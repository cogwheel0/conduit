//! The daemon's plain HTTP routes, with `Authorization: Bearer <token>`.
//!
//! * `POST /upload`: the file's bytes as the whole body, its name in a
//!   percent-encoded `x-conduit-filename` header (headers are Latin-1, and
//!   `résumé.pdf` must survive), progress reported as the body streams.
//! * `GET /files/{server}/{id}`: an attachment's bytes and content type.
//! * `POST /transcribe`, `GET /recordings/{id}`: dictation's recordings.
//!
//! The client never uses a proxy: the token is a bearer credential.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use bytes::Bytes;
use futures_util::StreamExt as _;
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use serde_json::Value;

use crate::protocol::{APP_ORIGIN, RpcError, RpcErrorExt as _, SUBPROTOCOL, codes, error};
use crate::secrets::subprotocol_token;
use conduit_protocol::routes;

/// A message on a [`DaemonSocket`].
pub use tokio_tungstenite::tungstenite::Message as SocketMessage;

/// A WebSocket to the daemon ([`HttpClient::websocket`]).
pub type DaemonSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// What `encodeURIComponent` leaves alone; Dart's `Uri.decodeComponent`
/// reverses it.
const COMPONENT: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'!')
    .remove(b'~')
    .remove(b'*')
    .remove(b'\'')
    .remove(b'(')
    .remove(b')');

pub fn encode_component(s: &str) -> String {
    utf8_percent_encode(s, COMPONENT).to_string()
}

/// A downloaded attachment.
#[derive(Clone, Debug)]
pub struct FileBytes {
    pub bytes: Bytes,
    pub content_type: String,
}

/// Whose recording `POST /transcribe` is given: its backend alone hears it,
/// and none hears one of a chat that names neither.
#[derive(Clone, Copy, Debug)]
pub enum TranscribeFor<'a> {
    /// A chat's: `model`'s backend, or that of the model it was saved with;
    /// refused once another account than `account` is in charge of the chats.
    Chat {
        account: Option<&'a str>,
        model: Option<&'a str>,
        chat_id: Option<&'a str>,
    },
    /// A note's: the Open WebUI server of `account`, whose note it is; refused
    /// once another account is in use.
    Note { account: Option<&'a str> },
}

#[derive(Clone)]
pub struct HttpClient {
    client: reqwest::Client,
    base: String,
    token: String,
}

/// Bytes sent so far and the total.
pub type Progress = Arc<dyn Fn(u64, u64) + Send + Sync>;

const CHUNK: usize = 64 * 1024;

/// The header that says whose server a file is for.
fn named(account: Option<&str>) -> Vec<(&'static str, String)> {
    account
        .map(|id| ("x-conduit-account", encode_component(id)))
        .into_iter()
        .collect()
}

/// The headers that say whose draft a file is of.
fn draft_headers(chat: Option<&str>, folder: Option<&str>) -> Vec<(&'static str, String)> {
    let of = [("x-conduit-chat", chat), ("x-conduit-folder", folder)];
    of.into_iter()
        .filter_map(|(name, id)| Some((name, encode_component(id?))))
        .collect()
}

impl HttpClient {
    pub fn new(port: u16, token: impl Into<String>) -> Self {
        Self::with_base(format!("http://127.0.0.1:{port}"), token)
    }

    pub fn with_base(base: impl Into<String>, token: impl Into<String>) -> Self {
        let client = reqwest::Client::builder()
            .no_proxy()
            .build()
            .expect("a plain-HTTP reqwest client always builds");
        Self {
            client,
            base: base.into(),
            token: token.into(),
        }
    }

    fn bearer(&self) -> String {
        format!("Bearer {}", self.token)
    }

    /// `http://127.0.0.1:{port}`.
    pub(crate) fn base(&self) -> &str {
        &self.base
    }

    pub(crate) fn token(&self) -> &str {
        &self.token
    }

    /// `POST /terminal-upload`: `body` as `name` into `directory` on the
    /// machine of the terminal `handle` names.
    pub async fn terminal_upload(
        &self,
        handle: &str,
        directory: &str,
        name: &str,
        body: Bytes,
    ) -> Result<(), RpcError> {
        let response = self
            .client
            .post(format!("{}/terminal-upload", self.base))
            .header("authorization", self.bearer())
            .header("x-conduit-filename", encode_component(name))
            .header("x-conduit-terminal", encode_component(handle))
            .header("x-conduit-directory", encode_component(directory))
            .body(body)
            .send()
            .await
            .map_err(transport)?;
        let status = response.status();
        if !status.is_success() {
            let text = response.text().await.map_err(transport)?;
            return Err(problem(status.as_u16(), &text));
        }
        Ok(())
    }

    /// Uploads `body` as `name`; answers the daemon's `UploadedFile` JSON.
    /// `progress` sees `(sent, total)` as chunks go out, ending at
    /// `(total, total)`.
    /// `POST /upload`. `attempt` (1 for the first) lets the daemon answer a
    /// failure with the core's advice on trying again (the error's `retry`
    /// and `retryAfterMs` args). `account`: whose server it is for
    /// (`x-conduit-account`); refused once another one is in use.
    pub async fn upload(
        &self,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        attempt: u32,
        account: Option<&str>,
    ) -> Result<Value, RpcError> {
        self.post_file(
            routes::UPLOAD,
            name,
            content_type,
            body,
            progress,
            attempt,
            None,
            None,
            &named(account),
        )
        .await
    }

    /// [`Self::upload`] for a message: a chat's (`x-conduit-message`), which
    /// the account may be refused, or, with `channel` (`x-conduit-channel`),
    /// a channel's, whose members may read the file.
    #[allow(clippy::too_many_arguments)]
    pub async fn upload_to(
        &self,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        attempt: u32,
        channel: Option<&str>,
        account: Option<&str>,
    ) -> Result<Value, RpcError> {
        let mut extra = named(account);
        if channel.is_none() {
            extra.push(("x-conduit-message", "1".into()));
        }
        self.post_file(
            routes::UPLOAD,
            name,
            content_type,
            body,
            progress,
            attempt,
            channel,
            None,
            &extra,
        )
        .await
    }

    /// `POST /hermes-files`: a file for a message to the Hermes gateway in
    /// use, held by the daemon on this computer, never sent to Open WebUI.
    /// The body is the file's raw bytes; the headers are those
    /// [`conduit_protocol::routes::HERMES_FILES`] names.
    /// `hold`: the composer's key for the file and this try's number; the
    /// daemon keeps one copy per key, the newest try's.
    pub async fn hermes_file(
        &self,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        hold: Option<(&str, u32)>,
    ) -> Result<Value, RpcError> {
        self.post_file(
            routes::HERMES_FILES,
            name,
            content_type,
            body,
            progress,
            1,
            None,
            hold,
            &[],
        )
        .await
    }

    /// `POST /direct-files`: a file held on this computer for the next
    /// message to `model` in `chat` (none for a new chat), beside `tray`, the
    /// message's other files as `(name, size, image)`, as
    /// [`conduit_protocol::routes::DIRECT_FILES`] names.
    #[allow(clippy::too_many_arguments)]
    pub async fn direct_file(
        &self,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        model: &str,
        chat: Option<&str>,
        tray: &[(String, u64, bool)],
        hold: Option<(&str, u32)>,
    ) -> Result<Value, RpcError> {
        let mut headers = vec![("x-conduit-model", encode_component(model))];
        if let Some(chat) = chat {
            headers.push(("x-conduit-chat", encode_component(chat)));
        }
        if !tray.is_empty() {
            let entries: Vec<String> = tray
                .iter()
                .map(|(name, size, image)| {
                    let kind = if *image { "image" } else { "file" };
                    format!("{}:{size}:{kind}", encode_component(name))
                })
                .collect();
            headers.push(("x-conduit-tray", entries.join(",")));
        }
        self.post_file(
            routes::DIRECT_FILES,
            name,
            content_type,
            body,
            progress,
            1,
            None,
            hold,
            &headers,
        )
        .await
    }

    /// `POST /librechat-files`: a file for the next message to `model`, a
    /// LibreChat model, sent at once to the LibreChat server of the account
    /// in use, as [`conduit_protocol::routes::LIBRECHAT_FILES`] names.
    /// `attempt`: which try this is, for the retry rules `/upload` has.
    #[allow(clippy::too_many_arguments)]
    pub async fn librechat_file(
        &self,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        model: &str,
        attempt: u32,
        account: Option<&str>,
    ) -> Result<Value, RpcError> {
        let mut headers = named(account);
        headers.push(("x-conduit-model", encode_component(model)));
        self.post_file(
            routes::LIBRECHAT_FILES,
            name,
            content_type,
            body,
            progress,
            attempt,
            None,
            None,
            &headers,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn post_file(
        &self,
        route: &str,
        name: &str,
        content_type: Option<&str>,
        body: Bytes,
        progress: Option<Progress>,
        attempt: u32,
        channel: Option<&str>,
        hold: Option<(&str, u32)>,
        extra: &[(&str, String)],
    ) -> Result<Value, RpcError> {
        let total = body.len() as u64;
        let sent = Arc::new(AtomicU64::new(0));
        let chunks: Vec<Bytes> = (0..body.len())
            .step_by(CHUNK)
            .map(|i| body.slice(i..(i + CHUNK).min(body.len())))
            .collect();
        let stream = futures_util::stream::iter(chunks).map(move |chunk| {
            let now = sent.fetch_add(chunk.len() as u64, Ordering::SeqCst) + chunk.len() as u64;
            if let Some(p) = &progress {
                p(now, total);
            }
            Ok::<Bytes, std::io::Error>(chunk)
        });
        let mut request = self
            .client
            .post(format!("{}{route}", self.base))
            .header("authorization", self.bearer())
            .header("x-conduit-filename", encode_component(name))
            .header("x-conduit-attempt", attempt.max(1))
            .header("content-length", total)
            .body(reqwest::Body::wrap_stream(stream));
        if let Some(ct) = content_type {
            request = request.header("content-type", ct);
        }
        if let Some(channel) = channel {
            request = request.header("x-conduit-channel", channel);
        }
        for (name, value) in extra {
            request = request.header(*name, value);
        }
        if let Some((key, try_)) = hold {
            request = request
                .header("x-conduit-hold-key", encode_component(key))
                .header("x-conduit-hold-sequence", try_);
        }
        let response = request.send().await.map_err(transport)?;
        let status = response.status();
        let text = response.text().await.map_err(transport)?;
        if !status.is_success() {
            return Err(problem(status.as_u16(), &text));
        }
        serde_json::from_str(&text).map_err(|e| error(codes::DECODE, e.to_string()))
    }

    /// `GET /files/{server}/{id}`.
    pub async fn file(&self, server_id: &str, file_id: &str) -> Result<FileBytes, RpcError> {
        let url = format!(
            "{}/files/{}/{}",
            self.base,
            encode_component(server_id),
            encode_component(file_id)
        );
        self.get_bytes(url).await
    }

    /// `POST /draft-files`: the daemon keeps a copy of a file attached to the
    /// unsent message in `chat` (none: a new one, in `folder` or none), and
    /// answers its name ([`conduit_protocol::routes::DRAFT_FILES`]).
    pub async fn keep_draft_file(
        &self,
        chat: Option<&str>,
        folder: Option<&str>,
        name: &str,
        body: Bytes,
    ) -> Result<String, RpcError> {
        let of = draft_headers(chat, folder);
        let kept = (self)
            .post_file(
                routes::DRAFT_FILES,
                name,
                None,
                body,
                None,
                1,
                None,
                None,
                &of,
            )
            .await?;
        serde_json::from_value::<conduit_protocol::KeptDraftFile>(kept)
            .map(|kept| kept.name)
            .map_err(|e| error(codes::DECODE, e.to_string()))
    }

    /// `GET /draft-files/{name}`: that copy, while the message's draft names it.
    pub async fn draft_file(
        &self,
        chat: Option<&str>,
        folder: Option<&str>,
        name: &str,
    ) -> Result<FileBytes, RpcError> {
        let url = format!(
            "{}{}/{}",
            self.base,
            routes::DRAFT_FILES,
            encode_component(name)
        );
        self.get_with(url, &draft_headers(chat, folder)).await
    }

    /// `GET /chat-pictures/{name}`: a picture that `chat` holds itself
    /// ([`conduit_protocol::ChatPictureDto`]).
    pub async fn chat_picture(&self, chat: &str, name: &str) -> Result<FileBytes, RpcError> {
        let url = format!(
            "{}{}/{}",
            self.base,
            routes::CHAT_PICTURES,
            encode_component(name)
        );
        self.get_with(url, &draft_headers(Some(chat), None)).await
    }

    /// `GET /files/{server}/models/{model}`: a model's profile image (the
    /// one it keeps, or a picture on its server); 404 when it has none.
    pub async fn model_image(
        &self,
        server_id: &str,
        model_id: &str,
    ) -> Result<FileBytes, RpcError> {
        let url = format!(
            "{}/files/{}/models/{}",
            self.base,
            encode_component(server_id),
            encode_component(model_id)
        );
        self.get_bytes(url).await
    }

    /// `GET /media/{kind}?url=`: a picture (`kind` `image`) or a PDF
    /// (`pdf`) on another site, fetched by the daemon with nothing of the
    /// user's sent along. Refused with `media.tooLarge`, `media.wrongType`,
    /// `media.timedOut` or `media.failed`.
    pub async fn media(&self, kind: &str, url: &str) -> Result<FileBytes, RpcError> {
        let url = format!(
            "{}/media/{}?url={}",
            self.base,
            encode_component(kind),
            encode_component(url)
        );
        self.get_bytes(url).await
    }

    /// `GET /tts/{jobId}`: the audio of a `voice.speak` job.
    pub async fn speech(&self, job_id: &str) -> Result<FileBytes, RpcError> {
        let url = format!("{}/tts/{}", self.base, encode_component(job_id));
        self.get_bytes(url).await
    }

    /// A WebSocket on the daemon at `path` (`/calls/{handle}`, a realtime
    /// call's audio), opened as the RPC socket is: the app's origin and the
    /// session token in the subprotocols. Runs on the shared runtime.
    pub async fn websocket(&self, path: &str) -> Result<DaemonSocket, RpcError> {
        use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
        use tokio_tungstenite::tungstenite::http::HeaderValue;

        let url = format!("{}{}", self.base.replacen("http", "ws", 1), path);
        let mut request = url
            .into_client_request()
            .map_err(|e| error(codes::INTERNAL, e.to_string()))?;
        let headers = request.headers_mut();
        headers.insert("Origin", HeaderValue::from_static(APP_ORIGIN));
        let protocols = format!("{SUBPROTOCOL}, {}", subprotocol_token(&self.token));
        headers.insert(
            "Sec-WebSocket-Protocol",
            HeaderValue::from_str(&protocols).map_err(|e| error(codes::INTERNAL, e.to_string()))?,
        );
        let (socket, _) = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            crate::link::connect(request),
        )
        .await
        .map_err(|_| error(codes::DAEMON_UNAVAILABLE, "the daemon did not answer"))?
        .map_err(|e| error(codes::DAEMON_UNAVAILABLE, e.to_string()))?;
        Ok(socket)
    }

    /// `POST /transcribe`: `wav` (16 kHz mono) as text, by `engine`
    /// (`server`, `local`; the saved one when None) for the backend of whom it
    /// is `for_`.
    /// Answers the daemon's `VoiceTranscript` JSON.
    pub async fn transcribe(
        &self,
        wav: Bytes,
        engine: Option<&str>,
        for_: TranscribeFor<'_>,
    ) -> Result<Value, RpcError> {
        let mut url = format!("{}/transcribe", self.base);
        let mut query = vec![];
        let mut headers = vec![];
        if let Some(engine) = engine {
            query.push(format!("engine={}", encode_component(engine)));
        }
        match for_ {
            TranscribeFor::Chat {
                account,
                model,
                chat_id,
            } => {
                headers = named(account);
                if let Some(model) = model {
                    query.push(format!("model={}", encode_component(model)));
                }
                if let Some(chat_id) = chat_id {
                    query.push(format!("chatId={}", encode_component(chat_id)));
                }
            }
            TranscribeFor::Note { account } => {
                query.push("note=true".into());
                headers = named(account);
            }
        }
        if !query.is_empty() {
            url = format!("{url}?{}", query.join("&"));
        }
        let mut request = self
            .client
            .post(url)
            .header("authorization", self.bearer())
            .header("content-type", "audio/wav");
        for (name, value) in headers {
            request = request.header(name, value);
        }
        let response = request.body(wav).send().await.map_err(transport)?;
        let status = response.status();
        let text = response.text().await.map_err(transport)?;
        if !status.is_success() {
            return Err(problem(status.as_u16(), &text));
        }
        serde_json::from_str(&text).map_err(|e| error(codes::DECODE, e.to_string()))
    }

    /// `GET /recordings/{id}`: a draft's saved recording as WAV.
    pub async fn recording(
        &self,
        id: &str,
        chat_id: Option<&str>,
        folder_id: Option<&str>,
    ) -> Result<FileBytes, RpcError> {
        let mut url = format!("{}/recordings/{}", self.base, encode_component(id));
        let query: Vec<String> = [("chatId", chat_id), ("folderId", folder_id)]
            .into_iter()
            .filter_map(|(k, v)| v.map(|v| format!("{k}={}", encode_component(v))))
            .collect();
        if !query.is_empty() {
            url = format!("{url}?{}", query.join("&"));
        }
        self.get_bytes(url).await
    }

    /// `GET /recordings/{id}?noteId=`: one of a note's recordings still
    /// waiting to upload, as recorded. `account`: the one the note was opened under.
    pub async fn note_recording(
        &self,
        note_id: &str,
        id: &str,
        account: Option<&str>,
    ) -> Result<FileBytes, RpcError> {
        let mut url = format!(
            "{}/recordings/{}?noteId={}",
            self.base,
            encode_component(id),
            encode_component(note_id)
        );
        if let Some(account) = account {
            url = format!("{url}&accountId={}", encode_component(account));
        }
        self.get_bytes(url).await
    }

    async fn get_bytes(&self, url: String) -> Result<FileBytes, RpcError> {
        self.get_with(url, &[]).await
    }

    async fn get_with(
        &self,
        url: String,
        headers: &[(&str, String)],
    ) -> Result<FileBytes, RpcError> {
        let mut request = self.client.get(url).header("authorization", self.bearer());
        for (name, value) in headers {
            request = request.header(*name, value);
        }
        let response = request.send().await.map_err(transport)?;
        let status = response.status();
        let content_type = response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("application/octet-stream")
            .to_string();
        let bytes = response.bytes().await.map_err(transport)?;
        if !status.is_success() {
            return Err(problem(status.as_u16(), &String::from_utf8_lossy(&bytes)));
        }
        Ok(FileBytes {
            bytes,
            content_type,
        })
    }
}

fn transport(e: reqwest::Error) -> RpcError {
    error(codes::HTTP, e.to_string()).retryable()
}

/// The daemon's error body (`{code, args, debugMessage, retryable}`), or a
/// status-only error.
fn problem(status: u16, body: &str) -> RpcError {
    if let Ok(e) = serde_json::from_str::<RpcError>(body)
        && !e.code.as_str().is_empty()
    {
        return e;
    }
    let mut e = error(codes::HTTP, format!("HTTP {status}"));
    e.args.insert("status".into(), status.to_string());
    e
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filenames_encode_like_encode_uri_component() {
        assert_eq!(encode_component("résumé.pdf"), "r%C3%A9sum%C3%A9.pdf");
        assert_eq!(encode_component("a b+c/d"), "a%20b%2Bc%2Fd");
        assert_eq!(encode_component("it's (1)!~*"), "it's%20(1)!~*");
    }
}

//! How the app reaches the daemon, ported from `subprotocol.dart`,
//! `protocol_version.dart` and `ConduitHttpRoutes` in `http_routes.dart`.

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;

/// The `Origin` header every WebSocket upgrade must carry, `/rpc` and
/// `/terminal/*` alike. A browser page cannot claim it; a missing one is
/// refused.
pub const APP_ORIGIN: &str = "app://conduit";

/// The subprotocol that identifies a Conduit client, and the one the daemon
/// echoes back.
pub const SUBPROTOCOL: &str = "conduit.v1";

/// The JSON-RPC notification every event travels under, its params an
/// [`crate::EventEnvelope`].
pub const EVENT_NOTIFICATION: &str = "event";

/// The member of a call's params that asks to be told while the call waits
/// for a person (`kWaitToken` in the Dart package): its value names the call
/// in [`WAIT_NOTIFICATION`].
pub const WAIT_TOKEN: &str = "waitToken";

/// The JSON-RPC notification that a call waits for a person (`waits`), or
/// does no more (`kWaitNotification`).
pub const WAIT_NOTIFICATION: &str = "waiting";

const TOKEN_PREFIX: &str = "tk.";

/// The `Sec-WebSocket-Protocol` list to offer with the upgrade:
/// [`SUBPROTOCOL`], then the session token as `tk.` + its UTF-8 bytes in
/// base64url without padding (`=` is not legal in a subprotocol token).
pub fn subprotocols(session_token: &str) -> [String; 2] {
    [
        SUBPROTOCOL.to_owned(),
        format!("{TOKEN_PREFIX}{}", URL_SAFE_NO_PAD.encode(session_token)),
    ]
}

/// HTTP paths served beside the RPC socket. Requests carry
/// `Authorization: Bearer <session token>`.
pub mod routes {
    /// The JSON-RPC WebSocket.
    pub const RPC: &str = "/rpc";

    /// `POST` multipart: an attachment, streamed to the server. Answers with
    /// an [`crate::UploadedFile`]. `x-conduit-account` (percent-encoded,
    /// optional) says whose server it is for: refused (`auth.sessionExpired`)
    /// unread when another account is in use.
    pub const UPLOAD: &str = "/upload";

    /// `POST` a recording as the body, its type as `content-type`: answers
    /// with a [`crate::VoiceTranscript`].
    pub const TRANSCRIBE: &str = "/transcribe";

    /// `POST` with `x-conduit-terminal` (a handle) and `x-conduit-directory`:
    /// an upload into a terminal's files. Same body as [`UPLOAD`].
    pub const TERMINAL_UPLOAD: &str = "/terminal-upload";

    /// `POST`, the file's bytes as the raw body: a file or image for a
    /// message to the Hermes gateway in use, held on this computer until the
    /// message is sent. Never sent to Open WebUI. Answers with an
    /// [`crate::UploadedFile`] whose id `turns.send` names.
    ///
    /// Headers: `authorization` (the bearer token); `x-conduit-filename`,
    /// the file's name, percent-encoded (required); `content-type`
    /// (optional); `content-length` (optional: one that declares a body
    /// past the per-file limit is refused before the body is read; without
    /// it the body is read until it passes that limit, then refused);
    /// `x-conduit-hold-key`, the
    /// composer's file, and `x-conduit-hold-sequence`, this try of it
    /// (optional: one copy is held per key, the newest try's).
    pub const HERMES_FILES: &str = "/hermes-files";

    /// `POST`, the file's bytes as the raw body: a file for the next message
    /// to a Direct (or Apple) model, held on this computer and carried by the
    /// model's own request to its provider (which may be remote); never
    /// uploaded to an account's server. Taken only when the
    /// core's verdict for the chat is `device` (`ComposerOptions::
    /// attachment_route`). Headers as [`HERMES_FILES`], and
    /// `x-conduit-model` (required), `x-conduit-chat` and `x-conduit-tray`
    /// (the message's other files, `name:size:kind` each, the name
    /// percent-encoded, comma-separated). A refusal names the core's reason
    /// in `args.reason`, with `args.limit`.
    pub const DIRECT_FILES: &str = "/direct-files";

    /// `POST`, the file's bytes as the raw body: the daemon keeps a copy of a
    /// file attached to an unsent message, for its draft to name. Answers a
    /// [`crate::KeptDraftFile`]. `x-conduit-filename` (percent-encoded), and
    /// `x-conduit-chat` or, for a new chat in one, `x-conduit-folder`.
    /// `GET` of a kept name under it, with the same chat or folder: the bytes.
    pub const DRAFT_FILES: &str = "/draft-files";

    /// `GET` of a name under it ([`crate::ChatPictureDto`]), with the chat it is
    /// in as `x-conduit-chat`: a picture that the chat holds itself.
    pub const CHAT_PICTURES: &str = "/chat-pictures";

    /// `POST`, the file's bytes as the raw body: a file for the next message
    /// to a LibreChat model, sent at once to the LibreChat server of the
    /// account in use, which keeps it for the turn that names its id. Taken
    /// only when the core's verdict is `libreChat`. Headers as `/upload`'s,
    /// and `x-conduit-model` (required). A refusal past the server's limit
    /// carries `args.limit`; a failure the `/upload` retry args.
    pub const LIBRECHAT_FILES: &str = "/librechat-files";

    /// `GET`: a file from the server, fetched with its credentials.
    pub fn file(server_id: &str, file_id: &str) -> String {
        format!("/files/{server_id}/{file_id}")
    }

    /// `GET`: the audio of a `voice.speak` job.
    pub fn tts(job_id: &str) -> String {
        format!("/tts/{job_id}")
    }

    /// `WS`: the raw byte tunnel to a terminal's shell.
    pub fn terminal(handle: &str) -> String {
        format!("/terminal/{handle}")
    }
}

//! A terminal's shell: `WS /terminal/{handle}` on the daemon, which opens
//! the session, sends the credential and then pipes bytes both ways.
//!
//! [`spawn`] runs the socket on the shared runtime. Keystrokes go up as
//! binary frames; `resize` and `ping` as JSON text, as Open Terminal reads
//! them. The shell's output reaches `on_output` on a runtime thread, where
//! a terminal emulator can parse it without holding up the UI thread; the
//! end of the socket reaches `on_closed` once, with the close code when
//! there was one.
//!
//! A shell that went on without the window is joined again: what it said
//! before comes first, between the daemon's `{"type":"replay","on":true}` and
//! the same with false, and `on_output` hears that it is a replay.

use std::time::Duration;

use futures_util::{SinkExt as _, StreamExt as _};
use tokio::sync::mpsc;
use tokio::time::{interval, timeout};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
use tokio_tungstenite::tungstenite::http::HeaderValue;

use crate::http::{HttpClient, encode_component};
use crate::protocol::{APP_ORIGIN, SUBPROTOCOL};
use crate::runtime;
use crate::secrets::subprotocol_token;

/// What the window sends the shell.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TerminalInput {
    /// Keystrokes and pasted text, as the shell reads them.
    Bytes(Vec<u8>),
    /// The visible grid's new size.
    Resize { cols: u16, rows: u16 },
}

impl TerminalInput {
    fn message(&self) -> Message {
        match self {
            Self::Bytes(bytes) => Message::binary(bytes.clone()),
            Self::Resize { cols, rows } => Message::text(
                serde_json::json!({"type": "resize", "cols": cols, "rows": rows}).to_string(),
            ),
        }
    }
}

/// How a shell's socket ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TerminalEnd {
    /// It never opened: the daemon refused the upgrade or could not be
    /// reached.
    Refused(String),
    /// It opened and later closed, with the code the far end gave.
    Closed(Option<u16>),
    /// It opened and broke off: nobody closed it.
    Lost,
    /// The window let it go.
    Dropped,
}

impl TerminalEnd {
    /// Whether the socket went and not the shell: it never opened, it broke
    /// off, or the daemon gave up on a window that didn't answer its pings
    /// (going away).
    pub fn is_lost(&self) -> bool {
        matches!(
            self,
            Self::Refused(_) | Self::Lost | Self::Closed(Some(1001))
        )
    }
}

enum Command {
    Input(TerminalInput),
    Close,
}

/// The window's end of a running shell. Clones share the socket, which
/// closes on [`TerminalLink::close`] or when the last clone goes.
#[derive(Clone)]
pub struct TerminalLink {
    input: mpsc::UnboundedSender<Command>,
}

impl TerminalLink {
    /// A link with no socket behind it, for a test of what holds one: a
    /// socket's thread would wake the test's tasks from outside.
    pub fn to_nowhere() -> Self {
        Self {
            input: mpsc::unbounded_channel().0,
        }
    }

    /// Queues `input` for the shell; false once the socket is gone.
    pub fn send(&self, input: TerminalInput) -> bool {
        self.input.send(Command::Input(input)).is_ok()
    }

    /// Closes the socket (the shell's session ends).
    pub fn close(&self) {
        let _ = self.input.send(Command::Close);
    }
}

/// How often the shell is pinged while idle, as mobile's terminal does, so
/// proxies between here and the terminal keep the socket open.
const PING_EVERY: Duration = Duration::from_secs(25);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// What is known of a shell before the first it says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShellNews {
    /// The daemon took the socket.
    Opened,
    /// Which shell it is, and whether it goes on without the window.
    Is(String, bool),
}

/// Which of a terminal's shells a socket is for.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum ShellAsk {
    /// The page's newest, or a new one.
    #[default]
    Any,
    /// The one the page had, if it still runs; else any.
    Last(String),
    /// The one somebody chose, or none.
    Chosen(String),
}

impl ShellAsk {
    fn query(&self) -> String {
        match self {
            Self::Any => String::new(),
            Self::Last(id) => format!("?last={}", encode_component(id)),
            Self::Chosen(id) => format!("?shell={}", encode_component(id)),
        }
    }
}

/// Opens `handle`'s shell through the daemon `http` names, and pumps it
/// until either end closes. `initial` (the grid's size, say) goes out
/// first; `on_news` hears of the shell before `on_output` does.
pub fn spawn(
    http: &HttpClient,
    handle: &str,
    ask: &ShellAsk,
    initial: Vec<TerminalInput>,
    mut on_news: impl FnMut(ShellNews) + Send + 'static,
    mut on_output: impl FnMut(&[u8], bool) + Send + 'static,
    on_closed: impl FnOnce(TerminalEnd) + Send + 'static,
) -> TerminalLink {
    let (tx, mut rx) = mpsc::unbounded_channel::<Command>();
    let url = format!(
        "{}/terminal/{}{}",
        http.base().replacen("http://", "ws://", 1),
        encode_component(handle),
        ask.query()
    );
    let token = http.token().to_string();
    runtime::shared().spawn(async move {
        let request = match connect_request(&url, &token) {
            Ok(request) => request,
            Err(e) => return on_closed(TerminalEnd::Refused(e)),
        };
        let connected = timeout(CONNECT_TIMEOUT, tokio_tungstenite::connect_async(request)).await;
        let mut ws = match connected {
            Ok(Ok((ws, _))) => ws,
            Ok(Err(e)) => return on_closed(TerminalEnd::Refused(e.to_string())),
            Err(_) => return on_closed(TerminalEnd::Refused("connect timed out".into())),
        };
        on_news(ShellNews::Opened);
        for input in initial {
            if ws.send(input.message()).await.is_err() {
                return on_closed(TerminalEnd::Lost);
            }
        }
        let mut ping = interval(PING_EVERY);
        ping.tick().await;
        let mut replay = false;
        let end = loop {
            tokio::select! {
                command = rx.recv() => match command {
                    Some(Command::Input(input)) => {
                        if ws.send(input.message()).await.is_err() {
                            break TerminalEnd::Lost;
                        }
                    }
                    Some(Command::Close) | None => {
                        let _ = ws.close(None).await;
                        break TerminalEnd::Dropped;
                    }
                },
                _ = ping.tick() => {
                    let ping = Message::text(r#"{"type":"ping"}"#);
                    if ws.send(ping).await.is_err() {
                        break TerminalEnd::Lost;
                    }
                }
                message = ws.next() => match message {
                    Some(Ok(Message::Binary(bytes))) => on_output(&bytes, replay),
                    Some(Ok(Message::Text(text))) => {
                        // A server's own JSON (a pong) is not output.
                        if !text.trim_start().starts_with('{') {
                            on_output(text.as_bytes(), replay);
                        } else if let Some(on) = replay_mark(&text) {
                            replay = on;
                        } else if let Some((id, keeps)) = shell_named(&text) {
                            on_news(ShellNews::Is(id, keeps));
                        }
                    }
                    Some(Ok(Message::Close(frame))) => {
                        break TerminalEnd::Closed(frame.map(|f| u16::from(f.code)));
                    }
                    Some(Ok(_)) => {}
                    Some(Err(_)) | None => break TerminalEnd::Lost,
                },
            }
        };
        on_closed(end);
    });
    TerminalLink { input: tx }
}

/// Whether the daemon says with `text` that a replay begins or ends.
fn replay_mark(text: &str) -> Option<bool> {
    let mark: serde_json::Value = serde_json::from_str(text).ok()?;
    (mark["type"] == "replay").then(|| mark["on"].as_bool())?
}

/// The shell the daemon names with `text`, and whether it goes on without the
/// window.
fn shell_named(text: &str) -> Option<(String, bool)> {
    let mark: serde_json::Value = serde_json::from_str(text).ok()?;
    let id = mark["id"].as_str().filter(|_| mark["type"] == "shell")?;
    Some((id.to_string(), mark["keeps"] == true))
}

fn connect_request(
    url: &str,
    token: &str,
) -> Result<tokio_tungstenite::tungstenite::handshake::client::Request, String> {
    let mut request = url.into_client_request().map_err(|e| e.to_string())?;
    let headers = request.headers_mut();
    headers.insert("Origin", HeaderValue::from_static(APP_ORIGIN));
    let protocols = format!("{SUBPROTOCOL}, {}", subprotocol_token(token));
    headers.insert(
        "Sec-WebSocket-Protocol",
        HeaderValue::from_str(&protocols).map_err(|e| e.to_string())?,
    );
    Ok(request)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn input_goes_up_as_the_shell_reads_it() {
        assert_eq!(
            TerminalInput::Bytes(b"ls\r".to_vec()).message(),
            Message::binary(b"ls\r".to_vec())
        );
        let Message::Text(text) = (TerminalInput::Resize {
            cols: 100,
            rows: 30,
        })
        .message() else {
            panic!("a resize is text");
        };
        let value: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(
            value,
            serde_json::json!({"type": "resize", "cols": 100, "rows": 30})
        );
    }

    #[test]
    fn a_replay_is_marked_by_the_daemon() {
        assert_eq!(replay_mark(r#"{"type":"replay","on":true}"#), Some(true));
        assert_eq!(replay_mark(r#"{"type":"replay","on":false}"#), Some(false));
        assert_eq!(replay_mark(r#"{"type":"pong"}"#), None);
        assert_eq!(replay_mark("{ not json"), None);
    }

    #[test]
    fn a_socket_says_which_shell_it_is_for_and_hears_which_it_is() {
        for (ask, query) in [
            (ShellAsk::Any, ""),
            (ShellAsk::Last("s 1".into()), "?last=s%201"),
            (ShellAsk::Chosen("a&b".into()), "?shell=a%26b"),
        ] {
            assert_eq!(ask.query(), query);
        }
        assert_eq!(
            shell_named(r#"{"type":"shell","id":"s-1","keeps":true}"#),
            Some(("s-1".to_string(), true))
        );
        for other in [r#"{"type":"pong"}"#, r#"{"type":"replay","on":true}"#, "{"] {
            assert_eq!(shell_named(other), None);
        }
    }

    #[test]
    fn the_socket_authenticates_as_the_rpc_connection_does() {
        let request = connect_request("ws://127.0.0.1:1/terminal/h", "tok").unwrap();
        assert_eq!(request.headers()["Origin"], APP_ORIGIN);
        let protocols = request.headers()["Sec-WebSocket-Protocol"]
            .to_str()
            .unwrap();
        assert!(protocols.starts_with(SUBPROTOCOL));
        assert!(protocols.contains(&subprotocol_token("tok")));
    }
}

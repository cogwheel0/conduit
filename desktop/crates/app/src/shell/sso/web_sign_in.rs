//! Sign-in through Open WebUI's own page (0.14.2 and later), for SSO, a
//! trusted header, or a sign-in proxy in front of the server.
//!
//! The daemon asks the server for a sign-in request (`auth.beginWebSignIn`)
//! and keeps its secrets. [`run_web_sign_in`] shows the server's approval
//! page in a window with a non-persistent store, and catches the page's last
//! navigation, to `http://127.0.0.1:<port>`, which nothing listens on: it
//! goes to `auth.completeWebSignIn` instead of loading. Closing the window
//! ends the request (`auth.cancelWebSignIn`), as running out of time does.
//!
//! WebKit asks about each navigation synchronously, so [`nav`] is the
//! desktop's copy of the core's `classifyWebSignInNavigation`, held to the
//! core's cases (`web_sign_in_navigation.json`).

use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{AuthSnapshot, ErrorCode, WebSignInStarted};
use gpui_kit::{App, Task};
use url::{Host, Url};

/// As long as the server keeps a sign-in request: the window closes then.
pub const WEB_SIGN_IN_TIMEOUT: Duration = Duration::from_secs(600);

/// What the window does with one navigation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Nav {
    /// The sign-in's callback: cancelled, and handed to the daemon.
    Callback,
    /// Never loaded, and the sign-in goes on: another loopback address or
    /// port, a file, data or script URL, or an app's own scheme.
    Block,
    /// An ordinary web page: the server's or the identity provider's.
    Allow,
}

/// [`Nav`] for `url` while the sign-in waits for `callback_prefix`, for the
/// server at `server_urls` (its own origin loads even on this Mac).
pub fn nav(url: &str, callback_prefix: &str, server_urls: &[&str]) -> Nav {
    let url = url.trim();
    let Ok(callback) = Url::parse(callback_prefix) else {
        return Nav::Block;
    };
    // A host that is not ASCII is read differently by each parser (WebKit
    // hands a real international name on in its `xn--` form).
    if !host_is_ascii(url) {
        return Nav::Block;
    }
    let Ok(u) = Url::parse(url) else {
        return Nav::Block;
    };
    match u.scheme() {
        "about" => {
            // A frame's own blank page, never a document from anywhere.
            return match u.path().to_ascii_lowercase().as_str() {
                "blank" | "srcdoc" => Nav::Allow,
                _ => Nav::Block,
            };
        }
        "http" | "https" => {}
        _ => return Nav::Block,
    }
    let Some(host) = u.host() else {
        return Nav::Block;
    };
    if u.scheme() == "http"
        && u.port().is_some()
        && u.port() == callback.port()
        && matches!(host, Host::Ipv4(_))
        && Some(host.clone()) == callback.host()
    {
        return Nav::Callback;
    }
    if server_urls.iter().any(|s| same_origin(&u, s)) {
        return Nav::Allow;
    }
    if is_loopback(&host) {
        Nav::Block
    } else {
        Nav::Allow
    }
}

/// Whether `url` is exactly `server`'s origin: scheme, host and port.
fn same_origin(url: &Url, server: &str) -> bool {
    let server = server.trim();
    if !host_is_ascii(server) {
        return false;
    }
    let Ok(s) = Url::parse(server) else {
        return false;
    };
    s.has_host()
        && s.scheme() == url.scheme()
        && s.host() == url.host()
        && s.port_or_known_default() == url.port_or_known_default()
}

fn is_loopback(host: &Host<&str>) -> bool {
    let v4 = |o: [u8; 4]| o[0] == 127 || o == [0; 4];
    match host {
        Host::Ipv4(a) => v4(a.octets()),
        Host::Ipv6(a) => {
            let b = a.octets();
            let zero_head = b[..10].iter().all(|&x| x == 0);
            let zero_twelve = zero_head && b[10] == 0 && b[11] == 0;
            let mapped = zero_head && b[10] == 0xff && b[11] == 0xff;
            let tail = [b[12], b[13], b[14], b[15]];
            // `::1`, and an IPv4 loopback mapped (`::ffff:127.0.0.1`) or in
            // the old compatible form (`::127.0.0.1`); `::` among them.
            (zero_twelve && tail == [0, 0, 0, 1]) || ((mapped || zero_twelve) && v4(tail))
        }
        Host::Domain(d) => {
            let name = d.strip_suffix('.').unwrap_or(d);
            name == "localhost" || name.ends_with(".localhost")
        }
    }
}

/// Whether the host written in `url`, its escapes decoded, is ASCII. A URL
/// with no authority (`about:`, `data:`) has none to check.
fn host_is_ascii(url: &str) -> bool {
    let Some((_, rest)) = url.split_once("://") else {
        return true;
    };
    let authority = rest.split(['/', '?', '#', '\\']).next().unwrap_or("");
    let host = authority.rsplit('@').next().unwrap_or("");
    let hex = |b: u8| (b as char).to_digit(16);
    let bytes = host.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let mut byte = bytes[i];
        if byte == b'%'
            && let (Some(hi), Some(lo)) = (
                bytes.get(i + 1).and_then(|&b| hex(b)),
                bytes.get(i + 2).and_then(|&b| hex(b)),
            )
        {
            byte = (hi * 16 + lo) as u8;
            i += 2;
        }
        if !byte.is_ascii() {
            return false;
        }
        i += 1;
    }
    true
}

/// Which window a begin's answer calls for.
#[derive(Debug, PartialEq)]
pub enum SsoPath {
    /// The server's own page (Open WebUI 0.14.2 and later).
    ServerPage(WebSignInStarted),
    /// The server has no sign-in for apps there (before 0.14.2): the window
    /// that reads its session as before.
    ReadsSession,
    /// No window: the begin was refused, for the reason it gives.
    Refused(RpcError),
}

/// [`SsoPath`] from `auth.beginWebSignIn`'s answer. Only the daemon's
/// "unsupported" (a server that said a version before 0.14.2, or that has no
/// such route) keeps the earlier window: any other refusal is told as is.
pub fn sso_path(begun: Result<WebSignInStarted, RpcError>) -> SsoPath {
    match begun {
        Ok(started) => SsoPath::ServerPage(started),
        Err(e)
            if e.code == ErrorCode::SignInFailed
                && e.args.get("reason").map(String::as_str) == Some("unsupported") =>
        {
            SsoPath::ReadsSession
        }
        Err(e) => SsoPath::Refused(e),
    }
}

/// What [`run_web_sign_in`] ends with.
#[derive(Debug)]
pub enum WebSignInOutcome {
    /// The daemon's answer to `auth.completeWebSignIn`.
    Completed(Box<Result<AuthSnapshot, RpcError>>),
    /// The user closed the window; its request ended.
    Cancelled,
    TimedOut,
    Failed(String),
}

/// What a sign-in whose window closed (or ran out of time) while its code
/// was being exchanged ends as, from the daemon's late `answer`: signed in
/// only when the daemon kept the session before the cancel reached it,
/// which a cancel does not undo; otherwise as the window ended.
pub fn after_close(
    answer: Result<AuthSnapshot, RpcError>,
    ended: WebSignInOutcome,
) -> WebSignInOutcome {
    match answer {
        Ok(snapshot) if snapshot.is_authenticated => {
            WebSignInOutcome::Completed(Box::new(Ok(snapshot)))
        }
        _ => ended,
    }
}

/// Opens the server's approval page from `started` for the server at
/// `server_url`, and resolves once the daemon answered its callback, or the
/// window closed or ran out of time (the request ended then).
pub fn run_web_sign_in(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: crate::stores::rpc::Rpc,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    if super::origin_of(&started.approval_url).is_none() {
        return Task::ready(WebSignInOutcome::Failed(
            "not an http(s) approval page".into(),
        ));
    }
    #[cfg(target_os = "macos")]
    {
        super::macos::web_sign_in_window::run(started, server_url, title, rpc, cx)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (server_url, title, rpc, cx);
        Task::ready(WebSignInOutcome::Failed("needs macOS for now".into()))
    }
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use super::*;

    /// The core's cases, against the desktop's copy of the rule.
    #[test]
    fn navigations_read_as_the_cores_shared_cases_read_them() {
        let file = crate::shared_cases::file("web_sign_in_navigation.json");
        let callback = file["callbackPrefix"].as_str().expect("callbackPrefix");
        let cases = file["cases"].as_array().expect("cases");
        assert!(!cases.is_empty());
        let mut failures = vec![];
        for case in cases {
            let name = case["case"].as_str().expect("case");
            let url = case["url"].as_str().expect("url");
            let servers: Vec<&str> = case
                .get("server")
                .and_then(Value::as_str)
                .into_iter()
                .collect();
            let want = match case["expected"].as_str() {
                Some("callback") => Nav::Callback,
                Some("block") => Nav::Block,
                Some("allow") => Nav::Allow,
                other => panic!("{name}: unknown expectation {other:?}"),
            };
            let got = nav(url, callback, &servers);
            if got != want {
                failures.push(format!(
                    "{name}: the desktop gives {got:?}, the core {want:?}"
                ));
            }
        }
        assert!(failures.is_empty(), "{}", failures.join("\n"));
    }

    fn refused(code: ErrorCode, reason: Option<&str>) -> RpcError {
        let mut e = RpcError::new(code);
        if let Some(reason) = reason {
            e.args.insert("reason".into(), reason.into());
        }
        e
    }

    #[test]
    fn only_a_server_without_the_sign_in_keeps_the_earlier_window() {
        let started = WebSignInStarted {
            approval_url: "https://chat.example/auth/sessions/abc".into(),
            callback_prefix: "http://127.0.0.1:50123".into(),
        };
        assert_eq!(sso_path(Ok(started.clone())), SsoPath::ServerPage(started));
        assert_eq!(
            sso_path(Err(refused(ErrorCode::SignInFailed, Some("unsupported")))),
            SsoPath::ReadsSession
        );
        // Refusals of the sign-in itself, and a server not reached: no
        // window that could not sign in either.
        for e in [
            refused(ErrorCode::SignInDisabled, Some("disabled")),
            refused(ErrorCode::SignInFailed, Some("refused")),
            refused(ErrorCode::SessionExpired, Some("superseded")),
            refused(ErrorCode::ConnectionFailed, None),
        ] {
            assert_eq!(sso_path(Err(e.clone())), SsoPath::Refused(e));
        }
    }

    fn snapshot(authenticated: bool) -> AuthSnapshot {
        serde_json::from_value(serde_json::json!({
            "phase": if authenticated { "authenticated" } else { "error" },
            "isAuthenticated": authenticated,
            "isLoading": false,
        }))
        .unwrap()
    }

    #[test]
    fn a_late_answer_after_the_window_closed_signs_in_only_what_was_kept() {
        // The daemon refused the commit once the cancel reached it.
        let refused = refused(ErrorCode::SessionExpired, Some("superseded"));
        assert!(matches!(
            after_close(Err(refused), WebSignInOutcome::Cancelled),
            WebSignInOutcome::Cancelled
        ));
        assert!(matches!(
            after_close(Ok(snapshot(false)), WebSignInOutcome::TimedOut),
            WebSignInOutcome::TimedOut
        ));
        // It had kept the session before the cancel came: that stands.
        assert!(matches!(
            after_close(Ok(snapshot(true)), WebSignInOutcome::Cancelled),
            WebSignInOutcome::Completed(answer)
                if answer.as_ref().as_ref().is_ok_and(|s| s.is_authenticated)
        ));
    }
}

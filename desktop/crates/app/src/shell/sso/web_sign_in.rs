//! Sign-in through Open WebUI's own page (0.14.2 and later), for SSO, a
//! trusted header, or a sign-in proxy in front of the server.
//!
//! The daemon asks the server for a sign-in request (`auth.beginWebSignIn`)
//! and keeps its secrets. [`run_web_sign_in`] shows the server's approval
//! page in a window with a non-persistent store, and catches the page's last
//! navigation, to `http://127.0.0.1:<port>`, which nothing listens on: it
//! goes to `auth.completeWebSignIn` instead of loading. Every way the window
//! ends but a kept sign-in ends the request (`auth.cancelWebSignIn`, once):
//! a close, running out of time, a failed daemon call, or no window at all
//! ([`follow`], [`finish`]).
//!
//! WebKit asks about each navigation synchronously, so [`nav`] is the
//! desktop's copy of the core's `classifyWebSignInNavigation`, held to the
//! core's cases (`web_sign_in_navigation.json`).

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{
    AuthSnapshot, ErrorCode, NoParams, WebSignInCancel, WebSignInStarted, methods,
};
use futures::stream::FusedStream;
use futures::{FutureExt as _, StreamExt as _};
use gpui_kit::{App, AsyncApp, Task};
use url::{Host, Url};

use super::attempt::Attempt;
use super::proxy_sign_in::Refusal;
use crate::stores::rpc::Rpc;

/// As long as the server keeps a sign-in request: the window closes then.
pub const WEB_SIGN_IN_TIMEOUT: Duration = Duration::from_secs(600);

/// What the window does with one navigation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Nav {
    /// The sign-in's callback: cancelled, and handed to the daemon.
    Callback,
    /// Never loaded: another loopback address or port, a file, data or script
    /// URL, or an app's own scheme. The sign-in goes on, unless the page itself
    /// was to go to a web address: its window ends then, as for a page that
    /// can't be loaded.
    Block,
    /// An ordinary web page: the server's or the identity provider's.
    Allow,
}

/// [`Nav`] for `url` while the sign-in waits for `callback_prefix`, for the
/// server at `server_urls` (its own origin loads even on this Mac).
pub fn nav(url: &str, callback_prefix: &str, server_urls: &[&str]) -> Nav {
    let Ok(callback) = Url::parse(callback_prefix) else {
        return Nav::Block;
    };
    web_nav(url, server_urls, |u, host| {
        u.scheme() == "http"
            && u.port().is_some()
            && u.port() == callback.port()
            && matches!(host, Host::Ipv4(_))
            && Some(host.clone()) == callback.host()
    })
}

/// Whether the sign-in proxy in front of the server at `server_url` may take
/// its window to `url`: any web page, as [`nav`] has it. Another address on
/// this Mac only if the server is on it too, with its sign-in beside it.
pub fn proxy_nav(url: &str, server_url: &str) -> bool {
    let here = Url::parse(server_url.trim())
        .is_ok_and(|server| server.host().is_some_and(|host| is_loopback(&host)));
    let own = [server_url, if here { url } else { server_url }];
    web_nav(url, &own, |_, _| false) == Nav::Allow
}

/// The rules every sign-in page shares, around its own `is_callback`, which
/// is asked of web addresses only.
pub(super) fn web_nav(
    url: &str,
    server_urls: &[&str],
    is_callback: impl Fn(&Url, &Host<&str>) -> bool,
) -> Nav {
    let url = url.trim();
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
    if is_callback(&u, &host) {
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
    /// A sign-in proxy in front of the server asks for its own sign-in: the
    /// window that passes it ([`super::proxy_sign_in`]).
    AtProxy(Refusal),
    /// No window: the begin was refused, for the reason it gives.
    Refused(RpcError),
}

/// [`SsoPath`] from `auth.beginWebSignIn`'s answer. Only the daemon's
/// "unsupported" (a server that said a version before 0.14.2, or that has no
/// such route) keeps the earlier window, and only its "proxySignInRequired"
/// opens the proxy's: any other refusal is told as is.
pub fn sso_path(begun: Result<WebSignInStarted, RpcError>) -> SsoPath {
    let e = match begun {
        Ok(started) => return SsoPath::ServerPage(started),
        Err(e) => e,
    };
    if let Some(refusal) = Refusal::of(&e) {
        return SsoPath::AtProxy(refusal);
    }
    match e.args.get("reason").map(String::as_str) {
        Some("unsupported") if e.code == ErrorCode::SignInFailed => SsoPath::ReadsSession,
        _ => SsoPath::Refused(e),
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
    /// As [`super::SsoOutcome::ServersUnread`].
    ServersUnread,
    /// As [`super::SsoOutcome::NotLoaded`].
    NotLoaded,
    /// As [`super::SsoOutcome::Blocked`].
    Blocked(String),
    Failed(String),
}

impl From<super::NoPage> for WebSignInOutcome {
    fn from(why: super::NoPage) -> Self {
        match why {
            super::NoPage::ServersUnread => Self::ServersUnread,
            super::NoPage::NotLoaded => Self::NotLoaded,
            super::NoPage::Blocked(host) => Self::Blocked(host),
            super::NoPage::Rule(why) => Self::Failed(why),
        }
    }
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

/// Ends one sign-in request on the daemon (`auth.cancelWebSignIn`), at most
/// once however many of the window's exits reach it, and remembers whether
/// the page's callback reached the daemon first.
#[derive(Clone)]
pub struct EndRequest {
    rpc: Rpc,
    callback_prefix: String,
    sent: Arc<AtomicBool>,
    asked: Arc<AtomicBool>,
}

impl EndRequest {
    pub fn new(rpc: Rpc, callback_prefix: String) -> Self {
        Self {
            rpc,
            callback_prefix,
            sent: Arc::default(),
            asked: Arc::default(),
        }
    }

    /// The callback goes to the daemon: from here it may keep a session.
    fn asking(&self) {
        self.asked.store(true, Ordering::SeqCst);
    }

    /// Whether the callback went to the daemon.
    pub fn was_asking(&self) -> bool {
        self.asked.load(Ordering::SeqCst)
    }

    /// Asks the daemon to end the request, the first time only. A daemon
    /// out of reach keeps it until its own 600 seconds run out.
    pub async fn send(&self) {
        if self.sent.swap(true, Ordering::SeqCst) {
            return;
        }
        let call = self
            .rpc
            .call::<methods::AuthCancelWebSignIn>(&WebSignInCancel {
                callback_prefix: self.callback_prefix.clone(),
            });
        if call.await.is_err() {
            log::info!("web sign-in: the daemon did not take the cancel");
        }
    }
}

/// Whether `outcome` is a sign-in the daemon kept: the one exit that leaves
/// the request alone.
fn kept(outcome: &WebSignInOutcome) -> bool {
    matches!(outcome, WebSignInOutcome::Completed(answer)
        if answer.as_ref().as_ref().is_ok_and(|s| s.is_authenticated))
}

/// An open window's task: waits for the page's `callbacks` (or why one could
/// not be taken, which ends the sign-in before the daemon is asked), the window
/// `closed`, or it is `cut_short` (out of time, or refused), then hands the
/// callback to `complete`. A window closed or cut short while the code is
/// being exchanged ends the request before the late answer is awaited, so it
/// signs in only what the daemon kept already; one cut short closes first.
/// Every exit closes it.
pub async fn follow<C, F>(
    mut callbacks: impl FusedStream<Item = Result<C, WebSignInOutcome>> + Unpin,
    closed: impl Future<Output = ()>,
    cut_short: impl Future<Output = WebSignInOutcome>,
    complete: impl FnOnce(C) -> F,
    end: &EndRequest,
    mut close_window: impl FnMut(),
) -> WebSignInOutcome
where
    F: Future<Output = Result<AuthSnapshot, RpcError>>,
{
    let closed = closed.fuse();
    let cut_short = cut_short.fuse();
    futures::pin_mut!(closed, cut_short);
    let callback = futures::select_biased! {
        _ = closed => return WebSignInOutcome::Cancelled,
        outcome = cut_short => {
            close_window();
            return outcome;
        }
        callback = callbacks.next() => match callback {
            Some(callback) => callback,
            None => return WebSignInOutcome::Cancelled,
        },
    };
    // Taking it may have read the window, which can close it meanwhile.
    futures::select_biased! {
        _ = closed => return WebSignInOutcome::Cancelled,
        outcome = cut_short => {
            close_window();
            return outcome;
        }
        default => {}
    }
    let callback = match callback {
        Ok(callback) => callback,
        Err(outcome) => {
            close_window();
            return outcome;
        }
    };
    log::info!("web sign-in: the server's page answered; asking the daemon");
    end.asking();
    let call = complete(callback).fuse();
    futures::pin_mut!(call);
    let ended = futures::select_biased! {
        answer = call => Ok(answer),
        _ = closed => Err(WebSignInOutcome::Cancelled),
        outcome = cut_short => {
            close_window();
            Err(outcome)
        }
    };
    let outcome = match ended {
        Ok(answer) => WebSignInOutcome::Completed(Box::new(answer)),
        Err(ended) => {
            end.send().await;
            after_close(call.await, ended)
        }
    };
    close_window();
    outcome
}

/// The window's `outcome`, once the request is ended for every exit but a
/// kept sign-in: a failed or timed-out daemon call, a close, a timeout, a
/// Tailscale rule that could not be read, or a window that never opened.
///
/// Once the callback reached the daemon, no exit of the window knows for
/// sure what the daemon did: a failed or lost answer, a close or a timeout
/// during the exchange, may each follow a session it kept before the cancel
/// reached it, which the cancel does not undo. So for every such exit, once
/// the request is ended, `auth.status` says which. Before the callback the
/// daemon has no code to keep anything with, and nothing is asked.
pub async fn finish(
    window: impl Future<Output = WebSignInOutcome>,
    end: &EndRequest,
) -> WebSignInOutcome {
    let outcome = window.await;
    if kept(&outcome) {
        return outcome;
    }
    end.send().await;
    if end.was_asking()
        && let Ok(now) = end.rpc.call::<methods::AuthStatus>(&NoParams).await
        && now.is_authenticated
    {
        return WebSignInOutcome::Completed(Box::new(Ok(now)));
    }
    outcome
}

/// Opens the server's approval page from `started` for the server at
/// `server_url`, and resolves once the daemon answered its callback, or the
/// window closed or ran out of time. The request is ended on every exit but
/// a kept sign-in ([`finish`]).
pub fn run_web_sign_in(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let end = EndRequest::new(rpc.clone(), started.callback_prefix.clone());
    let window = if super::origin_of(&started.approval_url).is_none() {
        Task::ready(WebSignInOutcome::Failed(
            "not an http(s) approval page".into(),
        ))
    } else {
        open_window(started, server_url, title, rpc, end.clone(), attempt, cx)
    };
    cx.spawn(async move |_: &mut AsyncApp| finish(window, &end).await)
}

#[cfg(target_os = "macos")]
fn open_window(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    end: EndRequest,
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    super::macos::web_sign_in_window::run(started, server_url, title, rpc, end, attempt, cx)
}

#[cfg(not(target_os = "macos"))]
fn open_window(
    _: WebSignInStarted,
    _: String,
    _: String,
    _: Rpc,
    _: EndRequest,
    _: Attempt,
    _: &mut App,
) -> Task<WebSignInOutcome> {
    Task::ready(WebSignInOutcome::Failed("needs macOS for now".into()))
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
    fn a_proxy_takes_its_window_to_web_pages_and_not_to_this_mac() {
        let away = "https://chat.example/base";
        let here = "http://localhost:3000";
        for (url, from_away, from_here) in [
            ("https://sso.example/login", true, true),
            // At home, where many a proxy has its sign-in.
            ("http://192.168.1.4:9091/", true, true),
            ("about:blank", true, true),
            ("about:srcdoc", true, true),
            ("http://localhost:9091/", false, true),
            ("http://127.0.0.1:631/", false, true),
            ("http://[::1]:8080/", false, true),
            ("file:///etc/hosts", false, false),
            ("javascript:alert(1)", false, false),
            ("app-scheme://x", false, false),
        ] {
            assert_eq!(proxy_nav(url, away), from_away, "{url}");
            assert_eq!(proxy_nav(url, here), from_here, "{url}");
        }
    }

    #[test]
    fn each_refusal_opens_its_own_window_or_none() {
        let mut at_proxy = refused(ErrorCode::SignInFailed, Some("proxySignInRequired"));
        at_proxy.args.extend([
            ("refusal".to_string(), "refusal-1".to_string()),
            ("address".to_string(), "https://chat.example".to_string()),
        ]);
        let started = WebSignInStarted {
            approval_url: "https://chat.example/auth/sessions/abc".into(),
            callback_prefix: "http://127.0.0.1:50123".into(),
        };
        assert_eq!(sso_path(Ok(started.clone())), SsoPath::ServerPage(started));
        assert_eq!(
            sso_path(Err(refused(ErrorCode::SignInFailed, Some("unsupported")))),
            SsoPath::ReadsSession
        );
        assert_eq!(
            sso_path(Err(at_proxy.clone())),
            SsoPath::AtProxy(Refusal {
                name: "refusal-1".into(),
                address: "https://chat.example".into(),
            })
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

    /// One window's run over [`follow`] and [`finish`], driven by hand: the
    /// page's callback, the close, the timeout and the daemon's answer to
    /// `auth.completeWebSignIn` are each sent when a case says.
    struct Run {
        pool: futures::executor::LocalPool,
        daemon: crate::stores::rpc::fake::FakeDaemon,
        callback: Option<futures::channel::mpsc::UnboundedSender<String>>,
        close: Option<futures::channel::oneshot::Sender<()>>,
        timeout: Option<futures::channel::oneshot::Sender<()>>,
        answer: Option<futures::channel::oneshot::Sender<Result<AuthSnapshot, RpcError>>>,
        closes: std::rc::Rc<std::cell::Cell<usize>>,
        outcome: std::rc::Rc<std::cell::RefCell<Option<WebSignInOutcome>>>,
    }

    impl Run {
        fn start() -> Self {
            use futures::channel::{mpsc, oneshot};
            use futures::task::LocalSpawnExt as _;
            let pool = futures::executor::LocalPool::new();
            let daemon = crate::stores::rpc::fake::FakeDaemon::new();
            let end = EndRequest::new(daemon.rpc(), "http://127.0.0.1:50123".into());
            let (callback, callbacks) = mpsc::unbounded::<String>();
            let (close, closed) = oneshot::channel::<()>();
            let (timeout, timed_out) = oneshot::channel::<()>();
            let (answer, answered) = oneshot::channel::<Result<AuthSnapshot, RpcError>>();
            let closes = std::rc::Rc::new(std::cell::Cell::new(0));
            let outcome: std::rc::Rc<std::cell::RefCell<Option<WebSignInOutcome>>> =
                std::rc::Rc::default();
            let (counted, written) = (closes.clone(), std::rc::Rc::clone(&outcome));
            pool.spawner()
                .spawn_local(async move {
                    let window = follow(
                        callbacks.map(Ok),
                        closed.map(|_| ()),
                        timed_out.map(|_| WebSignInOutcome::TimedOut),
                        |_| answered.map(|a| a.unwrap_or_else(|_| Err(RpcError::internal("gone")))),
                        &end,
                        || counted.set(counted.get() + 1),
                    );
                    let done = finish(window, &end).await;
                    *written.borrow_mut() = Some(done);
                })
                .unwrap();
            let mut run = Self {
                pool,
                daemon,
                callback: Some(callback),
                close: Some(close),
                timeout: Some(timeout),
                answer: Some(answer),
                closes,
                outcome,
            };
            run.settle();
            run
        }

        fn settle(&mut self) {
            self.pool.run_until_stalled();
        }

        fn page_answers(&mut self) {
            let callback = self.callback.as_ref().unwrap();
            callback
                .unbounded_send("http://127.0.0.1:50123/?code=c&state=s".into())
                .unwrap();
            self.settle();
        }

        fn closed(&mut self) {
            drop(self.close.take());
            self.settle();
        }

        fn times_out(&mut self) {
            let _ = self.timeout.take().unwrap().send(());
            self.settle();
        }

        fn daemon_answers(&mut self, answer: Result<AuthSnapshot, RpcError>) {
            let _ = self.answer.take().unwrap().send(answer);
            self.settle();
        }

        fn cancels(&self) -> usize {
            self.daemon.calls::<methods::AuthCancelWebSignIn>().len()
        }

        fn outcome(&self) -> std::cell::Ref<'_, Option<WebSignInOutcome>> {
            self.outcome.borrow()
        }
    }

    #[test]
    fn a_failed_or_timed_out_daemon_call_ends_the_request() {
        for failure in [
            ErrorCode::Timeout,
            ErrorCode::ConnectionFailed,
            ErrorCode::SignInFailed,
        ] {
            let mut run = Run::start();
            run.page_answers();
            assert_eq!(run.cancels(), 0, "nothing ended while the daemon works");
            run.daemon_answers(Err(RpcError::new(failure.clone())));
            assert!(
                matches!(&*run.outcome(), Some(WebSignInOutcome::Completed(a)) if a.is_err()),
                "{failure:?}"
            );
            assert_eq!(run.cancels(), 1, "{failure:?}");
            assert_eq!(run.closes.get(), 1, "{failure:?}");
        }
    }

    /// Every way a window can end but a kept sign-in, driven on a fresh run.
    /// `asked`: the page's callback reached the daemon first, so the daemon
    /// may have kept the session whatever the window heard.
    /// One exit: its name, whether the daemon was asked, and how to drive it.
    type Exit = (&'static str, bool, fn(&mut Run));

    fn every_exit() -> Vec<Exit> {
        vec![
            ("closed before the page answered", false, |run| run.closed()),
            ("out of time before the page answered", false, |run| {
                run.times_out()
            }),
            ("the daemon call failed", true, |run| {
                run.page_answers();
                run.daemon_answers(Err(RpcError::new(ErrorCode::Timeout)));
            }),
            ("the daemon answered signed out", true, |run| {
                run.page_answers();
                run.daemon_answers(Ok(snapshot(false)));
            }),
            ("closed during the exchange, the answer lost", true, |run| {
                run.page_answers();
                run.closed();
                run.daemon_answers(Err(RpcError::new(ErrorCode::Timeout)));
            }),
            (
                "out of time during the exchange, the answer lost",
                true,
                |run| {
                    run.page_answers();
                    run.times_out();
                    run.daemon_answers(Err(RpcError::new(ErrorCode::Timeout)));
                },
            ),
        ]
    }

    #[test]
    fn every_exit_after_the_daemon_was_asked_reports_a_session_it_kept() {
        for (exit, asked, drive) in every_exit() {
            for daemon_signed_in in [true, false] {
                let mut run = Run::start();
                run.daemon
                    .returns::<methods::AuthStatus>(snapshot(daemon_signed_in));
                drive(&mut run);
                let reported_kept = matches!(
                    &*run.outcome(),
                    Some(WebSignInOutcome::Completed(a)) if a.as_ref().as_ref().is_ok_and(|s| s.is_authenticated)
                );
                assert_eq!(
                    reported_kept,
                    asked && daemon_signed_in,
                    "{exit}, signed in: {daemon_signed_in}"
                );
                assert_eq!(run.cancels(), 1, "{exit}: the request ended once");
                // Only a sign-in the daemon was asked for is looked up.
                let looked = run.daemon.calls::<methods::AuthStatus>().len();
                assert_eq!(looked, usize::from(asked), "{exit}");
            }
        }
        // No window at all: never asked, never looked up.
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        daemon.returns::<methods::AuthStatus>(snapshot(true));
        let end = EndRequest::new(daemon.rpc(), "http://127.0.0.1:50123".into());
        let outcome = futures::executor::block_on(finish(
            futures::future::ready(WebSignInOutcome::Failed("no rule".into())),
            &end,
        ));
        assert!(matches!(outcome, WebSignInOutcome::Failed(_)));
        assert!(daemon.calls::<methods::AuthStatus>().is_empty());
    }

    #[test]
    fn a_kept_sign_in_is_left_alone() {
        let mut run = Run::start();
        run.page_answers();
        run.daemon_answers(Ok(snapshot(true)));
        assert!(matches!(&*run.outcome(), Some(WebSignInOutcome::Completed(a)) if a.is_ok()));
        assert_eq!(run.cancels(), 0);
        assert_eq!(run.closes.get(), 1);
    }

    #[test]
    fn a_window_closed_or_out_of_time_before_the_page_answers_ends_the_request_once() {
        let mut run = Run::start();
        run.closed();
        assert!(matches!(&*run.outcome(), Some(WebSignInOutcome::Cancelled)));
        assert_eq!(run.cancels(), 1);

        let mut run = Run::start();
        run.times_out();
        assert!(matches!(&*run.outcome(), Some(WebSignInOutcome::TimedOut)));
        assert_eq!(run.cancels(), 1);
        assert!(run.closes.get() >= 1, "the timed-out window closed");
    }

    #[test]
    fn a_close_or_timeout_during_the_exchange_ends_the_request_before_the_late_answer() {
        let mut run = Run::start();
        run.page_answers();
        run.closed();
        assert_eq!(run.cancels(), 1, "ended while the daemon still works");
        assert!(run.outcome().is_none(), "the late answer is still awaited");
        run.daemon_answers(Err(RpcError::new(ErrorCode::SessionExpired)));
        assert!(matches!(&*run.outcome(), Some(WebSignInOutcome::Cancelled)));
        assert_eq!(run.cancels(), 1, "once");

        let mut run = Run::start();
        run.page_answers();
        run.times_out();
        assert_eq!(run.closes.get(), 1, "the window closed at its deadline");
        assert_eq!(run.cancels(), 1);
        // The daemon had kept the session before the cancel reached it.
        run.daemon_answers(Ok(snapshot(true)));
        assert!(matches!(&*run.outcome(), Some(WebSignInOutcome::Completed(a)) if a.is_ok()));
        assert_eq!(run.cancels(), 1, "once");
    }

    #[test]
    fn no_window_at_all_ends_the_request() {
        // A Tailscale rule that could not be read, or a window that did not
        // open: the window's task answers Failed without running `follow`.
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let end = EndRequest::new(daemon.rpc(), "http://127.0.0.1:50123".into());
        let outcome = futures::executor::block_on(finish(
            futures::future::ready(WebSignInOutcome::Failed("no rule".into())),
            &end,
        ));
        assert!(matches!(outcome, WebSignInOutcome::Failed(_)));
        assert_eq!(daemon.calls::<methods::AuthCancelWebSignIn>().len(), 1);
        assert_eq!(
            daemon.calls::<methods::AuthCancelWebSignIn>()[0]["callbackPrefix"],
            "http://127.0.0.1:50123"
        );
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

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use conduit_protocol::AuthSnapshot;
use futures::channel::{mpsc, oneshot};
use futures::task::LocalSpawnExt as _;
use serde_json::{Value, json};

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

const SERVER: &str = "https://chat.example/base";

/// The window, driven by hand: the cookies it has now, and what it was told.
#[derive(Default)]
struct Window {
    cookies: RefCell<Cookies>,
    /// Whether reading them fails.
    unreadable: Cell<bool>,
    loaded: RefCell<Vec<(String, String)>>,
    /// Whether it was told that the page called back.
    answered: Cell<bool>,
    closes: Cell<usize>,
    /// What happens to it while its cookies are read, once.
    meanwhile: RefCell<Option<Box<dyn FnOnce()>>>,
}

impl ProxyWindow for Rc<Window> {
    fn cookies(&self) -> Result<Cookies, String> {
        if let Some(meanwhile) = self.meanwhile.take() {
            meanwhile();
        }
        if self.unreadable.get() {
            return Err("no cookies".into());
        }
        Ok(self.cookies.borrow().clone())
    }

    fn approve(&self, url: &str, callback_prefix: &str) -> bool {
        self.loaded
            .borrow_mut()
            .push((url.into(), callback_prefix.into()));
        true
    }

    fn answered(&self) {
        self.answered.set(true);
    }

    fn close(&self) {
        self.closes.set(self.closes.get() + 1);
    }
}

struct Run {
    pool: futures::executor::LocalPool,
    daemon: FakeDaemon,
    window: Rc<Window>,
    pages: mpsc::UnboundedSender<()>,
    callbacks: mpsc::UnboundedSender<String>,
    close: Option<oneshot::Sender<()>>,
    /// Cuts short the part the sign-in is in.
    timer: Rc<RefCell<Option<oneshot::Sender<WebSignInOutcome>>>>,
    outcome: Rc<RefCell<Option<WebSignInOutcome>>>,
}

fn refused(code: ErrorCode, reason: &str) -> RpcError {
    RpcError {
        args: [("reason".to_string(), reason.to_string())].into(),
        ..RpcError::new(code)
    }
}

fn at_proxy(name: &str) -> Result<WebSignInStarted, RpcError> {
    at_proxy_of(name, SERVER)
}

fn at_proxy_of(name: &str, address: &str) -> Result<WebSignInStarted, RpcError> {
    let mut e = refused(ErrorCode::SignInFailed, "proxySignInRequired");
    e.args.extend([
        ("refusal".to_string(), name.to_string()),
        ("address".to_string(), address.to_string()),
    ]);
    Err(e)
}

fn started() -> WebSignInStarted {
    WebSignInStarted {
        approval_url: "https://chat.example/base/auth/sessions/abc".into(),
        callback_prefix: "http://127.0.0.1:50123".into(),
    }
}

fn snapshot(authenticated: bool) -> AuthSnapshot {
    serde_json::from_value(json!({
        "phase": if authenticated { "authenticated" } else { "unauthenticated" },
        "isAuthenticated": authenticated,
        "isLoading": false,
    }))
    .unwrap()
}

impl Run {
    fn start() -> Self {
        let pool = futures::executor::LocalPool::new();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AuthStatus>(snapshot(false));
        let window = Rc::new(Window::default());
        let (pages, page) = mpsc::unbounded();
        let (callbacks, callback) = mpsc::unbounded();
        let (close, closed) = oneshot::channel::<()>();
        let timer: Rc<RefCell<Option<oneshot::Sender<WebSignInOutcome>>>> = Rc::default();
        let outcome: Rc<RefCell<Option<WebSignInOutcome>>> = Rc::default();
        let (shown, waits, written) = (window.clone(), timer.clone(), outcome.clone());
        let rpc = daemon.rpc();
        let afterwards = pool.spawner();
        pool.spawner()
            .spawn_local(async move {
                let done = sign_in(
                    &shown,
                    Account {
                        id: Some("account-1".into()),
                        refusal: Refusal {
                            name: "first".into(),
                            address: SERVER.into(),
                        },
                    },
                    Reports {
                        pages: page,
                        callbacks: callback,
                        closed: closed.map(|_| ()),
                    },
                    |_| {
                        let (ring, rung) = oneshot::channel();
                        *waits.borrow_mut() = Some(ring);
                        // One replaced by the next wait never rings.
                        async move {
                            match rung.await {
                                Ok(outcome) => outcome,
                                Err(_) => futures::future::pending().await,
                            }
                        }
                    },
                    |work| afterwards.spawn_local(work).unwrap(),
                    rpc,
                )
                .await;
                *written.borrow_mut() = Some(done);
            })
            .unwrap();
        let mut run = Self {
            pool,
            daemon,
            window,
            pages,
            callbacks,
            close: Some(close),
            timer,
            outcome,
        };
        run.settle();
        run
    }

    fn settle(&mut self) {
        self.pool.run_until_stalled();
    }

    /// A page finishes at the server's address, or the approval page shows,
    /// the window now holding `cookies`.
    fn page(&mut self, cookies: &[(&str, &str)]) {
        *self.window.cookies.borrow_mut() = cookies
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        let _ = self.pages.unbounded_send(());
        self.settle();
    }

    fn closed(&mut self) {
        drop(self.close.take());
        self.settle();
    }

    fn cut_short(&mut self, outcome: WebSignInOutcome) {
        let _ = self.timer.borrow_mut().take().unwrap().send(outcome);
        self.settle();
    }

    fn times_out(&mut self) {
        self.cut_short(WebSignInOutcome::TimedOut);
    }

    /// Its Tailscale rule could not be read again.
    fn refused_its_rule(&mut self) {
        self.cut_short(WebSignInOutcome::Failed("no rule".into()));
    }

    /// It is closed (`cancelled`), or refused its Tailscale rule, as its
    /// cookies are read next.
    fn goes_while_read(&mut self, said: &'static str) {
        let (close, timer) = (self.close.take(), self.timer.clone());
        *self.window.meanwhile.borrow_mut() = Some(Box::new(move || {
            if said == "cancelled" {
                return drop(close);
            }
            // Kept open: only its rule is refused.
            std::mem::forget(close);
            let ring = timer.borrow_mut().take().unwrap();
            let _ = ring.send(WebSignInOutcome::Failed("no rule".into()));
        }));
    }

    fn begins(&self) -> Vec<Value> {
        self.daemon.calls::<methods::AuthBeginWebSignIn>()
    }

    /// What the daemon was asked but to begin and to cancel.
    fn completed(&self) -> Vec<Value> {
        self.daemon.calls::<methods::AuthCompleteWebSignIn>()
    }

    fn cancels(&self) -> usize {
        self.daemon.calls::<methods::AuthCancelWebSignIn>().len()
    }

    /// `signed in`, `signed out`, the refusal's reason, or how it ended.
    fn ended(&self) -> String {
        match &*self.outcome.borrow() {
            None => "open".into(),
            Some(WebSignInOutcome::Completed(answer)) => match answer.as_ref() {
                Ok(s) if s.is_authenticated => "signed in".into(),
                Ok(_) => "signed out".into(),
                Err(e) => e.args.get("reason").cloned().unwrap_or_default(),
            },
            Some(WebSignInOutcome::Cancelled) => "cancelled".into(),
            Some(WebSignInOutcome::TimedOut) => "timed out".into(),
            Some(WebSignInOutcome::ServersUnread) => "servers unread".into(),
            Some(WebSignInOutcome::NotLoaded) => "not loaded".into(),
            Some(WebSignInOutcome::Blocked(_)) => "blocked".into(),
            Some(WebSignInOutcome::Failed(_)) => "failed".into(),
        }
    }
}

const GATE: &[(&str, &str)] = &[("_gate", "open")];

/// The proxy is on the server's own address and the window never leaves it:
/// the server's answer through the cookies is what ends the proxy's part.
#[test]
fn one_window_passes_the_proxy_and_signs_in() {
    let mut run = Run::start();
    run.daemon
        .once::<methods::AuthBeginWebSignIn>(at_proxy("next"))
        .once::<methods::AuthBeginWebSignIn>(Ok(started()))
        .returns::<methods::AuthCompleteWebSignIn>(snapshot(true));
    run.page(&[]);
    assert!(
        run.begins().is_empty(),
        "nothing to go through the proxy with"
    );
    run.page(&[("_csrf", "1")]);
    assert_eq!(run.ended(), "open");
    run.page(GATE);
    assert_eq!(
        run.begins()[1],
        json!({
            "account": "account-1",
            "proxyCookies": {"_gate": "open"},
            "proxyOrigin": "https://chat.example",
            "proxyRefusal": "next",
        })
    );
    assert_eq!(run.begins()[0]["proxyRefusal"], "first");
    let page = started();
    assert_eq!(
        *run.window.loaded.borrow(),
        [(page.approval_url, page.callback_prefix)]
    );
    // The approval page and any after it ask for nothing more. The proxy may
    // renew its cookie there: the code goes with what the window has last.
    run.page(GATE);
    run.page(&[("_gate", "renewed")]);
    assert_eq!(run.begins().len(), 2);
    assert!(!run.window.answered.get());
    run.callbacks
        .unbounded_send("http://127.0.0.1:50123/?code=c&state=s".into())
        .unwrap();
    run.settle();
    assert_eq!(run.ended(), "signed in");
    assert!(run.window.answered.get());
    assert_eq!((run.window.closes.get(), run.cancels()), (1, 0));
    assert_eq!(
        run.completed()[0]["proxyCookies"],
        json!({"_gate": "renewed"})
    );
}

#[test]
fn the_same_cookies_are_never_asked_with_twice_and_one_begin_runs_at_a_time() {
    let mut run = Run::start();
    run.daemon
        .on::<methods::AuthBeginWebSignIn>(|_| at_proxy("next").map(|_| Value::Null));
    run.page(GATE);
    run.page(GATE);
    assert_eq!(run.begins().len(), 1);

    let held = run.daemon.hold::<methods::AuthBeginWebSignIn>();
    run.page(&[("_gate", "2")]);
    run.page(&[("_gate", "3")]);
    run.page(&[("_gate", "4")]);
    assert_eq!(run.begins().len(), 2);
    held.release();
    run.settle();
    // What the window had last, once.
    let begins = run.begins();
    assert_eq!(begins.len(), 3);
    assert_eq!(begins[2]["proxyCookies"], json!({"_gate": "4"}));
    assert_eq!(run.ended(), "open");
}

/// Closed or out of time while a begin is out: the sign-in ends at once, and
/// a request the server takes yet is ended after it.
#[test]
fn a_window_gone_during_a_begin_ends_what_it_brings() {
    for (gone, said) in [
        (Run::closed as fn(&mut Run), "cancelled"),
        (Run::times_out, "timed out"),
        (Run::refused_its_rule, "failed"),
    ] {
        for taken in [true, false] {
            let mut run = Run::start();
            run.daemon
                .on::<methods::AuthBeginWebSignIn>(move |_| match taken {
                    true => Ok(serde_json::to_value(started()).unwrap()),
                    false => at_proxy("next").map(|_| Value::Null),
                });
            let held = run.daemon.hold::<methods::AuthBeginWebSignIn>();
            run.page(GATE);
            gone(&mut run);
            assert_eq!(run.ended(), said, "waits for the daemon");
            held.release();
            run.settle();
            assert_eq!(run.cancels(), usize::from(taken), "{said}");
            assert!(run.window.loaded.borrow().is_empty());
            assert!(run.completed().is_empty());
        }
    }
}

/// Closed or refused its rule while its cookies are read: the server is not
/// asked for a sign-in nobody will see.
#[test]
fn a_window_gone_while_its_cookies_are_read_asks_for_nothing() {
    for said in ["cancelled", "failed"] {
        let mut run = Run::start();
        run.daemon.returns::<methods::AuthBeginWebSignIn>(started());
        run.goes_while_read(said);
        run.page(GATE);
        assert_eq!(run.ended(), said);
        assert!(run.begins().is_empty(), "{said}: the server was asked");
    }
}

/// Past the proxy, before the approval page shows (one that never does ends
/// so) and after it: the sign-in ends at once, however slow the daemon is to
/// end the request, and nothing more is sent.
#[test]
fn a_window_gone_past_the_proxy_ends_at_once_and_keeps_nothing() {
    for (gone, said) in [
        (Run::closed as fn(&mut Run), "cancelled"),
        (Run::times_out, "timed out"),
        (Run::refused_its_rule, "failed"),
    ] {
        for shows in [false, true] {
            let mut run = Run::start();
            run.daemon
                .once::<methods::AuthBeginWebSignIn>(Ok(started()));
            run.page(GATE);
            assert_eq!(run.window.loaded.borrow().len(), 1);
            if shows {
                run.page(GATE);
            }
            assert_eq!(run.ended(), "open");
            let held = run.daemon.hold::<methods::AuthCancelWebSignIn>();
            gone(&mut run);
            assert_eq!(run.ended(), said, "waits for the daemon");
            // Closed by the user, it is gone already.
            assert!(run.window.closes.get() > 0 || said == "cancelled");
            held.release();
            run.settle();
            assert_eq!(run.cancels(), 1);
            assert!(run.completed().is_empty());
        }
    }
}

/// The run loop turns while the cookies are read for the exchange: a window
/// that goes then signs nobody in.
#[test]
fn a_window_gone_while_its_cookies_are_read_exchanges_nothing() {
    for said in ["cancelled", "failed"] {
        let mut run = Run::start();
        run.daemon
            .once::<methods::AuthBeginWebSignIn>(Ok(started()))
            .returns::<methods::AuthCompleteWebSignIn>(snapshot(true));
        run.page(GATE);
        run.page(GATE);
        run.goes_while_read(said);
        run.callbacks
            .unbounded_send("http://127.0.0.1:50123/?code=c&state=s".into())
            .unwrap();
        run.settle();
        assert_eq!(run.ended(), said);
        assert!(run.completed().is_empty(), "{said}: the code went out");
        assert_eq!(run.cancels(), 1);
    }
}

/// The proxy may have renewed its cookie: without reading it, the code would go
/// out with the one from the begin.
#[test]
fn a_callback_whose_cookies_cannot_be_read_fails_without_an_exchange() {
    let mut run = Run::start();
    run.daemon
        .once::<methods::AuthBeginWebSignIn>(Ok(started()))
        .returns::<methods::AuthCompleteWebSignIn>(snapshot(true));
    run.page(GATE);
    run.page(GATE);
    run.window.unreadable.set(true);
    run.callbacks
        .unbounded_send("http://127.0.0.1:50123/?code=c&state=s".into())
        .unwrap();
    run.settle();
    assert_eq!(run.ended(), "failed");
    assert!(run.completed().is_empty(), "the code went out");
    assert_eq!((run.window.closes.get(), run.cancels()), (1, 1));
}

/// The account is reached at another address by now: this window's proxy, and
/// its cookies, are not that one's.
#[test]
fn a_refusal_at_another_address_ends_the_window() {
    for moved in ["https://moved.example/base", "https://chat.example/other"] {
        let mut run = Run::start();
        run.daemon
            .once::<methods::AuthBeginWebSignIn>(at_proxy_of("next", moved));
        run.page(GATE);
        assert_eq!(run.ended(), "proxySignInRequired", "{moved}");
        assert_eq!((run.window.closes.get(), run.begins().len()), (1, 1));
        run.page(&[("_gate", "2")]);
        assert_eq!(run.begins().len(), 1);
    }
}

#[test]
fn any_other_refusal_closes_the_window_and_is_said() {
    for (code, reason) in [
        (ErrorCode::SignInFailed, "signOutUnfinished"),
        (ErrorCode::SignInFailed, "refused"),
        // Before 0.14.2: the form opens the window for those.
        (ErrorCode::SignInFailed, "unsupported"),
        (ErrorCode::SignInDisabled, "disabled"),
        (ErrorCode::ConnectionFailed, ""),
        (ErrorCode::SessionExpired, "superseded"),
    ] {
        let mut run = Run::start();
        run.daemon
            .once::<methods::AuthBeginWebSignIn>(Err(refused(code, reason)));
        run.page(GATE);
        assert_eq!(run.ended(), reason);
        assert_eq!(run.window.closes.get(), 1);
    }
}

/// The daemon's address for the page is the server's word: only the
/// account's own server is loaded.
#[test]
fn an_approval_page_elsewhere_is_not_loaded() {
    for url in [
        "https://elsewhere.example/base/auth/sessions/abc",
        "https://chat.example/other/auth/sessions/abc",
        "https://chat.example/based/auth/sessions/abc",
        "javascript:alert(1)",
        "",
    ] {
        let mut run = Run::start();
        run.daemon
            .once::<methods::AuthBeginWebSignIn>(Ok(WebSignInStarted {
                approval_url: url.into(),
                ..started()
            }));
        run.page(GATE);
        assert_eq!(run.ended(), "failed", "{url}");
        assert!(run.window.loaded.borrow().is_empty());
        assert_eq!((run.window.closes.get(), run.cancels()), (1, 1));
    }
}

#[test]
fn what_a_window_captured_prints_no_cookie() {
    let captured = super::super::SsoOutcome::Captured {
        origin: "https://chat.example".into(),
        cookies: [("_gate".to_string(), "made-up".to_string())].into(),
        token: Some("made-up".into()),
    };
    let start = WebSignInStart {
        proxy_cookies: Some([("_gate".to_string(), "made-up".to_string())].into()),
        ..Default::default()
    };
    assert!(!format!("{captured:?} {start:?}").contains("made-up"));
}

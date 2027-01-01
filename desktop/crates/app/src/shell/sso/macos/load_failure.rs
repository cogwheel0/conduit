//! Tells the app that a web view's page could not be loaded, which wry does not:
//! refused by the system, no connection, a name not found, a certificate, or an
//! address that the window's own rule keeps it from.

use std::cell::RefCell;
use std::ffi::c_void;
use std::rc::Rc;

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol, ProtocolObject, Sel};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_foundation::NSError;
use objc2_web_kit::{
    WKNavigationAction, WKNavigationActionPolicy, WKNavigationDelegate, WKWebView,
};
use wry::WebViewExtMacOS as _;

use crate::shell::sso::new_window::{NewWindows, address};
use crate::shell::sso::{NoPage, is_web};

/// Whether an error of a page's load means that it can't be shown. Not one that gave
/// way: to another load, or to a rule or a download that stopped it. Nor one of an
/// address that is another app's (-1002), where the page that asked stays. The
/// phones go by the same (`webViewLoadFailed`).
fn failed(domain: &str, code: isize) -> bool {
    !matches!(
        (domain, code),
        ("NSURLErrorDomain", -999 | -1002) | ("WebKitErrorDomain", 102)
    )
}

/// The address a window's rule just stopped. wry asks that rule with the address alone,
/// so whether the page itself was to go there, a frame in it or a window of its own, is
/// for [`Failures`] to say.
#[derive(Clone, Default)]
pub struct Stopped {
    at: Rc<RefCell<Option<String>>>,
    pub new_windows: NewWindows,
}

impl Stopped {
    /// The rule's answer to `url`, which it stops: false, for wry.
    pub fn at(&self, url: &str) -> bool {
        log::info!("web sign-in: a navigation was blocked");
        self.at.replace(Some(url.to_string()));
        false
    }
}

pub struct Ivars {
    /// The delegate before, wry's: it goes on hearing everything.
    before: Retained<ProtocolObject<dyn WKNavigationDelegate>>,
    stopped: Stopped,
    on_failure: Box<dyn Fn(NoPage)>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements; no Drop.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "ConduitLoadFailures"]
    #[ivars = Ivars]
    /// A web view's navigation delegate, in front of the one it had.
    pub struct Failures;

    unsafe impl NSObjectProtocol for Failures {}

    unsafe impl WKNavigationDelegate for Failures {}

    impl Failures {
        /// WebKit says so of the page alone, never of a frame in it.
        #[unsafe(method(webView:didFailProvisionalNavigation:withError:))]
        fn did_fail_at_first(&self, _: *mut c_void, _: *mut c_void, error: &NSError) {
            self.heard(error);
        }

        /// The page broke off on its way. Not one that is there: what fails in it then,
        /// WebKit keeps to itself.
        #[unsafe(method(webView:didFailNavigation:withError:))]
        fn did_fail(&self, _: *mut c_void, _: *mut c_void, error: &NSError) {
            self.heard(error);
        }

        /// The one before decides, by the window's rule.
        #[unsafe(method(webView:decidePolicyForNavigationAction:decisionHandler:))]
        fn decides(
            &self,
            view: &WKWebView,
            action: &WKNavigationAction,
            handler: &block2::DynBlock<dyn Fn(WKNavigationActionPolicy)>,
        ) {
            let Ivars { before, stopped, on_failure } = self.ivars();
            stopped.at.take();
            // SAFETY: what WebKit gave, handed on to wry's delegate, which answers it.
            unsafe {
                before.webView_decidePolicyForNavigationAction_decisionHandler(
                    view, action, handler,
                );
            }
            let Some(url) = stopped.at.take() else {
                return;
            };
            // SAFETY: a main-thread read of the action WebKit gave. Without a target, it
            // is for a new window.
            let page = unsafe { action.targetFrame().map(|f| f.isMainFrame()) };
            match page {
                None => stopped.new_windows.asked_for(&url),
                // At another app's address, the page that asked stays ([`failed`]).
                Some(true) if is_web(&url) => {
                    log::warn!("sso: the page was to go where its window does not");
                    on_failure(NoPage::Blocked(address(&url)));
                }
                Some(_) => {}
            }
        }

        #[unsafe(method(respondsToSelector:))]
        fn responds(&self, selector: Sel) -> bool {
            let own: bool = unsafe { msg_send![super(self), respondsToSelector: selector] };
            own || unsafe { msg_send![&*self.ivars().before, respondsToSelector: selector] }
        }

        #[unsafe(method(forwardingTargetForSelector:))]
        fn forward(&self, _: Sel) -> *mut AnyObject {
            Retained::as_ptr(&self.ivars().before).cast_mut().cast()
        }
    }
);

impl Failures {
    fn heard(&self, error: &NSError) {
        let (domain, code) = (error.domain().to_string(), error.code());
        if failed(&domain, code) {
            log::warn!("sso: a page was not loaded ({domain} {code})");
            (self.ivars().on_failure)(NoPage::NotLoaded);
        }
    }

    fn new(
        before: Retained<ProtocolObject<dyn WKNavigationDelegate>>,
        stopped: Stopped,
        on_failure: impl Fn(NoPage) + 'static,
        mtm: MainThreadMarker,
    ) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(Ivars {
            before,
            stopped,
            on_failure: Box::new(on_failure),
        });
        // SAFETY: NSObject's designated initializer.
        unsafe { msg_send![super(this), init] }
    }
}

/// Runs `on_failure` each time a page of `webview` can't be loaded, or the window's rule
/// `stopped` it, while what this gives back is held.
#[must_use]
pub fn tell(
    webview: &wry::WebView,
    stopped: Stopped,
    on_failure: impl Fn(NoPage) + 'static,
) -> Option<Retained<Failures>> {
    let mtm = MainThreadMarker::new()?;
    let view = webview.webview();
    // SAFETY: main-thread WebKit calls on a live web view, which does not keep its
    // delegate alive: the caller does.
    unsafe {
        let failures = Failures::new(view.navigationDelegate()?, stopped, on_failure, mtm);
        view.setNavigationDelegate(Some(ProtocolObject::from_ref(&*failures)));
        Some(failures)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::ptr::null_mut;

    use objc2::{AnyThread as _, sel};
    use objc2_foundation::NSString;

    use super::*;

    define_class!(
        // SAFETY: NSObject has no subclassing requirements; no Drop.
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        #[name = "ConduitLoadFailuresTestBefore"]
        #[ivars = Cell<usize>]
        struct Before;

        unsafe impl NSObjectProtocol for Before {}

        unsafe impl WKNavigationDelegate for Before {}

        impl Before {
            #[unsafe(method(webView:didFinishNavigation:))]
            fn did_finish(&self, _: *mut c_void, _: *mut c_void) {
                self.ivars().set(self.ivars().get() + 1);
            }
        }
    );

    /// What wry's delegate does of a navigation: asks a window's rule.
    struct Asks {
        rule: Box<dyn Fn() -> bool>,
    }

    define_class!(
        // SAFETY: NSObject has no subclassing requirements; no Drop.
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        #[name = "ConduitLoadFailuresTestAsks"]
        #[ivars = Asks]
        struct AsksTheRule;

        unsafe impl NSObjectProtocol for AsksTheRule {}

        unsafe impl WKNavigationDelegate for AsksTheRule {}

        impl AsksTheRule {
            #[unsafe(method(webView:decidePolicyForNavigationAction:decisionHandler:))]
            fn decides(
                &self,
                _: &AnyObject,
                _: &AnyObject,
                handler: &block2::DynBlock<dyn Fn(WKNavigationActionPolicy)>,
            ) {
                handler.call((match (self.ivars().rule)() {
                    true => WKNavigationActionPolicy::Allow,
                    false => WKNavigationActionPolicy::Cancel,
                },));
            }
        }
    );

    define_class!(
        // SAFETY: NSObject has no subclassing requirements; no Drop.
        /// A navigation of the page (`Some(true)`), of a frame in it, or to a new window;
        /// its own target frame.
        #[unsafe(super(NSObject))]
        #[name = "ConduitLoadFailuresTestAction"]
        #[ivars = Option<bool>]
        struct Action;

        unsafe impl NSObjectProtocol for Action {}

        impl Action {
            #[unsafe(method(targetFrame))]
            fn target_frame(&self) -> *mut AnyObject {
                match self.ivars() {
                    Some(_) => std::ptr::from_ref(self).cast_mut().cast(),
                    None => null_mut(),
                }
            }

            #[unsafe(method(isMainFrame))]
            fn is_main_frame(&self) -> bool {
                *self.ivars() == Some(true)
            }
        }
    );

    /// The page itself was to go to an address on this Mac that the window's rule keeps
    /// it from: told of, as a page that can't be loaded. Not so for a frame in it, for
    /// another app's address, or for where it may go; and the rule's answer stands.
    #[test]
    fn a_page_that_the_rule_stops_is_told_of() {
        use crate::shell::sso::web_sign_in::{Nav, nav};
        const PROVIDER: &str = "http://127.0.0.1:8191/authorize";
        for (url, target, tells) in [
            (PROVIDER, Some(true), true),
            (PROVIDER, Some(false), false),
            (PROVIDER, None, false),
            ("HTTPS://localhost/authorize", Some(true), true),
            ("authenticator://approve", Some(true), false),
            ("http://127.0.0.1:8190/auth", Some(true), false),
            ("https://login.example/authorize", Some(true), false),
        ] {
            let stopped = Stopped::default();
            let asked = stopped.clone();
            let goes = nav(url, "http://127.0.0.1:50123", &["http://127.0.0.1:8190"]);
            let rule = move || goes == Nav::Allow || asked.at(url);
            let heard = asks(rule, stopped, target);
            assert_eq!(heard, (goes == Nav::Allow, tells), "{url} {target:?}");
        }
    }

    /// The same for the window of a Hermes dashboard, which has a rule of its own: out
    /// to a provider at an https address once, and back.
    #[test]
    fn a_page_that_the_dashboards_rule_stops_is_told_of() {
        use crate::shell::sso::macos::{dashboard_rule, tailscale_proxy::Commits};
        const HOME: &str = "http://127.0.0.1:8642";
        const PROVIDER: &str = "https://login.example/authorize";
        const HERE: &str = "http://127.0.0.1:8191/authorize";
        for (before, url, target, goes, tells) in [
            (&[][..], HERE, true, false, true),
            (&[], HERE, false, false, false),
            (&[], "authenticator://approve", true, false, false),
            (&[], PROVIDER, true, true, false),
            (&[PROVIDER, HOME], PROVIDER, true, false, true),
            (&[PROVIDER], HOME, true, true, false),
        ] {
            let seen = Commits::default();
            let rule = dashboard_rule(format!("{HOME}/login"), HOME.into(), seen.clone());
            for page in before {
                assert!(rule(page.to_string()), "{page}");
            }
            let heard = asks(move || rule(url.into()), seen.1, Some(target));
            assert_eq!(heard, (goes, tells), "{before:?} {url} {target}");
        }
    }

    /// A window of its own, which the rule stops before the web view is asked for it, is
    /// answered with its address. The page that asked stays.
    #[test]
    fn a_new_window_that_the_rule_stops_is_named() {
        for (url, named) in [
            ("http://127.0.0.1:8191/authorize?state=s", "127.0.0.1:8191"),
            ("authenticator://approve", "authenticator:"),
        ] {
            for (target, hears) in [(None, true), (Some(true), false), (Some(false), false)] {
                let stopped = Stopped::default();
                let asked = stopped.clone();
                let (goes, _) = asks(move || asked.at(url), stopped.clone(), target);
                assert!(!goes);
                let named = hears.then(|| named.to_string());
                let last = stopped.new_windows.last_asked();
                assert_eq!(last, named, "{url} {target:?}");
            }
        }
    }

    const HOSTS: [&str; 3] = ["127.0.0.1:8191", "localhost", "login.example"];

    /// One navigation, as WebKit asks about it: whether `rule` let it go, and whether the
    /// app was told.
    fn asks(
        rule: impl Fn() -> bool + 'static,
        stopped: Stopped,
        target: Option<bool>,
    ) -> (bool, bool) {
        // SAFETY: plain objects that no other thread sees; no web view is made.
        let mtm = unsafe { MainThreadMarker::new_unchecked() };
        let rule = Box::new(rule);
        let before: Retained<AsksTheRule> = unsafe {
            msg_send![
                super(AsksTheRule::alloc(mtm).set_ivars(Asks { rule })),
                init
            ]
        };
        let told = Rc::new(Cell::new(0));
        let count = told.clone();
        let failures = Failures::new(
            ProtocolObject::from_retained(before),
            stopped,
            move |why| {
                let NoPage::Blocked(host) = why else {
                    panic!("{why:?}")
                };
                assert!(HOSTS.contains(&host.as_str()), "{host}");
                count.set(count.get() + 1)
            },
            mtm,
        );
        let action: Retained<Action> =
            unsafe { msg_send![super(Action::alloc().set_ivars(target)), init] };
        let answer = Rc::new(Cell::new(None));
        let heard = answer.clone();
        let handler =
            block2::RcBlock::new(move |policy: WKNavigationActionPolicy| heard.set(Some(policy)));
        let _: () = unsafe {
            msg_send![
                &*failures,
                webView: &*action,
                decidePolicyForNavigationAction: &*action,
                decisionHandler: &*handler
            ]
        };
        assert!(told.get() < 2);
        let goes = answer.get().expect("an answer") == WKNavigationActionPolicy::Allow;
        (goes, told.get() == 1)
    }

    /// A page that can't be loaded is told of, one that gave way isn't, and the
    /// delegate before hears all else, and is asked for nothing it has no answer to.
    #[test]
    fn a_page_that_was_not_loaded_is_told_of() {
        // SAFETY: plain objects that no other thread sees; no web view is made.
        let mtm = unsafe { MainThreadMarker::new_unchecked() };
        let before: Retained<Before> =
            unsafe { msg_send![super(Before::alloc(mtm).set_ivars(Cell::new(0))), init] };
        let told = Rc::new(Cell::new(0));
        let count = told.clone();
        let failures = Failures::new(
            ProtocolObject::from_retained(before.clone()),
            Stopped::default(),
            move |why| {
                assert_eq!(why, NoPage::NotLoaded);
                count.set(count.get() + 1)
            },
            mtm,
        );
        for (domain, code, tells) in [
            ("NSURLErrorDomain", -1022, true),
            ("NSURLErrorDomain", -1009, true),
            ("NSURLErrorDomain", -1005, true),
            ("NSURLErrorDomain", -1003, true),
            ("NSURLErrorDomain", -1202, true),
            ("NSURLErrorDomain", -999, false),
            ("NSURLErrorDomain", -1002, false),
            ("WebKitErrorDomain", 102, false),
        ] {
            let error = NSError::new(code, &NSString::from_str(domain));
            let none: *mut c_void = null_mut();
            told.set(0);
            let _: () = unsafe {
                msg_send![&*failures, webView: none, didFailProvisionalNavigation: none, withError: &*error]
            };
            assert_eq!(told.get(), usize::from(tells), "at first: {domain} {code}");
            told.set(0);
            let _: () = unsafe {
                msg_send![&*failures, webView: none, didFailNavigation: none, withError: &*error]
            };
            assert_eq!(
                told.get(),
                usize::from(tells),
                "on its way: {domain} {code}"
            );
        }
        let hears = |selector: Sel| -> bool {
            unsafe { msg_send![&*failures, respondsToSelector: selector] }
        };
        assert!(hears(sel!(webView:didFailProvisionalNavigation:withError:)));
        assert!(hears(sel!(webView:didFailNavigation:withError:)));
        assert!(hears(sel!(webView:didFinishNavigation:)));
        assert!(!hears(sel!(webView:didCommitNavigation:)));
        let none: *mut c_void = null_mut();
        let _: () = unsafe { msg_send![&*failures, webView: none, didFinishNavigation: none] };
        assert_eq!(before.ivars().get(), 1);
    }
}

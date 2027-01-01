//! Tells the app that a web view's page could not be loaded, which wry does not:
//! refused by the system, no connection, a name not found, a certificate.

use std::ffi::c_void;

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol, ProtocolObject, Sel};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_foundation::NSError;
use objc2_web_kit::WKNavigationDelegate;
use wry::WebViewExtMacOS as _;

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

pub struct Ivars {
    /// The delegate before, wry's: it goes on hearing everything.
    before: Retained<ProtocolObject<dyn WKNavigationDelegate>>,
    on_failure: Box<dyn Fn()>,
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
            (self.ivars().on_failure)();
        }
    }

    fn new(
        before: Retained<ProtocolObject<dyn WKNavigationDelegate>>,
        on_failure: impl Fn() + 'static,
        mtm: MainThreadMarker,
    ) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(Ivars {
            before,
            on_failure: Box::new(on_failure),
        });
        // SAFETY: NSObject's designated initializer.
        unsafe { msg_send![super(this), init] }
    }
}

/// Runs `on_failure` each time a page of `webview` can't be loaded, while what this
/// gives back is held.
#[must_use]
pub fn tell(webview: &wry::WebView, on_failure: impl Fn() + 'static) -> Option<Retained<Failures>> {
    let mtm = MainThreadMarker::new()?;
    let view = webview.webview();
    // SAFETY: main-thread WebKit calls on a live web view, which does not keep its
    // delegate alive: the caller does.
    unsafe {
        let failures = Failures::new(view.navigationDelegate()?, on_failure, mtm);
        view.setNavigationDelegate(Some(ProtocolObject::from_ref(&*failures)));
        Some(failures)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::ptr::null_mut;
    use std::rc::Rc;

    use objc2::sel;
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
            move || count.set(count.get() + 1),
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

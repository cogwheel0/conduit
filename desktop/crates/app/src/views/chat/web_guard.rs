//! What the app enforces itself, natively, for the web views that show an
//! answer's untrusted pages (HTML or SVG a tool returned, a remote page, an
//! MCP App): the page's scripts can't get around any of it.
//!
//! * **Only the top document talks to the app.** Messages come through the
//!   app's own script handler ([`HOST_HANDLER`]), which drops anything a
//!   child frame posts (`WKFrameInfo.isMainFrame`), instead of wry's `ipc`
//!   handler, which takes every frame's. The top document is a host page of
//!   Conduit's, with the content in a frame.
//! * **No file picker, camera or microphone, and no new windows.** The web
//!   view's UI delegate is the app's, which refuses `<input type=file>`'s
//!   open panel and media capture (wry's opens the panel and grants
//!   capture), and makes no window for `window.open`. An embed hears where
//!   one was to lead ([`guard_with_windows`]) and opens it as a link.
//! * **A link opens only after a click or key press in that web view.** A
//!   page asking to open a URL is honoured only within
//!   [`ACTIVATION_WINDOW`] of a mouse-up or a Return, Enter or Space key
//!   press the app saw itself (an `NSEvent` monitor) whose target was that
//!   web view: the view the click hit (`hitTest:` when it happened) or the
//!   key's first responder is the web view or inside it ([`landed_in`]).
//!   Where the web view is now plays no part, so a click on another control
//!   in the same place never counts. Each one opens at most one link — a
//!   page can't open tabs on its own, whatever its scripts post.
//! * **Esc counts only when it was pressed.** A page may say that it was, and
//!   is believed as a link is ([`take_escape`]).

use std::time::{Duration, Instant};

/// The app's script handler: `window.webkit.messageHandlers.conduitHost`.
pub const HOST_HANDLER: &str = "conduitHost";

/// The function of an MCP App's host page that takes the host's messages. The
/// daemon makes that page (`McpAppsService.hostPage`) with this name and
/// [`HOST_HANDLER`].
pub const APP_DELIVER: &str = "conduitDeliver";

/// How long after a click or key press in a web view a link it asks for
/// may still open.
pub const ACTIVATION_WINDOW: Duration = Duration::from_secs(1);

/// How long after it the page may still say where the part is that a clicked link
/// led to, as on the phones: it does so once its own scrolling has come to rest.
pub const PART_WINDOW: Duration = Duration::from_secs(2);

/// The last click or key press, and where it was; used up by the one link
/// it lets open. A click counts where its mouse-down went (a mouse-up goes
/// to the view the press began in, so a drag released over a web view is
/// not a click in it), and only once its mouse-up follows.
#[derive(Debug)]
pub struct Gate<T> {
    last: Option<(Instant, T)>,
    /// A mouse-down, and the view it hit, waiting for its mouse-up.
    pressed: Option<T>,
}

impl<T> Default for Gate<T> {
    fn default() -> Self {
        Self {
            last: None,
            pressed: None,
        }
    }
}

impl<T> Gate<T> {
    /// A key press at `at`, on `target`.
    pub fn record(&mut self, at: Instant, target: T) {
        self.pressed = None;
        self.last = Some((at, target));
    }

    /// A mouse-down on `target`.
    pub fn press(&mut self, target: T) {
        self.pressed = Some(target);
        self.last = None;
    }

    /// A mouse-up at `at`: the click its mouse-down began, if there was
    /// one. A mouse-up alone counts for nothing.
    pub fn release(&mut self, at: Instant) {
        if let Some(target) = self.pressed.take() {
            self.last = Some((at, target));
        }
    }

    /// Whether a link may open at `now` for the web view `inside` tells
    /// apart: only after a recent click or key press in it, and only once
    /// per click or key press.
    pub fn take(&mut self, now: Instant, inside: impl Fn(&T) -> bool) -> bool {
        self.take_within(ACTIVATION_WINDOW, now, inside)
    }

    /// [`Self::take`] for what may come `window` after it.
    pub fn take_within(
        &mut self,
        window: Duration,
        now: Instant,
        inside: impl Fn(&T) -> bool,
    ) -> bool {
        let fresh = self.last.as_ref().is_some_and(|(at, target)| {
            now.checked_duration_since(*at).is_some_and(|d| d <= window) && inside(target)
        });
        if fresh {
            self.last = None;
        }
        fresh
    }
}

/// Whether the view a click or key press went to, `hit`, is `webview` or
/// inside it, walking up through `parent` (a view's superview).
pub fn landed_in<V: PartialEq>(hit: &V, webview: &V, parent: impl Fn(&V) -> Option<V>) -> bool {
    if hit == webview {
        return true;
    }
    let mut up = parent(hit);
    while let Some(view) = up {
        if &view == webview {
            return true;
        }
        up = parent(&view);
    }
    false
}

/// Whether a page at `address` that shows its content in a frame may let
/// `frame` (whether it is the main one, and what it shows now; none for a
/// window) go to `url`: only its own documents, and with `sites` other sites in
/// the frames inside the content. The content's own frame, which shows
/// `about:srcdoc` or a part of it, goes nowhere else: from a blank or a `data:`
/// page it could go on to any site.
#[cfg(any(test, target_os = "macos"))]
fn stays(url: &str, frame: Option<(bool, &str)>, address: &str, sites: bool) -> bool {
    match frame {
        None => false,
        Some((true, _)) => url == address,
        Some((false, shows)) if shows.starts_with("about:srcdoc") => {
            url.starts_with("about:srcdoc")
        }
        Some((false, _)) => {
            super::preview::own_document(url)
                || sites && (url.starts_with("https://") || url.starts_with("http://"))
        }
    }
}

/// The JavaScript that sends `payload` (a string expression) to the app.
/// Looked up when sent: the handler is added just after the web view is
/// made, which a script run at document start could come before.
pub fn post_script(payload: &str) -> String {
    format!("window.webkit.messageHandlers.{HOST_HANDLER}.postMessage({payload})")
}

/// Hands one answer's `messages` to the page's [`APP_DELIVER`], in order and in
/// one script: another answer's must not come between them.
#[cfg(any(test, target_os = "macos"))]
fn deliver_script(messages: &[String]) -> String {
    messages
        .iter()
        .map(|message| {
            let message = crate::views::chat::preview::js_string(message);
            format!("{APP_DELIVER}({message});")
        })
        .collect()
}

#[cfg(target_os = "macos")]
pub use macos::{
    Guard, deliver, guard, guard_with_links, guard_with_windows, saw, take_activation,
    take_activation_for_part, take_escape,
};

#[cfg(target_os = "macos")]
mod macos {
    use std::cell::RefCell;
    use std::ptr::{NonNull, null_mut};
    use std::thread::LocalKey;
    use std::time::{Duration, Instant};

    use block2::RcBlock;
    use objc2::rc::Retained;
    use objc2::runtime::{AnyObject, ProtocolObject};
    use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, Message, define_class, msg_send};
    use objc2_app_kit::{NSEvent, NSEventMask, NSEventType, NSResponder, NSView};
    use objc2_foundation::{NSArray, NSObject, NSObjectProtocol, NSString, NSURL, NSURLRequest};
    use objc2_web_kit::{
        WKFrameInfo, WKMediaCaptureType, WKNavigationAction, WKNavigationActionPolicy,
        WKNavigationDelegate, WKOpenPanelParameters, WKPermissionDecision, WKScriptMessage,
        WKScriptMessageHandler, WKSecurityOrigin, WKUIDelegate, WKUserContentController, WKWebView,
        WKWebViewConfiguration, WKWindowFeatures,
    };

    use super::{ACTIVATION_WINDOW, Gate, HOST_HANDLER, PART_WINDOW, landed_in, stays};

    /// The view a click hit, or the responder a key press went to.
    enum Target {
        /// A mouse-up: the view under it when it happened.
        Click(Retained<NSView>),
        /// A key press with this responder first.
        Key(Retained<NSResponder>),
    }

    thread_local! {
        static GATE: RefCell<Gate<Target>> = RefCell::new(Gate::default());
        /// The last Esc.
        static ESCAPE: RefCell<Gate<Target>> = RefCell::new(Gate::default());
        static MONITOR: RefCell<Option<Retained<AnyObject>>> = const { RefCell::new(None) };
    }

    /// Return, keypad Enter and Space: the keys that follow a focused link.
    const ACTIVATING_KEYS: [u16; 3] = [36, 76, 49];

    const ESCAPE_KEY: u16 = 53;

    /// Watches the app's clicks and key presses, once.
    fn watch() {
        if MONITOR.with(|m| m.borrow().is_some()) {
            return;
        }
        let block = RcBlock::new(|event: NonNull<NSEvent>| -> *mut NSEvent {
            // SAFETY: AppKit hands the monitor a live event on the main
            // thread.
            saw(unsafe { event.as_ref() });
            event.as_ptr()
        });
        // SAFETY: the block returns the event it was given.
        let monitor = unsafe {
            NSEvent::addLocalMonitorForEventsMatchingMask_handler(
                NSEventMask::LeftMouseDown | NSEventMask::LeftMouseUp | NSEventMask::KeyDown,
                &block,
            )
        };
        MONITOR.with(|m| *m.borrow_mut() = monitor);
    }

    /// Notes a click or key press on its way to the app.
    pub fn saw(e: &NSEvent) {
        let Some(mtm) = MainThreadMarker::new() else {
            return;
        };
        match e.r#type() {
            // The view the press went to, as AppKit hit-tests it now
            // (the content view's superview uses window coordinates);
            // its mouse-up then makes it a click.
            NSEventType::LeftMouseDown => {
                let hit = e
                    .window(mtm)
                    .and_then(|w| w.contentView())
                    .and_then(|content| content.hitTest(e.locationInWindow()));
                GATE.with(|g| match hit {
                    Some(hit) => g.borrow_mut().press(Target::Click(hit)),
                    None => *g.borrow_mut() = Gate::default(),
                });
            }
            NSEventType::LeftMouseUp => {
                GATE.with(|g| g.borrow_mut().release(Instant::now()));
            }
            NSEventType::KeyDown => {
                let gate = match e.keyCode() {
                    ESCAPE_KEY => &ESCAPE,
                    key if ACTIVATING_KEYS.contains(&key) => &GATE,
                    _ => return,
                };
                if let Some(target) = e.window(mtm).and_then(|w| w.firstResponder()) {
                    gate.with(|g| g.borrow_mut().record(Instant::now(), Target::Key(target)));
                }
            }
            _ => {}
        }
    }

    /// Whether `target` went to `webview` (or a view inside it).
    fn inside(webview: &WKWebView, target: &Target) -> bool {
        let view: &NSView = webview;
        let hit: Option<Retained<NSView>> = match target {
            Target::Click(hit) => Some(hit.clone()),
            Target::Key(responder) => responder.clone().downcast::<NSView>().ok(),
        };
        let Some(hit) = hit else { return false };
        // SAFETY: main-thread AppKit calls on live views.
        landed_in(&hit, &view.retain(), |v| unsafe { v.superview() })
    }

    /// Whether `webview` may open a link now (and uses up the click or key
    /// press that lets it).
    pub fn take_activation(webview: &wry::WebView) -> bool {
        take(&GATE, ACTIVATION_WINDOW, webview)
    }

    /// Whether the page in `webview` may have the chat bring a part of it into
    /// view now (and uses up the same click or key press).
    pub fn take_activation_for_part(webview: &wry::WebView) -> bool {
        take(&GATE, PART_WINDOW, webview)
    }

    /// Whether Esc was pressed in `webview` a moment ago (and uses it up).
    pub fn take_escape(webview: &wry::WebView) -> bool {
        take(&ESCAPE, ACTIVATION_WINDOW, webview)
    }

    fn take(
        gate: &'static LocalKey<RefCell<Gate<Target>>>,
        window: Duration,
        webview: &wry::WebView,
    ) -> bool {
        use wry::WebViewExtMacOS as _;
        let webview = webview.webview();
        gate.with(|g| {
            g.borrow_mut()
                .take_within(window, Instant::now(), |target| inside(&webview, target))
        })
    }

    struct HostIvars {
        on_message: Box<dyn Fn(String)>,
    }

    define_class!(
        // SAFETY: NSObject has no subclassing requirements and `Host` does
        // not implement Drop.
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        #[ivars = HostIvars]
        struct Host;

        unsafe impl NSObjectProtocol for Host {}

        unsafe impl WKScriptMessageHandler for Host {
            #[unsafe(method(userContentController:didReceiveScriptMessage:))]
            fn did_receive(
                &self,
                _controller: &WKUserContentController,
                message: &WKScriptMessage,
            ) {
                // SAFETY: WebKit hands the handler a live message.
                let (main, body) = unsafe { (message.frameInfo().isMainFrame(), message.body()) };
                if !main {
                    log::warn!("a web view's child frame posted to the app: dropped");
                    return;
                }
                if let Ok(body) = body.downcast::<NSString>() {
                    (self.ivars().on_message)(body.to_string());
                }
            }
        }
    );

    impl Host {
        fn new(mtm: MainThreadMarker, on_message: Box<dyn Fn(String)>) -> Retained<Self> {
            let this = Self::alloc(mtm).set_ivars(HostIvars { on_message });
            // SAFETY: NSObject's designated initializer.
            unsafe { msg_send![super(this), init] }
        }
    }

    struct RefusingIvars {
        /// Hears the address a window was asked for.
        on_window: Option<Box<dyn Fn(String)>>,
    }

    define_class!(
        // SAFETY: NSObject has no subclassing requirements and `Refusing`
        // does not implement Drop.
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        #[ivars = RefusingIvars]
        struct Refusing;

        unsafe impl NSObjectProtocol for Refusing {}

        unsafe impl WKUIDelegate for Refusing {
            // No window for `window.open` or a `target=_blank` link.
            #[unsafe(method_id(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:))]
            fn create_window(
                &self,
                _webview: &WKWebView,
                _configuration: &WKWebViewConfiguration,
                action: &WKNavigationAction,
                _features: &WKWindowFeatures,
            ) -> Option<Retained<WKWebView>> {
                if let Some(on_window) = &self.ivars().on_window {
                    // SAFETY: WebKit hands the delegate a live action.
                    let url = unsafe { action.request() }.URL();
                    if let Some(url) = url.and_then(|url| url.absoluteString()) {
                        on_window(url.to_string());
                    }
                }
                None
            }

            #[unsafe(method(webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:))]
            fn open_panel(
                &self,
                _webview: &WKWebView,
                _parameters: &WKOpenPanelParameters,
                _frame: &WKFrameInfo,
                completion_handler: &block2::DynBlock<dyn Fn(*mut NSArray<NSURL>)>,
            ) {
                log::info!("a web view asked for a file: refused");
                completion_handler.call((null_mut(),));
            }

            #[unsafe(method(webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:))]
            fn media_capture(
                &self,
                _webview: &WKWebView,
                _origin: &WKSecurityOrigin,
                _frame: &WKFrameInfo,
                _kind: WKMediaCaptureType,
                decision_handler: &block2::DynBlock<dyn Fn(WKPermissionDecision)>,
            ) {
                decision_handler.call((WKPermissionDecision::Deny,));
            }
        }

        impl Refusing {
            /// WebKit's own word for a scroll no part of the page took.
            #[unsafe(method(_webView:didNotHandleWheelEvent:))]
            fn scroll_left_over(&self, webview: &WKWebView, event: &NSEvent) {
                super::super::page_scroll::left_over(webview, event);
            }
        }
    );

    impl Refusing {
        fn new(mtm: MainThreadMarker, on_window: Option<Box<dyn Fn(String)>>) -> Retained<Self> {
            let this = Self::alloc(mtm).set_ivars(RefusingIvars { on_window });
            // SAFETY: NSObject's designated initializer.
            unsafe { msg_send![super(this), init] }
        }
    }

    struct StayingIvars {
        address: String,
        sites: bool,
        on_link: Box<dyn Fn(String)>,
    }

    define_class!(
        // SAFETY: NSObject has no subclassing requirements and `Staying`
        // does not implement Drop.
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        #[ivars = StayingIvars]
        struct Staying;

        unsafe impl NSObjectProtocol for Staying {}

        unsafe impl WKNavigationDelegate for Staying {
            #[unsafe(method(webView:decidePolicyForNavigationAction:decisionHandler:))]
            fn decide(
                &self,
                _webview: &WKWebView,
                action: &WKNavigationAction,
                decision_handler: &block2::DynBlock<dyn Fn(WKNavigationActionPolicy)>,
            ) {
                let text = |request: Retained<NSURLRequest>| {
                    let url = request.URL().and_then(|url| url.absoluteString());
                    url.map(|url| url.to_string()).unwrap_or_default()
                };
                // SAFETY: WebKit hands the delegate a live action.
                let (url, frame, download) = unsafe {
                    let frame = action
                        .targetFrame()
                        .map(|f| (f.isMainFrame(), text(f.request())));
                    let download = action.shouldPerformDownload();
                    (text(action.request()), frame, download)
                };
                let ivars = self.ivars();
                let frame = frame.as_ref().map(|(main, shows)| (*main, shows.as_str()));
                let stays = !download && stays(&url, frame, &ivars.address, ivars.sites);
                if !stays && !download {
                    (ivars.on_link)(url);
                }
                decision_handler.call((if stays {
                    WKNavigationActionPolicy::Allow
                } else {
                    WKNavigationActionPolicy::Cancel
                },));
            }
        }
    );

    /// The app's handler and UI delegate for one web view: kept as long as
    /// the web view (WebKit holds the delegate weakly).
    pub struct Guard {
        controller: Retained<WKUserContentController>,
        _host: Retained<Host>,
        _ui: Retained<Refusing>,
        _staying: Option<Retained<Staying>>,
    }

    impl Drop for Guard {
        fn drop(&mut self) {
            // SAFETY: removes the handler this guard added.
            unsafe {
                self.controller
                    .removeScriptMessageHandlerForName(&NSString::from_str(HOST_HANDLER));
            }
        }
    }

    /// Puts `webview` under the app's rules: only its top document's
    /// messages reach `on_message`, it gets no file picker, capture or new
    /// window, and the app watches clicks for [`take_activation`].
    pub fn guard(webview: &wry::WebView, on_message: impl Fn(String) + 'static) -> Option<Guard> {
        put_under(webview, Box::new(on_message), None)
    }

    /// [`guard`], and `on_window` hears the address of each window a page asks
    /// for, in any of its frames, whether or not anybody clicked.
    pub fn guard_with_windows(
        webview: &wry::WebView,
        on_message: impl Fn(String) + 'static,
        on_window: impl Fn(String) + 'static,
    ) -> Option<Guard> {
        put_under(webview, Box::new(on_message), Some(Box::new(on_window)))
    }

    /// [`guard`] for the page at `address`, which never leaves its place:
    /// `on_link` hears each address it, or a
    /// window it asks for, would go to. Any script can ask: [`take_activation`]
    /// tells a click. With `sites`, frames in the page show other sites.
    pub fn guard_with_links(
        webview: &wry::WebView,
        address: String,
        sites: bool,
        on_message: impl Fn(String) + 'static,
        on_link: impl Fn(String) + 'static,
    ) -> Option<Guard> {
        use wry::WebViewExtMacOS as _;
        let on_link = std::rc::Rc::new(on_link);
        let on_window = on_link.clone();
        let mut guard = put_under(
            webview,
            Box::new(on_message),
            Some(Box::new(move |url| on_window(url))),
        )?;
        let staying = Staying::alloc(MainThreadMarker::new()?).set_ivars(StayingIvars {
            address,
            sites,
            on_link: Box::new(move |url| on_link(url)),
        });
        // SAFETY: NSObject's designated initializer, then a main-thread WebKit
        // call on a live web view; the guard keeps the delegate alive.
        unsafe {
            let staying: Retained<Staying> = msg_send![super(staying), init];
            webview
                .webview()
                .setNavigationDelegate(Some(ProtocolObject::from_ref(&*staying)));
            guard._staying = Some(staying);
        }
        Some(guard)
    }

    /// Hands one answer's `messages` to the page ([`super::deliver_script`]). Not by wry's
    /// `evaluate_script`, which holds a script back until wry's own navigation
    /// delegate saw the page load: [`guard_with_links`] put ours there.
    pub fn deliver(webview: &wry::WebView, messages: &[String]) {
        use wry::WebViewExtMacOS as _;
        if messages.is_empty() {
            return;
        }
        let script = super::deliver_script(messages);
        // SAFETY: a main-thread WebKit call on a live web view.
        unsafe {
            webview
                .webview()
                .evaluateJavaScript_completionHandler(&NSString::from_str(&script), None);
        }
    }

    fn put_under(
        webview: &wry::WebView,
        on_message: Box<dyn Fn(String)>,
        on_window: Option<Box<dyn Fn(String)>>,
    ) -> Option<Guard> {
        use wry::WebViewExtMacOS as _;
        let mtm = MainThreadMarker::new()?;
        watch();
        super::super::page_scroll::install();
        let view = webview.webview();
        let controller = webview.manager();
        let host = Host::new(mtm, on_message);
        let ui = Refusing::new(mtm, on_window);
        // SAFETY: main-thread WebKit calls on a live web view; the guard
        // keeps both objects alive while it is.
        unsafe {
            controller.addScriptMessageHandler_name(
                ProtocolObject::from_ref(&*host),
                &NSString::from_str(HOST_HANDLER),
            );
            view.setUIDelegate(Some(ProtocolObject::from_ref(&*ui)));
        }
        Some(Guard {
            controller,
            _host: host,
            _ui: ui,
            _staying: None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Two changes refused together: with one answer's messages in several
    /// scripts, the other's could come between and leave a value on the page
    /// that was never saved.
    #[test]
    fn an_answer_is_handed_over_whole() {
        let answer = [
            r#"{"type":"state"}"#.to_string(),
            "</script>\u{2028}".to_string(),
        ];
        let script = deliver_script(&answer);
        assert_eq!(script.matches("conduitDeliver(").count(), 2);
        assert!(script.starts_with(r#"conduitDeliver("{\"type\":\"state\"}");conduitDeliver("#));
        assert!(!script.contains("</script>"));
    }

    #[test]
    fn a_link_opens_only_once_after_a_click_in_its_web_view() {
        let t0 = Instant::now();
        let mut gate = Gate::<&str>::default();
        // Nothing clicked: a page can't open a link on its own.
        assert!(!gate.take(t0, |_| true));
        // A click elsewhere (another web view, the transcript).
        gate.record(t0, "elsewhere");
        assert!(!gate.take(t0, |t| *t == "embed"));
        // A click in it: one link, not two.
        gate.record(t0, "embed");
        assert!(gate.take(t0 + Duration::from_millis(30), |t| *t == "embed"));
        assert!(!gate.take(t0 + Duration::from_millis(40), |t| *t == "embed"));
        // Too long after the click.
        gate.record(t0, "embed");
        assert!(
            !gate.take(t0 + ACTIVATION_WINDOW + Duration::from_millis(1), |t| {
                *t == "embed"
            })
        );
    }

    /// A page tells where a part is once it has come to rest, which may take
    /// longer than a link has. It is the same click, for one or the other.
    #[test]
    fn a_part_of_a_page_has_longer_after_the_click() {
        let t0 = Instant::now();
        let mut gate = Gate::<&str>::default();
        let late = t0 + ACTIVATION_WINDOW + Duration::from_millis(500);
        gate.record(t0, "embed");
        assert!(!gate.take(late, |t| *t == "embed"));
        assert!(!gate.take_within(PART_WINDOW, late, |t| *t == "elsewhere"));
        assert!(gate.take_within(PART_WINDOW, late, |t| *t == "embed"));
        assert!(!gate.take_within(PART_WINDOW, late, |t| *t == "embed"));
        gate.record(t0, "embed");
        let too_late = t0 + PART_WINDOW + Duration::from_millis(1);
        assert!(!gate.take_within(PART_WINDOW, too_late, |t| *t == "embed"));
    }

    #[test]
    fn a_click_counts_only_if_it_went_to_the_web_view() {
        // window ─ content ─┬─ gpui (draws every control, the whole window)
        //                   └─ clip ─ webview ─ wk-content
        let parent = |v: &&str| match *v {
            "content" => Some("window"),
            "gpui" | "clip" => Some("content"),
            "webview" => Some("clip"),
            "wk-content" => Some("webview"),
            _ => None,
        };
        // A button drawn where the web view is (another embed's Open
        // Preview, under a replacement web view): the hit is GPUI's view.
        assert!(!landed_in(&"gpui", &"webview", parent));
        assert!(!landed_in(&"clip", &"webview", parent));
        // In the page: WebKit's own view inside the web view.
        assert!(landed_in(&"wk-content", &"webview", parent));
        assert!(landed_in(&"webview", &"webview", parent));
        // And the gate only lets a link through for such a click.
        let t0 = Instant::now();
        let mut gate = Gate::<&str>::default();
        gate.press("gpui");
        gate.release(t0);
        assert!(!gate.take(t0, |hit| landed_in(hit, &"webview", parent)));
        gate.press("wk-content");
        gate.release(t0);
        assert!(gate.take(t0, |hit| landed_in(hit, &"webview", parent)));
    }

    #[test]
    fn a_drag_released_over_the_web_view_opens_nothing() {
        fn parent(v: &&'static str) -> Option<&'static str> {
            match *v {
                "gpui" | "webview" => Some("content"),
                "wk-content" => Some("webview"),
                _ => None,
            }
        }
        let inside = |hit: &&'static str| landed_in(hit, &"webview", parent);
        let t0 = Instant::now();
        let mut gate = Gate::<&str>::default();
        // Pressed in the transcript, released over the embed: the press's
        // view is the click's.
        gate.press("gpui");
        gate.release(t0);
        assert!(!gate.take(t0, inside));
        // A mouse-up with no mouse-down the app saw counts for nothing.
        gate.release(t0);
        assert!(!gate.take(t0, inside));
        // Pressed in the page and released: one link.
        gate.press("wk-content");
        assert!(!gate.take(t0, inside), "a press alone is not a click");
        gate.release(t0);
        assert!(gate.take(t0, inside));
    }

    #[test]
    fn a_page_stays_in_its_place_and_only_its_inner_frames_show_sites() {
        let at = "https://embed.example/";
        let map = "https://map.example/";
        let content = Some((false, "about:srcdoc"));
        let inner = Some((false, ""));
        for (url, frame, sites, may) in [
            (at, Some((true, "")), true, true),
            (map, Some((true, at)), true, false),
            ("about:srcdoc", content, false, true),
            (map, content, true, false),
            (map, Some((false, "about:srcdoc#end")), true, false),
            ("about:srcdoc#end", content, true, true),
            ("data:text/html,x", content, true, false),
            (map, inner, true, true),
            (map, Some((false, "https://other.example/")), true, true),
            (map, inner, false, false),
            ("file:///etc/hosts", inner, true, false),
            (map, None, true, false),
        ] {
            assert_eq!(
                stays(url, frame, at, sites),
                may,
                "{url} in {frame:?}, {sites}"
            );
        }
    }

    #[test]
    fn pages_post_through_the_apps_own_handler() {
        assert_eq!(
            post_script("p"),
            "window.webkit.messageHandlers.conduitHost.postMessage(p)"
        );
    }
}

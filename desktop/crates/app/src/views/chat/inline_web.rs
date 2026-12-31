//! A native web view (WKWebView, through wry) drawn inline in a GPUI
//! window: an embed or an MCP App in the transcript.
//!
//! GPUI draws into one Metal layer; a native view sits above all of it. So
//! each inline web view lives in a clipping container (`clipsToBounds`), a
//! subview of the window's content view, which every frame that draws it
//! is set to the part of its place that shows (the transcript's content
//! mask), with the web view offset inside it. What GPUI draws over the
//! transcript, the toolbar and the composer, lies under it all the same: a
//! view ends at them ([`clear_of`]). What floats over the chat (the model
//! picker, a popover) keeps its place too: the view leaves it out
//! ([`super::page_holes`]).
//!
//! A frame that does not draw it (scrolled out of the virtualized list, or
//! another pane shown) must hide it, or it would stay where it last was.
//! [`frame_start`] and [`frame_end`] bracket a window's root: each frame
//! counts, every inline view drawn records the count, and the end hides
//! the window's views that were not drawn. Dropping the view takes it out
//! of the window.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::{Rc, Weak};

use futures::channel::oneshot;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Bounds, HitboxBehavior, Pixels, Window, canvas, div, px};

#[cfg(target_os = "macos")]
use super::held_page::HeldPage;

/// The windows' frame counts and the inline views drawn in them.
#[derive(Default)]
struct Frames {
    count: u64,
    /// Where a view may show now, inside [`clear_of`].
    room: Option<Bounds<Pixels>>,
    views: Vec<Weak<InlineWebView>>,
}

thread_local! {
    static FRAMES: RefCell<HashMap<u64, Frames>> = RefCell::new(HashMap::new());
}

fn window_key(window: &Window) -> u64 {
    window.window_handle().window_id().as_u64()
}

/// Opens a frame of `window`: put first in its root.
pub fn frame_start() -> AnyElement {
    canvas(
        |_, window, cx| {
            let key = window_key(window);
            FRAMES.with(|f| f.borrow_mut().entry(key).or_default().count += 1);
            // The last frame's, where nobody took them.
            conduit_components::views::overlays::take_overlays(window, cx);
        },
        // The first thing painted, so everything is laid out by now, and
        // what floats over the window is noted.
        |_, _, window, cx| {
            #[cfg(target_os = "macos")]
            window.on_mouse_event(|_: &gpui_kit::ScrollEvent, phase, _, _| {
                if phase == gpui_kit::DispatchPhase::Capture {
                    super::page_scroll::chat_saw();
                }
            });
            let over = conduit_components::views::overlays::overlays(window, cx);
            let key = window_key(window);
            FRAMES.with(|f| {
                let frames = f.borrow();
                let Some(frame) = frames.get(&key) else {
                    return;
                };
                for view in frame.views.iter().filter_map(Weak::upgrade) {
                    if view.seen.get() == frame.count {
                        view.leave_out(&over);
                    }
                }
            });
        },
    )
    .absolute()
    .size_0()
    .into_any_element()
}

/// Closes a frame of `window`: put last in its root. Hides the inline
/// views it did not draw.
pub fn frame_end() -> AnyElement {
    canvas(
        |_, window, cx| {
            super::visualization::live::frame_ended(window, cx);
            let key = window_key(window);
            let stale: Vec<Rc<InlineWebView>> = FRAMES.with(|f| {
                let mut frames = f.borrow_mut();
                let Some(frame) = frames.get_mut(&key) else {
                    return vec![];
                };
                let count = frame.count;
                frame.views.retain(|v| v.strong_count() > 0);
                frame
                    .views
                    .iter()
                    .filter_map(Weak::upgrade)
                    .filter(|v| v.seen.get() != count)
                    .collect()
            });
            for view in stale {
                view.hide();
            }
        },
        |_, _, _, _| {},
    )
    .absolute()
    .size_0()
    .into_any_element()
}

/// One inline web view and its clipping container.
pub struct InlineWebView {
    #[cfg(target_os = "macos")]
    inner: mac::Inner,
    /// What holds its pages to the hosts they may reach ([`Self::held`]).
    #[cfg(target_os = "macos")]
    page: Option<HeldPage<super::held_page::Web>>,
    seen: Cell<u64>,
    shown: Cell<bool>,
    /// Where the page's upper edge is in the window, also above what shows.
    top: Cell<Pixels>,
}

impl InlineWebView {
    /// Whether [`Self::held`] ones can be had on this computer.
    pub const HELD: bool = cfg!(target_os = "macos");

    /// [`Self::new`] for a page someone else wrote, which reaches only
    /// `hosts` (and shows `frame_hosts` in frames): [`super::held_page`].
    /// `builder` must have no page; it is given to [`Self::load`].
    #[cfg(target_os = "macos")]
    pub fn held(
        builder: wry::WebViewBuilder,
        window: &Window,
        hosts: &[String],
        frame_hosts: &[String],
    ) -> Option<Rc<Self>> {
        use super::held_page;
        let rules = held_page::host_rules(hosts, frame_hosts);
        Self::held_by(builder, window, &held_page::frame_scripts(), &rules)
    }

    /// [`Self::held`] by content `rules` (a rule list's JSON) and
    /// `frame_scripts` the daemon gave with the page.
    #[cfg(target_os = "macos")]
    pub fn held_by(
        builder: wry::WebViewBuilder,
        window: &Window,
        frame_scripts: &str,
        rules: &serde_json::Value,
    ) -> Option<Rc<Self>> {
        let builder =
            builder.with_initialization_script_for_main_only(frame_scripts.to_string(), false);
        let builder = super::dropped_files::keep_from_page(builder);
        let inner = mac::Inner::new(builder, window)?;
        let page = match &inner.content {
            mac::Content::Web(web) => super::held_page::hold(web, rules),
            mac::Content::View(_) => return None,
        };
        Some(Rc::new(Self {
            inner,
            page: Some(page),
            seen: Cell::new(0),
            shown: Cell::new(false),
            top: Cell::default(),
        }))
    }

    #[cfg(not(target_os = "macos"))]
    pub fn held(
        _: wry::WebViewBuilder,
        _: &Window,
        _: &[String],
        _: &[String],
    ) -> Option<Rc<Self>> {
        None
    }

    #[cfg(not(target_os = "macos"))]
    pub fn held_by(
        _: wry::WebViewBuilder,
        _: &Window,
        _: &str,
        _: &serde_json::Value,
    ) -> Option<Rc<Self>> {
        None
    }

    /// A page at `address`, held to `rules` (content rules as JSON), or with
    /// none given to nothing. `builder` must have no page, and brings the
    /// scripts its frames need.
    #[cfg(target_os = "macos")]
    pub fn at(
        address: &str,
        rules: Option<&str>,
        html: &str,
        builder: wry::WebViewBuilder,
        window: &Window,
        ready: impl FnOnce(&wry::WebView) -> bool,
    ) -> Option<Rc<Self>> {
        use super::held_page;
        use wry::WebViewExtMacOS as _;
        let builder = super::dropped_files::keep_from_page(builder);
        let inner = mac::Inner::new(builder, window)?;
        let mac::Content::Web(web) = &inner.content else {
            return None;
        };
        if !ready(web) {
            return None;
        }
        let rules: Option<serde_json::Value> = match rules {
            Some(rules) => Some(serde_json::from_str(rules).ok()?),
            None => None,
        };
        let page = rules.map(|rules| held_page::hold_at(Some(address.to_string()), web, &rules));
        match &page {
            Some(page) => page.load(html),
            None => held_page::load_at(&web.webview(), html, Some(address)),
        }
        Some(Rc::new(Self {
            inner,
            page,
            seen: Cell::new(0),
            shown: Cell::new(false),
            top: Cell::default(),
        }))
    }

    /// Loads `html`; a [`Self::held`] one once its rules are set.
    pub fn load(&self, html: &str) {
        #[cfg(target_os = "macos")]
        match &self.page {
            Some(page) => page.load(html),
            None => {
                let _ = self.webview().load_html(html);
            }
        }
        #[cfg(not(target_os = "macos"))]
        let _ = html;
    }

    /// Answers when a [`Self::held`] one's rules can't be set, so that no
    /// page is shown.
    pub fn refused(&self) -> Option<oneshot::Receiver<()>> {
        #[cfg(target_os = "macos")]
        return self.page.as_ref()?.refused();
        #[cfg(not(target_os = "macos"))]
        None
    }

    /// Builds `builder` as a web view in `window`, hidden until drawn. For a
    /// page that may use the network; any other is [`Self::held`].
    #[cfg(target_os = "macos")]
    pub fn new(builder: wry::WebViewBuilder, window: &Window) -> Option<Rc<Self>> {
        let inner = mac::Inner::new(builder, window)?;
        Some(Rc::new(Self {
            inner,
            page: None,
            seen: Cell::new(0),
            shown: Cell::new(false),
            top: Cell::default(),
        }))
    }

    #[cfg(not(target_os = "macos"))]
    pub fn new(_: wry::WebViewBuilder, _: &Window) -> Option<Rc<Self>> {
        None
    }

    /// A video player (AVPlayerView, with its own controls and full-screen
    /// button) for the movie at `path`, hidden until drawn; it starts
    /// playing.
    #[cfg(target_os = "macos")]
    pub fn player(path: &std::path::Path, window: &Window) -> Option<Rc<Self>> {
        let inner = mac::Inner::player(path, window)?;
        Some(Rc::new(Self {
            inner,
            page: None,
            seen: Cell::new(0),
            shown: Cell::new(false),
            top: Cell::default(),
        }))
    }

    #[cfg(not(target_os = "macos"))]
    pub fn player(_: &std::path::Path, _: &Window) -> Option<Rc<Self>> {
        None
    }

    /// The web view, to run scripts in (none for a player).
    #[cfg(target_os = "macos")]
    pub fn webview(&self) -> &wry::WebView {
        match &self.inner.content {
            mac::Content::Web(w) => w,
            mac::Content::View(_) => unreachable!("a player has no web view"),
        }
    }

    /// The player takes the whole screen (AVPlayerView's own full screen).
    pub fn enter_full_screen(&self) {
        #[cfg(target_os = "macos")]
        self.inner.enter_full_screen();
    }

    /// Stops the player's sound and picture (it goes with its view).
    pub fn pause(&self) {
        #[cfg(target_os = "macos")]
        self.inner.pause();
    }

    /// Hides it (not drawn this frame); a playing video stops, rather than
    /// go on playing sound where it can't be seen.
    fn hide(&self) {
        if self.shown.replace(false) {
            #[cfg(target_os = "macos")]
            {
                self.inner.set_hidden(true);
                self.inner.pause();
            }
        }
    }

    /// Gives the page the round corners of the card it fills: the card clips
    /// only what GPUI draws.
    pub fn round(&self, radius: Pixels) {
        #[cfg(target_os = "macos")]
        self.inner.round(radius);
        #[cfg(not(target_os = "macos"))]
        let _ = radius;
    }

    /// Leaves out of the view what `over` lies on.
    fn leave_out(&self, over: &[conduit_components::views::overlays::Overlay]) {
        #[cfg(target_os = "macos")]
        self.inner.leave_out(over);
        #[cfg(not(target_os = "macos"))]
        let _ = over;
    }

    /// Where its page begins in the window, while it is drawn there.
    pub fn top(&self) -> Option<Pixels> {
        self.shown.get().then(|| self.top.get())
    }

    /// Shows it at `bounds` of its window without a frame: GPUI draws none
    /// while the window is covered (the fixtures).
    #[cfg(feature = "harness")]
    pub fn show_at(&self, bounds: Bounds<Pixels>) {
        self.place(bounds, bounds);
    }

    /// Puts the view at `document` (window coordinates), showing only the
    /// part inside `clip`.
    fn place(&self, document: Bounds<Pixels>, clip: Bounds<Pixels>) {
        self.top.set(document.top());
        let visible = document.intersect(&clip);
        if visible.size.width <= px(0.) || visible.size.height <= px(0.) {
            self.hide();
            return;
        }
        #[cfg(target_os = "macos")]
        self.inner.place(document, visible);
        if !self.shown.replace(true) {
            #[cfg(target_os = "macos")]
            self.inner.set_hidden(false);
        }
    }
}

/// `content`, whose web views end at what floats over it: `top` points of its
/// upper edge and `bottom` of its lower one (as last measured). Everything
/// else in it runs under both.
pub fn clear_of(top: f32, bottom: Rc<Cell<f32>>, content: impl IntoElement) -> AnyElement {
    let set = |room: Option<Bounds<Pixels>>, window: &Window| {
        let key = window_key(window);
        FRAMES.with(|f| f.borrow_mut().entry(key).or_default().room = room);
    };
    div()
        .size_full()
        .child(
            canvas(
                move |mut bounds, window, _| {
                    bounds.origin.y += px(top);
                    bounds.size.height -= px(top + bottom.get());
                    set(Some(bounds), window);
                },
                |_, _, _, _| {},
            )
            .absolute()
            .size_full(),
        )
        .child(content)
        .child(
            canvas(move |_, window, _| set(None, window), |_, _, _, _| {})
                .absolute()
                .size_0(),
        )
        .into_any_element()
}

/// The part of `window` a view drawn now may show in.
fn free(window: &Window) -> Bounds<Pixels> {
    let mask = window.content_mask().bounds;
    let key = window_key(window);
    let room = FRAMES.with(|f| f.borrow().get(&key).and_then(|frame| frame.room));
    room.map_or(mask, |room| mask.intersect(&room))
}

/// The element that shows `view` in its place: as wide as its parent and
/// `height` tall.
pub fn inline_web(view: Rc<InlineWebView>, height: f32) -> AnyElement {
    div()
        .w_full()
        .h(px(height))
        .child(placed(view))
        .into_any_element()
}

/// The element that shows `view` filling its parent (the side pane).
pub fn inline_web_fill(view: Rc<InlineWebView>) -> AnyElement {
    div().size_full().child(placed(view)).into_any_element()
}

fn placed(view: Rc<InlineWebView>) -> AnyElement {
    let placed = view;
    div()
        .size_full()
        .child(
            canvas(
                move |bounds, window, _: &mut App| {
                    let key = window_key(window);
                    let count = FRAMES.with(|f| {
                        let mut frames = f.borrow_mut();
                        let frame = frames.entry(key).or_default();
                        if !frame
                            .views
                            .iter()
                            .any(|v| v.as_ptr() == Rc::as_ptr(&placed))
                        {
                            frame.views.push(Rc::downgrade(&placed));
                        }
                        frame.count
                    });
                    placed.seen.set(count);
                    let clip = free(window);
                    placed.place(bounds, clip);
                    // The native view takes the clicks over its part; GPUI
                    // content under it must not. What a page leaves of a
                    // scroll is the chat's ([`super::page_scroll`]).
                    let visible = bounds.intersect(&clip);
                    (visible.size.width > px(0.) && visible.size.height > px(0.)).then(|| {
                        window.insert_hitbox(visible, HitboxBehavior::BlockMouseExceptScroll)
                    })
                },
                |_, _, _, _| {},
            )
            .size_full(),
        )
        .into_any_element()
}

#[cfg(target_os = "macos")]
mod mac {
    use std::ffi::c_void;
    use std::ptr::NonNull;

    use conduit_components::views::overlays::Overlay;
    use gpui_kit::{Bounds, Pixels, Window};
    use objc2::MainThreadMarker;
    use objc2::rc::Retained;
    use objc2_app_kit::NSView;
    use objc2_foundation::{NSPoint, NSRect, NSSize};
    use raw_window_handle::{
        AppKitWindowHandle, HandleError, HasWindowHandle, RawWindowHandle, WindowHandle,
    };

    use crate::views::chat::page_holes::{Clip, holes};

    pub enum Content {
        Web(wry::WebView),
        /// A native view (the video player).
        View(Retained<NSView>),
    }

    pub struct Inner {
        pub content: Content,
        container: Retained<Clip>,
        parent: Retained<NSView>,
        /// The part of the window the container is at.
        visible: std::cell::Cell<Bounds<Pixels>>,
    }

    #[link(name = "AVKit", kind = "framework")]
    unsafe extern "C" {}
    #[link(name = "AVFoundation", kind = "framework")]
    unsafe extern "C" {}

    fn parts(window: &Window) -> Option<(MainThreadMarker, Retained<NSView>, Retained<Clip>)> {
        let mtm = MainThreadMarker::new()?;
        let RawWindowHandle::AppKit(handle) = HasWindowHandle::window_handle(window).ok()?.as_raw()
        else {
            return None;
        };
        // SAFETY: GPUI's content view, alive as long as its window.
        let parent: Retained<NSView> =
            unsafe { Retained::retain(handle.ns_view.as_ptr().cast::<NSView>())? };
        let container = Clip::new(mtm);
        container.setWantsLayer(true);
        container.setClipsToBounds(true);
        container.setHidden(true);
        parent.addSubview(&container);
        Some((mtm, parent, container))
    }

    /// The container, as the parent wry builds its web view in.
    struct Parent(NonNull<c_void>);

    impl HasWindowHandle for Parent {
        fn window_handle(&self) -> Result<WindowHandle<'_>, HandleError> {
            let raw = RawWindowHandle::AppKit(AppKitWindowHandle::new(self.0));
            // SAFETY: the container outlives the build that borrows it.
            Ok(unsafe { WindowHandle::borrow_raw(raw) })
        }
    }

    impl Inner {
        pub fn new(builder: wry::WebViewBuilder, window: &Window) -> Option<Self> {
            let (_, parent, container) = parts(window)?;
            let raw = Retained::as_ptr(&container) as *mut c_void;
            let webview = match builder.build_as_child(&Parent(NonNull::new(raw)?)) {
                Ok(w) => {
                    crate::shell::web_media::guard(&w);
                    w
                }
                Err(e) => {
                    log::warn!("inline web view: {e}");
                    container.removeFromSuperview();
                    return None;
                }
            };
            Some(Self {
                content: Content::Web(webview),
                container,
                parent,
                visible: Default::default(),
            })
        }

        pub fn player(path: &std::path::Path, window: &Window) -> Option<Self> {
            use objc2::msg_send;
            use objc2::runtime::{AnyClass, AnyObject};
            use objc2_foundation::{NSString, NSURL};
            let (_, parent, container) = parts(window)?;
            let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
            let player_class = AnyClass::get(c"AVPlayer")?;
            let view_class = AnyClass::get(c"AVPlayerView")?;
            // SAFETY: AVKit's documented API, on the main thread.
            let view: Retained<NSView> = unsafe {
                let player: Retained<AnyObject> = msg_send![player_class, playerWithURL: &*url];
                let alloc: objc2::rc::Allocated<AnyObject> = msg_send![view_class, alloc];
                let view: Retained<AnyObject> = msg_send![
                    alloc,
                    initWithFrame: NSRect::new(NSPoint::new(0., 0.), NSSize::new(0., 0.))
                ];
                let _: () = msg_send![&*view, setPlayer: &*player];
                // AVPlayerViewControlsStyleInline.
                let _: () = msg_send![&*view, setControlsStyle: 1isize];
                let _: () = msg_send![&*view, setShowsFullScreenToggleButton: true];
                let _: () = msg_send![&*player, play];
                Retained::cast_unchecked::<NSView>(view)
            };
            container.addSubview(&view);
            Some(Self {
                content: Content::View(view),
                container,
                parent,
                visible: Default::default(),
            })
        }

        pub fn enter_full_screen(&self) {
            use objc2::msg_send;
            use objc2::runtime::Sel;
            if let Content::View(view) = &self.content {
                let selector = Sel::register(c"enterFullScreen:");
                // SAFETY: only when AVPlayerView answers it.
                unsafe {
                    let responds: bool = msg_send![&**view, respondsToSelector: selector];
                    if responds {
                        let _: () = msg_send![&**view, enterFullScreen: std::ptr::null::<objc2::runtime::AnyObject>()];
                    }
                }
            }
        }

        pub fn pause(&self) {
            use objc2::msg_send;
            use objc2::runtime::AnyObject;
            if let Content::View(view) = &self.content {
                // SAFETY: AVPlayerView's player, if it has one.
                unsafe {
                    let player: Option<Retained<AnyObject>> = msg_send![&**view, player];
                    if let Some(player) = player {
                        let _: () = msg_send![&*player, pause];
                    }
                }
            }
        }

        pub fn set_hidden(&self, hidden: bool) {
            self.container.setHidden(hidden);
        }

        pub fn round(&self, radius: Pixels) {
            use objc2::msg_send;
            use objc2::runtime::AnyObject;
            use wry::WebViewExtMacOS as _;
            let web;
            let view: &NSView = match &self.content {
                Content::Web(webview) => {
                    web = webview.webview();
                    &web
                }
                Content::View(view) => view,
            };
            view.setWantsLayer(true);
            // SAFETY: Core Animation calls on the view's own layer, on the main
            // thread.
            unsafe {
                let layer: *mut AnyObject = msg_send![view, layer];
                if !layer.is_null() {
                    let _: () = msg_send![layer, setCornerRadius: f64::from(f32::from(radius))];
                    let _: () = msg_send![layer, setMasksToBounds: true];
                }
            }
        }

        pub fn leave_out(&self, over: &[Overlay]) {
            let popover = over.iter().any(|overlay| overlay.popover);
            self.container
                .leave_out(holes(self.visible.get(), over), popover);
        }

        pub fn place(&self, document: Bounds<Pixels>, visible: Bounds<Pixels>) {
            self.visible.set(visible);
            let f = |p: Pixels| f64::from(f32::from(p));
            let parent_height = self.parent.frame().size.height;
            let y = if self.parent.isFlipped() {
                f(visible.origin.y)
            } else {
                parent_height - f(visible.origin.y) - f(visible.size.height)
            };
            self.container.setFrame(NSRect::new(
                NSPoint::new(f(visible.origin.x), y),
                NSSize::new(f(visible.size.width), f(visible.size.height)),
            ));
            let (x, y) = (
                f(document.origin.x - visible.origin.x),
                f(document.origin.y - visible.origin.y),
            );
            let (w, h) = (f(document.size.width), f(document.size.height));
            match &self.content {
                Content::Web(webview) => {
                    let rect = wry::Rect {
                        position: wry::dpi::LogicalPosition::new(x, y).into(),
                        size: wry::dpi::LogicalSize::new(w, h).into(),
                    };
                    let _ = webview.set_bounds(rect);
                }
                Content::View(view) => {
                    // The container is not flipped: y runs up from its bottom.
                    let container_height = f(visible.size.height);
                    view.setFrame(NSRect::new(
                        NSPoint::new(x, container_height - y - h),
                        NSSize::new(w, h),
                    ));
                }
            }
        }
    }

    impl Drop for Inner {
        fn drop(&mut self) {
            self.pause();
            self.container.removeFromSuperview();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use conduit_components::views::overlays::{Overlay, card_marker, overlays};
    use gpui_kit::{Context, Render, SharedString, TestAppContext, point, size};

    use crate::views::sheet::{self, SheetBody};

    type Seen = Rc<RefCell<Vec<Bounds<Pixels>>>>;

    struct Page(Seen);

    impl Render for Page {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            let view = || {
                let seen = self.0.clone();
                canvas(
                    move |_, window, _| seen.borrow_mut().push(free(window)),
                    |_, _, _, _| {},
                )
                .size_full()
            };
            div()
                .w(px(300.))
                .h(px(400.))
                .relative()
                .overflow_hidden()
                .child(clear_of(48., Rc::new(Cell::new(90.)), view()))
                .child(div().absolute().size_full().child(view()))
        }
    }

    #[gpui_kit::test]
    fn a_view_ends_at_what_floats_over_its_place_and_only_there(cx: &mut TestAppContext) {
        cx.update(gpui_kit::init);
        let seen = Seen::default();
        let (_, cx) = cx.add_window_view(|_, _| Page(seen.clone()));
        cx.run_until_parked();
        let at =
            |y: f32, height: f32| Bounds::new(point(px(0.), px(y)), size(px(300.), px(height)));
        let seen = seen.borrow();
        assert_eq!(seen[seen.len() - 2..], [at(48., 262.), at(0., 400.)]);
    }

    const FOOTER: f32 = 40.;

    /// A sheet's body too tall for it, all of it a view's place.
    struct Tall(Seen);

    impl Render for Tall {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            let seen = self.0.clone();
            div().w_full().h(px(4_000.)).child(
                canvas(
                    move |bounds, window, _| {
                        seen.borrow_mut().push(bounds.intersect(&free(window)))
                    },
                    |_, _, _, _| {},
                )
                .size_full(),
            )
        }
    }

    impl SheetBody for Tall {
        fn cancel(&mut self, _: &mut Window, _: &mut Context<Self>) {}

        fn label(&self, _: &App) -> SharedString {
            "Synthetic".into()
        }

        fn footer(&mut self, _: &mut Window, _: &mut Context<Self>) -> Option<AnyElement> {
            Some(div().h(px(FOOTER)).into_any_element())
        }
    }

    /// In a sheet too low for its body, which scrolls, a view ends above the
    /// buttons: they are seen and take their clicks.
    #[gpui_kit::test]
    fn a_view_ends_above_the_buttons_of_a_low_sheet(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let vcx = cx.add_empty_window();
        let seen = Seen::default();
        let of = seen.clone();
        vcx.update(|window, cx| sheet::open(window, 400., cx, move |_, _| Tall(of)))
            .expect("the sheet opens");
        vcx.run_until_parked();
        let low = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let height = vcx
            .cx
            .update(|cx| low.update(cx, |_, window, _| window.viewport_size().height))
            .unwrap();
        let shows = *seen.borrow().last().expect("nothing was drawn");
        assert!(height < px(4_000.), "as tall as its body: {height:?}");
        assert!(shows.size.height > px(0.));
        assert!(
            shows.bottom() <= height - px(FOOTER),
            "{shows:?} in {height:?}"
        );
    }

    type Draw = Box<dyn Fn(&mut App) -> AnyElement>;
    /// A place kept free: its height, where that is fixed, and its radius.
    type Kept = (Option<Pixels>, Pixels);

    struct Floating(Rc<RefCell<Vec<Overlay>>>, Draw);

    impl Render for Floating {
        fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let seen = self.0.clone();
            div()
                .size_full()
                .relative()
                .child(frame_start())
                .child(canvas(
                    |_, _, _| {},
                    move |_, _, window, cx| *seen.borrow_mut() = overlays(window, cx),
                ))
                .child((self.1)(cx))
        }
    }

    /// A popover is laid out after the page it lies over, and is known all
    /// the same before the frame is painted; the last frame's is forgotten.
    #[gpui_kit::test]
    fn what_floats_over_a_window_is_known_as_it_is_painted(cx: &mut TestAppContext) {
        cx.update(gpui_kit::init);
        let seen = Rc::default();
        let draw: Draw = Box::new(|_| {
            gpui_kit::deferred(
                div()
                    .absolute()
                    .top(px(20.))
                    .left(px(30.))
                    .w(px(80.))
                    .h(px(40.))
                    .border_1()
                    .child(card_marker(px(12.))),
            )
            .into_any_element()
        });
        let (view, cx) = cx.add_window_view(|_, _| Floating(Rc::clone(&seen), draw));
        for _ in 0..2 {
            view.update(cx, |_, cx| cx.notify());
            cx.run_until_parked();
        }
        let card = Overlay {
            bounds: Bounds::new(point(px(30.), px(20.)), size(px(80.), px(40.))),
            radius: px(12.),
            popover: false,
        };
        assert_eq!(*seen.borrow(), [card]);
    }

    /// What the window itself draws over a chat keeps its place over a page,
    /// with its own corners.
    #[gpui_kit::test]
    fn banners_tooltips_and_a_dragged_chat_keep_their_place(cx: &mut TestAppContext) {
        use crate::views::{sidebar::DraggedChat, status};
        use conduit_components::{ActiveConduitTheme as _, views::focus::Tip};
        cx.update(|cx| {
            gpui_kit::init(cx);
            crate::views::test_globals(cx);
        });
        let row = cx.update(|cx| {
            let t = cx.conduit();
            (px(t.metrics.row_height), t.row_radius())
        });
        let cases: [(Draw, Vec<Kept>); 4] = [
            (
                Box::new(|cx| status::reconnect_banner("Waiting".into(), cx).into_any_element()),
                vec![(Some(px(28.)), px(14.))],
            ),
            (
                Box::new(|cx| status::offline_banner("Offline".into(), cx).into_any_element()),
                vec![(None, px(14.))],
            ),
            (
                Box::new(|cx| {
                    let (label, shortcut) = ("New Chat".into(), None);
                    cx.new(|_| Tip { label, shortcut }).into_any_element()
                }),
                vec![(None, px(5.))],
            ),
            (
                Box::new(|cx| {
                    cx.new(|_| DraggedChat {
                        chat_id: "a".into(),
                        title: "Garden".into(),
                        folder_id: None,
                        chat_ids: vec!["a".into(), "b".into()],
                        grab: point(px(0.), px(0.)),
                    })
                    .into_any_element()
                }),
                // The row, and how many chats move.
                vec![(Some(row.0), row.1), (Some(px(20.)), px(10.))],
            ),
        ];
        for (at, (draw, expected)) in cases.into_iter().enumerate() {
            let seen: Rc<RefCell<Vec<Overlay>>> = Rc::default();
            let (_, cx) = cx.add_window_view(|_, _| Floating(Rc::clone(&seen), draw));
            cx.run_until_parked();
            let seen = seen.borrow();
            assert_eq!(seen.len(), expected.len(), "case {at}: {seen:?}");
            for (overlay, (height, radius)) in seen.iter().zip(expected) {
                assert_eq!(overlay.radius, radius, "case {at}");
                assert!(overlay.bounds.size.width > px(9.), "case {at}");
                if let Some(height) = height {
                    assert_eq!(overlay.bounds.size.height, height, "case {at}");
                }
            }
        }
    }
}

//! Scrolling over a page in an answer. WebKit keeps every scroll over a web
//! view to itself, so the chat would stand still under the pointer as soon as a
//! page came there.
//!
//! The page is asked first: one with a long table, or a map that zooms, has a
//! use for it. What it leaves goes to the chat. A gesture stays with whoever
//! had its beginning, so a page that comes under the pointer while the chat
//! scrolls doesn't take over, and neither does the chat once a table is at its
//! end.
//!
//! WebKit says what a page left over by a method of its UI delegate that is not
//! public (`_webView:didNotHandleWheelEvent:`). Where it doesn't, a page keeps
//! its scrolls, as before.

/// How long a wheel, which has no beginning or end, may rest in one gesture.
const REST: f64 = 0.3;

/// Where an event is in its gesture.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Step {
    /// Fingers were put on a trackpad.
    Begins,
    /// They move, or what they started goes on by itself.
    GoesOn,
    /// A wheel's, which has no such thing.
    Alone,
}

/// Who has a gesture.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Owner {
    Chat,
    /// The page of this web view.
    Page(usize),
}

#[derive(Clone, Copy, Debug)]
struct Gesture {
    owner: Owner,
    /// When the page was first given one that moves.
    first: Option<f64>,
    last: f64,
}

/// The scroll gesture that goes on now.
#[derive(Debug, Default)]
pub struct Scrolls(Option<Gesture>);

impl Scrolls {
    fn going(&mut self, step: Step, at: f64) -> Option<&mut Gesture> {
        self.0.as_mut().filter(|gesture| match step {
            Step::Begins => false,
            Step::GoesOn => true,
            Step::Alone => at - gesture.last < REST,
        })
    }

    /// A scroll over `page` at time `at`; `moves` unless it is only a touch.
    /// Whether the page is given it, rather than the chat.
    pub fn over_page(&mut self, page: usize, step: Step, moves: bool, at: f64) -> bool {
        if let Some(gesture) = self.going(step, at) {
            gesture.last = at;
            if gesture.owner == Owner::Chat {
                return false;
            }
            // The next page is asked first too.
            if std::mem::replace(&mut gesture.owner, Owner::Page(page)) != Owner::Page(page) {
                gesture.first = None;
            }
            if moves {
                gesture.first.get_or_insert(at);
            }
            return true;
        }
        self.0 = Some(Gesture {
            owner: Owner::Page(page),
            first: moves.then_some(at),
            last: at,
        });
        true
    }

    /// The window had a scroll that no page took.
    pub fn over_chat(&mut self, at: f64) {
        self.0 = Some(Gesture {
            owner: Owner::Chat,
            first: None,
            last: at,
        });
    }

    /// `page` had no use for the scroll it was given at `at`. Whether the chat
    /// gets it: only if the page didn't use the gesture's beginning.
    pub fn left_over(&mut self, page: usize, at: f64) -> bool {
        let Some(gesture) = &mut self.0 else {
            return false;
        };
        match gesture.owner {
            // The page was given more before it had answered the first.
            Owner::Chat => true,
            Owner::Page(owner) => {
                let begins = owner == page && gesture.first == Some(at);
                if begins {
                    gesture.owner = Owner::Chat;
                }
                begins
            }
        }
    }
}

#[cfg(target_os = "macos")]
pub use macos::{chat_saw, install, left_over};

#[cfg(target_os = "macos")]
mod macos {
    use std::cell::{Cell, RefCell};

    use objc2::rc::Retained;
    use objc2::runtime::{AnyClass, AnyObject, Imp, Sel};
    use objc2::{ClassType as _, msg_send, sel};
    use objc2_app_kit::{NSEvent, NSEventPhase, NSView};
    use objc2_foundation::NSProcessInfo;
    use objc2_web_kit::WKWebView;

    use super::super::page_holes::Clip;
    use super::{Scrolls, Step};

    thread_local! {
        static SCROLLS: RefCell<Scrolls> = RefCell::new(Scrolls::default());
        static INSTALLED: Cell<bool> = const { Cell::new(false) };
    }

    /// The class of every web view the app builds.
    const WEB_VIEW: &std::ffi::CStr = c"WryWebView";

    fn step(event: &NSEvent) -> Step {
        let (phase, after) = (event.phase(), event.momentumPhase());
        if phase.intersects(NSEventPhase::Began | NSEventPhase::MayBegin) {
            Step::Begins
        } else if phase.is_empty() && after.is_empty() {
            Step::Alone
        } else {
            Step::GoesOn
        }
    }

    /// Gives the chat under `view` the scroll: up through the container the
    /// view is in, to the window's own.
    fn give_chat(view: &NSView, event: &NSEvent) {
        // SAFETY: AppKit on the main thread.
        if let Some(container) = unsafe { view.superview() } {
            container.scrollWheel(event);
        }
    }

    /// Whether `view` is in a chat, which is then under it.
    fn in_chat(view: &NSView) -> bool {
        // SAFETY: AppKit on the main thread.
        unsafe { view.superview() }.is_some_and(|v| v.downcast::<Clip>().is_ok())
    }

    /// `-[WryWebView scrollWheel:]`.
    unsafe extern "C-unwind" fn scroll_wheel(this: *mut AnyObject, _: Sel, event: *mut NSEvent) {
        // SAFETY: AppKit calls it with a live view and event, on the main
        // thread.
        let (view, event) = unsafe { (&*this.cast::<NSView>(), &*event) };
        let moves = event.scrollingDeltaX() != 0. || event.scrollingDeltaY() != 0.;
        let pages = !in_chat(view)
            || SCROLLS.with(|s| {
                let mut scrolls = s.borrow_mut();
                scrolls.over_page(this as usize, step(event), moves, event.timestamp())
            });
        if pages {
            // SAFETY: what the class would do without this method.
            let _: () = unsafe { msg_send![super(&*this, WKWebView::class()), scrollWheel: event] };
        } else {
            give_chat(view, event);
        }
    }

    /// Has the app's web views ask here, once.
    pub fn install() {
        if INSTALLED.replace(true) {
            return;
        }
        let Some(class) = AnyClass::get(WEB_VIEW) else {
            log::warn!("web views keep their scrolls: another class");
            return;
        };
        // SAFETY: `scroll_wheel` has the selector's signature, the class is
        // wry's and has no such method of its own, and this is the main thread.
        let added = unsafe {
            let imp: Imp = std::mem::transmute(
                scroll_wheel as unsafe extern "C-unwind" fn(*mut AnyObject, Sel, *mut NSEvent),
            );
            let class = std::ptr::from_ref(class).cast_mut();
            objc2::ffi::class_addMethod(class, sel!(scrollWheel:), imp, c"v@:@".as_ptr())
        };
        if !added.as_bool() {
            log::warn!("web views keep their scrolls: they have a method of their own");
        }
    }

    /// The page of `webview` had no use for `event`.
    pub fn left_over(webview: &WKWebView, event: &NSEvent) {
        // A page in a window of its own has this delegate too.
        if !in_chat(webview) {
            return;
        }
        let page = std::ptr::from_ref(webview) as usize;
        let chat = SCROLLS.with(|s| s.borrow_mut().left_over(page, event.timestamp()));
        if chat {
            let view: Retained<NSView> = Retained::into_super(objc2::Message::retain(webview));
            give_chat(&view, event);
        }
    }

    /// The window had a scroll.
    pub fn chat_saw() {
        let now = NSProcessInfo::processInfo().systemUptime();
        SCROLLS.with(|s| s.borrow_mut().over_chat(now));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TABLE: usize = 1;

    #[test]
    fn what_a_page_leaves_goes_to_the_chat() {
        let mut scrolls = Scrolls::default();
        assert!(scrolls.over_page(TABLE, Step::Begins, false, 1.0));
        assert!(scrolls.over_page(TABLE, Step::GoesOn, true, 1.1));
        // Given before the first was answered.
        assert!(scrolls.over_page(TABLE, Step::GoesOn, true, 1.2));
        assert!(scrolls.left_over(TABLE, 1.1));
        assert!(scrolls.left_over(TABLE, 1.2));
        // The page is not asked again in this gesture.
        assert!(!scrolls.over_page(TABLE, Step::GoesOn, true, 1.3));
        // But in the next.
        assert!(scrolls.over_page(TABLE, Step::Begins, true, 9.0));
    }

    #[test]
    fn a_table_at_its_end_keeps_the_gesture() {
        let mut scrolls = Scrolls::default();
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 1.0));
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 1.1));
        // Only the second was left over: the first was used.
        assert!(!scrolls.left_over(TABLE, 1.1));
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 1.2));
        // The wheel rests, and is turned again.
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 2.0));
        assert!(scrolls.left_over(TABLE, 2.0));
        assert!(!scrolls.over_page(TABLE, Step::Alone, true, 2.1));
    }

    #[test]
    fn the_next_page_is_asked_first_too() {
        let mut scrolls = Scrolls::default();
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 1.0));
        assert!(scrolls.over_page(2, Step::Alone, true, 1.1));
        // The one left behind has no more say.
        assert!(!scrolls.left_over(TABLE, 1.0));
        assert!(scrolls.left_over(2, 1.1));
        assert!(!scrolls.over_page(2, Step::Alone, true, 1.2));
    }

    #[test]
    fn a_page_that_comes_under_the_pointer_takes_nothing() {
        let mut scrolls = Scrolls::default();
        scrolls.over_chat(1.0);
        assert!(!scrolls.over_page(TABLE, Step::GoesOn, true, 1.1));
        assert!(!scrolls.over_page(TABLE, Step::Alone, true, 1.2));
        // What fingers started goes on for longer than a wheel rests.
        assert!(!scrolls.over_page(TABLE, Step::GoesOn, true, 3.0));
        assert!(scrolls.over_page(TABLE, Step::Alone, true, 4.0));
    }
}

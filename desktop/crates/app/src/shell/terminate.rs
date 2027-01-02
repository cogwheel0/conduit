//! Quit from the Dock, and logging out of, restarting or shutting down the Mac: each
//! sends the app a quit event, and AppKit asks its delegate whether it may go
//! (`applicationShouldTerminate:`). GPUI's delegate doesn't answer that, so it is put on
//! its class here.
//!
//! The app's own Quit comes by another way, asked about before: GPUI ends the app from a
//! block on the main queue. "Later" must never be the answer there. AppKit would wait
//! inside that block, and nothing else on the queue would run, the question neither.

use std::cell::{Cell, RefCell};
use std::ffi::CStr;
use std::rc::Rc;

use gpui_kit::{App, AsyncApp, Task};
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Imp, Sel};
use objc2::{MainThreadMarker, msg_send, sel};
use objc2_app_kit::{NSApplication, NSApplicationTerminateReply};
use objc2_foundation::NSAppleEventManager;

/// Asks whether the app may quit. None where there is nothing to ask.
type Asks = fn(&mut App) -> Option<Task<bool>>;

thread_local! {
    static ASKED: RefCell<Option<Rc<dyn Fn() -> NSApplicationTerminateReply>>> =
        const { RefCell::new(None) };
}

/// `NSApplicationTerminateReply (id, SEL, NSApplication *)`.
const TYPES: &CStr = c"Q@:@";

unsafe extern "C-unwind" fn should_terminate(
    _this: *mut AnyObject,
    _cmd: Sel,
    _app: *mut AnyObject,
) -> NSApplicationTerminateReply {
    // Let go of before it runs, as AppKit can come back here.
    let asked = ASKED.with(|asked| asked.borrow().clone());
    asked.map_or(NSApplicationTerminateReply::TerminateNow, |asked| asked())
}

/// Puts the answer on `class`. False where it has one of its own.
fn answers_on(class: &AnyClass) -> bool {
    // SAFETY: `should_terminate` has the selector's signature (TYPES), and the class is
    // registered.
    unsafe {
        let imp: Imp = std::mem::transmute(
            should_terminate
                as unsafe extern "C-unwind" fn(
                    *mut AnyObject,
                    Sel,
                    *mut AnyObject,
                ) -> NSApplicationTerminateReply,
        );
        let class = class as *const AnyClass as *mut AnyClass;
        objc2::ffi::class_addMethod(
            class,
            sel!(applicationShouldTerminate:),
            imp,
            TYPES.as_ptr(),
        )
        .as_bool()
    }
}

/// Whether what runs now came of a quit event.
fn by_quit_event() -> bool {
    let Some(event) = NSAppleEventManager::sharedAppleEventManager().currentAppleEvent() else {
        return false;
    };
    // SAFETY: both give a four-character code.
    let (class, id): (u32, u32) =
        unsafe { (msg_send![&*event, eventClass], msg_send![&*event, eventID]) };
    (class, id) == (u32::from_be_bytes(*b"aevt"), u32::from_be_bytes(*b"quit"))
}

/// What AppKit is told from now on: to go at once, or to wait for what `asks` answers,
/// which `reply` tells.
fn listen(
    cx: AsyncApp,
    asks: Asks,
    by_event: impl Fn() -> bool + 'static,
    reply: impl Fn(bool) + 'static,
) {
    let waits = Rc::new(Cell::new(false));
    let reply = Rc::new(reply);
    let asked = move || {
        if !by_event() {
            return NSApplicationTerminateReply::TerminateNow;
        }
        // The question that stands is one already.
        if waits.get() {
            return NSApplicationTerminateReply::TerminateCancel;
        }
        let Some(may) = cx.update(asks) else {
            return NSApplicationTerminateReply::TerminateNow;
        };
        waits.set(true);
        let (waits, reply) = (waits.clone(), reply.clone());
        cx.spawn(async move |_| {
            let may = may.await;
            waits.set(false);
            reply(may);
        })
        .detach();
        NSApplicationTerminateReply::TerminateLater
    };
    ASKED.with(|hook| *hook.borrow_mut() = Some(Rc::new(asked)));
}

/// Has the Mac wait for what `asks` answers before the app ends.
pub fn install(asks: Asks, cx: &App) {
    let Some(mtm) = MainThreadMarker::new() else {
        return;
    };
    // SAFETY: the delegate is an object, or nil.
    let delegate: Option<Retained<AnyObject>> =
        unsafe { msg_send![&*NSApplication::sharedApplication(mtm), delegate] };
    if !delegate.is_some_and(|delegate| answers_on(delegate.class())) {
        log::warn!("quit: the Dock's Quit and a shutdown can't be asked about");
        return;
    }
    listen(cx.to_async(), asks, by_quit_event, |may| {
        if let Some(mtm) = MainThreadMarker::new() {
            NSApplication::sharedApplication(mtm).replyToApplicationShouldTerminate(may);
        }
    });
}

/// The call AppKit makes on a quit event, with `asks` to answer it, and what was replied.
#[cfg(test)]
pub(crate) fn called(
    asks: Asks,
    cx: &App,
) -> (
    impl Fn() -> NSApplicationTerminateReply + use<>,
    Rc<RefCell<Vec<bool>>>,
) {
    let replies = Rc::new(RefCell::new(vec![]));
    let told = replies.clone();
    listen(
        cx.to_async(),
        asks,
        || true,
        move |may| told.borrow_mut().push(may),
    );
    let call = || {
        let nil = std::ptr::null_mut();
        // SAFETY: it looks at none of them.
        unsafe { should_terminate(nil, sel!(applicationShouldTerminate:), nil) }
    };
    (call, replies)
}

#[cfg(test)]
mod tests {
    use futures::channel::oneshot;
    use gpui_kit::{Global, TestAppContext};
    use objc2::ClassType as _;
    use objc2::runtime::{ClassBuilder, NSObject};

    use super::*;

    /// What is asked next, if anything.
    #[derive(Default)]
    struct Question(Option<oneshot::Receiver<bool>>);

    impl Global for Question {}

    fn asks(cx: &mut App) -> Option<Task<bool>> {
        let answer = cx.default_global::<Question>().0.take()?;
        Some(cx.spawn(async move |_| answer.await.unwrap_or(false)))
    }

    /// The call AppKit makes, on a delegate like GPUI's: it goes at once where nothing is
    /// to be asked, and with the app's own Quit, and waits for the answer else.
    #[gpui_kit::test]
    fn a_quit_event_waits_for_the_question_and_nothing_else_does(cx: &mut TestAppContext) {
        let class = ClassBuilder::new(c"ConduitQuitTestDelegate", NSObject::class())
            .expect("a new class")
            .register();
        assert!(answers_on(class));
        assert!(!answers_on(class), "it has an answer by now");
        // SAFETY: a plain NSObject subclass.
        let delegate: Retained<AnyObject> = unsafe { msg_send![class, new] };
        let should = || -> NSApplicationTerminateReply {
            let app: *mut AnyObject = std::ptr::null_mut();
            // SAFETY: the method's own signature.
            unsafe { msg_send![&*delegate, applicationShouldTerminate: app] }
        };
        let (now, cancel, later) = (
            NSApplicationTerminateReply::TerminateNow,
            NSApplicationTerminateReply::TerminateCancel,
            NSApplicationTerminateReply::TerminateLater,
        );
        assert_eq!(should(), now, "nobody listens yet");

        let event = Rc::new(Cell::new(true));
        let replies = Rc::new(RefCell::new(vec![]));
        let (by_event, told) = (event.clone(), replies.clone());
        listen(
            cx.to_async(),
            asks,
            move || by_event.get(),
            move |may| told.borrow_mut().push(may),
        );
        assert_eq!(should(), now, "nothing to ask");

        for may in [false, true] {
            let (answer, asked) = oneshot::channel();
            cx.update(|cx| cx.default_global::<Question>().0 = Some(asked));
            event.set(false);
            assert_eq!(should(), now, "the app's own Quit");
            event.set(true);
            assert_eq!(should(), later);
            assert_eq!(should(), cancel, "a second one while the question stands");
            cx.run_until_parked();
            assert!(replies.take().is_empty(), "it waits for the answer");
            answer.send(may).expect("it is waited for");
            cx.run_until_parked();
            assert_eq!(replies.take(), [may]);
        }
        ASKED.with(|hook| hook.borrow_mut().take());
    }
}

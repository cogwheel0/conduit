//! The held key of Hold to Talk ([`crate::hold`]), as the Mac tells of it.
//!
//! macOS keeps the key-up of a key pressed with Command from an app's windows.
//! A local event monitor comes before that, and letting go of Command itself is
//! a change of the modifier keys. Should both stay out, [`is_down`] asks the
//! system.

use std::cell::{Cell, RefCell};
use std::ptr::NonNull;

use block2::RcBlock;
use futures::StreamExt as _;
use futures::channel::mpsc::{UnboundedSender, unbounded};
use gpui_kit::{App, AsyncApp};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{class, msg_send};
use objc2_app_kit::{NSEvent, NSEventMask, NSEventModifierFlags, NSEventType};
use objc2_foundation::NSString;

use crate::hold::keys::{KeyEvent, Keys, Pressed};
use crate::hold::{self, By};

const ESCAPE: u16 = 53;
pub const SPACE: u16 = 49;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    /// `CGEventSourceKeyState`: whether a key is down, by its code.
    fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
}

/// `kCGEventSourceStateCombinedSessionState`.
const SESSION: i32 = 0;

enum Said {
    /// This key, which holds, or one it was pressed with, is up.
    Up(u16),
    Escape,
    /// The Mac goes to sleep.
    Sleep,
}

thread_local! {
    static KEYS: RefCell<Keys> = RefCell::default();
    static TAKES_ESCAPE: Cell<bool> = const { Cell::new(false) };
    static SAYS: RefCell<Option<UnboundedSender<Said>>> = const { RefCell::new(None) };
    static MONITOR: RefCell<Option<Retained<AnyObject>>> = const { RefCell::new(None) };
}

/// Watches the app's keys, and the Mac's sleep, once.
pub fn install(cx: &mut App) {
    if MONITOR.with(|m| m.borrow().is_some()) {
        return;
    }
    let (tx, mut rx) = unbounded();
    SAYS.with(|s| *s.borrow_mut() = Some(tx));
    cx.spawn(async move |cx: &mut AsyncApp| {
        while let Some(said) = rx.next().await {
            cx.update(|cx| match said {
                Said::Up(key) => {
                    if key == SPACE {
                        hold::space_up(cx);
                    }
                    hold::key_up(key, cx);
                }
                Said::Escape => hold::release(false, cx),
                Said::Sleep => hold::take_away(cx),
            });
        }
    })
    .detach();
    let block = RcBlock::new(|event: NonNull<NSEvent>| -> *mut NSEvent {
        // SAFETY: AppKit hands the monitor a live event on the main thread.
        if passes(unsafe { event.as_ref() }) {
            event.as_ptr()
        } else {
            std::ptr::null_mut()
        }
    });
    // SAFETY: the block returns the event it was given, or nil to drop it.
    let monitor = unsafe {
        NSEvent::addLocalMonitorForEventsMatchingMask_handler(
            NSEventMask::KeyDown | NSEventMask::KeyUp | NSEventMask::FlagsChanged,
            &block,
        )
    };
    MONITOR.with(|m| *m.borrow_mut() = monitor);
    on_sleep(|| say(Said::Sleep));
}

/// Calls `sleeps` on the main thread as the Mac goes to sleep.
fn on_sleep(sleeps: impl Fn() + 'static) {
    let block = RcBlock::new(move |_: *mut AnyObject| sleeps());
    let name = NSString::from_str("NSWorkspaceWillSleepNotification");
    // SAFETY: Foundation calls on the main thread; the observer is kept for the life
    // of the process (the token is retained, never removed).
    unsafe {
        let workspace: *mut AnyObject = msg_send![class!(NSWorkspace), sharedWorkspace];
        let center: *mut AnyObject = msg_send![workspace, notificationCenter];
        let queue: *mut AnyObject = msg_send![class!(NSOperationQueue), mainQueue];
        let token: *mut AnyObject = msg_send![
            center,
            addObserverForName: &*name,
            object: std::ptr::null_mut::<AnyObject>(),
            queue: queue,
            usingBlock: &*block
        ];
        let _: *mut AnyObject = msg_send![token, retain];
    }
}

/// The key whose own event the app handles now.
pub fn pressed() -> Option<Pressed> {
    // SAFETY: on the main thread, where actions run; the event is only read.
    let event = unsafe {
        let app: *mut AnyObject = msg_send![class!(NSApplication), sharedApplication];
        let event: *mut NSEvent = msg_send![app, currentEvent];
        event.as_ref()
    };
    let event = told(event?)?;
    KEYS.with(|k| k.borrow().handled(event))
}

/// Key `code` begins a hold.
pub fn begins(code: u16) {
    KEYS.with(|k| k.borrow_mut().begins(code));
}

/// Whether Esc throws away what is held.
pub fn takes_escape(on: bool) {
    TAKES_ESCAPE.set(on);
}

/// Whether the system says that `by` is down.
pub fn is_down(by: By) -> bool {
    match by {
        // SAFETY: a plain question by value.
        By::Key(key) => unsafe { CGEventSourceKeyState(SESSION, key) },
        // SAFETY: as above.
        By::Space => unsafe { CGEventSourceKeyState(SESSION, SPACE) },
        By::Button(_) => {
            // SAFETY: a class method without arguments; bit 0 is the left button.
            let buttons: usize = unsafe { msg_send![class!(NSEvent), pressedMouseButtons] };
            buttons & 1 == 1
        }
    }
}

fn say(said: Said) {
    SAYS.with(|s| {
        if let Some(tx) = s.borrow().as_ref() {
            let _ = tx.unbounded_send(said);
        }
    });
}

/// The modifier keys `event` has.
fn held_with(event: &NSEvent) -> usize {
    let keys = NSEventModifierFlags::Command
        | NSEventModifierFlags::Shift
        | NSEventModifierFlags::Option
        | NSEventModifierFlags::Control;
    (event.modifierFlags() & keys).0
}

fn told(event: &NSEvent) -> Option<KeyEvent> {
    match event.r#type() {
        NSEventType::KeyDown => Some(KeyEvent::Down {
            key: event.keyCode(),
            with: held_with(event),
            at: event.timestamp(),
            repeat: event.isARepeat(),
        }),
        NSEventType::KeyUp => Some(KeyEvent::Up {
            key: event.keyCode(),
        }),
        NSEventType::FlagsChanged => Some(KeyEvent::Modifiers(held_with(event))),
        _ => None,
    }
}

/// Notes a key on its way to the app. False: it goes no further.
fn passes(event: &NSEvent) -> bool {
    let Some(event) = told(event) else {
        return true;
    };
    if TAKES_ESCAPE.get() && matches!(event, KeyEvent::Down { key: ESCAPE, .. }) {
        say(Said::Escape);
        return false;
    }
    let heard = KEYS.with(|k| k.borrow_mut().hear(event));
    if let Some(key) = heard.up {
        say(Said::Up(key));
    }
    heard.goes_on
}

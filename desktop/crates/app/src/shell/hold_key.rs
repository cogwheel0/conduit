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

use crate::hold::{self, By};

const ESCAPE: u16 = 53;
const SPACE: u16 = 49;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    /// `CGEventSourceKeyState`: whether a key is down, by its code.
    fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
}

/// `kCGEventSourceStateCombinedSessionState`.
const SESSION: i32 = 0;

enum Said {
    /// This key, or one it was pressed with, is up.
    Up(u16),
    Escape,
}

thread_local! {
    /// The last key that went down, and what was held with it, until it is up.
    static DOWN: Cell<Option<(u16, usize)>> = const { Cell::new(None) };
    /// A key whose modifiers were let go first: what it still repeats isn't typed.
    static MUTED: Cell<Option<u16>> = const { Cell::new(None) };
    static TAKES_ESCAPE: Cell<bool> = const { Cell::new(false) };
    static SAYS: RefCell<Option<UnboundedSender<Said>>> = const { RefCell::new(None) };
    static MONITOR: RefCell<Option<Retained<AnyObject>>> = const { RefCell::new(None) };
}

/// Watches the app's keys, once.
pub fn install(cx: &mut App) {
    if MONITOR.with(|m| m.borrow().is_some()) {
        return;
    }
    let (tx, mut rx) = unbounded();
    SAYS.with(|s| *s.borrow_mut() = Some(tx));
    cx.spawn(async move |cx: &mut AsyncApp| {
        while let Some(said) = rx.next().await {
            cx.update(|cx| match said {
                Said::Up(key) => hold::release_key(key, cx),
                Said::Escape => hold::release(false, cx),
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
}

/// The key that is down, while the event for it is handled.
pub fn pressed() -> Option<u16> {
    DOWN.get().map(|(key, _)| key)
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

/// Notes a key on its way to the app. False: it goes no further.
fn passes(event: &NSEvent) -> bool {
    match event.r#type() {
        NSEventType::KeyDown => {
            let key = event.keyCode();
            if key == ESCAPE && TAKES_ESCAPE.get() {
                say(Said::Escape);
                return false;
            }
            if event.isARepeat() {
                return MUTED.get() != Some(key);
            }
            MUTED.set(None);
            DOWN.set(Some((key, held_with(event))));
        }
        NSEventType::KeyUp => {
            let key = event.keyCode();
            if MUTED.get() == Some(key) {
                MUTED.set(None);
            }
            if pressed() == Some(key) {
                DOWN.set(None);
                say(Said::Up(key));
            }
        }
        NSEventType::FlagsChanged => {
            if let Some((key, with)) = DOWN.get()
                && held_with(event) & with != with
            {
                DOWN.set(None);
                MUTED.set(Some(key));
                say(Said::Up(key));
            }
        }
        _ => {}
    }
    true
}

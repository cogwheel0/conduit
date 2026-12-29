//! Whether Stop Generating is a field's Esc.

use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::{App, Subscription};

/// Set while a press of the Esc key is being dispatched. Stop Generating,
/// which Esc is bound to app-wide, is a field's Esc only then: chosen from the
/// Chat menu (or from another key bound to it) it stops the reply.
pub struct EscKey {
    pressed: Rc<Cell<bool>>,
    _seen: Subscription,
}

impl EscKey {
    pub fn new(cx: &mut App) -> Self {
        let pressed = Rc::new(Cell::new(false));
        let seen = cx.intercept_keystrokes({
            let pressed = pressed.clone();
            move |ev, _, cx| {
                if ev.keystroke.key == "escape" {
                    pressed.set(true);
                    // Until this key's dispatch is over.
                    let pressed = pressed.clone();
                    cx.defer(move |_| pressed.set(false));
                }
            }
        });
        Self {
            pressed,
            _seen: seen,
        }
    }

    pub fn pressed(&self) -> bool {
        self.pressed.get()
    }
}

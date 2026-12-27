//! The keyboard goes back to the message box from what can't keep it.

use gpui_kit::{Context, FocusHandle, Subscription, Window};

/// Calls `back` when the keyboard is on `area` itself, which takes no keys: a
/// click on a button puts it there where macOS's Full Keyboard Access is off.
/// And when the control of `area` that had it is no longer drawn, with nothing
/// else having taken it.
pub(crate) fn keyboard_back<V: 'static>(
    area: &FocusHandle,
    back: fn(&mut V, &mut Window, &mut Context<V>),
    window: &mut Window,
    cx: &mut Context<V>,
) -> [Subscription; 2] {
    let lost_in = area.clone();
    [
        cx.on_focus(area, window, back),
        cx.on_focus_lost(window, move |this, window, cx| {
            if window.focus_lost_restore_target(cx).as_ref() == Some(&lost_in) {
                back(this, window, cx);
            }
        }),
    ]
}

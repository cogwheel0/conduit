//! Keys that find nothing to do in a window, as Esc on a page of Settings, do nothing without
//! a word: AppKit beeps for a key that nobody takes, and for one whose menu item is greyed.

use gpui_kit::{App, Keystroke};

use crate::actions as a;

pub fn register(cx: &mut App) {
    // Told of a key once everyone in the window had it.
    cx.observe_keystrokes(|event, _, cx| {
        if event.action.is_none() && is_quiet(&event.keystroke, cx) {
            cx.stop_propagation();
        }
    })
    .detach();
}

/// Esc, and the keys of the commands that are greyed away from the main window or from a
/// page with a page behind it. An input method has had its Esc before, and a field has ended
/// its marked text.
fn is_quiet(key: &Keystroke, cx: &App) -> bool {
    if key.key == "escape" && !key.modifiers.modified() {
        return true;
    }
    // One that types, as ⌥ and a letter on the Mac, is for the field that has the keyboard.
    if key.key_char.is_some() {
        return false;
    }
    let bound = cx.all_bindings_for_input(std::slice::from_ref(key));
    bound.iter().any(|binding| {
        let action = binding.action().as_any();
        action.is::<a::StopGenerating>()
            || action.is::<a::GoBack>()
            || action.is::<a::FocusComposer>()
            || action.is::<a::FocusModelPicker>()
            || action.is::<a::CopyLastResponse>()
            || action.is::<a::CopyLastCodeBlock>()
            || action.is::<a::Dictate>()
            || action.is::<a::ExpandEditor>()
            || action.is::<a::ToggleSidebar>()
    })
}

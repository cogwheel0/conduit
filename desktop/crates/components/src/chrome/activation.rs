//! Bringing one of the app's windows forward.
//!
//! GPUI on Windows wins the foreground for a window by injecting an Alt
//! press and release (`SendInput`), which reaches the window as a lone Alt:
//! the key that opens ☰. So the app brings its windows forward through
//! [`activate`], which marks the window as owed that Alt, and ☰ takes the
//! first lone Alt after it as the activation's ([`is_injected_alt`]). An Alt
//! that GPUI drops, since it came before the window was active, settles it too.

use std::time::{Duration, Instant};

use gpui_kit::{AnyWindowHandle, App, Global, Keystroke, Modifiers, Window};

/// How long after an activation its Alt may still arrive: the activation
/// runs from a task, and a window just opened may draw first.
pub const INJECTED_ALT_WITHIN: Duration = Duration::from_secs(3);

/// The windows brought forward whose injected Alt hasn't arrived yet, one
/// entry per activation: each injects an Alt of its own.
#[derive(Default)]
struct InjectedAlt(Vec<Owed>);

struct Owed {
    window: AnyWindowHandle,
    at: Instant,
    /// The window's `alts_dropped_in_switches` at the activation.
    dropped: usize,
}

impl Global for InjectedAlt {}

/// Brings `window` forward (`Window::activate_window`), for every window
/// the app brings forward itself.
pub fn activate(window: &Window, cx: &mut App) {
    let now = Instant::now();
    let owed = &mut cx.default_global::<InjectedAlt>().0;
    owed.retain(|o| now.duration_since(o.at) < INJECTED_ALT_WITHIN);
    owed.push(Owed {
        window: window.window_handle(),
        at: now,
        dropped: window.alts_dropped_in_switches(),
    });
    window.activate_window();
}

/// `keystroke` reached `window`: whether it is the Alt one of that window's
/// activations injected (each lone Alt pays one). Any other key settles
/// them all: a key before them means their Alts went to another window.
pub fn is_injected_alt(window: &Window, keystroke: &Keystroke, cx: &mut App) -> bool {
    if !cx.has_global::<InjectedAlt>() {
        return false;
    }
    let handle = window.window_handle();
    let owed = &mut cx.global_mut::<InjectedAlt>().0;
    // Each Alt dropped since an activation pays the oldest one before it.
    let mut paid = 0;
    owed.retain(|o| {
        let next = paid.max(o.dropped);
        let settled = o.window == handle && next < window.alts_dropped_in_switches();
        if settled {
            paid = next + 1;
        }
        !settled && o.at.elapsed() < INJECTED_ALT_WITHIN
    });
    // It pays only once: what is still owed counts from after it.
    for o in owed.iter_mut().filter(|o| o.window == handle) {
        o.dropped = o.dropped.max(paid);
    }
    if keystroke.key == "alt" && keystroke.modifiers == Modifiers::default() {
        let oldest = owed.iter().position(|o| o.window == handle);
        oldest.map(|i| owed.remove(i)).is_some()
    } else {
        owed.retain(|o| o.window != handle);
        false
    }
}

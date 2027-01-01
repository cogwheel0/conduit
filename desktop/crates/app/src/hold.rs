//! Hold to Talk: the microphone's button, or the Dictate shortcut, held down
//! listens, and letting go ends it. In a voice call that is held to talk
//! (`CallState.holdToTalk`) the Space bar does, too, while nothing else has the
//! keyboard.
//!
//! One thing is held at a time, here. Whatever ends it goes through
//! [`release`] or [`take_away`]: the key or the button let go, another window
//! or app in front, a letting go that never arrived ([`look`]). A call or a
//! dictation that is over by itself leaves nothing to end.

use std::time::{Duration, Instant};

use conduit_protocol::CallHoldEnd;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AnyWindowHandle, App, AsyncApp, Global, MouseButton, Pixels, Point, WeakEntity,
    Window, div,
};

use crate::AppState;
use crate::stores::call::CallStore;
use crate::views::chat::composer::ChatComposer;

/// A press shorter than this is a tap: the button does what it does without
/// Hold to Talk.
const TAP: Duration = Duration::from_millis(300);

/// How often it is looked whether what is held is held still.
const LOOK: Duration = Duration::from_millis(100);

/// How far the pointer may be let go from where it went down and still be on the
/// button.
const BESIDE: f32 = 32.;

/// The core's `holdToTalkEnd`, by its cases (`hold_to_talk.json`).
pub fn hold_end(held: Duration, on_button: bool, taken_away: bool) -> CallHoldEnd {
    match (held < TAP, on_button && !taken_away) {
        (true, true) => CallHoldEnd::Tap,
        (false, true) => CallHoldEnd::Send,
        (true, false) => CallHoldEnd::Undo,
        (false, false) => CallHoldEnd::Discard,
    }
}

/// What is held down.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum By {
    /// The Dictate shortcut, by its key's code.
    Key(u16),
    Space,
    /// The button, from this point of its window.
    Button(Point<Pixels>),
}

/// Who listens meanwhile.
#[derive(Clone)]
pub enum Talks {
    /// This call.
    Call(i64),
    /// This message box. `began`: the press began the dictation; else it found it
    /// under way, and ends it as the button does.
    Dictation {
        composer: WeakEntity<ChatComposer>,
        began: bool,
    },
}

struct Hold {
    by: By,
    talks: Talks,
    since: Instant,
    window: AnyWindowHandle,
    /// The window was in front as it began.
    in_front: bool,
    /// The system has said that the key or the button is down: only then does it
    /// count when it says that it isn't.
    seen_down: bool,
}

#[derive(Default)]
struct Holding {
    hold: Option<Hold>,
    /// Counts the holds, so that one's look ends with it.
    count: u64,
    /// A press of the mouse was taken here: the click it makes isn't another.
    pressed: bool,
}

impl Global for Holding {}

/// Whether Settings › Voice has Hold to Talk on.
pub fn is_on(cx: &App) -> bool {
    cx.try_global::<AppState>()
        .is_some_and(|s| s.stores.app_settings.read(cx).settings().voice_hold_to_talk)
}

pub fn is_held(cx: &App) -> bool {
    cx.try_global::<Holding>().is_some_and(|h| h.hold.is_some())
}

/// The microphone of `call` goes down, where it is a call held to talk.
pub fn press_call(
    call: &gpui_kit::Entity<CallStore>,
    by: By,
    window: &Window,
    cx: &mut App,
) -> bool {
    let store = call.read(cx);
    if is_held(cx) || !store.is_active() || !store.state().hold_to_talk {
        return false;
    }
    let number = store.state().call;
    call.update(cx, |c, cx| c.begin_talking(cx));
    begin(by, Talks::Call(number), window, cx);
    true
}

/// `talks` listens from now on until it is let go.
pub fn begin(by: By, talks: Talks, window: &Window, cx: &mut App) {
    let hold = Hold {
        by,
        talks,
        since: cx.background_executor().now(),
        window: window.window_handle(),
        in_front: window.is_window_active(),
        seen_down: false,
    };
    let holding = cx.default_global::<Holding>();
    holding.count += 1;
    holding.pressed = matches!(by, By::Button(_));
    holding.hold = Some(hold);
    let count = holding.count;
    #[cfg(target_os = "macos")]
    crate::shell::hold_key::takes_escape(true);
    cx.spawn(async move |cx: &mut AsyncApp| {
        loop {
            cx.background_executor().timer(LOOK).await;
            if !cx.update(|cx| look(count, cx)) {
                break;
            }
        }
    })
    .detach();
}

/// The click that a press taken here makes: nothing is to be done for it. Any
/// other click (VoiceOver's, the keyboard's) is the button's own.
pub fn took_click(cx: &mut App) -> bool {
    std::mem::take(&mut cx.default_global::<Holding>().pressed)
}

/// The mouse was let go at `at`.
pub fn release_mouse(at: Point<Pixels>, cx: &mut App) {
    // Once its click was made, the next one is another.
    cx.defer(|cx| cx.default_global::<Holding>().pressed = false);
    if let Some(By::Button(from)) = held_by(cx) {
        let off = at - from;
        let beside = f32::from(off.x).abs() > BESIDE || f32::from(off.y).abs() > BESIDE;
        release(!beside, cx);
    }
}

/// The key with this code was let go, or a key it needs beside it.
#[cfg(target_os = "macos")]
pub fn release_key(code: u16, cx: &mut App) {
    if held_by(cx) == Some(By::Key(code)) {
        release(true, cx);
    }
}

pub fn release_space(cx: &mut App) {
    if held_by(cx) == Some(By::Space) {
        release(true, cx);
    }
}

/// What holds it.
pub fn held_by(cx: &App) -> Option<By> {
    let holding = cx.try_global::<Holding>()?;
    holding.hold.as_ref().map(|h| h.by)
}

/// Let go, on the button (a key always is) or beside it.
pub fn release(on_button: bool, cx: &mut App) {
    end(on_button, false, cx);
}

/// The system took it: what was said isn't meant to go.
pub fn take_away(cx: &mut App) {
    end(true, true, cx);
}

fn end(on_button: bool, taken_away: bool, cx: &mut App) {
    let now = cx.background_executor().now();
    let Some(hold) = forget(cx) else {
        return;
    };
    let held = now.saturating_duration_since(hold.since);
    let end = hold_end(held, on_button, taken_away);
    // Not within the window's own event, which has the window.
    cx.defer(move |cx| match hold.talks {
        Talks::Call(number) => {
            let Some(call) = cx.try_global::<AppState>().map(|s| s.stores.call.clone()) else {
                return;
            };
            call.update(cx, |c, cx| {
                if c.is_active() && c.state().call == number {
                    c.end_talking(end, cx);
                }
            });
        }
        Talks::Dictation { composer, began } => {
            let _ = hold.window.update(cx, |_, window, cx| {
                composer.update(cx, |c, cx| c.let_go(end, began, taken_away, window, cx))
            });
        }
    });
}

fn forget(cx: &mut App) -> Option<Hold> {
    #[cfg(target_os = "macos")]
    crate::shell::hold_key::takes_escape(false);
    cx.default_global::<Holding>().hold.take()
}

/// Looks whether hold `count` is held still, and ends it where nothing said that
/// it isn't. Whether to look again.
fn look(count: u64, cx: &mut App) -> bool {
    let holding = cx.default_global::<Holding>();
    if holding.count != count {
        return false;
    }
    let Some(hold) = &holding.hold else {
        return false;
    };
    let (by, talks, window) = (hold.by, hold.talks.clone(), hold.window);
    let (in_front, seen_down) = (hold.in_front, hold.seen_down);
    let over = match &talks {
        Talks::Call(number) => cx.try_global::<AppState>().is_none_or(|s| {
            let call = s.stores.call.read(cx);
            !call.is_active() || call.state().call != *number
        }),
        Talks::Dictation { composer, began } => {
            *began
                && composer
                    .upgrade()
                    .is_none_or(|c| !c.read(cx).is_dictating(cx))
        }
    };
    if over {
        forget(cx);
        return false;
    }
    let active = window.update(cx, |_, window, _| window.is_window_active());
    if in_front && !active.unwrap_or(false) {
        take_away(cx);
        return false;
    }
    match is_down(by) {
        Some(true) => {
            if let Some(hold) = cx.default_global::<Holding>().hold.as_mut() {
                hold.seen_down = true;
            }
        }
        Some(false) if seen_down => {
            // Up, and nobody said so. Where the mouse was, isn't known.
            release(!matches!(by, By::Button(_)), cx);
            return false;
        }
        _ => {}
    }
    true
}

/// Whether the system says that `by` is down; None where it can't be asked.
#[cfg(target_os = "macos")]
fn is_down(by: By) -> Option<bool> {
    Some(crate::shell::hold_key::is_down(by))
}

#[cfg(not(target_os = "macos"))]
fn is_down(_: By) -> Option<bool> {
    None
}

/// The key that is down, where its letting go is heard of.
#[cfg(target_os = "macos")]
pub fn pressed_key() -> Option<u16> {
    crate::shell::hold_key::pressed()
}

#[cfg(not(target_os = "macos"))]
pub fn pressed_key() -> Option<u16> {
    None
}

/// A button that is held with the mouse: `press` as it goes down. Its own click is
/// VoiceOver's and the keyboard's, once [`took_click`] says that it isn't the
/// mouse's.
pub fn holdable(
    button: impl IntoElement,
    press: impl Fn(By, &mut Window, &mut App) + 'static,
) -> AnyElement {
    div()
        .flex_none()
        .capture_any_mouse_down(move |e, window, cx| {
            if e.button == MouseButton::Left {
                press(By::Button(e.position), window, cx);
            }
        })
        .capture_any_mouse_up(|e, _, cx| release_mouse(e.position, cx))
        .on_mouse_up_out(MouseButton::Left, |e, _, cx| release_mouse(e.position, cx))
        .child(button)
        .into_any_element()
}

#[cfg(test)]
mod tests;

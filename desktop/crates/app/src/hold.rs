//! Hold to Talk: the microphone's button, or the Dictate shortcut, held down
//! listens, and letting go ends it. In a voice call that is held to talk
//! (`CallState.holdToTalk`) the Space bar does, too, while nothing else has the
//! keyboard.
//!
//! One thing is held at a time, here. Whatever ends it goes through
//! [`release`] or [`take_away`]: the key or the button let go, another window
//! or app in front, a letting go that never arrived ([`look`]). A call or a
//! dictation that is over by itself leaves nothing to end.
//!
//! A hold begins only with a key or a button that goes down, never with what a key
//! repeats nor from a menu. And a key that began one begins nothing more until it
//! was up, whatever ended the hold.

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

#[cfg(any(target_os = "macos", test))]
pub mod keys;

/// A press shorter than this is a tap: the button does what it does without
/// Hold to Talk.
const TAP: Duration = Duration::from_millis(300);

/// How often it is looked whether what is held is held still.
const LOOK: Duration = Duration::from_millis(100);

/// The looks in which the system may not have noticed yet that the key is down.
const LOOKS_UNSEEN: u8 = 2;

/// A key held down repeats sooner than this, whatever the system's settings.
#[cfg(any(not(target_os = "macos"), test))]
const REPEATS_WITHIN: Duration = Duration::from_millis(1_200);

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
    /// The looks in which it still doesn't count when the system says that the key or
    /// the button is up: none once it has said that it is down.
    unseen: u8,
}

#[derive(Default)]
struct Holding {
    hold: Option<Hold>,
    /// Counts the holds, so that one's look ends with it.
    count: u64,
    /// A press of the mouse was taken here: the click it makes isn't another.
    pressed: bool,
    /// The key that began the last hold, until it was up.
    spent: Option<By>,
    /// Off the Mac: Esc threw a hold away, and came last now. None once it was up.
    #[cfg(any(not(target_os = "macos"), test))]
    escaped: Option<Instant>,
}

impl Global for Holding {}

/// Hears of the keys that no window tells of, once.
pub fn install(cx: &mut App) {
    #[cfg(target_os = "macos")]
    crate::shell::hold_key::install(cx);
    #[cfg(not(target_os = "macos"))]
    watch_escape(cx);
}

/// Esc throws away what is held, and neither that nor what it repeats does anything
/// else. On the Mac [`keys`] hear of it before the windows.
#[cfg(any(not(target_os = "macos"), test))]
fn watch_escape(cx: &mut App) {
    cx.intercept_keystrokes(|e, _, cx| {
        if e.keystroke.key != "escape" {
            return;
        }
        let now = cx.background_executor().now();
        let holding = cx.default_global::<Holding>();
        let repeats = (holding.escaped)
            .is_some_and(|last| now.saturating_duration_since(last) < REPEATS_WITHIN);
        if holding.hold.is_none() && !repeats {
            holding.escaped = None;
            return;
        }
        holding.escaped = Some(now);
        release(false, cx);
        cx.stop_propagation();
    })
    .detach();
}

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

/// The Dictate shortcut, or its menu item, in `call` where that is held to talk: false
/// where it isn't.
pub fn press_shortcut(
    call: &gpui_kit::Entity<CallStore>,
    press: Press,
    window: &Window,
    cx: &mut App,
) -> bool {
    let store = call.read(cx);
    if !store.is_active() || !store.state().hold_to_talk {
        return false;
    }
    match press {
        Press::Down(by) => {
            press_call(call, by, window, cx);
            true
        }
        Press::Repeat(_) => true,
        // A call has the microphone: dictation begins nothing.
        Press::Tap => false,
    }
}

/// `talks` listens from now on until it is let go.
pub fn begin(by: By, talks: Talks, window: &Window, cx: &mut App) {
    let hold = Hold {
        by,
        talks,
        since: cx.background_executor().now(),
        window: window.window_handle(),
        in_front: window.is_window_active(),
        unseen: LOOKS_UNSEEN,
    };
    let holding = cx.default_global::<Holding>();
    holding.count += 1;
    holding.pressed = matches!(by, By::Button(_));
    holding.spent = Some(by).filter(|by| !matches!(by, By::Button(_)));
    holding.hold = Some(hold);
    let count = holding.count;
    #[cfg(any(target_os = "macos", test))]
    keys::begins(
        match by {
            By::Key(code) => Some(code),
            By::Space => Some(keys::SPACE),
            By::Button(_) => None,
        },
        count,
    );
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

/// What the system said of a hold. It comes late: of another one than the last it says
/// nothing any more.
#[cfg(any(target_os = "macos", test))]
pub fn told(said: keys::Said, cx: &mut App) {
    use keys::Said;
    let (Said::Up(number) | Said::Escape(number) | Said::Sleep(number)) = said;
    let holding = cx.default_global::<Holding>();
    if holding.count != number {
        return;
    }
    match said {
        Said::Up(_) => {
            holding.spent = None;
            release(true, cx);
        }
        Said::Escape(_) => release(false, cx),
        Said::Sleep(_) => take_away(cx),
    }
}

/// `by` goes down anew. What it holds still is over, though nothing said so: what it
/// begins now comes after that, in a [`App::defer`] of its own.
pub fn goes_down(by: By, cx: &mut App) {
    if held_by(cx) == Some(by) {
        release(true, cx);
    }
}

/// Space goes down with nothing else to take it: a call held to talk listens.
pub fn press_space(call: &gpui_kit::Entity<CallStore>, window: &Window, cx: &mut App) {
    goes_down(By::Space, cx);
    let call = call.clone();
    window.defer(cx, move |window, cx| {
        press_call(&call, By::Space, window, cx);
    });
}

/// A key was let go in the main window.
pub fn key_up(key: &str, cx: &mut App) {
    match key {
        "space" => space_up(cx),
        #[cfg(any(not(target_os = "macos"), test))]
        "escape" => cx.default_global::<Holding>().escaped = None,
        _ => {}
    }
}

fn space_up(cx: &mut App) {
    let holding = cx.default_global::<Holding>();
    if holding.spent == Some(By::Space) {
        holding.spent = None;
    }
    if held_by(cx) == Some(By::Space) {
        release(true, cx);
    }
}

/// Space goes down in the main window, or `repeats` there. Whether that goes no
/// further: it held a call, and wasn't up since.
pub fn takes_space(repeats: bool, cx: &mut App) -> bool {
    if !repeats {
        // Its letting go went to another app.
        let holding = cx.default_global::<Holding>();
        if holding.spent == Some(By::Space) {
            holding.spent = None;
        }
    }
    repeats && is_spent(By::Space, cx)
}

/// Whether `by` still is down since it began a hold, over by now or not: it begins
/// nothing more.
fn is_spent(by: By, cx: &App) -> bool {
    cx.try_global::<Holding>()
        .is_some_and(|h| h.spent == Some(by))
}

/// What holds it.
pub fn held_by(cx: &App) -> Option<By> {
    let holding = cx.try_global::<Holding>()?;
    holding.hold.as_ref().map(|h| h.by)
}

/// Let go, on the button (a key always is) or beside it. Where its window was left
/// before that, it was taken away.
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
    // Not within the window's own event, which has the window.
    cx.defer(move |cx| {
        let active = (hold.window).update(cx, |_, window, _| window.is_window_active());
        // One that can't be asked is closed.
        let is_left = active.map_or(true, |active| hold.in_front && !active);
        let taken_away = taken_away || on_button && is_left;
        let end = hold_end(held, on_button, taken_away);
        match hold.talks {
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
                let told = hold.window.update(cx, |_, window, cx| {
                    composer.update(cx, |c, cx| c.let_go(end, began, taken_away, window, cx))
                });
                // Closed, and its message box lives on with what listens for it.
                if told.is_err() {
                    let _ = composer.update(cx, |c, cx| c.window_gone(cx));
                }
            }
        }
    });
}

fn forget(cx: &mut App) -> Option<Hold> {
    #[cfg(any(target_os = "macos", test))]
    keys::is_over();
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
    let (in_front, unseen) = (hold.in_front, hold.unseen);
    let over = match &talks {
        Talks::Call(number) => cx.try_global::<AppState>().is_none_or(|s| {
            let call = s.stores.call.read(cx);
            !call.is_active() || call.state().call != *number
        }),
        Talks::Dictation { composer, began } => {
            *began && composer.upgrade().is_none_or(|c| !c.read(cx).dictating(cx))
        }
    };
    if over {
        forget(cx);
        return false;
    }
    let active = window.update(cx, |_, window, _| window.is_window_active());
    if !active.is_ok_and(|active| active || !in_front) {
        take_away(cx);
        return false;
    }
    let down = is_down(by);
    if down == Some(false) && unseen <= 1 {
        // Up, and nobody said so. Where the mouse was, isn't known.
        release(!matches!(by, By::Button(_)), cx);
        return false;
    }
    if let (Some(down), Some(hold)) = (down, cx.default_global::<Holding>().hold.as_mut()) {
        hold.unseen = if down { 0 } else { unseen - 1 };
    }
    true
}

/// Whether the system says that `by` is down; None where it can't be asked.
#[cfg(all(target_os = "macos", not(test)))]
fn is_down(by: By) -> Option<bool> {
    Some(crate::shell::hold_key::is_down(by))
}

#[cfg(all(not(target_os = "macos"), not(test)))]
fn is_down(_: By) -> Option<bool> {
    None
}

/// The press of the Dictate shortcut.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Press {
    /// Its key goes down now, and its letting go is heard of.
    Down(By),
    /// Its key is held down already.
    Repeat(By),
    /// From a menu, or where a letting go isn't heard of: a tap.
    Tap,
}

/// What the shortcut's action comes from. To be asked while it is handled.
#[cfg(any(target_os = "macos", test))]
pub fn press() -> Press {
    #[cfg(not(test))]
    let pressed = crate::shell::hold_key::pressed();
    #[cfg(test)]
    let pressed = tests::EVENT.get().and_then(keys::handled);
    match pressed {
        Some(keys::Pressed::Down(code)) => Press::Down(By::Key(code)),
        Some(keys::Pressed::Repeat(code)) => Press::Repeat(By::Key(code)),
        None => Press::Tap,
    }
}

#[cfg(not(any(target_os = "macos", test)))]
pub fn press() -> Press {
    Press::Tap
}

#[cfg(test)]
fn is_down(_: By) -> Option<bool> {
    tests::IS_DOWN.get()
}

/// A button that is held with the mouse: `press` as it goes down. Its own click is
/// VoiceOver's and the keyboard's, once [`took_click`] says that it isn't the
/// mouse's. Its window is a [`hears_release`]: the button can be gone by then.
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
        .child(button)
        .into_any_element()
}

/// `root`, all of a window, which hears of the mouse let go wherever that is.
pub fn hears_release<E: InteractiveElement>(root: E) -> E {
    root.capture_any_mouse_up(|e, _, cx| {
        if e.button == MouseButton::Left {
            release_mouse(e.position, cx);
        }
    })
    .on_mouse_up_out(MouseButton::Left, |e, _, cx| release_mouse(e.position, cx))
}

#[cfg(test)]
pub(crate) mod tests;

use std::cell::Cell;

use conduit_protocol::{CallState, methods};
use gpui_kit::{
    Entity, KeyBinding, KeyDownEvent, Keystroke, Modifiers, TestAppContext, VisualTestContext,
    point, px,
};
use serde_json::{Value, json};

use super::*;
use crate::shared_cases::cases;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::main_window::MainWindow;
use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats, redraw};

thread_local! {
    /// The key whose event is handled, as no test's event is AppKit's.
    pub(crate) static PRESSED: Cell<Option<keys::Pressed>> = const { Cell::new(None) };
    /// What the system says of every key and button; None where it isn't asked.
    pub(crate) static IS_DOWN: Cell<Option<bool>> = const { Cell::new(None) };
}

/// The key of the Dictate shortcut.
const L: u16 = 37;
const DICTATE: &str = "cmd-shift-l";

/// The end of a press by the core's cases.
#[test]
fn the_end_of_a_press_is_the_cores() {
    for case in cases("hold_to_talk.json") {
        let it = case.take(&["heldMs", "onButton", "takenAway", "end"]);
        let held = Duration::from_millis(it["heldMs"].as_u64().unwrap());
        let (on_button, taken) = (
            it["onButton"].as_bool().unwrap(),
            it["takenAway"].as_bool().unwrap(),
        );
        let end = serde_json::to_value(hold_end(held, on_button, taken)).unwrap();
        assert_eq!(end, it["end"], "{}", case.name);
    }
}

fn call(held_to_talk: bool, phase: &str) -> CallState {
    serde_json::from_value(json!({
        "phase": phase, "call": 4, "mode": "standard", "chatId": "chat-a",
        "muted": phase == "muted", "holdToTalk": held_to_talk,
    }))
    .unwrap()
}

/// The main window with a call held to talk, which rests.
fn in_a_call(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let (daemon, stores, _, vcx) = with_a_call(cx);
    (daemon, stores, vcx)
}

fn with_a_call(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<MainWindow>,
    &mut VisualTestContext,
) {
    let daemon = chats();
    daemon.returns::<methods::CallsBeginTalking>(call(true, "listening"));
    daemon.returns::<methods::CallsEndTalking>(call(true, "muted"));
    daemon.returns::<methods::CallsGet>(call(true, "muted"));
    let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
    on(&stores, vcx);
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    (daemon, stores, view, vcx)
}

/// Hold to Talk is on, and the shortcut is where it is.
fn on(stores: &Stores, vcx: &mut VisualTestContext) {
    vcx.update(|_, cx| cx.bind_keys([KeyBinding::new(DICTATE, crate::actions::Dictate, None)]));
    stores.app_settings.update(vcx, |s, cx| {
        let mut settings = s.settings().clone();
        settings.voice_hold_to_talk = true;
        s.adopt(settings, cx);
    });
    vcx.run_until_parked();
}

/// A chat with a message box and Hold to Talk on. The daemon is still asked what
/// dictation begins with, each time it begins: that is how often it did.
fn in_a_chat(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<MainWindow>,
    &mut VisualTestContext,
) {
    let daemon = chats();
    let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
    on(&stores, vcx);
    (daemon, stores, view, vcx)
}

fn begun(daemon: &FakeDaemon) -> usize {
    daemon.calls::<methods::DictationStatus>().len()
}

fn dictates(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> bool {
    view.read_with(vcx, |v, cx| {
        v.chat_pane.read(cx).composer.read(cx).is_listening(cx)
    })
}

/// `keys` go down in the window, or are held there.
fn key(keys: &'static str, is_held: bool, vcx: &mut VisualTestContext) {
    vcx.simulate_event(KeyDownEvent {
        keystroke: Keystroke::parse(keys).unwrap(),
        is_held,
        prefer_character_input: false,
    });
    vcx.run_until_parked();
}

/// The shortcut goes down in the window, or repeats there.
fn shortcut(is_held: bool, vcx: &mut VisualTestContext) {
    PRESSED.set(Some(match is_held {
        true => keys::Pressed::Repeat(L),
        false => keys::Pressed::Down(L),
    }));
    key(DICTATE, is_held, vcx);
    PRESSED.set(None);
}

fn press(stores: &Stores, by: By, vcx: &mut VisualTestContext) -> bool {
    let call = stores.call.clone();
    let pressed = vcx.update(|window, cx| press_call(&call, by, window, cx));
    vcx.run_until_parked();
    pressed
}

fn ends(daemon: &FakeDaemon) -> Vec<Value> {
    (daemon.calls::<methods::CallsEndTalking>().iter())
        .map(|p| p["end"].clone())
        .collect()
}

fn wait(ms: u64, vcx: &mut VisualTestContext) {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.run_until_parked();
}

/// A call is held once at a time, and ends as the press did: by how long it was, and
/// where the mouse was let go.
#[gpui_kit::test]
fn a_call_listens_while_it_is_held(cx: &mut TestAppContext) {
    let at = point(px(200.), px(300.));
    let beside = point(px(200.), px(400.));
    for (by, ms, up, end) in [
        (By::Space, 100, None, "tap"),
        (By::Space, 900, None, "send"),
        (By::Button(at), 900, Some(at), "send"),
        (By::Button(at), 900, Some(beside), "discard"),
        (By::Button(at), 100, Some(beside), "undo"),
    ] {
        let (daemon, stores, vcx) = in_a_call(cx);
        assert!(press(&stores, by, vcx));
        assert!(!press(&stores, By::Space, vcx), "held twice");
        assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 1);
        wait(ms, vcx);
        assert!(ends(&daemon).is_empty(), "{by:?} ended by itself");
        vcx.update(|_, cx| match up {
            Some(up) => release_mouse(up, cx),
            None => space_up(cx),
        });
        vcx.run_until_parked();
        assert_eq!(ends(&daemon), [end], "{by:?} for {ms} ms, up at {up:?}");
        assert!(!vcx.update(|_, cx| is_held(cx)));
        // Nothing is left that could end it again.
        wait(1_000, vcx);
        assert_eq!(ends(&daemon).len(), 1);
    }
}

/// Another window in front takes the call from the user's hand.
#[gpui_kit::test]
fn a_held_call_is_over_when_its_window_is_left(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert!(vcx.update(|window, _| window.is_window_active()));
    assert!(press(&stores, By::Space, vcx));
    wait(900, vcx);
    vcx.deactivate_window();
    wait(200, vcx);
    assert_eq!(ends(&daemon), ["discard"]);
    assert!(!vcx.update(|_, cx| is_held(cx)));
}

/// A call that ends while it is held leaves nothing to end, and the next one isn't
/// held.
#[gpui_kit::test]
fn a_call_over_while_it_is_held_is_let_go(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    assert!(press(&stores, By::Space, vcx));
    daemon.returns::<methods::CallsGet>(call(true, "ended"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    wait(200, vcx);
    assert!(!vcx.update(|_, cx| is_held(cx)));
    vcx.update(|_, cx| space_up(cx));
    vcx.run_until_parked();
    assert!(ends(&daemon).is_empty());
}

/// A call that isn't held to talk takes no press.
#[gpui_kit::test]
fn another_call_is_not_held(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    daemon.returns::<methods::CallsGet>(call(false, "listening"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    assert!(!press(&stores, By::Space, vcx));
    assert!(daemon.calls::<methods::CallsBeginTalking>().is_empty());
}

/// A dictation that ends by itself with the shortcut held down (here the daemon refuses
/// it) isn't begun again by what the key repeats, only by the next press.
#[gpui_kit::test]
fn a_held_shortcut_begins_one_dictation(cx: &mut TestAppContext) {
    let (daemon, _, view, vcx) = in_a_chat(cx);
    let asked = daemon.hold::<methods::DictationStatus>();
    shortcut(false, vcx);
    assert_eq!(begun(&daemon), 1);
    assert!(dictates(&view, vcx) && vcx.update(|_, cx| is_held(cx)));
    shortcut(true, vcx);
    asked.release();
    vcx.run_until_parked();
    for _ in 0..3 {
        wait(150, vcx);
        shortcut(true, vcx);
    }
    assert!(!vcx.update(|_, cx| is_held(cx)));
    assert_eq!(begun(&daemon), 1, "begun by a repeat");
    vcx.update(|_, cx| key_up(L, cx));
    shortcut(false, vcx);
    assert_eq!(begun(&daemon), 2);
}

/// Nor does the message box listen once a call is over that the shortcut still holds.
#[gpui_kit::test]
fn a_shortcut_that_held_a_call_dictates_nothing(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx) = with_a_call(cx);
    shortcut(false, vcx);
    assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 1);
    daemon.returns::<methods::CallsGet>(call(true, "ended"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    for _ in 0..3 {
        wait(150, vcx);
        shortcut(true, vcx);
    }
    assert!(!stores.call.read_with(vcx, |c, _| c.is_active()));
    assert_eq!(begun(&daemon), 0);
    assert!(!dictates(&view, vcx));
}

/// Space, too: what it repeats once the call is over isn't typed.
#[gpui_kit::test]
fn a_space_that_held_a_call_types_nothing(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx) = with_a_call(cx);
    key("space", false, vcx);
    assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 1);
    daemon.returns::<methods::CallsGet>(call(true, "ended"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    wait(150, vcx);
    let seen = vcx.update(|_, cx| {
        let held = takes_space(true, cx);
        (held, takes_space(false, cx), takes_space(true, cx))
    });
    assert_eq!(seen, (true, false, false), "until it goes down anew");
    let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
    assert_eq!(composer.read_with(vcx, |c, cx| c.text(cx)), "");
}

/// From the menu dictation begins and nothing holds it, whatever key went down before.
#[gpui_kit::test]
fn the_menus_dictation_is_held_by_nothing(cx: &mut TestAppContext) {
    let (daemon, _, view, vcx) = in_a_chat(cx);
    let _asked = daemon.hold::<methods::DictationStatus>();
    vcx.dispatch_action(crate::actions::Dictate);
    vcx.run_until_parked();
    assert!(dictates(&view, vcx));
    assert!(!vcx.update(|_, cx| is_held(cx)));
}

/// A key that the system never says is down holds nothing for long: the press was a
/// tap. One that it says is down is let go as it says that it's up.
#[gpui_kit::test]
fn a_key_that_isnt_down_is_let_go(cx: &mut TestAppContext) {
    let (daemon, _, view, vcx) = in_a_chat(cx);
    let _asked = daemon.hold::<methods::DictationStatus>();
    let goes = |view: &Entity<MainWindow>, vcx: &mut VisualTestContext| {
        let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
        composer.read_with(vcx, |c, cx| {
            let store = c.dictation.as_ref().expect("a microphone");
            store.read(cx).goes_through_pauses()
        })
    };
    IS_DOWN.set(Some(false));
    shortcut(false, vcx);
    assert!(goes(&view, vcx));
    wait(100, vcx);
    wait(100, vcx);
    assert!(!vcx.update(|_, cx| is_held(cx)));
    assert!(dictates(&view, vcx) && !goes(&view, vcx), "a tap's");

    vcx.update(|_, cx| key_up(L, cx));
    shortcut(false, vcx);
    vcx.update(|_, cx| key_up(L, cx));
    vcx.run_until_parked();
    assert!(!dictates(&view, vcx), "the next press ends it");
    IS_DOWN.set(Some(true));
    shortcut(false, vcx);
    wait(900, vcx);
    assert!(vcx.update(|_, cx| is_held(cx)));
    IS_DOWN.set(Some(false));
    wait(100, vcx);
    assert!(!vcx.update(|_, cx| is_held(cx)));
    assert!(!dictates(&view, vcx));
    IS_DOWN.set(None);
}

/// Space talks after a click in the call's strip, which takes the keyboard from the
/// window itself.
#[gpui_kit::test]
fn space_talks_after_a_click_in_the_strip(cx: &mut TestAppContext) {
    let (daemon, _, _, vcx) = with_a_call(cx);
    // The keyboard moves in a window in front alone.
    vcx.update(|window, _| window.activate_window());
    redraw(vcx);
    let strip = vcx.debug_bounds("call-strip").expect("the call's strip");
    let words = point(strip.left() + px(12.), strip.top() + px(12.));
    vcx.simulate_click(words, Modifiers::default());
    redraw(vcx);
    key("space", false, vcx);
    assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 1);
}

/// A window closed with the microphone held stops the dictation, which its view
/// outlives.
#[gpui_kit::test]
fn a_closed_window_listens_to_nothing(cx: &mut TestAppContext) {
    let (daemon, _, view, vcx) = in_a_chat(cx);
    vcx.update(|window, _| window.activate_window());
    let _asked = daemon.hold::<methods::DictationStatus>();
    shortcut(false, vcx);
    assert!(dictates(&view, vcx));
    vcx.update(|window, _| window.remove_window());
    let cx = &mut vcx.cx;
    cx.run_until_parked();
    cx.executor().advance_clock(Duration::from_millis(200));
    cx.run_until_parked();
    assert!(!cx.update(|cx| is_held(cx)));
    let listens = view.read_with(cx, |v, cx| {
        v.chat_pane.read(cx).composer.read(cx).is_listening(cx)
    });
    assert!(!listens);
}

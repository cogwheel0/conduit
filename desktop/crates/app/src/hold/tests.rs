use std::cell::Cell;

use conduit_protocol::{CallState, methods};
use gpui_kit::{
    Entity, KeyBinding, KeyDownEvent, Keystroke, Modifiers, MouseDownEvent, MouseUpEvent,
    TestAppContext, VisualTestContext, point, px,
};
use serde_json::{Value, json};

use super::keys::KeyEvent;
use super::*;
use crate::shared_cases::cases;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::main_window::MainWindow;
use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats, redraw};

thread_local! {
    /// The event that is handled, as no test's event is AppKit's.
    pub(crate) static EVENT: Cell<Option<KeyEvent>> = const { Cell::new(None) };
    /// When the last key went down.
    static AT: Cell<f64> = const { Cell::new(0.) };
    /// What the system says of every key and button; None where it isn't asked.
    pub(crate) static IS_DOWN: Cell<Option<bool>> = const { Cell::new(None) };
}

/// The key of the Dictate shortcut.
const L: u16 = 37;
const DICTATE: &str = "cmd-shift-l";
/// The modifier keys it has.
const WITH: usize = 0b11;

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
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(json!({"chat": {
            "summary": {"id": "chat-a", "title": "Tide tables", "updatedAtMs": 2},
            "messages": [
                {"id": "u1", "role": "user", "content": "When is low tide?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "At noon.", "timestampMs": 2,
                 "blocks": [{"kind": "text", "markdown": "At noon."}]},
            ],
        }}))
    });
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
    keys::reset();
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
        v.chat_pane.read(cx).composer.read(cx).dictating(cx)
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

/// What the watch of the system's keys says of `event`, as the app is told of it: once
/// `handled`, the event's own action, is over.
fn heard(
    event: KeyEvent,
    vcx: &mut VisualTestContext,
    handled: impl FnOnce(&mut VisualTestContext),
) {
    let heard = keys::hear(event);
    if heard.goes_on {
        EVENT.set(Some(event));
        handled(vcx);
        EVENT.set(None);
    }
    if let Some(said) = heard.says {
        vcx.update(|_, cx| told(said, cx));
        vcx.run_until_parked();
    }
}

/// The key `code` goes down, which is `strokes` in the window.
fn goes_down(code: u16, strokes: &'static str, vcx: &mut VisualTestContext) {
    AT.set(AT.get() + 1.);
    let event = KeyEvent::Down {
        key: code,
        with: if code == L { WITH } else { 0 },
        at: AT.get(),
        repeat: false,
    };
    heard(event, vcx, |vcx| key(strokes, false, vcx));
}

fn goes_up(code: u16, vcx: &mut VisualTestContext) {
    heard(KeyEvent::Up { key: code }, vcx, |_| ());
}

/// The shortcut goes down, or repeats in the window, should the watch ever let that
/// pass.
fn shortcut(is_held: bool, vcx: &mut VisualTestContext) {
    if !is_held {
        return goes_down(L, DICTATE, vcx);
    }
    EVENT.set(Some(KeyEvent::Down {
        key: L,
        with: WITH,
        at: AT.get(),
        repeat: true,
    }));
    key(DICTATE, true, vcx);
    EVENT.set(None);
}

/// How a key is let go that the app doesn't hear of.
#[derive(Clone, Copy, Debug)]
enum Unheard {
    /// Another app is in front by then.
    InAnotherApp,
    /// macOS keeps it, as Command is still down, and says that it's up when asked.
    Kept,
    /// As that, and the key goes down again before it was asked.
    NotAskedYet,
}

const UNHEARD: [Unheard; 3] = [Unheard::InAnotherApp, Unheard::Kept, Unheard::NotAskedYet];

fn let_go(how: Unheard, vcx: &mut VisualTestContext) {
    match how {
        Unheard::InAnotherApp => {
            vcx.deactivate_window();
            wait(200, vcx);
            vcx.update(|window, _| window.activate_window());
            vcx.run_until_parked();
        }
        Unheard::Kept => {
            IS_DOWN.set(Some(true));
            wait(100, vcx);
            IS_DOWN.set(Some(false));
            wait(100, vcx);
            IS_DOWN.set(None);
        }
        Unheard::NotAskedYet => {}
    }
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
    goes_up(L, vcx);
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
    redraw(vcx);
    let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
    composer.update_in(vcx, |c, window, cx| c.focus_input(window, cx));
    redraw(vcx);
    assert!(composer.update_in(vcx, |c, window, cx| c.has_keyboard(window, cx)));
    // Whether the window leaves it to AppKit, which types it.
    let types = |is_held: bool, vcx: &mut VisualTestContext| {
        let space = gpui_kit::PlatformInput::KeyDown(KeyDownEvent {
            keystroke: Keystroke::parse("space").unwrap(),
            is_held,
            prefer_character_input: false,
        });
        let left = vcx.update(|window, cx| window.dispatch_event(space, cx));
        left.propagate && !left.default_prevented
    };
    assert!(!types(true, vcx) && !types(true, vcx), "a repeat is typed");
    assert!(types(false, vcx), "it goes down anew");
    assert!(types(true, vcx), "and repeats as in any text");
}

/// A hold whose letting go isn't heard of, or only as the next one has begun, leaves
/// that one as it is, time after time: it listens until it is let go itself.
#[gpui_kit::test]
fn a_call_held_again_listens_until_it_is_let_go(cx: &mut TestAppContext) {
    for (code, strokes) in [(L, DICTATE), (keys::SPACE, "space")] {
        for how in UNHEARD {
            let what = format!("{strokes}, {how:?}");
            let (daemon, _, vcx) = in_a_call(cx);
            vcx.update(|window, _| window.activate_window());
            redraw(vcx);
            for _ in 0..3 {
                goes_down(code, strokes, vcx);
                wait(900, vcx);
                assert!(vcx.update(|_, cx| is_held(cx)), "{what}: a tap");
                let_go(how, vcx);
            }
            goes_down(code, strokes, vcx);
            wait(900, vcx);
            assert!(vcx.update(|_, cx| is_held(cx)), "{what}: a tap");
            goes_up(code, vcx);
            wait(1_000, vcx);
            assert!(!vcx.update(|_, cx| is_held(cx)), "{what}");
            let lost = match how {
                Unheard::InAnotherApp => "discard",
                Unheard::Kept | Unheard::NotAskedYet => "send",
            };
            assert_eq!(ends(&daemon), [lost, lost, lost, "send"], "{what}");
            assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 4);
        }
    }
}

/// The same of a dictation.
#[gpui_kit::test]
fn a_dictation_held_again_listens_until_it_is_let_go(cx: &mut TestAppContext) {
    for how in UNHEARD {
        let (daemon, _, view, vcx) = in_a_chat(cx);
        vcx.update(|window, _| window.activate_window());
        redraw(vcx);
        let _asked = daemon.hold::<methods::DictationStatus>();
        for round in 1..=3 {
            goes_down(L, DICTATE, vcx);
            wait(900, vcx);
            assert!(vcx.update(|_, cx| is_held(cx)), "{how:?}: a tap");
            assert!(dictates(&view, vcx), "{how:?}");
            assert_eq!(begun(&daemon), round, "{how:?}");
            if round < 3 {
                let_go(how, vcx);
            }
        }
        goes_up(L, vcx);
        assert!(!vcx.update(|_, cx| is_held(cx)), "{how:?}");
        assert!(!dictates(&view, vcx), "{how:?}: it listens on");
    }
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

    goes_up(L, vcx);
    shortcut(false, vcx);
    goes_up(L, vcx);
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

/// Space talks wherever a click in the chat leaves the keyboard: in the call's strip, on a
/// question, on the words of an answer, one of them selected or not. On a button it is the
/// button's.
#[gpui_kit::test]
fn space_talks_after_a_click_in_the_chat(cx: &mut TestAppContext) {
    use conduit_components::views::focus::KeyboardAccess;
    for (clicked, clicks, then_tab) in [
        ("call-strip", 1, false),
        ("question-bubble-u1", 1, false),
        ("answer-text-a1", 1, false),
        ("answer-text-a1", 2, false),
        ("answer-text-a1", 1, true),
    ] {
        let what = format!("{clicked}, clicks: {clicks}, then Tab: {then_tab}");
        let (daemon, _, view, vcx) = with_a_call(cx);
        vcx.update(|window, cx| {
            cx.set_global(KeyboardAccess { all_controls: true });
            // The keyboard moves in a window in front alone.
            window.activate_window();
        });
        redraw(vcx);
        let at = vcx.debug_bounds(clicked).expect(clicked);
        let position = point(at.left() + px(8.), at.top() + px(8.));
        for click_count in 1..=clicks {
            vcx.simulate_event(MouseDownEvent {
                position,
                button: MouseButton::Left,
                modifiers: Modifiers::default(),
                click_count,
                first_mouse: false,
            });
            vcx.simulate_event(MouseUpEvent {
                position,
                button: MouseButton::Left,
                modifiers: Modifiers::default(),
                click_count,
            });
        }
        redraw(vcx);
        let words = vcx.update(|window, _| {
            let innermost = window.context_stack().pop();
            innermost.is_some_and(|c| c.contains("TextView"))
        });
        assert_eq!(words, clicked == "answer-text-a1", "{what}");
        let selected = view.read_with(vcx, |v, cx| {
            let chat = v.chat_pane.read(cx).chat.as_ref().expect("an open chat");
            chat.transcript.read(cx).selected_reply_text(cx)
        });
        assert_eq!(selected.is_some(), clicks == 2, "{what}: {selected:?}");
        if then_tab {
            vcx.update(|window, cx| window.focus_next(cx));
            redraw(vcx);
            let button = vcx.update(|window, cx| window.focused(cx).is_some_and(|f| f.tab_stop));
            assert!(button, "{what}");
        }
        key("space", false, vcx);
        let begun = daemon.calls::<methods::CallsBeginTalking>().len();
        assert_eq!(begun, usize::from(!then_tab), "{what}");
        vcx.update(|_, cx| space_up(cx));
    }
}

/// Nor does Space talk from a note's text or the list of notes, which aren't always Tab
/// stops.
#[gpui_kit::test]
fn space_is_a_notes_own(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    use crate::views::notes::pane::tests::bench::detail;
    let (daemon, stores, view, vcx) = with_a_call(cx);
    daemon.on::<methods::NotesGet>(|_| Ok(json!({"note": detail("n1", "main", "Ridge at dawn")})));
    stores.session.update(vcx, |s, cx| {
        let mut caps = s.system_capabilities.clone().unwrap_or_default();
        caps.notes = true;
        s.system_capabilities = Some(caps);
        cx.notify();
    });
    vcx.update(|window, _| window.activate_window());
    for (item, text) in [
        (AreaItem::AllNotes, false),
        (AreaItem::Note("n1".into()), true),
    ] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        redraw(vcx);
        let notes = view.read_with(vcx, |v, cx| v.area_pane.read(cx).notes.clone());
        notes.update_in(vcx, |a, window, cx| match a.note_pane().cloned() {
            Some(pane) if text => pane.update(cx, |p, cx| p.focus_text(window, cx)),
            _ => {
                let list = gpui_kit::Focusable::focus_handle(a.list.read(cx), cx);
                window.focus(&list, cx);
            }
        });
        redraw(vcx);
        // The list as without Full Keyboard Access: no Tab stop either.
        let takes = vcx.update(|window, cx| {
            let on = window.focused(cx).expect("somewhere");
            let innermost = window.context_stack().pop().expect("a context");
            (innermost.contains("NotesList"), on.tab_stop)
        });
        assert_eq!(takes, (!text, false), "text: {text}");
        key("space", false, vcx);
        let begun = daemon.calls::<methods::CallsBeginTalking>().len();
        assert_eq!(begun, 0, "text: {text}");
    }
}

fn mouse(down: bool, button: MouseButton, position: Point<Pixels>, vcx: &mut VisualTestContext) {
    let modifiers = Modifiers::default();
    match down {
        true => vcx.simulate_event(MouseDownEvent {
            position,
            button,
            modifiers,
            click_count: 1,
            first_mouse: false,
        }),
        false => vcx.simulate_event(MouseUpEvent {
            position,
            button,
            modifiers,
            click_count: 1,
        }),
    }
}

/// The message box draws something else as soon as it listens: the mouse let go counts
/// all the same, by where it is. Only the left button's.
#[gpui_kit::test]
fn the_mouse_let_go_counts_though_its_button_is_gone(cx: &mut TestAppContext) {
    for (ms, transcribes, beside, goes_on) in [
        (40, false, false, true),
        (900, false, false, false),
        (900, false, true, false),
        (900, true, false, true),
        (900, true, true, false),
    ] {
        let what = format!("{ms} ms, transcribes: {transcribes}, beside: {beside}");
        let (daemon, _, view, vcx) = in_a_chat(cx);
        let _asked = daemon.hold::<methods::DictationStatus>();
        vcx.update(|window, _| window.activate_window());
        redraw(vcx);
        let mic = vcx.debug_bounds("dictate-button").expect("the microphone");
        let at = mic.center();
        mouse(true, MouseButton::Left, at, vcx);
        redraw(vcx);
        assert!(dictates(&view, vcx), "{what}");
        if transcribes {
            let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
            let store = composer.read_with(vcx, |c, _| c.dictation.clone()).unwrap();
            store.update(vcx, |d, cx| {
                d.phase = crate::stores::dictation::Phase::Transcribing;
                cx.notify();
            });
            redraw(vcx);
        }
        wait(ms, vcx);
        // The message box keeps the mouse from what lies behind it; the chat doesn't.
        for other in [at, at - point(px(0.), px(300.))] {
            mouse(false, MouseButton::Right, other, vcx);
            assert!(vcx.update(|_, cx| is_held(cx)), "{what}: another button");
        }
        let up = if beside {
            at - point(px(200.), px(0.))
        } else {
            at
        };
        mouse(false, MouseButton::Left, up, vcx);
        vcx.run_until_parked();
        assert!(!vcx.update(|_, cx| is_held(cx)), "{what}");
        assert_eq!(dictates(&view, vcx), goes_on, "{what}");
    }
}

/// Esc throws away what is held, also where no watch of the system's keys hears of it,
/// and is no other Esc until it was up.
#[gpui_kit::test]
fn escape_throws_away_what_is_held(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    let others = std::rc::Rc::new(Cell::new(0));
    vcx.update(|_, cx| {
        watch_escape(cx);
        let others = others.clone();
        cx.observe_keystrokes(move |e, _, _| {
            others.set(others.get() + usize::from(e.keystroke.key == "escape"))
        })
        .detach();
    });
    key("escape", false, vcx);
    assert_eq!(others.get(), 1, "nothing is held");
    for is_told in [true, false] {
        others.set(0);
        assert!(press(&stores, By::Button(point(px(200.), px(300.))), vcx));
        wait(900, vcx);
        key("escape", false, vcx);
        assert!(!vcx.update(|_, cx| is_held(cx)));
        assert_eq!(ends(&daemon).pop().unwrap(), "discard");
        for _ in 0..3 {
            wait(500, vcx);
            key("escape", true, vcx);
        }
        assert_eq!(others.get(), 0, "its repeats");
        if is_told {
            vcx.update(|_, cx| key_up("escape", cx));
        } else {
            wait(2_000, vcx);
        }
        key("escape", false, vcx);
        assert_eq!(others.get(), 1, "the next one, told: {is_told}");
    }
}

/// Let go just after another window of ours came to the front, before anybody looked:
/// that was taken away.
#[gpui_kit::test]
fn a_key_let_go_in_another_window_sends_nothing(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = in_a_call(cx);
    vcx.update(|window, _| window.activate_window());
    redraw(vcx);
    goes_down(L, DICTATE, vcx);
    wait(900, vcx);
    vcx.deactivate_window();
    goes_up(L, vcx);
    assert_eq!(ends(&daemon), ["discard"]);
}

/// Nor one let go just after its window was closed: the call goes on without that, and
/// a dictation is over.
#[gpui_kit::test]
fn a_key_let_go_after_its_window_closed_sends_nothing(cx: &mut TestAppContext) {
    for in_call in [true, false] {
        let (daemon, _, view, vcx) = match in_call {
            true => with_a_call(cx),
            false => in_a_chat(cx),
        };
        let _asked = daemon.hold::<methods::DictationStatus>();
        vcx.update(|window, _| window.activate_window());
        redraw(vcx);
        goes_down(L, DICTATE, vcx);
        wait(900, vcx);
        vcx.update(|window, _| window.remove_window());
        // Before anybody looks.
        let said = keys::hear(KeyEvent::Up { key: L }).says.expect("its hold");
        let cx = &mut vcx.cx;
        cx.update(|cx| {
            assert!(is_held(cx), "in a call: {in_call}");
            told(said, cx);
        });
        cx.run_until_parked();
        assert!(!cx.update(|cx| is_held(cx)));
        if in_call {
            assert_eq!(ends(&daemon), ["discard"]);
        } else {
            let composer = view.read_with(cx, |v, cx| v.chat_pane.read(cx).composer.clone());
            let (listens, taken) =
                composer.read_with(cx, |c, cx| (c.dictating(cx), c.dictation_taken));
            assert_eq!((listens, taken), (false, true));
        }
    }
}

/// A dictation that reached its limit still is held while its words are on their way:
/// taken away then, they aren't sent.
#[gpui_kit::test]
fn a_dictation_at_its_limit_still_is_held(cx: &mut TestAppContext) {
    let (daemon, _, view, vcx) = in_a_chat(cx);
    let _asked = daemon.hold::<methods::DictationStatus>();
    vcx.update(|window, _| window.activate_window());
    redraw(vcx);
    goes_down(L, DICTATE, vcx);
    let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
    let store = composer.read_with(vcx, |c, _| c.dictation.clone()).unwrap();
    store.update(vcx, |d, _| {
        d.phase = crate::stores::dictation::Phase::Transcribing
    });
    wait(300, vcx);
    assert!(vcx.update(|_, cx| is_held(cx)));
    vcx.deactivate_window();
    wait(200, vcx);
    assert!(!vcx.update(|_, cx| is_held(cx)));
    assert!(dictates(&view, vcx), "its words still come");
    assert!(composer.read_with(vcx, |c, _| c.dictation_taken));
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
        v.chat_pane.read(cx).composer.read(cx).dictating(cx)
    });
    assert!(!listens);
}

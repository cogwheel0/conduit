//! Esc closes the Live Updates popover wherever the keyboard is in the main
//! window, after the sidebar's search has taken its Esc and before a running
//! answer's Stop; another key bound to Stop Generating goes past it.

use gpui_kit::{FocusHandle, KeyBinding};

use super::*;
use crate::actions::StopGenerating;
use crate::views::main_window::MainWindow;
use crate::views::main_window::chat_menu_tests::{bench, chats};
use crate::views::main_window::note_stop_tests::{chat_stops, read_aloud};

/// The main window on a chat whose realtime socket has been down long
/// enough for Live Updates to show, its popover open; Esc and ⌘. stand for
/// Stop Generating, with an answer read aloud to stop.
fn opened(
    cx: &mut TestAppContext,
) -> (
    Stores,
    Entity<MainWindow>,
    FakeDaemon,
    &mut VisualTestContext,
) {
    let daemon = chats();
    let (stores, main, vcx) = bench(&daemon, cx);
    vcx.cx.update(|cx| {
        cx.bind_keys([
            KeyBinding::new("escape", StopGenerating, None),
            KeyBinding::new("cmd-.", StopGenerating, None),
        ]);
    });
    read_aloud(&daemon, &stores, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    stores.app_settings.update(vcx, |s, cx| {
        s.health = Some(
            serde_json::from_value(serde_json::json!({"available": true, "connected": false}))
                .unwrap(),
        );
        cx.notify();
    });
    pane(&main, vcx).update(vcx, |p, cx| {
        let since = std::time::Instant::now() - crate::views::chat::live_connection::SHOW_AFTER;
        p.live_down_since = Some(since);
        p.live_anchor = Some(gpui_kit::point(gpui_kit::px(900.), gpui_kit::px(20.)));
        cx.notify();
    });
    vcx.run_until_parked();
    assert!(open(&main, vcx), "Live Updates did not open");
    (stores, main, daemon, vcx)
}

fn pane(main: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> Entity<ChatPane> {
    main.read_with(vcx, |m, _| m.chat_pane.clone())
}

fn open(main: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> bool {
    let pane = pane(main, vcx);
    pane.read_with(vcx, |p, _| p.live_drawn && p.live_anchor.is_some())
}

fn focused(vcx: &mut VisualTestContext) -> Option<FocusHandle> {
    vcx.update(|window, cx| window.focused(cx))
}

fn press(keys: &str, vcx: &mut VisualTestContext) {
    vcx.simulate_keystrokes(keys);
    vcx.run_until_parked();
}

/// From the message field: Esc closes it, the field keeps the keyboard.
#[gpui_kit::test]
fn escape_from_the_message_field_closes_live_updates(cx: &mut TestAppContext) {
    let (_, main, _, vcx) = opened(cx);
    main.update_in(vcx, |m, window, cx| {
        m.chat_pane.update(cx, |p, cx| p.focus_composer(window, cx))
    });
    vcx.run_until_parked();
    let before = focused(vcx);
    assert!(before.is_some(), "the message field has no focus");
    press("escape", vcx);
    assert!(!open(&main, vcx), "Esc left Live Updates open");
    assert_eq!(focused(vcx), before, "focus moved");
}

/// From the sidebar's list: Esc closes it, the list keeps the keyboard.
#[gpui_kit::test]
fn escape_from_the_sidebar_closes_live_updates(cx: &mut TestAppContext) {
    let (_, main, _, vcx) = opened(cx);
    let sidebar = main.read_with(vcx, |m, _| m.sidebar.clone());
    sidebar.update_in(vcx, |s, window, cx| s.focus_list(window, cx));
    vcx.run_until_parked();
    let before = focused(vcx);
    assert!(before.is_some(), "the sidebar has no focus");
    press("escape", vcx);
    assert!(!open(&main, vcx), "Esc left Live Updates open");
    assert_eq!(focused(vcx), before, "focus moved");
}

/// In the sidebar's search, Esc clears the search first, as it does
/// without Live Updates, which stays open for a later Esc.
#[gpui_kit::test]
fn the_sidebar_search_takes_escape_before_live_updates(cx: &mut TestAppContext) {
    let (stores, main, daemon, vcx) = opened(cx);
    let sidebar = main.read_with(vcx, |m, _| m.sidebar.clone());
    sidebar.update_in(vcx, |s, window, cx| {
        s.focus_search(window, cx);
        s.search_for("tide", window, cx);
    });
    vcx.run_until_parked();
    press("escape", vcx);
    assert!(
        !stores.chat_list.read_with(vcx, |c, _| c.is_searching()),
        "Esc did not clear the search"
    );
    assert!(
        open(&main, vcx),
        "Esc closed Live Updates before the search"
    );
    assert_eq!(
        chat_stops(&daemon),
        0,
        "Esc in the search stopped the answer"
    );
}

/// With an answer running: the first Esc closes Live Updates and stops
/// nothing; the next stops the answer.
#[gpui_kit::test]
fn escape_closes_live_updates_before_it_stops_an_answer(cx: &mut TestAppContext) {
    let (_, main, daemon, vcx) = opened(cx);
    press("escape", vcx);
    assert!(!open(&main, vcx), "Esc left Live Updates open");
    assert_eq!(chat_stops(&daemon), 0, "the first Esc stopped the answer");
    press("escape", vcx);
    assert_eq!(
        chat_stops(&daemon),
        1,
        "the second Esc did not stop the answer"
    );
}

/// Another key bound to Stop Generating stops the answer on its first press
/// and leaves Live Updates open.
#[gpui_kit::test]
fn a_rebound_stop_generating_goes_past_live_updates(cx: &mut TestAppContext) {
    let (_, main, daemon, vcx) = opened(cx);
    press("cmd-.", vcx);
    assert_eq!(chat_stops(&daemon), 1, "⌘. did not stop the answer");
    assert!(open(&main, vcx), "⌘. closed Live Updates");
}

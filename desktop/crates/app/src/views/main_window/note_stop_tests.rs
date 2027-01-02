//! Stop Generating (Esc) while a note is enhanced.

use conduit_protocol::{NoteResult, methods};
use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::chat_menu_tests::redraw;
use super::*;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::notes::pane::{AiAction, NotePane, tests::bench::detail};

/// The main window with a note shown, and how often the app was asked to stop a chat's
/// answer.
fn on_a_note<'a>(
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (
    Entity<MainWindow>,
    Entity<NotePane>,
    std::rc::Rc<std::cell::Cell<u32>>,
    &'a mut VisualTestContext,
) {
    daemon.returns::<methods::NotesGet>(NoteResult {
        note: Some(detail("n1", "main", "Ridge at dawn")),
    });
    daemon.on::<methods::NotesEnhance>(|_| {
        Ok(serde_json::json!({ "ops": [{ "insert": "Better words\n" }] }))
    });
    let (stores, main, vcx) = super::chat_menu_tests::bench(daemon, cx);
    let passed = std::rc::Rc::new(std::cell::Cell::new(0));
    vcx.update(|_, cx| {
        let passed = passed.clone();
        cx.on_action(move |_: &StopGenerating, _| passed.set(passed.get() + 1));
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let note = main.read_with(vcx, |m, cx| {
        let notes = m.area_pane.read(cx).notes.clone();
        notes.read(cx).note_pane().cloned().expect("the note shown")
    });
    (main, note, passed, vcx)
}

/// Esc itself, by the app's own keys: with the caret in the locked text, and with the
/// keyboard in the sidebar's list. The model hasn't answered yet.
#[gpui_kit::test]
fn the_esc_key_stops_the_enhancement(cx: &mut TestAppContext) {
    for in_sidebar in [false, true] {
        let daemon = FakeDaemon::new();
        let (main, note, passed, vcx) = on_a_note(&daemon, cx);
        vcx.update(|window, cx| {
            crate::menus::bind_keys(&crate::keymap::Keymap::default(), cx);
            window.activate_window();
        });
        let focus = match in_sidebar {
            true => main.read_with(vcx, |m, cx| m.sidebar.read(cx).list_focus.clone()),
            false => note.read_with(vcx, |n, cx| n.editor.read(cx).focus_handle(cx)),
        };
        vcx.update(|window, cx| window.focus(&focus, cx));
        let _model = daemon.hold::<methods::NotesEnhance>();
        note.update_in(vcx, |n, window, cx| n.enhance(window, cx));
        redraw(vcx);
        assert_eq!(note.read_with(vcx, |n, _| n.ai), Some(AiAction::Enhance));
        assert!(
            vcx.update(|window, _| focus.is_focused(window)),
            "{in_sidebar}"
        );
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        let stopped = note.read_with(vcx, |n, _| n.ai.is_none() && n.editable());
        assert!(stopped, "in the sidebar: {in_sidebar}");
        assert_eq!(passed.get(), 0, "taken by the note");
    }
}

/// Wherever the keyboard is, the note takes it while it is enhanced, and only then.
#[gpui_kit::test]
fn esc_stops_the_enhancement_of_the_note_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (_main, note, passed, vcx) = on_a_note(&daemon, cx);
    vcx.dispatch_action(StopGenerating);
    assert_eq!(passed.get(), 1, "nothing to stop in the note");

    let model = daemon.hold::<methods::NotesEnhance>();
    note.update_in(vcx, |n, window, cx| n.enhance(window, cx));
    vcx.run_until_parked();
    assert!(note.read_with(vcx, |n, _| n.ai.is_some()));
    vcx.dispatch_action(StopGenerating);
    drop(model);
    vcx.run_until_parked();
    assert_eq!(passed.get(), 1, "taken by the note");
    note.read_with(vcx, |n, cx| {
        assert!(n.ai.is_none() && n.editable());
        assert_eq!(n.editor.read(cx).doc.plain_text(), "Ridge at dawn");
    });
}

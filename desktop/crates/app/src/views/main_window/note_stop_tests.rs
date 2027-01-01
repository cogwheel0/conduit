//! Stop Generating (Esc) while a note is enhanced.

use conduit_protocol::{NoteResult, methods};
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::notes::pane::tests::bench::detail;

/// Wherever the keyboard is, the note takes it while it is enhanced, and only then.
#[gpui_kit::test]
fn esc_stops_the_enhancement_of_the_note_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::NotesGet>(NoteResult {
        note: Some(detail("n1", "main", "Ridge at dawn")),
    });
    daemon.on::<methods::NotesEnhance>(|_| {
        Ok(serde_json::json!({ "ops": [{ "insert": "Better words\n" }] }))
    });
    let (stores, main, vcx) = super::chat_menu_tests::bench(&daemon, cx);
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

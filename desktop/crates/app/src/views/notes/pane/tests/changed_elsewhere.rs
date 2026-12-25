//! A note changed elsewhere while it is open here.

use std::sync::{Arc, Mutex};

use conduit_protocol::NoteResult;
use gpui_kit::{TestAppContext, VisualTestContext};

use super::*;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::notes::doc::Pos;

const WEB: &str = "Ridge at dawn, says the web";

/// What the store holds of the note: saves go there, and `changed` puts the
/// web's text there and tells the pane.
struct Stored(Arc<Mutex<NoteDetail>>);

impl Stored {
    fn of(daemon: &FakeDaemon) -> Self {
        let note = Arc::new(Mutex::new(bench::detail("n1", "main", "Ridge at dawn")));
        let read = note.clone();
        daemon.on::<methods::NotesGet>(move |_| {
            let note = Some(read.lock().unwrap().clone());
            Ok(serde_json::to_value(NoteResult { note }).unwrap())
        });
        let write = note.clone();
        daemon.on::<methods::NotesSave>(move |p| {
            let mut note = write.lock().unwrap();
            note.ops = p["ops"].as_array().unwrap().clone();
            note.summary.title = p["title"].as_str().unwrap().into();
            Ok(serde_json::to_value(&*note).unwrap())
        });
        Self(note)
    }

    fn changed(&self, ops: Vec<Value>, pane: &Entity<NotePane>, vcx: &mut VisualTestContext) {
        self.0.lock().unwrap().ops = ops;
        pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
        vcx.run_until_parked();
    }
}

fn text_ops(text: &str) -> Vec<Value> {
    vec![serde_json::json!({ "insert": format!("{text}\n") })]
}

fn wait(vcx: &mut VisualTestContext, time: Duration) {
    vcx.executor().advance_clock(time);
    vcx.run_until_parked();
}

fn write(pane: &Entity<NotePane>, text: &str, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text(text, cx))
    });
    vcx.run_until_parked();
}

/// The text shown, and where its caret is.
fn shown(pane: &Entity<NotePane>, vcx: &mut VisualTestContext) -> (String, Pos) {
    let caret = pane.read_with(vcx, |p, cx| p.editor.read(cx).selection().head);
    (bench::text(pane, vcx), caret)
}

/// Somebody who writes keeps their text and caret. Written on in, the note is
/// saved over what it shows, not over what it never showed; after the rest it
/// shows what is stored.
#[gpui_kit::test]
fn a_page_being_written_in_stays_until_it_rests(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    write(&pane, "Cairn ", vcx);
    wait(vcx, SAVE_DELAY);
    let before = shown(&pane, vcx);
    let mine = stored.0.lock().unwrap().ops.clone();
    wait(vcx, Duration::from_secs(2));
    stored.changed(text_ops(WEB), &pane, vcx);
    wait(vcx, Duration::from_secs(2));
    assert_eq!(shown(&pane, vcx), before, "changed under the caret");

    write(&pane, "and moss ", vcx);
    wait(vcx, SAVE_DELAY);
    let last = daemon.calls::<methods::NotesSave>().pop().unwrap();
    assert!(
        last["ops"].to_string().contains("Cairn and moss "),
        "{last}"
    );
    assert_eq!(last["baseOps"], Value::from(mine), "names what it showed");

    stored.changed(text_ops(WEB), &pane, vcx);
    wait(vcx, NOTE_REST - SAVE_DELAY - Duration::from_millis(1));
    assert!(bench::text(&pane, vcx).contains("Cairn and moss "));
    wait(vcx, Duration::from_secs(2));
    assert_eq!(bench::text(&pane, vcx), WEB);
}

/// The title is written in as the text is, and rests with it.
#[gpui_kit::test]
fn a_title_being_written_stays_until_it_rests(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    let title = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.title.read(cx).value().to_string())
    };
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
    });
    vcx.simulate_keystrokes("end");
    vcx.simulate_input(" two");
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    stored.0.lock().unwrap().summary.title = "Web log".into();
    stored.changed(text_ops("Ridge at dawn"), &pane, vcx);
    assert_eq!(title(vcx), "Trail log two");
    wait(vcx, NOTE_REST);
    assert_eq!(title(vcx), "Web log");
}

/// Nothing was written here: the other text shows at once.
#[gpui_kit::test]
fn a_page_only_read_shows_the_change_at_once(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    stored.changed(text_ops(WEB), &pane, vcx);
    assert_eq!(bench::text(&pane, vcx), WEB);
}

/// Another app comes to the front: what is unsaved goes at once, and the text
/// is not replaced for it.
#[gpui_kit::test]
fn a_window_left_saves_and_keeps_the_text(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    write(&pane, "Cairn ", vcx);
    let before = shown(&pane, vcx);
    vcx.deactivate_window();
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    wait(vcx, Duration::from_secs(2));
    stored.changed(text_ops(WEB), &pane, vcx);
    assert_eq!(shown(&pane, vcx), before);
}

/// The note is left within the rest and opened again: it shows what is stored,
/// and leaving sent nothing over it.
#[gpui_kit::test]
fn a_note_left_within_the_rest_opens_as_stored(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    write(&pane, "Cairn ", vcx);
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    stored.changed(text_ops(WEB), &pane, vcx);
    drop(pane);
    for item in [AreaItem::AllNotes, AreaItem::Note("n1".into())] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    }
    let pane = bench::pane(&area, vcx);
    assert_eq!(bench::text(&pane, vcx), WEB);
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
}

/// A recording attached meanwhile shows at once, and its card is no edit: it
/// is not saved over the other text.
#[gpui_kit::test]
fn a_file_attached_while_writing_shows_and_saves_nothing(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    write(&pane, "Cairn ", vcx);
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    let mut ops = text_ops(WEB);
    ops.push(serde_json::json!({
        "insert": "tide.wav",
        "attributes": { "link": "/api/v1/files/f1/content" }
    }));
    ops.push(serde_json::json!({ "insert": "\n" }));
    stored.changed(ops, &pane, vcx);
    let cards = pane.read_with(vcx, |p, cx| p.editor.read(cx).cards().len());
    assert_eq!(cards, 1);
    assert!(bench::text(&pane, vcx).contains("Cairn "));
    wait(vcx, Duration::from_secs(5));
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
}

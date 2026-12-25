//! A note changed elsewhere while it is open here.

use std::sync::atomic::{AtomicBool, Ordering};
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
        let away = AtomicBool::new(true);
        daemon.on::<methods::NotesGet>(move |p| {
            // Out of reach when it is asked after first.
            if p["id"] == "away" && away.swap(false, Ordering::Relaxed) {
                return Err(conduit_daemon::protocol::error("network", "away"));
            }
            let note = match p["id"].as_str().unwrap() {
                "n1" => Some(read.lock().unwrap().clone()),
                // Made here, and on the server since.
                "local:c1" => Some(bench::detail("c1", "main", "Kept")),
                "gone" => None,
                id => Some(bench::detail(id, "main", "Kept")),
            };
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

    fn has_copy(&self, id: Option<&str>) {
        self.0.lock().unwrap().conflict_copy_id = id.map(Into::into);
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

fn says_copy(pane: &Entity<NotePane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, _| p.copy_shown())
}

/// Both sides changed the note, and the copy that comes of it is told once the
/// text shown is the stored one: after the rest, or as the note is written on.
#[gpui_kit::test]
fn a_copy_that_comes_while_the_note_is_open_is_told(cx: &mut TestAppContext) {
    use crate::stores::navigation::{AreaItem, Selection};
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    write(&pane, "Cairn ", vcx);
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    assert!(!says_copy(&pane, vcx));
    stored.has_copy(Some("c5"));
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(!says_copy(&pane, vcx), "it holds the very text shown");
    wait(vcx, NOTE_REST);
    assert_eq!(bench::text(&pane, vcx), WEB);
    assert!(says_copy(&pane, vcx));

    pane.update(vcx, |p, cx| p.dismiss_copy(cx));
    stored.changed(text_ops("Ridge at dusk"), &pane, vcx);
    assert!(!says_copy(&pane, vcx), "told twice");

    stored.has_copy(Some("c6"));
    write(&pane, "Moss ", vcx);
    wait(vcx, SAVE_DELAY);
    assert!(says_copy(&pane, vcx));
    pane.update(vcx, |p, cx| p.open_copy(cx));
    vcx.run_until_parked();
    assert_eq!(
        stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone()),
        Selection::Area(AreaItem::Note("c6".into()))
    );
}

/// Another id for the copy is no new copy when the one before goes by it now, or
/// is gone and an older one is named.
#[gpui_kit::test]
fn only_a_new_copy_is_told(cx: &mut TestAppContext) {
    for (at_opening, later, told) in [
        (Some("c0"), Some("c0"), false),
        (Some("local:c1"), Some("c1"), false),
        (Some("local:c1"), Some("local:c2"), true),
        (Some("c0"), Some("local:c2"), true),
        (Some("gone"), Some("c0"), false),
        (None, Some("local:c2"), true),
        (Some("c0"), None, false),
    ] {
        let (daemon, _stores, area, vcx) = bench::open(cx);
        let stored = Stored::of(&daemon);
        stored.has_copy(at_opening);
        let pane = bench::pane(&area, vcx);
        pane.update_in(vcx, |p, window, cx| {
            p.copy = ConflictCopy::default();
            p.open_page(None, window, cx)
        });
        vcx.run_until_parked();
        assert!(!says_copy(&pane, vcx), "an old copy: {at_opening:?}");
        stored.has_copy(later);
        stored.changed(text_ops(WEB), &pane, vcx);
        assert_eq!(says_copy(&pane, vcx), told, "{at_opening:?} to {later:?}");
    }
}

/// The line stays while the copy it tells of gets the server's id, and opens it
/// there. It goes with the copy.
#[gpui_kit::test]
fn the_line_follows_its_copy(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    for (id, told) in [(Some("local:c1"), true), (Some("c1"), true), (None, false)] {
        stored.has_copy(id);
        stored.changed(text_ops(WEB), &pane, vcx);
        assert_eq!(says_copy(&pane, vcx), told, "{id:?}");
        assert_eq!(pane.read_with(vcx, |p, _| p.copy.id.clone()).as_deref(), id);
    }
}

/// Asking after the copy named before is no opening of it, and Open Copy opens
/// the newest meanwhile. Without an answer it is asked again.
#[gpui_kit::test]
fn the_newest_copy_opens_before_the_older_is_known(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    let id = |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, _| p.copy.id.clone());
    stored.has_copy(Some("away"));
    stored.changed(text_ops(WEB), &pane, vcx);
    pane.update(vcx, |p, cx| p.dismiss_copy(cx));

    let answer = daemon.hold_one::<methods::NotesGet>(1);
    stored.has_copy(Some("c6"));
    stored.changed(text_ops(WEB), &pane, vcx);
    let asked = daemon.calls::<methods::NotesGet>();
    let [.., of_note, of_copy] = asked.as_slice() else {
        panic!("not asked after: {asked:?}")
    };
    assert_eq!(
        (&of_note["id"], &of_note["peek"]),
        (&"n1".into(), &false.into())
    );
    assert_eq!(
        (&of_copy["id"], &of_copy["peek"]),
        (&"away".into(), &true.into())
    );
    assert_eq!(id(vcx).as_deref(), Some("c6"));
    answer.release();
    vcx.run_until_parked();
    assert_eq!(id(vcx).as_deref(), Some("c6"));
    assert!(!says_copy(&pane, vcx), "told without an answer");

    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(says_copy(&pane, vcx), "never told");
}

/// Leaving the note takes the line away, also when its pane is kept for a save
/// still out and shown again.
#[gpui_kit::test]
fn a_note_shown_again_has_no_old_line(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    stored.has_copy(Some("c5"));
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(says_copy(&pane, vcx));
    let save = daemon.hold::<methods::NotesSave>();
    write(&pane, "Cairn ", vcx);
    for item in [AreaItem::AllNotes, AreaItem::Note("n1".into())] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    }
    assert_eq!(bench::pane(&area, vcx), pane, "a pane of its own");
    assert!(!says_copy(&pane, vcx));
    drop(save);
    vcx.run_until_parked();
    assert!(!says_copy(&pane, vcx));
}

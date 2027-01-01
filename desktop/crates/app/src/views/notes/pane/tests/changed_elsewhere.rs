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
        daemon.on::<methods::NotesGet>(move |p| {
            let note = match p["id"].as_str().unwrap() {
                "n1" => read.lock().unwrap().clone(),
                id => bench::detail(id, "main", "Kept"),
            };
            Ok(serde_json::to_value(NoteResult { note: Some(note) }).unwrap())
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

    /// The copy left that was filled last, and when; the last fill of any is
    /// `newest`.
    fn has_copy(&self, copy: Option<(&str, i64)>, newest: i64) {
        let mut note = self.0.lock().unwrap();
        note.conflict_copy_id = copy.map(|c| c.0.into());
        note.conflict_copy_fill = copy.map(|c| c.1);
        note.conflict_fills = Some(newest);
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
    assert!(!says_shown_in_copy(&pane, vcx), "in no copy");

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

/// Whether the footer says, in place of "Saved", that the copy has the text shown.
fn says_shown_in_copy(pane: &Entity<NotePane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, _| p.save == SaveState::Saved && p.copy.holds_shown)
}

fn says_copy(pane: &Entity<NotePane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, _| p.copy.shown())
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
    stored.has_copy(Some(("c5", 6)), 6);
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(!says_copy(&pane, vcx), "it holds the very text shown");
    assert!(says_shown_in_copy(&pane, vcx));
    let before = shown(&pane, vcx);
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(says_shown_in_copy(&pane, vcx), "asked once more");
    assert_eq!(shown(&pane, vcx), before);
    // A new title says nothing of the text.
    pane.update_in(vcx, |p, window, cx| {
        p.title
            .update(cx, |t, cx| t.set_value("Trail log two", window, cx));
        p.edited(cx)
    });
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    assert_eq!(stored.0.lock().unwrap().summary.title, "Trail log two");
    assert!(says_shown_in_copy(&pane, vcx), "a title alone was saved");
    assert!(!says_copy(&pane, vcx));
    stored.has_copy(None, 6);
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(!says_shown_in_copy(&pane, vcx), "the copy was deleted");
    stored.has_copy(Some(("c5", 6)), 6);
    stored.changed(text_ops(WEB), &pane, vcx);
    assert!(says_shown_in_copy(&pane, vcx), "filled once more");
    wait(vcx, NOTE_REST);
    assert_eq!(bench::text(&pane, vcx), WEB);
    assert!(says_copy(&pane, vcx));
    assert!(!says_shown_in_copy(&pane, vcx));

    pane.update(vcx, |p, cx| p.dismiss_copy(cx));
    stored.changed(text_ops("Ridge at dusk"), &pane, vcx);
    assert!(!says_copy(&pane, vcx), "told twice");

    stored.has_copy(Some(("c6", 7)), 7);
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

/// The line is about a text that went into the copy named since the note opened
/// (its last fill was 5) or since the line was dismissed, whatever the copy's
/// id does.
#[gpui_kit::test]
fn the_line_is_about_fills_not_yet_told(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    for (what, copy, newest, told) in [
        ("an old one", Some(("c0", 5)), 5, false),
        ("back after a refused deletion", Some(("c4", 4)), 5, false),
        ("a new one", Some(("local:c1", 6)), 6, true),
        ("it got the server's id", Some(("c1", 6)), 6, true),
        ("deleted, an old one is left", Some(("c0", 5)), 6, false),
        (
            "deleted, and one filled since",
            Some(("local:c2", 7)),
            7,
            true,
        ),
        ("another note's copy", Some(("local:c2", 7)), 8, true),
        ("none left", None, 8, false),
    ] {
        stored.has_copy(copy, newest);
        stored.changed(text_ops(WEB), &pane, vcx);
        assert_eq!(says_copy(&pane, vcx), told, "{what}");
        let id = pane.read_with(vcx, |p, _| p.copy.id.clone());
        assert_eq!(id.as_deref(), copy.map(|c| c.0), "{what}");
    }
    for (what, fill, told) in [
        ("a new one", 9, true),
        ("the same one, dismissed", 9, false),
        ("the same one, filled again", 10, true),
    ] {
        if !told {
            pane.update(vcx, |p, cx| p.dismiss_copy(cx));
        }
        stored.has_copy(Some(("local:c3", fill)), fill);
        stored.changed(text_ops(WEB), &pane, vcx);
        assert_eq!(says_copy(&pane, vcx), told, "{what}");
    }
}

/// While the page rests, a line that shows goes with its copy. A copy filled then has
/// the very text shown, and is told of once the other one shows.
#[gpui_kit::test]
fn a_line_that_shows_follows_its_copy_during_the_rest(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    stored.has_copy(Some(("c5", 6)), 6);
    write(&pane, "Cairn ", vcx);
    wait(vcx, SAVE_DELAY + Duration::from_secs(2));
    assert!(says_copy(&pane, vcx));
    for (copy, newest, told, holds) in [
        (Some(("c5", 6)), 6, true, false),
        (Some(("c6", 7)), 7, false, true),
        (None, 7, false, false),
        (Some(("c7", 8)), 8, false, true),
    ] {
        stored.has_copy(copy, newest);
        stored.changed(text_ops(WEB), &pane, vcx);
        assert_eq!(says_copy(&pane, vcx), told, "{copy:?}");
        assert_eq!(says_shown_in_copy(&pane, vcx), holds, "{copy:?}");
        assert_eq!(bench::text(&pane, vcx), "Cairn Ridge at dawn");
    }
    wait(vcx, NOTE_REST);
    assert!(says_copy(&pane, vcx));
}

/// A change that comes while a save is out is looked at after it, also when
/// nobody has written for a while.
#[gpui_kit::test]
fn a_change_during_a_long_save_is_not_dropped(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    let save = daemon.hold::<methods::NotesSave>();
    write(&pane, "Cairn ", vcx);
    wait(vcx, NOTE_REST + Duration::from_secs(1));
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    drop(save);
    vcx.run_until_parked();
    assert!(!says_copy(&pane, vcx));
    // As it is once the save was answered.
    stored.0.lock().unwrap().ops = text_ops(WEB);
    stored.has_copy(Some(("c5", 6)), 6);
    wait(vcx, Duration::from_secs(1));
    wait(vcx, Duration::from_secs(2));
    assert_eq!(bench::text(&pane, vcx), WEB);
    assert!(says_copy(&pane, vcx));
}

/// Leaving the note takes the line away, also when its pane is kept for a save
/// still out and shown again.
#[gpui_kit::test]
fn a_note_shown_again_has_no_old_line(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let stored = Stored::of(&daemon);
    stored.has_copy(Some(("c5", 6)), 6);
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

/// Offline, a note this computer does not hold is not called missing: it opens
/// once the network is back.
#[gpui_kit::test]
fn a_note_not_here_opens_once_its_server_is_reached(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesGet>(|_| {
        Err(conduit_daemon::protocol::error("net.offline", "not stored"))
    });
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(crate::stores::navigation::AreaItem::Note("n2".into()), cx)
    });
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let load = |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, _| p.load.clone());
    assert_eq!(load(vcx), Load::NotHere);

    let _stored = Stored::of(&daemon);
    crate::stores::event_tests::offline_then_online(&stores, vcx);
    assert_eq!(load(vcx), Load::Ready);
    assert_eq!(bench::text(&pane, vcx), "Kept");
}

/// Deleted elsewhere, with words from here that never got there: conduitd
/// answers with the copy that is left, and the pane goes on in it and says so.
#[gpui_kit::test]
fn a_note_deleted_elsewhere_goes_on_in_what_is_left_of_it(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesGet>(move |_| {
        let mut left = bench::detail("local:c1", "main", "Ridge at dawn");
        left.recovered_from = Some("n1".into());
        Ok(serde_json::to_value(NoteResult { note: Some(left) }).unwrap())
    });
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    pane.read_with(vcx, |p, _| {
        assert_eq!(p.note_id(), "local:c1");
        assert!(p.recovered);
    });
}

/// Shown as it is stored, the server then says that the account may not read it any
/// more: it closes. Any other failure leaves it.
#[gpui_kit::test]
fn a_note_that_may_not_be_read_any_more_closes(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    for (code, closes) in [("rpc.timeout", false), ("rpc.unauthorized", true)] {
        daemon.on::<methods::NotesGet>(move |_| {
            Err(conduit_daemon::protocol::error(code, "refused"))
        });
        pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
        vcx.run_until_parked();
        let closed = pane.read_with(vcx, |p, _| p.load == Load::NoAccess);
        assert_eq!(closed, closes, "{code}");
    }
}

/// So it does where something was typed and taken back meanwhile. Words that are saved
/// nowhere stay, with what can be done with them.
#[gpui_kit::test]
fn words_typed_before_a_note_may_not_be_read_stay(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let refused = || {
        Err(conduit_daemon::protocol::error(
            "rpc.unauthorized",
            "refused",
        ))
    };
    for taken_back in [false, true] {
        pane.update(vcx, |p, cx| {
            p.refused = None;
            p.editor.update(cx, |e, cx| e.set_read_only(false, cx));
        });
        daemon.once::<methods::NotesGet>(refused());
        let held = daemon.hold::<methods::NotesGet>();
        pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
        write(&pane, "Cairn ", vcx);
        if taken_back {
            pane.update(vcx, |p, cx| p.editor.update(cx, |e, cx| e.undo(cx)));
        }
        assert_eq!(pane.read_with(vcx, |p, cx| p.dirty(cx)), !taken_back);
        drop(held);
        vcx.run_until_parked();
        let closed = pane.read_with(vcx, |p, _| p.load == Load::NoAccess);
        assert_eq!(closed, taken_back);
        if !taken_back {
            assert!(pane.read_with(vcx, |p, _| p.refused == Some(Refusal::ReadOnly)));
            assert!(bench::text(&pane, vcx).contains("Cairn "));
            wait(vcx, SAVE_DELAY);
            assert_eq!(daemon.calls::<methods::NotesSave>().len(), 0);
            pane.update(vcx, |p, cx| {
                p.editor.update(cx, |e, cx| {
                    e.set_read_only(false, cx);
                    e.undo(cx)
                })
            });
            vcx.run_until_parked();
        }
    }
}

/// A dictation under way then ends first: its last words stay with the choices, and
/// without any the note closes.
#[gpui_kit::test]
fn a_dictation_ends_before_a_note_that_may_not_be_read_closes(cx: &mut TestAppContext) {
    for heard in [false, true] {
        let (daemon, _stores, area, vcx) = bench::open(cx);
        let pane = bench::pane(&area, vcx);
        let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
        daemon.on::<methods::NotesGet>(|_| {
            Err(conduit_daemon::protocol::error(
                "rpc.unauthorized",
                "refused",
            ))
        });
        let held = daemon.hold::<methods::NotesGet>();
        pane.update(vcx, |p, cx| {
            p.changed_elsewhere(cx);
            p.run = Some(DictationRun {
                anchor: 0,
                len: 0,
                started: false,
                revision: p.editor.read(cx).revision(),
            });
        });
        drop(held);
        vcx.run_until_parked();
        let closed =
            |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, _| p.load == Load::NoAccess);
        assert!(!closed(vcx), "it waits for the last words");
        dictation.update(vcx, |_, cx| {
            if heard {
                cx.emit(DictationEvent::Text {
                    text: "Cairn".into(),
                    done: true,
                });
            }
        });
        wait(vcx, SAVE_DELAY);
        assert_eq!(daemon.calls::<methods::NotesSave>().len(), 0);
        dictation.update(vcx, |_, cx| {
            cx.emit(DictationEvent::Ended { restore: false })
        });
        vcx.run_until_parked();
        assert_eq!(closed(vcx), !heard);
        if heard {
            assert!(pane.read_with(vcx, |p, _| p.refused == Some(Refusal::ReadOnly)));
            assert!(bench::text(&pane, vcx).contains("Cairn"));
        }
    }
}

/// A change that comes while somebody dictates, or whose text does, waits for the end of
/// that, also where no word was heard.
#[gpui_kit::test]
fn a_change_during_a_dictation_shows_after_it(cx: &mut TestAppContext) {
    for asked_before in [true, false] {
        let (daemon, _stores, area, vcx) = bench::open(cx);
        let pane = bench::pane(&area, vcx);
        let stored = Stored::of(&daemon);
        stored.0.lock().unwrap().ops = text_ops(WEB);
        let read = asked_before.then(|| {
            let read = daemon.hold::<methods::NotesGet>();
            pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
            read
        });
        pane.update(vcx, |p, cx| {
            p.run = Some(DictationRun {
                anchor: 0,
                len: 0,
                started: false,
                revision: p.editor.read(cx).revision(),
            });
            p.changed_elsewhere(cx);
        });
        drop(read);
        vcx.run_until_parked();
        assert_eq!(bench::text(&pane, vcx), "Ridge at dawn");
        let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
        dictation.update(vcx, |_, cx| {
            cx.emit(DictationEvent::Ended { restore: true })
        });
        vcx.run_until_parked();
        assert_eq!(bench::text(&pane, vcx), WEB, "asked before: {asked_before}");
    }
}

/// Words that were stored before the server could refuse them, and the page
/// read again without the right to edit: what to do with them is offered at
/// once, and again each time the note is open.
#[gpui_kit::test]
fn words_the_server_never_gets_are_offered_back(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let stored = Stored::of(&daemon);
    let pane = bench::pane(&area, vcx);
    write(&pane, "Cairn ", vcx);
    pane.update(vcx, |p, cx| p.save_now(cx));
    vcx.run_until_parked();
    assert!(pane.read_with(vcx, |p, _| p.refused.is_none()));

    let ops = {
        let mut note = stored.0.lock().unwrap();
        note.summary.can_edit = false;
        note.unsent_draft = true;
        note.ops.clone()
    };
    // Not only once the page has rested: it would say Saved until then.
    let caret = shown(&pane, vcx).1;
    stored.changed(ops.clone(), &pane, vcx);
    wait(vcx, Duration::from_secs(2));
    assert_eq!(shown(&pane, vcx).1, caret);
    assert_eq!(pane.read_with(vcx, |p, _| p.save), SaveState::Failed);
    let offered = |pane: &Entity<NotePane>, vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            p.refused == Some(Refusal::ReadOnly) && p.editor.read(cx).is_read_only()
        })
    };
    assert!(offered(&pane, vcx));
    assert!(bench::text(&pane, vcx).contains("Cairn"));
    wait(vcx, NOTE_REST);

    // Left and opened again: stored, so nobody is asked on the way out.
    drop(pane);
    for item in [AreaItem::AllNotes, AreaItem::Note("n1".into())] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    }
    let pane = bench::pane(&area, vcx);
    assert!(offered(&pane, vcx));

    // Not given up while the server can't be asked, then given up.
    daemon.on::<methods::NotesDiscardDraft>(|_| {
        Err(conduit_daemon::protocol::error("offline", "not reached"))
    });
    let discard = |pane: &Entity<NotePane>, vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| p.discard_changes(window, cx));
        vcx.run_until_parked();
    };
    discard(&pane, vcx);
    assert!(offered(&pane, vcx));
    let there = stored.0.clone();
    daemon.on::<methods::NotesDiscardDraft>(move |_| {
        let mut note = there.lock().unwrap();
        note.unsent_draft = false;
        note.ops = text_ops("Ridge at dawn");
        Ok(serde_json::to_value(NoteResult {
            note: Some(note.clone()),
        })
        .unwrap())
    });
    discard(&pane, vcx);
    assert_eq!(bench::text(&pane, vcx).trim(), "Ridge at dawn");
    assert!(pane.read_with(vcx, |p, _| p.refused.is_none()));
    let asked = daemon.calls::<methods::NotesDiscardDraft>();
    assert_eq!(asked.last().unwrap()["pageId"], "main", "this page's alone");

    // The right comes back while such words are shown: they are the note's.
    {
        let mut note = stored.0.lock().unwrap();
        note.unsent_draft = true;
    }
    stored.changed(ops.clone(), &pane, vcx);
    wait(vcx, Duration::from_secs(2));
    assert!(offered(&pane, vcx));
    {
        let mut note = stored.0.lock().unwrap();
        note.unsent_draft = false;
        note.summary.can_edit = true;
    }
    stored.changed(ops, &pane, vcx);
    wait(vcx, Duration::from_secs(2));
    assert!(pane.read_with(vcx, |p, cx| {
        p.refused.is_none() && !p.editor.read(cx).is_read_only()
    }));
}

/// Unsent words on two pages, and the right to edit gone: each page can be
/// gone to, with its words and what to do with them. Words that no page has
/// stored yet keep their page.
#[gpui_kit::test]
fn each_page_with_unsent_words_can_be_gone_to(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let go = |page: &str, vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| p.show_page(page.into(), window, cx));
        vcx.run_until_parked();
    };
    let offered = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            assert!(p.editor.read(cx).is_read_only());
            p.refused == Some(Refusal::ReadOnly)
        })
    };

    // Typed just now, and refused before anything stored it.
    let mut refused = conduit_daemon::protocol::error("notes.refused", "no right to edit");
    refused.args.insert("reason".into(), "readOnly".into());
    daemon.once::<methods::NotesSave>(Err(refused));
    write(&pane, "Cairn ", vcx);
    go("p2", vcx);
    assert!(bench::text(&pane, vcx).contains("Cairn"));
    assert!(offered(vcx));

    // Stored, as the note is read again: p3 holds nothing unsent.
    daemon.on::<methods::NotesGet>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main");
        let mut note = bench::detail("n1", page, &format!("Unsent on {page}"));
        note.summary.can_edit = false;
        note.unsent_draft = page != "p3";
        Ok(serde_json::to_value(NoteResult { note: Some(note) }).unwrap())
    });
    pane.update_in(vcx, |p, window, cx| {
        p.open_page(Some("main".into()), window, cx)
    });
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::NotesSave>().len();
    for (page, unsent) in [("p2", true), ("p3", false), ("main", true)] {
        go(page, vcx);
        assert_eq!(bench::text(&pane, vcx), format!("Unsent on {page}"));
        assert_eq!(offered(vcx), unsent, "{page}");
    }
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), saves);
}

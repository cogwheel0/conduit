//! A banner that comes while a note is open moves no line of it.

use conduit_protocol::NoteResult;
use gpui_kit::{Bounds, Pixels, TestAppContext, VisualTestContext, point};

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

/// The note is long; whether it can be edited, and holds words that its server refused, is
/// as said.
fn long_note(daemon: &FakeDaemon, (can_edit, unsent): (bool, bool)) {
    daemon.on::<methods::NotesGet>(move |p| {
        let id = p["id"].as_str().unwrap_or("n1");
        let text: Vec<_> = (0..80).map(|i| format!("Line {i} of the walk")).collect();
        let mut note = bench::detail(id, "main", &text.join("\n"));
        note.summary.can_edit = can_edit;
        note.unsent_draft = unsent;
        Ok(serde_json::to_value(NoteResult { note: Some(note) }).unwrap())
    });
}

/// Where the note's title is: the text goes with it.
fn title(vcx: &mut VisualTestContext) -> Bounds<Pixels> {
    vcx.run_until_parked();
    vcx.debug_bounds("note-title").expect("the title is drawn")
}

fn banner(vcx: &mut VisualTestContext) -> Option<Bounds<Pixels>> {
    vcx.run_until_parked();
    vcx.debug_bounds("note-banner")
}

fn scrolled(pane: &Entity<NotePane>, by: f32, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.editor.read(cx).scroll.set_offset(point(px(0.), px(-by)));
        cx.notify();
    });
    vcx.run_until_parked();
}

fn opened_again(
    daemon: &FakeDaemon,
    stores: &Stores,
    area: &Entity<crate::views::notes::area::NotesArea>,
    how: (bool, bool),
    vcx: &mut VisualTestContext,
) -> Entity<NotePane> {
    use crate::stores::navigation::AreaItem;
    long_note(daemon, how);
    for item in [AreaItem::AllNotes, AreaItem::Note("n1".into())] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    }
    bench::pane(area, vcx)
}

#[gpui_kit::test]
fn why_a_change_was_refused_lies_over_the_text(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    for by in [0., 200.] {
        let pane = opened_again(&daemon, &stores, &area, (true, false), vcx);
        scrolled(&pane, by, vcx);
        let before = title(vcx);
        assert!(banner(vcx).is_none());

        let mut refused = conduit_daemon::protocol::error("notes.refused", "no right to edit");
        refused.args.insert("reason".into(), "readOnly".into());
        daemon.once::<methods::NotesSave>(Err(refused));
        pane.update(vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
            p.save_now(cx);
        });
        let said = banner(vcx).expect("it is said");
        assert_eq!(title(vcx), before, "scrolled by {by}");
        let offset = pane.read_with(vcx, |p, cx| p.editor.read(cx).scroll.offset());
        assert_eq!(offset.y, px(-by));
        assert!(pane.read_with(vcx, |p, _| p.refused.is_some()));

        // The text's end comes clear of it.
        scrolled(&pane, 100_000., vcx);
        scrolled(&pane, 100_000., vcx);
        let end = pane.read_with(vcx, |p, cx| {
            p.editor.read(cx).layout.borrow().bounds.bottom()
        });
        assert!(end <= said.top(), "{end:?} under {said:?}");

        // Answered, and the text stays again.
        let before = title(vcx);
        pane.update(vcx, |p, cx| {
            p.refused = None;
            cx.notify();
        });
        assert!(banner(vcx).is_none());
        assert_eq!(title(vcx), before);
    }
}

/// Opened with words that its server refused: the text stays where it first shows, also
/// once they are answered and it says only that the note can be read.
#[gpui_kit::test]
fn the_text_stays_as_words_refused_before_are_answered(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = opened_again(&daemon, &stores, &area, (false, true), vcx);
    let before = title(vcx);
    assert!(banner(vcx).unwrap().top() > before.bottom());
    pane.update(vcx, |p, cx| {
        p.refused = None;
        cx.notify();
    });
    assert!(banner(vcx).unwrap().top() > before.bottom());
    assert_eq!(title(vcx), before);
}

#[gpui_kit::test]
fn a_kept_text_and_a_kept_copy_are_said_over_the_text(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = opened_again(&daemon, &stores, &area, (true, false), vcx);
    let before = title(vcx);
    pane.update(vcx, |p, cx| {
        p.recovered = true;
        cx.notify();
    });
    assert!(banner(vcx).unwrap().top() > before.bottom());
    assert_eq!(title(vcx), before);
}

/// The note can't be edited for a while: its bar stays, or the text would go up.
#[gpui_kit::test]
fn the_text_stays_while_it_is_enhanced(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = opened_again(&daemon, &stores, &area, (true, false), vcx);
    let before = title(vcx);
    for ai in [Some(AiAction::Enhance), None] {
        pane.update(vcx, |p, cx| {
            p.ai = ai;
            cx.notify();
        });
        assert_eq!(title(vcx), before);
    }
}

#[gpui_kit::test]
fn a_note_that_can_only_be_read_says_so_above(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    opened_again(&daemon, &stores, &area, (false, false), vcx);
    assert!(banner(vcx).unwrap().bottom() <= title(vcx).top());
}

/// Each page's banner has its own place: refused words on the second one are answered over
/// it, and the first says above its text that it can be read.
#[gpui_kit::test]
fn another_page_of_the_note_decides_anew(cx: &mut TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = opened_again(&daemon, &stores, &area, (false, false), vcx);
    daemon.on::<methods::NotesGet>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main");
        let mut note = bench::detail("n1", page, "Ridge at dawn");
        note.summary.can_edit = false;
        note.unsent_draft = page == "p2";
        Ok(serde_json::to_value(NoteResult { note: Some(note) }).unwrap())
    });
    for (page, low) in [("p2", true), ("main", false), ("p2", true)] {
        pane.update_in(vcx, |p, window, cx| p.show_page(page.into(), window, cx));
        vcx.run_until_parked();
        let title = title(vcx);
        let banner = banner(vcx).expect("it is said");
        assert_eq!(banner.top() > title.bottom(), low, "{page}");
    }
}

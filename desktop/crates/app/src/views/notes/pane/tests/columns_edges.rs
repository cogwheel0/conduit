//! Notes in two columns: the edges a review found (#1598).

use conduit_protocol::NoteSummary;
use gpui_kit::{ListOffset, VisualTestContext, px};

use super::*;
use crate::l10n::L10n;
use crate::stores::navigation::{Area, AreaItem};
use crate::views::main_window::PaneWidth;
use crate::views::notes::area::NotesArea;
use crate::views::notes::list::OpenSelected;

/// `n` notes, `n0` the newest (listed first).
pub(super) fn many(n: usize) -> Vec<NoteSummary> {
    (0..n)
        .map(|i| {
            let mut s = bench::detail(&format!("n{i}"), "main", "x").summary;
            s.title = format!("Note {i}");
            s.updated_at_ms = (n - i) as i64;
            s
        })
        .collect()
}

pub(super) fn load(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.areas.update(vcx, |a, cx| {
        a.set_wanted(&[Area::Notes], cx);
        a.refresh(Area::Notes, cx);
    });
    vcx.run_until_parked();
}

pub(super) fn width(area: &Entity<NotesArea>, w: f32, vcx: &mut VisualTestContext) {
    vcx.update(|_, cx| cx.set_global(PaneWidth(w)));
    area.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
}

pub(super) fn top(area: &Entity<NotesArea>, vcx: &mut VisualTestContext) -> usize {
    area.read_with(vcx, |a, cx| {
        a.list.read(cx).list_state().logical_scroll_top().item_ix
    })
}

/// A note open alone, back to All Notes, then the window widens into two
/// columns: no row is selected beside the empty note area.
#[gpui_kit::test]
fn widening_with_no_note_open_selects_no_row(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(3) });
    width(&area, 700., vcx);
    load(&stores, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    width(&area, 1000., vcx);
    let selected = area.read_with(vcx, |a, cx| a.list.read(cx).selected().map(str::to_string));
    assert_eq!(selected, None, "a row was selected beside no note");
}

/// The header's count says nothing until the list is known; a failed read
/// says so; an empty list is zero.
#[test]
fn the_count_waits_for_the_list() {
    use crate::views::notes::columns::header_subtitle;
    let l = L10n::new("en");
    assert_eq!(
        header_subtitle(None, false, "Open WebUI", &l),
        "Open WebUI",
        "not read yet"
    );
    assert_eq!(
        header_subtitle(None, true, "Open WebUI", &l),
        format!("{} \u{00b7} Open WebUI", l.failed_to_load_notes()),
        "the read failed"
    );
    assert_eq!(
        header_subtitle(Some(3), true, "Open WebUI", &l),
        format!("{} \u{00b7} Open WebUI", l.failed_to_load_notes()),
        "a refresh failed: said even with a count held"
    );
    assert_eq!(
        header_subtitle(Some(0), false, "Open WebUI", &l),
        format!("{} \u{00b7} Open WebUI", l.desktop_notes_count(0)),
        "an empty list"
    );
}

/// A note opened before the list has its row: once the list comes in,
/// the row is scrolled into view.
#[gpui_kit::test]
fn a_note_opened_before_the_list_is_revealed_when_it_arrives(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    width(&area, 1000., vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n150".into()), cx));
    vcx.run_until_parked();
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(200) });
    load(&stores, vcx);
    area.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    let at = top(&area, vcx);
    let row = area.read_with(vcx, |a, cx| a.list.read(cx).rows().get(at).cloned());
    assert!(
        matches!(&row, Some(crate::views::notes::list::Row::Note(n)) if n.id == "n150"),
        "the reveal stopped short of the note opened ({row:?} at the top)"
    );
}

/// Across the switch between one-line and two-line rows the list keeps the
/// row at its top, both ways.
#[gpui_kit::test]
fn the_list_keeps_its_place_across_the_row_change(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(200) });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    width(&area, 1000., vcx);
    load(&stores, vcx);
    area.read_with(vcx, |a, cx| {
        a.list.read(cx).list_state().scroll_to(ListOffset {
            item_ix: 100,
            offset_in_item: px(0.),
        })
    });
    area.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    width(&area, 700., vcx);
    assert_eq!(
        top(&area, vcx),
        100,
        "one column: the list went back to its top"
    );
    width(&area, 1000., vcx);
    assert_eq!(
        top(&area, vcx),
        100,
        "two columns: the list went back to its top"
    );
}

/// Return beside a note that could not be read leaves the keyboard in the
/// list (the arrows still work).
#[gpui_kit::test]
fn return_beside_a_note_that_failed_stays_in_the_list(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(3) });
    daemon.on::<methods::NotesGet>(|_| {
        Err(conduit_daemon::protocol::error(
            "notes.unavailable",
            "unreadable",
        ))
    });
    width(&area, 1000., vcx);
    load(&stores, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n2".into()), cx));
    vcx.run_until_parked();
    let list = area.read_with(vcx, |a, _| a.list.clone());
    vcx.update(|window, cx| {
        let focus = gpui_kit::Focusable::focus_handle(list.read(cx), cx);
        window.focus(&focus, cx);
    });
    vcx.run_until_parked();
    vcx.dispatch_action(OpenSelected);
    vcx.run_until_parked();
    let in_list = vcx.update(|window, cx| {
        gpui_kit::Focusable::focus_handle(list.read(cx), cx).contains_focused(window, cx)
    });
    assert!(
        in_list,
        "the keyboard left the list for a note that isn't there"
    );
}

/// The search field's placeholder follows a change of language.
#[gpui_kit::test]
fn the_search_placeholder_follows_the_language(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, stores, area, vcx) = bench::open(cx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    width(&area, 1000., vcx);
    vcx.update(|_, cx| cx.set_global(L10n::new("de")));
    area.update(vcx, |a, cx| a.list.update(cx, |_, cx| cx.notify()));
    vcx.run_until_parked();
    let shown = area.read_with(vcx, |a, cx| {
        a.list
            .read(cx)
            .search_field()
            .read(cx)
            .presentation()
            .placeholder()
            .to_string()
    });
    assert_eq!(
        shown,
        L10n::new("de").desktop_search(),
        "the placeholder stayed in English"
    );
}

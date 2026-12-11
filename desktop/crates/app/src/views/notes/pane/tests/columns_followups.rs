//! Notes in two columns: the follow-ups a review carried (#1598).

use gpui_kit::{ListOffset, px};

use super::columns_edges::{load, many, top, width};
use super::*;
use crate::stores::navigation::AreaItem;
use crate::views::notes::list::SelectNext;

/// Beside a note that could not be read, More is off: there is no menu to
/// show.
#[gpui_kit::test]
fn more_is_off_beside_a_note_that_failed(cx: &mut gpui_kit::TestAppContext) {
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
    let available = area.read_with(vcx, |a, cx| {
        crate::views::notes::columns::note_menu_available(a.note_pane(), cx)
    });
    assert!(!available, "More was on for a note with no menu");
}

/// Below the two columns, → in the list does nothing: it enters a note
/// only beside it (Return opens one).
#[gpui_kit::test]
fn right_arrow_does_nothing_in_one_column(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(3) });
    vcx.update(|_, cx| cx.bind_keys(crate::views::notes::list::bindings()));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    width(&area, 700., vcx);
    load(&stores, vcx);
    let list = area.read_with(vcx, |a, _| a.list.clone());
    vcx.update(|window, cx| {
        let focus = gpui_kit::Focusable::focus_handle(list.read(cx), cx);
        window.focus(&focus, cx);
    });
    vcx.dispatch_action(SelectNext);
    vcx.run_until_parked();
    vcx.simulate_keystrokes("right");
    vcx.run_until_parked();
    let item = stores
        .navigation
        .read_with(vcx, |n, _| n.selected_item().cloned());
    assert_eq!(
        item,
        Some(AreaItem::AllNotes),
        "→ opened a note in one column"
    );
}

/// A refresh that changes a row's text keeps the list where it was.
#[gpui_kit::test]
fn a_refresh_keeps_the_lists_place(cx: &mut gpui_kit::TestAppContext) {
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
    let mut edited = many(200);
    edited[5].preview = "Moss on the north wall".into();
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: edited });
    load(&stores, vcx);
    assert_eq!(
        top(&area, vcx),
        100,
        "the refresh sent the list back to its top"
    );
}

/// A note opened before its row was listed, then left for All Notes: when
/// the list comes in, nothing is revealed for it.
#[gpui_kit::test]
fn a_note_left_is_not_revealed_later(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    width(&area, 1000., vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n150".into()), cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(200) });
    load(&stores, vcx);
    assert_eq!(top(&area, vcx), 0, "a note no longer open was scrolled to");
}

/// A note opened alone before its row was listed, left for All Notes, then
/// opened again: when the window widens and the list comes in, its row is
/// scrolled into view.
#[gpui_kit::test]
fn a_note_opened_again_is_revealed_when_the_list_arrives(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    width(&area, 700., vcx);
    for item in [
        AreaItem::Note("n150".into()),
        AreaItem::AllNotes,
        AreaItem::Note("n150".into()),
    ] {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    }
    width(&area, 1000., vcx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(200) });
    load(&stores, vcx);
    area.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    let at = top(&area, vcx);
    let row = area.read_with(vcx, |a, cx| a.list.read(cx).rows().get(at).cloned());
    assert!(
        matches!(&row, Some(crate::views::notes::list::Row::Note(n)) if n.id == "n150"),
        "the note opened again was not revealed ({row:?} at the top)"
    );
}

/// Another row's menu beside the open note leaves the open note selected.
#[gpui_kit::test]
fn another_rows_menu_keeps_the_open_note_selected(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: many(3) });
    width(&area, 1000., vcx);
    load(&stores, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let list = area.read_with(vcx, |a, _| a.list.clone());
    let other = many(3)[2].clone();
    list.update_in(vcx, |l, window, cx| {
        l.menu(&other, gpui_kit::point(px(10.), px(10.)), window, cx)
    });
    vcx.run_until_parked();
    let selected = list.read_with(vcx, |l, _| l.selected().map(str::to_string));
    assert_eq!(
        selected.as_deref(),
        Some("n1"),
        "the menu moved the selection off the open note"
    );
}

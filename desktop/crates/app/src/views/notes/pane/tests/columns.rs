//! Notes in two columns: the list beside the note open.

use super::*;
use crate::stores::navigation::{Area, AreaItem};
use crate::views::main_window::PaneWidth;
use crate::views::notes::columns::{Shown, shown};
use crate::views::notes::list::{OpenSelected, SelectNext};

/// Room for the list column and a note: both (with no note open, an empty
/// note area beside the list); less: one or the other.
#[test]
fn the_list_sits_beside_the_note_while_both_fit() {
    for (width, open, want) in [
        (1000., false, Shown::Both),
        (760., false, Shown::Both),
        (759., false, Shown::List),
        (1000., true, Shown::Both),
        (760., true, Shown::Both),
        (759., true, Shown::Note),
        (440., true, Shown::Note),
        (440., false, Shown::List),
    ] {
        assert_eq!(
            shown(width, open),
            want,
            "{width} wide, a note open: {open}"
        );
    }
}

/// The area `width` wide, with notes `n1` and `n2` listed and `n1` open.
fn listed(
    cx: &mut gpui_kit::TestAppContext,
    width: f32,
) -> (
    Stores,
    Entity<super::super::super::area::NotesArea>,
    &mut gpui_kit::VisualTestContext,
) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    // n1 the newer: listed first, n2 under it.
    let summary = |id: &str, at: i64| {
        let mut s = bench::detail(id, "main", "x").summary;
        s.updated_at_ms = at;
        s
    };
    daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
        notes: vec![summary("n1", 2), summary("n2", 1)],
    });
    vcx.update(|_, cx| cx.set_global(PaneWidth(width)));
    stores.areas.update(vcx, |a, cx| {
        a.set_wanted(&[Area::Notes], cx);
        a.refresh(Area::Notes, cx);
    });
    vcx.run_until_parked();
    let notes = area.read_with(vcx, |a, cx| {
        a.list
            .read(cx)
            .rows()
            .iter()
            .filter(|r| matches!(r, crate::views::notes::list::Row::Note(_)))
            .count()
    });
    assert_eq!(notes, 2, "the two notes were not listed");
    area.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    (stores, area, vcx)
}

fn focus_list(
    area: &Entity<super::super::super::area::NotesArea>,
    vcx: &mut gpui_kit::VisualTestContext,
) {
    let list = area.read_with(vcx, |a, _| a.list.clone());
    vcx.update(|window, cx| {
        let focus = gpui_kit::Focusable::focus_handle(list.read(cx), cx);
        window.focus(&focus, cx);
    });
    vcx.run_until_parked();
}

/// A note opened anywhere (the sidebar, a link) is the list's selection.
#[gpui_kit::test]
fn the_note_open_is_the_lists_selection(cx: &mut gpui_kit::TestAppContext) {
    let (stores, area, vcx) = listed(cx, 1000.);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n2".into()), cx));
    vcx.run_until_parked();
    let selected = area.read_with(vcx, |a, cx| a.list.read(cx).selected().map(str::to_string));
    assert_eq!(
        selected.as_deref(),
        Some("n2"),
        "the list kept another row selected"
    );
}

/// ↓ in the list column shows the next note beside it, in place of the
/// one shown (no step of history for each row passed).
#[gpui_kit::test]
fn arrows_in_the_list_column_change_the_note_beside_it(cx: &mut gpui_kit::TestAppContext) {
    let (stores, area, vcx) = listed(cx, 1000.);
    let back_before = stores
        .navigation
        .read_with(vcx, |n, _| n.can_go_back(|_| true));
    focus_list(&area, vcx);
    vcx.dispatch_action(SelectNext);
    vcx.run_until_parked();
    let item = stores
        .navigation
        .read_with(vcx, |n, _| n.selected_item().cloned());
    assert_eq!(
        item,
        Some(AreaItem::Note("n2".into())),
        "the note beside the list stayed"
    );
    let back_after = stores
        .navigation
        .read_with(vcx, |n, _| n.can_go_back(|_| true));
    assert_eq!(
        back_after, back_before,
        "each row passed became a step back"
    );
}

/// Return in the list column takes the keyboard into the note beside it.
#[gpui_kit::test]
fn return_in_the_list_column_goes_into_the_note(cx: &mut gpui_kit::TestAppContext) {
    let (_stores, area, vcx) = listed(cx, 1000.);
    focus_list(&area, vcx);
    vcx.dispatch_action(OpenSelected);
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let in_note = vcx.update(|window, cx| {
        let focus = pane.read(cx).editor.read(cx).focus.clone();
        focus.contains_focused(window, cx)
    });
    assert!(in_note, "the keyboard stayed in the list");
}

/// Back to All Notes (no note open): the list selects nothing, as the note
/// area beside it says.
#[gpui_kit::test]
fn no_note_open_no_row_selected(cx: &mut gpui_kit::TestAppContext) {
    let (stores, area, vcx) = listed(cx, 1000.);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    let selected = area.read_with(vcx, |a, cx| a.list.read(cx).selected().map(str::to_string));
    assert_eq!(selected, None, "a row stayed selected beside no note");
}

/// Beside the list the note has no toolbar: while it is enhanced its last line has Stop,
/// and nothing on that line or above it moves. Alone, the toolbar's button is the one.
#[gpui_kit::test]
fn a_note_beside_the_list_shows_stop(cx: &mut gpui_kit::TestAppContext) {
    for beside in [true, false] {
        let (daemon, _, area, vcx) = bench::open(cx);
        let width = if beside { 1000. } else { 700. };
        vcx.update(|_, cx| cx.set_global(PaneWidth(width)));
        let pane = bench::pane(&area, vcx);
        let drawn = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            let all = ["note-footer", "note-save-status", "note-title"];
            let at = all.map(|name| vcx.debug_bounds(name).expect(name));
            (at, vcx.debug_bounds("note-footer-stop"))
        };
        let (before, none) = drawn(vcx);
        assert!(none.is_none());
        let _model = daemon.hold::<methods::NotesEnhance>();
        pane.update_in(vcx, |p, window, cx| p.enhance(window, cx));
        let (during, stop) = drawn(vcx);
        assert_eq!(during, before, "beside the list: {beside}");
        assert_eq!(stop.is_some(), beside);
        if let Some(stop) = stop {
            vcx.simulate_click(stop.center(), gpui_kit::Modifiers::default());
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, _| p.ai.is_none() && p.editable()));
            assert_eq!(drawn(vcx), (before, None));
        }
    }
}

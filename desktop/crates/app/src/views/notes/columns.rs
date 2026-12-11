//! Notes in two columns (v3-notes-light): All Notes' list beside the note
//! open, while the area right of the sidebar holds both; below that, one or
//! the other, as before.

/// The list column's width beside a note.
pub const LIST_COLUMN: f32 = 280.;
/// The narrowest a note gets beside the list.
pub const NOTE_MIN: f32 = 480.;

/// What the Notes area shows (with room for both and no note open, the
/// list beside an empty note area).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shown {
    /// All Notes' list, the whole width.
    List,
    /// The note alone, with a way back to the list.
    Note,
    /// The list column, and the note beside it.
    Both,
}

/// What the area `width` wide shows, a note open or not.
pub fn shown(width: f32, note_open: bool) -> Shown {
    match (width >= LIST_COLUMN + NOTE_MIN, note_open) {
        (true, _) => Shown::Both,
        (false, true) => Shown::Note,
        (false, false) => Shown::List,
    }
}

use std::rc::Rc;

use conduit_components::assets::IconName;
use conduit_components::views::primitives::{GlassPair, PairItem, TitleBlock};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Entity, SharedString};

use super::pane::NotePane;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::navigation::Area;
use crate::stores::session::Backend;

/// The line under "Notes": how many and where from. No count until the
/// list is known; a failed read says so, over a count kept from before.
pub fn header_subtitle(
    count: Option<usize>,
    failed: bool,
    source: &str,
    l: &crate::l10n::L10n,
) -> String {
    match (count, failed) {
        (_, true) => format!("{} \u{00b7} {source}", l.failed_to_load_notes()),
        (Some(n), false) => format!("{} \u{00b7} {source}", l.desktop_notes_count(n as i64)),
        (None, false) => source.to_string(),
    }
}

/// The header's title block over the list column: "Notes" over how many
/// and where they come from ("5 notes · Open WebUI"). The note's own title
/// is in the note.
pub fn header_title(stores: &Stores, cx: &App) -> AnyElement {
    let l = cx.l10n().clone();
    let areas = stores.areas.read(cx);
    let count = areas.notes.as_ref().map(Vec::len);
    let failed = areas.failed.contains(&Area::Notes);
    let source = match stores.session.read(cx).backend(cx) {
        Some(Backend::LibreChat) => l.libre_chat_title(),
        Some(Backend::Direct) => l.direct_connections_title(),
        _ => l.backend_chooser_open_web_ui_title(),
    };
    let notes = crate::views::sidebar::area_label(Area::Notes, &l);
    TitleBlock::new(
        "area-pane-title",
        SharedString::from(notes.clone()),
        SharedString::from(header_subtitle(count, failed, &source, &l)),
    )
    .pickable(false)
    .label(SharedString::from(notes))
    .into_any_element()
}

/// Whether the open note has a More menu to show: not one that could not
/// be read.
pub fn note_menu_available(note: Option<&Entity<NotePane>>, cx: &App) -> bool {
    note.is_some_and(|n| n.read(cx).loaded())
}

/// The header's glass pair beside the list: New Note, and the open note's
/// More (its actions; off while no note is open or it could not be read).
pub fn header_pair(note: Option<Entity<NotePane>>, cx: &App) -> GlassPair {
    let l = cx.l10n().clone();
    let keys = crate::keymap::shown(&crate::keymap::area_stroke(crate::keymap::AreaKey::NewNote));
    let off = !note_menu_available(note.as_ref(), cx);
    GlassPair::new(
        "notes-pair",
        PairItem::new("notes-pair-new", IconName::SquarePen, l.desktop_new_note())
            .shortcut(Some(keys.into()))
            .on_click(Rc::new(|_, window, cx| {
                window.dispatch_action(Box::new(super::NewNote), cx)
            })),
        PairItem::new("notes-pair-more", IconName::Ellipsis, l.more())
            .opens_menu()
            .disabled(off)
            .on_click(Rc::new(move |e, window, cx| {
                let menu = note.as_ref().and_then(|n| n.read(cx).toolbar_menu(cx));
                if let Some(menu) = menu {
                    menu.show(e.position(), window, cx);
                }
            })),
    )
}

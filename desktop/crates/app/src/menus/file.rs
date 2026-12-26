//! The File menu.

use gpui_kit::MenuItem;

use super::MenuState;
use crate::actions::*;
use crate::l10n::L10n;
use crate::stores::navigation::Area;

/// File: the new items, then Close Window.
pub(super) fn file_menu_items(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    let mut items: Vec<MenuItem> = [
        MenuItem::action(l10n.new_chat(), NewChat),
        // Finder's and Notes' New Folder: greyed where folders cannot
        // be made (no handler answers it then).
        MenuItem::action(l10n.desktop_new_folder(), NewFolder),
        // New Channel… likewise, for an account that may make one.
        MenuItem::action(
            l10n.desktop_new_channel(),
            crate::views::channels::NewChannel,
        ),
    ]
    .into_iter()
    // With Hermes on: New Room…, greyed where no room can be made.
    .chain(state.areas.contains(&Area::Hermes).then(|| {
        MenuItem::action(
            l10n.desktop_hermes_new_room_menu(),
            crate::views::hermes_rooms::NewRoom,
        )
    }))
    .chain([
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_close_window(), CloseWindow),
    ])
    .collect();
    if state.areas.contains(&Area::Notes) {
        // File › New Note, after New Temporary Chat (⌘N while the Notes
        // section is shown, as Notes' own).
        items.insert(
            1,
            MenuItem::action(l10n.desktop_new_note(), crate::views::notes::NewNote),
        );
    }
    if !state.no_temporary {
        items.insert(
            1,
            MenuItem::action(l10n.desktop_new_temporary_chat(), NewTemporaryChat),
        );
    }
    items
}

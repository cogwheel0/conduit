//! Whether Delete… is offered: not for a chat the core says the account may
//! not delete (`ChatMenuAbilities.delete`), nor for a selection with one.

use conduit_protocol::BulkChatAction;
use gpui_kit::App;
use gpui_kit::component::native_menu::NativeMenu;

use super::{ActOnSelected, KeyRow, SidebarView};
use crate::l10n::ActiveL10n as _;

impl SidebarView {
    /// Whether the account may delete `chat_id`, a listed chat or a search
    /// hit. Of one neither holds nothing is known, so it is not offered: not
    /// every server refuses what the account may not do.
    pub(super) fn deletes(&self, chat_id: &str, cx: &App) -> bool {
        // A Hermes session's Delete… is its connection's, not the account's.
        if crate::stores::navigation::hermes_session_of(chat_id).is_some() {
            return true;
        }
        let list = self.stores.chat_list.read(cx);
        if let Some(chat) = list.find(chat_id) {
            return chat.menu.delete;
        }
        (list.results.iter().flat_map(|r| r.hits.iter()))
            .any(|hit| hit.chat_id == chat_id && hit.deletable)
    }

    /// Whether Delete… has something to delete with the keyboard in the list:
    /// the chosen chats, or the row it is on, a chat or a folder.
    pub(super) fn deletes_from_list(&self, cx: &App) -> bool {
        if let Some(chosen) = &self.selecting {
            return !chosen.is_empty() && self.deletes_selected(cx);
        }
        match &self.cursor {
            Some(KeyRow::Chat(id) | KeyRow::PinnedInFolder(id)) => self.deletes(id, cx),
            Some(KeyRow::Folder(_)) => true,
            _ => false,
        }
    }

    /// Whether every chosen chat may be deleted.
    pub fn deletes_selected(&self, cx: &App) -> bool {
        (self.selecting.iter().flatten()).all(|id| self.deletes(id, cx))
    }

    /// The context menu of a multiple selection: what the bar above the
    /// list does, in the chat menus' order (Mail's menu with several
    /// messages selected).
    pub(super) fn selected_menu(&self, menu: NativeMenu, cx: &App) -> NativeMenu {
        let l = cx.l10n();
        let menu = menu
            .submenu(l.desktop_move_to_menu(), self.move_selected_menu(cx))
            .menu(
                l.desktop_archive_chat(),
                Box::new(ActOnSelected {
                    action: BulkChatAction::Archive,
                }),
            );
        if !self.deletes_selected(cx) {
            return menu;
        }
        menu.separator().menu(
            l.desktop_delete_ellipsis(),
            Box::new(ActOnSelected {
                action: BulkChatAction::Delete,
            }),
        )
    }
}

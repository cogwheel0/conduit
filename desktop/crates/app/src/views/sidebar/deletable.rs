//! Whether Delete… is offered: not for a chat the core says the account may
//! not delete (`ChatMenuAbilities.delete`), nor for a selection with one.

use conduit_protocol::BulkChatAction;
use gpui_kit::App;
use gpui_kit::component::native_menu::NativeMenu;

use super::{ActOnSelected, SidebarView};
use crate::l10n::ActiveL10n as _;

impl SidebarView {
    /// Whether the account may delete `chat_id`, a listed chat or a search
    /// hit. One neither holds is not known to be kept: its server decides.
    pub(super) fn deletes(&self, chat_id: &str, cx: &App) -> bool {
        let list = self.stores.chat_list.read(cx);
        let hit = || {
            (list.results.iter().flat_map(|r| r.hits.iter()))
                .filter_map(|h| h.summary.as_ref())
                .find(|c| c.id == chat_id)
        };
        (list.find(chat_id).or_else(hit)).is_none_or(|c| c.menu.delete)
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

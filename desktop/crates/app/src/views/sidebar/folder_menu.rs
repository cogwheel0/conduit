//! A folder's right-click menu, and what its commands do.

use conduit_protocol::FolderSummary;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{App, Context, Pixels, Point, Window};

use super::{FolderCommand, FolderMenu, KeyRow, SidebarView, offers_folder_settings};
use crate::actions::FocusComposer;
use crate::l10n::ActiveL10n as _;

impl SidebarView {
    /// The commands a folder's menu offers, in order (`None`: a
    /// separator), as Finder's and Mail's: new things in it, then its name
    /// and disclosure, then Delete apart at the end. Another user's folder
    /// offers only what its grant allows (a chat or subfolder in it with a
    /// write grant), never rename or delete.
    pub fn folder_menu_items(
        &self,
        folder: &FolderSummary,
        expanded: bool,
        cx: &App,
    ) -> Vec<Option<(String, FolderCommand)>> {
        let l = cx.l10n();
        let own = !folder.shared;
        let mut items = vec![];
        if folder.can_write {
            items.push(Some((l.desktop_folder_new_chat(), FolderCommand::NewChat)));
            if self.can_make_folders(cx) {
                items.push(Some((
                    l.desktop_new_subfolder(),
                    FolderCommand::NewSubfolder,
                )));
            }
            items.push(None);
            if self.has_server(cx) {
                items.push(Some((
                    l.new_chat_folder_use(),
                    FolderCommand::UseForNewChats,
                )));
                items.push(None);
            }
        }
        // Its settings: the owner's name and icon, a writer's project
        // defaults (as mobile's folder page); sharing for the owner (the
        // sheet says when the server allows none).
        if offers_folder_settings(folder) {
            items.push(Some((
                l.desktop_folder_settings_menu(),
                FolderCommand::Settings,
            )));
        }
        if own && self.has_server(cx) {
            items.push(Some((l.desktop_share_folder_menu(), FolderCommand::Share)));
        }
        if own || folder.can_write {
            items.push(None);
        }
        if own {
            items.push(Some((l.desktop_rename_ellipsis(), FolderCommand::Rename)));
        }
        items.push(Some((
            if expanded {
                l.desktop_folder_collapse()
            } else {
                l.desktop_folder_expand()
            },
            FolderCommand::Toggle,
        )));
        if own {
            items.push(None);
            items.push(Some((
                l.desktop_delete_folder_ellipsis(),
                FolderCommand::Delete,
            )));
        }
        items
    }

    /// A folder's right-click menu ([`Self::folder_menu_items`]).
    pub(super) fn folder_menu(
        &mut self,
        folder_id: &str,
        expanded: bool,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(folder) = self.stores.chat_list.read(cx).folder(folder_id).cloned() else {
            return;
        };
        let usual = self.stores.navigation.read(cx).usual_folder() == Some(folder_id);
        let mut menu = NativeMenu::new();
        for item in self.folder_menu_items(&folder, expanded, cx) {
            menu = match item {
                Some((label, command)) => menu.menu_with_check(
                    label,
                    usual && command == FolderCommand::UseForNewChats,
                    Box::new(FolderMenu {
                        folder_id: folder_id.to_string(),
                        command,
                    }),
                ),
                None => menu.separator(),
            };
        }
        self.cursor = Some(KeyRow::Folder(folder_id.to_string()));
        cx.notify();
        menu.show(position, window, cx);
    }

    /// Carries out a folder menu command.
    pub fn run_folder(
        &mut self,
        folder_id: &str,
        command: FolderCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match command {
            FolderCommand::Toggle => {
                self.stores
                    .chat_list
                    .update(cx, |c, cx| c.toggle_folder(folder_id, cx));
            }
            FolderCommand::NewChat => {
                let folder = folder_id.to_string();
                self.stores
                    .navigation
                    .update(cx, |n, cx| n.new_chat_in_folder(folder, cx));
                window.dispatch_action(Box::new(FocusComposer), cx);
            }
            FolderCommand::UseForNewChats => {
                // Chosen again, they go to none.
                let usual = self.stores.navigation.read(cx).usual_folder() == Some(folder_id);
                self.stores.app_settings.update(cx, |s, cx| {
                    s.set_new_chat_folder((!usual).then_some(folder_id), cx)
                });
            }
            FolderCommand::NewSubfolder => {
                self.start_new_folder(Some(folder_id.to_string()), window, cx)
            }
            FolderCommand::Rename => self.start_rename_folder(folder_id, window, cx),
            FolderCommand::Delete => self.confirm_delete_folder(folder_id, window, cx),
            FolderCommand::Settings => {
                crate::views::folder_settings::open(self.stores.clone(), folder_id, window, cx)
            }
            FolderCommand::Share => {
                let name = self
                    .stores
                    .chat_list
                    .read(cx)
                    .folder(folder_id)
                    .map(|f| f.name.clone())
                    .unwrap_or_default();
                crate::views::access_sheet::open_for_folder(
                    self.stores.clone(),
                    folder_id,
                    name,
                    window,
                    cx,
                )
            }
        }
    }
}

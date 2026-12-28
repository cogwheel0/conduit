//! Above the message box of a new chat, the folder it goes in, with a menu to
//! take this one chat out of it or put it back (the phones'
//! `new_chat_folder_menu.dart`).

use std::rc::Rc;

use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{Action, AnyElement, App, Context, Window, div, px};

use super::ChatPane;
use crate::l10n::ActiveL10n as _;
use crate::views::settings::controls::popup_menu;

/// The menu's choice: the new chat shown goes in `folder_id`, or in none.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_chat, no_json)]
pub struct FileNewChat {
    pub folder_id: Option<String>,
}

/// What the message box of a new chat says of its folder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NewChatFolder {
    /// The folder it goes in, by id and name; none outside every folder.
    pub folder: Option<(String, String)>,
    /// What its menu offers beside No Folder.
    pub offered: Vec<(String, String)>,
}

impl ChatPane {
    /// None where there is nothing to say: in an open chat, on a model whose
    /// chats have no folder, and with none chosen.
    pub fn new_chat_folder(&self, cx: &App) -> Option<NewChatFolder> {
        let options = self.composer_store.read(cx).answered_options()?;
        if self.chat.is_some() || !options.chat_in_folder {
            return None;
        }
        let list = self.stores.chat_list.read(cx);
        // One that may only be read takes no new chat, wherever that was asked for.
        let named = |id: &str| {
            let folder = list.folder(id).filter(|folder| folder.can_write)?;
            Some((folder.id.clone(), folder.name.clone()))
        };
        let navigation = self.stores.navigation.read(cx);
        let folder = navigation.filing_folder().0.and_then(named);
        let mut offered: Vec<_> = [navigation.usual_folder(), navigation.new_chat_folder()]
            .into_iter()
            .flatten()
            .filter_map(named)
            .chain(folder.clone())
            .collect();
        offered.sort_by(|a, b| a.1.cmp(&b.1));
        offered.dedup();
        (!offered.is_empty()).then_some(NewChatFolder { folder, offered })
    }

    pub fn file_new_chat_in(&mut self, folder_id: Option<String>, cx: &mut Context<Self>) {
        self.stores
            .navigation
            .update(cx, |n, cx| n.file_new_chat_in(folder_id, cx));
    }

    pub(super) fn new_chat_folder_row(
        &self,
        column: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let NewChatFolder { folder, offered } = self.new_chat_folder(cx)?;
        let l10n = cx.l10n().clone();
        let none = l10n.no_folder();
        let shown = folder.as_ref().map_or(none.clone(), |f| f.1.clone());
        let build = Rc::new(move || {
            let chosen = folder.as_ref().map(|f| &f.0);
            let item = |menu: NativeMenu, label: &str, folder_id: Option<String>| {
                menu.menu_with_check(
                    label.to_string(),
                    chosen == folder_id.as_ref(),
                    Box::new(FileNewChat { folder_id }),
                )
            };
            let menu = offered.iter().fold(NativeMenu::new(), |menu, (id, name)| {
                item(menu, name, Some(id.clone()))
            });
            item(menu, &none, None)
        });
        Some(
            div()
                .w_full()
                .flex()
                .justify_center()
                .px(px(16.))
                .pb(px(8.))
                .child(div().w_full().max_w(px(column)).flex().child(popup_menu(
                    "new-chat-folder",
                    &l10n.new_chat_folder_of_chat(),
                    &shown,
                    false,
                    build,
                    window,
                    cx,
                )))
                .into_any_element(),
        )
    }
}

//! A file the model showed from a terminal: its name, whatever it is, with
//! nothing read before a click. A click reads it from the terminal it names,
//! selected or not, and shows it in the terminal's viewer.

use std::rc::Rc;

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{ChatFileDto, ChatFileTerminalDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, ElementId, Role, SharedString, WeakEntity, div, px};

use super::rows::AssistantRow;
use crate::l10n::L10n;
use crate::stores::chat::RowItem;
use crate::views::terminal::chat::open_shown_file;

/// One answer for as long as it is shown: another version, and this one
/// looked at again, are others.
#[derive(Clone, Default)]
pub(super) struct OnScreen(Rc<()>);

impl OnScreen {
    /// `new` is drawn in `old`'s place.
    pub(super) fn follow(&mut self, old: &RowItem, new: &RowItem) {
        if old.version != new.version {
            *self = Self::default();
        }
    }

    fn is(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0)
    }
}

/// What a click on a file needs of the answer it is in.
#[derive(Clone)]
struct Answer {
    chat: Option<String>,
    model: Option<String>,
    row: WeakEntity<AssistantRow>,
    shown: OnScreen,
}

impl Answer {
    /// Whether the page still shows it.
    fn on_screen(&self, cx: &App) -> bool {
        self.row
            .upgrade()
            .is_some_and(|row| row.read(cx).on_screen.is(&self.shown))
    }
}

impl AssistantRow {
    /// A chip for each of `files` that is on a terminal; `id` names the block
    /// they are in.
    pub(super) fn terminal_files(
        &self,
        id: &str,
        files: &[ChatFileDto],
        l10n: &L10n,
        t: &ConduitTheme,
        cx: &Context<Self>,
    ) -> Vec<AnyElement> {
        let chat = self.host.store.upgrade();
        let answer = Answer {
            chat: chat.map(|s| s.read(cx).chat_id().to_string()),
            model: self.item.model.clone(),
            row: cx.weak_entity(),
            shown: self.on_screen.clone(),
        };
        let chip = |(n, file): (usize, &ChatFileDto)| {
            let id = ElementId::Name(format!("terminal-file-{id}-{n}").into());
            let at = file.terminal.clone()?;
            Some(chip(id, file, at, answer.clone(), l10n, t))
        };
        files.iter().enumerate().filter_map(chip).collect()
    }
}

fn chip(
    id: ElementId,
    file: &ChatFileDto,
    at: ChatFileTerminalDto,
    answer: Answer,
    l10n: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let r = t.roles;
    let hover = r.hover;
    div()
        .id(id)
        .role(Role::Button)
        .aria_label(SharedString::from(l10n.desktop_open_file(&file.name)))
        .h(px(36.))
        .max_w(px(260.))
        .pl(px(6.))
        .pr(px(10.))
        .flex()
        .items_center()
        .gap(px(8.))
        .rounded(t.card_radius())
        .border_1()
        .border_color(r.border)
        .bg(conduit_components::views::kit::raised_fill(t))
        .cursor_pointer()
        .hover(move |s| s.bg(hover))
        .child(icon(IconName::FileText, 16., r.text_subtle))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text)
                .child(SharedString::from(file.name.clone())),
        )
        .on_click(move |_, window, cx| {
            let Some(chat) = answer.chat.clone() else {
                return;
            };
            let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
                return;
            };
            let (model, asked) = (answer.model.clone(), answer.clone());
            let still = move |cx: &App| asked.on_screen(cx);
            open_shown_file(stores, chat, at.clone(), model, still, window, cx);
        })
        .into_any_element()
}

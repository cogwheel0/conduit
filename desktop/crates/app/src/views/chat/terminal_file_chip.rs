//! A file the model showed from a terminal: its name, whatever it is, with
//! nothing read before a click. A click reads it from the terminal it names,
//! selected or not, and shows it in the terminal's viewer.

use std::rc::Rc;

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{ChatFileDto, ChatFileTerminalDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, div, px};

use crate::l10n::L10n;
use crate::views::terminal::chat::open_shown_file;

/// Whether the page still shows the answer a file was clicked in.
pub(super) type Shown = Rc<dyn Fn(&App) -> bool>;

/// A chip for each of `files` that is on a terminal, in an answer of `model`
/// in `chat`; `id` names the block they are in.
pub(super) fn terminal_file_chips(
    id: &str,
    files: &[ChatFileDto],
    chat: Option<String>,
    model: Option<&String>,
    shown: Shown,
    l10n: &L10n,
    t: &ConduitTheme,
) -> Vec<AnyElement> {
    let chip = |(n, file): (usize, &ChatFileDto)| {
        let id = ElementId::Name(format!("terminal-file-{id}-{n}").into());
        let at = file.terminal.clone()?;
        let of = (chat.clone(), model.cloned(), shown.clone());
        Some(chip(id, file, at, of, l10n, t))
    };
    files.iter().enumerate().filter_map(chip).collect()
}

fn chip(
    id: ElementId,
    file: &ChatFileDto,
    at: ChatFileTerminalDto,
    (chat, model, shown): (Option<String>, Option<String>, Shown),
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
            let Some(chat) = chat.clone() else { return };
            let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
                return;
            };
            let shown = shown.clone();
            let still = move |cx: &App| shown(cx);
            open_shown_file(stores, chat, at.clone(), model.clone(), still, window, cx);
        })
        .into_any_element()
}

//! A file the model showed from a terminal: its name, whatever it is, with
//! nothing read before a click. A click reads it from the terminal it names,
//! selected or not, and shows it in the terminal's viewer.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{ChatFileDto, ChatFileTerminalDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, ElementId, Role, SharedString, div, px};

use crate::l10n::L10n;
use crate::views::terminal::chat::open_shown_file;

/// A chip for each of `files` that is on a terminal, in an answer of `model`
/// in `chat`; `id` names the block they are in.
pub(super) fn terminal_file_chips(
    id: &str,
    files: &[ChatFileDto],
    chat: Option<String>,
    model: Option<&String>,
    l10n: &L10n,
    t: &ConduitTheme,
) -> Vec<AnyElement> {
    let chip = |(n, file): (usize, &ChatFileDto)| {
        let id = ElementId::Name(format!("terminal-file-{id}-{n}").into());
        let at = file.terminal.clone()?;
        Some(chip(id, file, at, chat.clone(), model.cloned(), l10n, t))
    };
    files.iter().enumerate().filter_map(chip).collect()
}

fn chip(
    id: ElementId,
    file: &ChatFileDto,
    at: ChatFileTerminalDto,
    chat: Option<String>,
    model: Option<String>,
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
            open_shown_file(chat, at.clone(), model.clone(), window, cx);
        })
        .into_any_element()
}

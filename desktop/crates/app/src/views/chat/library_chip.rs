//! An Open WebUI library item on a message (a canvas, an artifact, a chat,
//! a knowledge base): the core gives its kind and the server's name for it,
//! and the window draws the name beside its kind's icon. Nothing opens.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::ChatFileDto;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, ElementId, Role, SharedString, div, px};

/// The icon for a `libraryKind`; one the window does not know is `Layers`.
pub(super) fn library_icon(kind: &str) -> IconName {
    match kind {
        "canvas" => IconName::Palette,
        "artifact" => IconName::Blocks,
        "chat" => IconName::MessageSquare,
        "collection" => IconName::Database,
        _ => IconName::Layers,
    }
}

/// A file chip's look, as plain text: no pointer, no hover, no action.
pub(super) fn library_chip(
    id: ElementId,
    file: &ChatFileDto,
    kind: &str,
    t: &ConduitTheme,
) -> AnyElement {
    let r = t.roles;
    let name = SharedString::from(file.name.clone());
    div()
        .id(id)
        .role(Role::Label)
        .aria_label(name.clone())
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
        .child(icon(library_icon(kind), 16., r.text_subtle))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text)
                .child(name),
        )
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_library_kind_has_its_icon_and_an_unknown_one_a_generic_icon() {
        let icons: Vec<IconName> = ["canvas", "artifact", "chat", "collection", "folder"]
            .into_iter()
            .map(library_icon)
            .collect();
        assert_eq!(
            icons,
            [
                IconName::Palette,
                IconName::Blocks,
                IconName::MessageSquare,
                IconName::Database,
                IconName::Layers,
            ]
        );
    }
}

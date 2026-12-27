//! An Open WebUI library item on a message (a canvas, an artifact, a chat,
//! a knowledge base): the core gives its kind and the server's name for it,
//! and the window draws the name beside its kind's icon. Nothing opens.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::ChatFileDto;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, ElementId, Role, SharedString, div, px};

/// The icon for a `libraryKind`; one the window does not know is `Layers`.
fn library_icon(kind: &str) -> IconName {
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
    named_chip(
        id,
        library_icon(kind),
        file.name.clone(),
        file.name.clone(),
        t,
    )
}

/// A chip that opens nothing: `name` beside `sign`, read out as `spoken`.
pub(super) fn named_chip(
    id: ElementId,
    sign: IconName,
    name: String,
    spoken: String,
    t: &ConduitTheme,
) -> AnyElement {
    let r = t.roles;
    div()
        .id(id)
        .role(Role::Label)
        .aria_label(SharedString::from(spoken))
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
        .child(icon(sign, 16., r.text_subtle))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text)
                .child(SharedString::from(name)),
        )
        .into_any_element()
}

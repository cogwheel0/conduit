//! The row under an open folder with nothing in it.

use conduit_components::views::primitives::{TREE_INDENT, tree_guides};
use gpui_kit::{AnyElement, ElementId, Role};

use super::*;

/// "Nothing in this folder yet.", a level in, on the folder's guide line:
/// read by VoiceOver as plain text, and no stop for the keyboard (it has
/// no [`KeyRow`](crate::views::sidebar_keys::KeyRow)).
pub(super) fn folder_empty_row(
    folder: &str,
    depth: usize,
    place: Option<&TreePlace>,
    l: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let text = l.desktop_folder_empty();
    div()
        .id(ElementId::Name(format!("folder-empty-{folder}").into()))
        .relative()
        .h_full()
        .flex()
        .items_center()
        .role(Role::Label)
        .aria_label(SharedString::from(text.clone()))
        .children(place.map(|p| tree_guides(p, ROW_CONTENT_INSET, t.metrics.row_height + 1., t)))
        .pl(px(ROW_CONTENT_INSET
            + ROW_STATUS_GUTTER
            + depth as f32 * TREE_INDENT))
        .text_size(px(t.metrics.small))
        .text_color(t.roles.sidebar_text_subtle)
        .child(text)
        .into_any_element()
}

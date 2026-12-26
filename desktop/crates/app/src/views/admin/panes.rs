//! What a list or a page of the Admin Panel shows when there is nothing to draw,
//! or when it couldn't be read.

use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::{Button, ClickHandler};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, ElementId, Role, SharedString, div, px};

use super::groups::ReadFailed;
use crate::l10n::L10n;

/// A line in place of a list, with Try Again when there is something to
/// try again.
#[track_caller]
pub(super) fn message_pane(
    text: String,
    retry: Option<(String, ClickHandler)>,
    t: &ConduitTheme,
) -> impl IntoElement {
    div()
        // A group and its tab can both have one: each by where it is made.
        .id(ElementId::CodeLocation(*std::panic::Location::caller()))
        .flex_1()
        .p(px(24.))
        .flex()
        .flex_col()
        .items_center()
        .justify_center()
        .gap(px(10.))
        .child(
            div()
                .id("admin-message")
                .role(Role::Status)
                .aria_label(SharedString::from(text.clone()))
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(text),
        )
        .when_some(retry, |d, (label, retry)| {
            d.child(Button::new("admin-try-again", label).on_click(retry))
        })
}

/// A failed read in place of what it would have shown. Not-admin draws
/// nothing here: the whole panel gives way to it.
#[track_caller]
pub(super) fn failed_pane(
    failed: ReadFailed,
    server: &str,
    retry: ClickHandler,
    l: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    match failed {
        ReadFailed::NotAdmin => div().into_any_element(),
        ReadFailed::Gone => message_pane(l.desktop_admin_group_gone(), None, t).into_any_element(),
        ReadFailed::Unreachable => message_pane(
            l.desktop_admin_unreachable(server),
            Some((l.desktop_try_again(), retry)),
            t,
        )
        .into_any_element(),
    }
}

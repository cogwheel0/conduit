//! What couldn't be read, with Try Again beside it.

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, ClickHandler, settings_row};
use conduit_components::views::settings::settings_section;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Div, SharedString, div, px};

use crate::l10n::ActiveL10n as _;

fn try_again(id: &'static str, retry: ClickHandler, cx: &App) -> impl IntoElement {
    div()
        .debug_selector(move || id.into())
        .child(Button::new(id, cx.l10n().desktop_try_again()).on_click(retry))
}

/// `text` where the content would be, in a sheet or a pane. `id` is the
/// button's.
pub fn line(id: &'static str, text: String, retry: ClickHandler, cx: &App) -> Div {
    let t = cx.conduit();
    let text = SharedString::from(text);
    div()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(8.))
        .child(
            div()
                .id(SharedString::from(format!("{id}-text")))
                .role(gpui_kit::Role::Status)
                .aria_label(text.clone())
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(text),
        )
        .child(try_again(id, retry, cx))
}

/// `text` as a row of a settings group.
pub fn row(id: &'static str, text: String, retry: ClickHandler, cx: &App) -> AnyElement {
    settings_row(None, text, None, try_again(id, retry, cx), cx).into_any_element()
}

/// The settings group `title` when what it shows couldn't be read.
pub fn section(
    id: &'static str,
    title: String,
    text: String,
    retry: ClickHandler,
    cx: &App,
) -> AnyElement {
    settings_section(title, None, vec![row(id, text, retry, cx)], cx).into_any_element()
}

//! What couldn't be read, with Try Again beside it.

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, ClickHandler, setting_row, settings_row};
use conduit_components::views::settings::settings_section;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Div, SharedString, div, px};

use crate::l10n::ActiveL10n as _;

/// Something whose first read failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unread {
    Failed,
    /// Try Again was pressed.
    AskedAgain,
}

fn try_again(
    id: &'static str,
    asked: bool,
    retry: ClickHandler,
    cx: &App,
) -> impl IntoElement + use<> {
    div().debug_selector(move || id.into()).child(
        Button::new(id, cx.l10n().desktop_try_again())
            .disabled(asked)
            .on_click(retry),
    )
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
        .child(try_again(id, false, retry, cx))
}

/// `text` as a row of a settings group.
pub fn row(id: &'static str, text: String, retry: ClickHandler, cx: &App) -> AnyElement {
    unread_row(id, text, Unread::Failed, retry, cx)
}

/// [`row`], which says that it loads once it was asked again.
pub fn unread_row(
    id: &'static str,
    text: String,
    unread: Unread,
    retry: ClickHandler,
    cx: &App,
) -> AnyElement {
    let (says, again) = parts(id, text, unread, retry, cx);
    settings_row(None, says, None, again, cx).into_any_element()
}

/// [`unread_row`] in a form, whose labels start at the card's inset: no row there has
/// an icon.
pub fn form_unread_row(
    id: &'static str,
    text: String,
    unread: Unread,
    retry: ClickHandler,
    cx: &App,
) -> AnyElement {
    let (says, again) = parts(id, text, unread, retry, cx);
    setting_row(says, None, again, cx).into_any_element()
}

/// What the row says, and its button.
fn parts(
    id: &'static str,
    text: String,
    unread: Unread,
    retry: ClickHandler,
    cx: &App,
) -> (String, impl IntoElement + use<>) {
    let asked = unread == Unread::AskedAgain;
    let says = if asked {
        cx.l10n().desktop_loading()
    } else {
        text
    };
    (says, try_again(id, asked, retry, cx))
}

/// The settings group `title` when what it shows couldn't be read.
pub fn section(
    id: &'static str,
    title: String,
    text: String,
    retry: ClickHandler,
    cx: &App,
) -> AnyElement {
    unread_section(id, title, text, Unread::Failed, retry, cx)
}

/// [`section`], with [`unread_row`] in it.
pub fn unread_section(
    id: &'static str,
    title: String,
    text: String,
    unread: Unread,
    retry: ClickHandler,
    cx: &App,
) -> AnyElement {
    let row = unread_row(id, text, unread, retry, cx);
    settings_section(title, None, vec![row], cx).into_any_element()
}

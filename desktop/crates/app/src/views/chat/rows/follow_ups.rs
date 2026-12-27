//! The follow-up questions suggested under an answer.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_components::views::focus::ControlExt as _;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, div, px, relative};

use super::RowHost;
use crate::l10n::ActiveL10n as _;

/// The questions of `items`, each sent alone when clicked.
pub(super) fn follow_up_list(
    key: &str,
    items: &[String],
    host: &RowHost,
    t: &ConduitTheme,
    cx: &App,
) -> AnyElement {
    let r = t.roles;
    let m = t.metrics;
    let l10n = cx.l10n().clone();
    // SPEC's Follow-up Row: plain rows led by "↳", glyph and text at body
    // size in the text colour, no heading, chip or card. The hover fill
    // reaches 8 past the text on each side (the row is drawn 8 wider than
    // the column's edge), so nothing moves under the pointer as it shows.
    div()
        .id(ElementId::Name(format!("follow-ups-{key}").into()))
        .role(Role::List)
        .aria_label(SharedString::from(l10n.desktop_suggestions_heading()))
        .flex()
        .flex_col()
        .children(items.iter().enumerate().map(|(i, text)| {
            let pane = host.pane.clone();
            let send = text.clone();
            div()
                .id(ElementId::Name(format!("follow-up-{key}-{i}").into()))
                .debug_selector({
                    let key = key.to_string();
                    move || format!("follow-up-{key}-{i}")
                })
                .role(Role::Button)
                .aria_label(SharedString::from(text.clone()))
                .mx(px(-FOLLOW_UP_INSET))
                .px(px(FOLLOW_UP_INSET))
                .py(px(5.))
                .flex()
                .items_start()
                .gap(px(10.))
                .rounded(px(8.))
                .cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .keyboard_border(cx)
                .text_size(px(m.body))
                .line_height(relative(FOLLOW_UP_LEADING))
                .text_color(r.text)
                // On the first line's centre, as the phone sets it.
                .child(
                    div()
                        .flex_none()
                        .h(px(m.body * FOLLOW_UP_LEADING))
                        .flex()
                        .items_center()
                        .child(icon(IconName::CornerDownRight, m.body, r.text)),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(SharedString::from(text.clone())),
                )
                .on_click(move |_, window, cx| {
                    let text = send.clone();
                    pane.send(text, window, cx);
                })
        }))
        .into_any_element()
}

/// How far a follow-up's hover fill reaches past its text (SPEC: the row's
/// padding `[5,8]` on hover).
const FOLLOW_UP_INSET: f32 = 8.;
/// A follow-up's line height: rows 28 apart at 15 pt (`v3-chat-light`).
const FOLLOW_UP_LEADING: f32 = 1.2;

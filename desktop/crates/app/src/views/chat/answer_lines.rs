//! The quiet lines under an answer: that it is waited for, and that its
//! question ran out.

use conduit_components::assets::{IconName, icon};
use conduit_components::motion;
use conduit_components::theme::ConduitTheme;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, Window, div, px};

use super::blocks::spinner;
use crate::l10n::L10n;

/// "Waiting for the answer…": a soft band of highlight gliding along it, or
/// under Reduce Motion a still line beside a spinner (an activity
/// indicator, which macOS keeps turning under Reduce Motion).
pub(super) fn waiting(
    mk: &str,
    t: &ConduitTheme,
    l10n: &L10n,
    window: &mut Window,
    cx: &App,
) -> AnyElement {
    let (r, m) = (t.roles, t.metrics);
    let text = SharedString::from(l10n.desktop_waiting_for_answer());
    let line = div()
        .id(ElementId::Name(format!("waiting-{mk}").into()))
        .flex()
        .items_center()
        .gap(px(6.))
        .h(px(22.))
        .text_size(px(m.control))
        .text_color(r.text_subtle);
    if cx.reduce_motion() {
        line.child(spinner(
            ElementId::Name(format!("waiting-spinner-{mk}").into()),
            13.,
            r.text_faint,
        ))
        .child(text)
        .into_any_element()
    } else {
        line.child(motion::shimmer_text(
            text,
            m.control,
            r.text_subtle,
            r.text,
            window,
            cx,
        ))
        .into_any_element()
    }
}

/// Its question ran out before the user answered it.
pub(super) fn ran_out(key: &str, t: &ConduitTheme, l10n: &L10n) -> AnyElement {
    let (r, m) = (t.roles, t.metrics);
    let words: SharedString = l10n.chat_question_ran_out().into();
    let id = format!("question-ran-out-{key}");
    div()
        .id(ElementId::Name(id.clone().into()))
        .debug_selector(move || id)
        .role(Role::Status)
        .aria_label(words.clone())
        .flex()
        .gap(px(6.))
        .text_size(px(m.small))
        .text_color(r.text_subtle)
        .child(
            div()
                .flex_none()
                .pt(px(2.))
                .child(icon(IconName::Clock, 12., r.text_subtle)),
        )
        .child(div().min_w_0().child(words))
        .into_any_element()
}

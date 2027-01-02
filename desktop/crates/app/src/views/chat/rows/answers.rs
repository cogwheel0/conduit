//! The answers to a question Hermes asks in its answer.

use conduit_components::views::kit::Button;
use conduit_protocol::AnswerQuestionDto;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, div, px};

use super::RowHost;
use crate::l10n::ActiveL10n as _;

/// Between two buttons, side by side and in rows.
const GAP: f32 = 8.;

/// A button for each answer to `question`, which sends its words alone, once. They rest
/// where no message `can_go` yet.
pub(super) fn answer_buttons(
    key: &str,
    question: &AnswerQuestionDto,
    can_go: bool,
    host: &RowHost,
    cx: &App,
) -> AnyElement {
    let l10n = cx.l10n();
    let yes_or_no = question.options.is_empty();
    let words = if yes_or_no {
        vec![
            l10n.desktop_elicitation_yes(),
            l10n.desktop_elicitation_no(),
        ]
    } else {
        question.options.clone()
    };
    div()
        .id(ElementId::Name(format!("answers-{key}").into()))
        .role(Role::Group)
        .flex()
        .flex_wrap()
        .gap(px(GAP))
        .children(words.into_iter().enumerate().map(|(i, words)| {
            let (host, key, send) = (host.clone(), key.to_string(), words.clone());
            let button = Button::new(format!("answer-{key}-{i}"), words)
                .shrinks()
                .disabled(!can_go)
                .on_click(std::rc::Rc::new(move |_, window, cx| {
                    if still_asks(&host, &key, cx) && host.pane.takes_words(cx) {
                        host.pane.send(send.clone(), window, cx);
                    }
                }));
            div()
                .max_w_full()
                .child(if question.danger && yes_or_no && i == 0 {
                    button.danger()
                } else {
                    button
                })
        }))
        .into_any_element()
}

/// Whether the answer `key` is still the last, with no message sent or waiting
/// since it was drawn.
fn still_asks(host: &RowHost, key: &str, cx: &App) -> bool {
    host.store.upgrade().is_some_and(|store| {
        let store = store.read(cx);
        !store.message_waits(cx)
            && (store.row_for_key(key))
                .and_then(|row| store.item(row))
                .is_some_and(|item| item.last_answer && !item.streaming)
    })
}

//! The answers to a question Hermes asks in its answer.

use conduit_components::views::focus::{RING_GAP, RING_WIDTH};
use conduit_components::views::kit::Button;
use conduit_protocol::AnswerQuestionDto;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, MouseButton, Role, WeakEntity, Window, div, px};

use super::{AssistantRow, Offered, RowHost, RowSink};
use crate::l10n::ActiveL10n as _;

/// Between two buttons, side by side and in rows.
const GAP: f32 = 8.;

impl Offered {
    /// The room that the keyboard's ring takes around a button, outside of them.
    pub(super) fn ring_room(&self) -> f32 {
        match self {
            Self::Answers(_) => RING_GAP + RING_WIDTH,
            Self::Suggestions(_) => 0.,
        }
    }
}

impl AssistantRow {
    /// The answer asks something that a button can answer.
    pub(super) fn asks(&self) -> bool {
        self.item.question.is_some()
    }
}

impl RowSink {
    /// The keyboard goes to the message box.
    fn focus_message_box(&self, window: &mut Window, cx: &mut App) {
        match self {
            Self::Pane(p) => {
                let _ = p.update(cx, |p, cx| p.focus_composer(window, cx));
            }
            Self::QuickAsk(q) => {
                let _ = q.update(cx, |q, cx| q.focus_composer(window, cx));
            }
            Self::None => {}
        }
    }
}

impl RowHost {
    /// No message can go yet, as the composer says ([`RowFlags::awaits_models`]).
    pub fn awaits_models(&self, cx: &App) -> bool {
        (self.composer.as_ref().and_then(WeakEntity::upgrade))
            .is_some_and(|c| !c.read(cx).can_name_model())
    }
}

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
        // A click leaves the keyboard where it is, on a button that rests, too.
        .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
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
                        // The button goes, and can have had the keyboard.
                        host.pane.focus_message_box(window, cx);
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

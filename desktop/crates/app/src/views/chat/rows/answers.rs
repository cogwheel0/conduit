//! The answers to a question Hermes asks in its answer.

use std::collections::HashSet;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::focus::{ControlExt as _, RING_GAP, RING_WIDTH, Ring};
use conduit_components::views::kit::{Button, ClickHandler};
use conduit_protocol::AnswerQuestionDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ElementId, MouseButton, Role, SharedString, Toggled, WeakEntity, Window, div,
    px,
};

use super::{AssistantRow, Offered, RowHost, RowSink};
use crate::l10n::ActiveL10n as _;
use crate::views::settings::controls::check_mark;

/// Between two buttons, side by side and in rows.
const GAP: f32 = 8.;
const ROW_RADIUS: f32 = 7.;

impl Offered {
    /// The room that the keyboard's ring takes around a button, outside of them.
    pub(super) fn ring_room(&self) -> f32 {
        match self {
            Self::Answers(_) => RING_GAP + RING_WIDTH,
            Self::Suggestions(_) => 0.,
        }
    }
}

/// What is ticked, and for which question, with the text it stood in: the same answer can
/// ask another once it was regenerated.
#[derive(Default)]
pub(super) struct Ticked {
    asked: Option<(AnswerQuestionDto, String)>,
    words: HashSet<String>,
}

impl AssistantRow {
    /// The answer asks something that a button can answer.
    pub(super) fn asks(&self) -> bool {
        self.item.question.is_some()
    }

    /// What is ticked for the question as it stands.
    fn ticked(&self) -> Option<&HashSet<String>> {
        let (question, text) = self.chosen.asked.as_ref()?;
        let same = self.item.question.as_ref() == Some(question) && self.item.text.trim() == text;
        same.then_some(&self.chosen.words)
    }

    /// Which of `question`'s answers are ticked.
    pub(super) fn ticks(&self, question: &AnswerQuestionDto) -> Vec<bool> {
        let ticked = self.ticked();
        (question.options.iter())
            .map(|words| ticked.is_some_and(|ticked| ticked.contains(words)))
            .collect()
    }

    /// Something is ticked that was not sent: only this row knows of it.
    pub(super) fn has_ticks(&self) -> bool {
        self.ticked().is_some_and(|ticked| !ticked.is_empty())
    }

    /// Ticks `words`, or takes the tick back.
    pub(in crate::views::chat) fn tick(&mut self, words: &str) {
        if self.ticked().is_none() {
            self.chosen = Ticked {
                asked: (self.item.question.clone())
                    .map(|question| (question, self.item.text.trim().to_string())),
                words: HashSet::new(),
            };
        }
        if !self.chosen.words.remove(words) {
            self.chosen.words.insert(words.to_string());
        }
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
            let button = Button::new(format!("answer-{key}-{i}"), words.clone())
                .shrinks()
                .disabled(!can_go)
                .on_click(pressed(host, key, words));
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

/// A row to tick for each answer to `question`, and a Send that rests until one of them is:
/// those with `ticks` go as one message, in the order they were asked in, a line each.
#[allow(clippy::too_many_arguments)]
pub(super) fn several_answers(
    key: &str,
    question: &AnswerQuestionDto,
    ticks: &[bool],
    can_go: bool,
    host: &RowHost,
    row: &WeakEntity<AssistantRow>,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let (r, m) = (t.roles, t.metrics);
    let count = question.options.len();
    let rows: Vec<AnyElement> = (question.options.iter().zip(ticks).enumerate())
        .map(|(i, (words, &on))| {
            let (row, pressed) = (row.clone(), words.clone());
            div()
                .id(ElementId::Name(format!("choose-{key}-{i}").into()))
                .debug_selector(|| format!("choose-{key}-{i}"))
                .role(Role::CheckBox)
                .aria_label(SharedString::from(words.clone()))
                .aria_toggled(if on { Toggled::True } else { Toggled::False })
                .aria_position_in_set(i + 1)
                .aria_size_of_set(count)
                .max_w_full()
                .min_h(px(m.row_height))
                .px(px(8.))
                .py(px(4.))
                .flex()
                .items_center()
                .gap(px(10.))
                .rounded(px(ROW_RADIUS))
                .cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .child(check_mark(on, &t))
                .child(
                    div()
                        .min_w_0()
                        .text_size(px(m.control))
                        .text_color(r.text)
                        .child(SharedString::from(words.clone())),
                )
                .on_click(move |_, _, cx| {
                    let _ = row.update(cx, |row, cx| {
                        row.tick(&pressed);
                        cx.notify();
                    });
                })
                .keyboard_control(Ring::Inset(ROW_RADIUS), window, cx)
                .into_any_element()
        })
        .collect();
    let told = (question
        .options
        .iter()
        .zip(ticks)
        .filter(|(_, on)| **on)
        .map(|(words, _)| words.clone()))
    .collect::<Vec<_>>()
    .join("\n");
    let send = Button::new(format!("answer-{key}-send"), cx.l10n().send())
        .disabled(!can_go || told.is_empty())
        .on_click(pressed(host, key, told));
    div()
        .id(ElementId::Name(format!("answers-{key}").into()))
        .role(Role::Group)
        // A click leaves the keyboard where it is, on a button that rests, too.
        .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
        .flex()
        .flex_col()
        .items_start()
        .gap(px(2.))
        .children(rows)
        .child(div().mt(px(GAP - 2.)).child(send))
        .into_any_element()
}

/// Sends `words` alone, once, as the button under the answer `key` is pressed.
fn pressed(host: &RowHost, key: &str, words: String) -> ClickHandler {
    let (host, key) = (host.clone(), key.to_string());
    std::rc::Rc::new(move |_, window, cx| {
        if still_asks(&host, &key, cx) && host.pane.takes_words(cx) {
            host.pane.send(words.clone(), window, cx);
            // The button goes, and can have had the keyboard.
            host.pane.focus_message_box(window, cx);
        }
    })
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

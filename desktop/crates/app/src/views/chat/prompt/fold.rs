//! The prompt's card folded to the answer given, and what it says of that. It leaves as
//! it was drawn last, though the answer is forgotten by then.

use super::*;
use crate::views::approvals::folded::{send_again, unconfirmed_words};

/// How the card is drawn.
#[derive(Clone, Default)]
pub(super) struct Look {
    /// The answer it is folded to, and whether nothing says that it arrived.
    folded: Option<(PromptGiven, bool)>,
    said: Option<Said>,
}

#[derive(Clone)]
enum Said {
    Alert(String),
    Note(String),
}

impl PromptCard {
    /// How the card for `prompt`, which waits, is to be drawn.
    pub(super) fn look_now(&self, prompt: &ChatPromptDto, l10n: &L10n, cx: &App) -> Look {
        let Some(store) = self.store.as_ref() else {
            return Look::default();
        };
        let store = store.read(cx);
        let said = if store.prompt_unsure && !store.prompt_busy {
            let mut words = unconfirmed_words(true, l10n);
            if store.prompt_failed {
                words = format!("{words}\n{}", l10n.libre_chat_answer_failed());
            }
            Some(Said::Alert(words))
        } else if store.prompt_busy {
            Some(Said::Note(l10n.prompt_answer_sending()))
        } else if prompt.reconnecting {
            Some(Said::Note(l10n.computer_reconnecting()))
        } else if store.prompt_failed {
            Some(Said::Note(l10n.desktop_approval_failed()))
        } else if let (Some(field), Some(form)) = (&store.prompt_invalid, &prompt.elicitation) {
            let field = elicitation::field_title(form, field);
            Some(Said::Alert(l10n.desktop_elicitation_invalid_value(&field)))
        } else {
            None
        };
        Look {
            folded: self.fold(cx),
            said,
        }
    }

    /// The card for `prompt`, drawn as `look`.
    pub(super) fn drawn_as(
        &mut self,
        prompt: &ChatPromptDto,
        look: Look,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> ApprovalCard {
        let card = match look.folded {
            Some((given, unsure)) => self.folded(prompt, &given, unsure, l10n, cx),
            None => self.card(prompt, l10n, window, cx),
        };
        let card = card.room(self.room);
        match look.said {
            Some(Said::Alert(words)) => card.alert(words),
            Some(Said::Note(words)) => card.note(words),
            None => card,
        }
    }

    /// The answer the card is folded to, and whether nothing says that it arrived.
    pub(super) fn fold(&self, cx: &App) -> Option<(PromptGiven, bool)> {
        let store = self.store.as_ref()?.read(cx);
        let given = store.prompt_given.clone()?;
        let unsure = store.prompt_unsure && !store.prompt_busy;
        (store.prompt_busy || unsure).then_some((given, unsure))
    }

    /// The card folded to the answer `given`.
    fn folded(
        &self,
        prompt: &ChatPromptDto,
        given: &PromptGiven,
        unsure: bool,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> ApprovalCard {
        let approval = prompt.kind == ChatPromptKind::ToolApproval;
        let answer = match given {
            PromptGiven::Answers(items) => items
                .iter()
                .map(|item| said(prompt, item))
                .collect::<Vec<_>>()
                .join("\n"),
            PromptGiven::Decision(true) if approval => l10n.hermes_approval_approve_action(),
            PromptGiven::Decision(false) if approval => l10n.hermes_approval_deny_action(),
            PromptGiven::Decision(true) => l10n.confirm(),
            PromptGiven::Decision(false) => l10n.cancel(),
        };
        let source = l10n.desktop_prompt_question();
        let title = match prompt.questions.first() {
            _ if approval => tool_question(&prompt.title, l10n),
            Some(q) if q.header.trim().is_empty() => q.question.clone(),
            Some(q) => q.header.clone(),
            None if prompt.title.trim().is_empty() => l10n.confirm(),
            None => prompt.title.clone(),
        };
        let mut actions = vec![];
        if unsure {
            let this = cx.entity().downgrade();
            actions.push(send_again(&prompt.id, l10n, move |cx| {
                let _ = this.update(cx, |s, cx| {
                    s.primary(cx);
                });
            }));
        }
        ApprovalCard::new(
            prompt.id.clone(),
            title,
            answer,
            source,
            ApprovalKind::Message,
        )
        .tile(IconName::MessageSquare)
        .actions(actions)
    }
}

/// What `item` answers, in words.
fn said(prompt: &ChatPromptDto, item: &conduit_protocol::ChatPromptAnswerItem) -> String {
    let question = prompt.questions.iter().find(|q| q.id == item.question_id);
    let option = item
        .option_index
        .and_then(|i| question?.options.get(usize::try_from(i).ok()?));
    match option {
        Some(option) => option.label.clone(),
        None => item.text.clone().unwrap_or_default(),
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::*;
    use crate::stores::chat::Subscribe;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A question folds with the press, and leaves folded once its answer is taken.
    #[gpui_kit::test]
    fn an_answered_question_leaves_as_it_was_folded(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatPromptsGet>(|_| {
            Ok(json!({"chatId": "c1", "prompt": {
                "id": "p1", "chatId": "c1", "kind": "askUser",
                "questions": [{
                    "id": "q", "header": "Departure", "question": "When?",
                    "options": [
                        {"label": "Morning", "description": "Calm"},
                        {"label": "Evening", "description": "Windy"},
                    ],
                }],
            }}))
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let s = store.clone();
        let (_, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(s), cx);
            card
        });
        let height = |ms: u64, vcx: &mut VisualTestContext| {
            vcx.executor().advance_clock(Duration::from_millis(ms));
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx)
            });
            vcx.run_until_parked();
            vcx.debug_bounds("approval-card").map(|b| b.size.height)
        };
        for _ in 0..4 {
            height(100, vcx);
        }
        let open = height(100, vcx).expect("the question");

        let _held = daemon.hold::<methods::ChatPromptsAnswer>();
        store.update(vcx, |s, cx| {
            let answer = ChatPromptAnswerItem {
                question_id: "q".into(),
                option_index: Some(0),
                text: None,
            };
            s.answer_prompt(vec![answer], cx)
        });
        vcx.run_until_parked();
        let folded = height(16, vcx).expect("the answer");
        assert!(folded < open, "it doesn't fold: {folded:?} of {open:?}");

        daemon.on::<methods::ChatPromptsGet>(|_| Ok(json!({"chatId": "c1"})));
        store.update(vcx, |s, cx| s.refresh_prompt(cx));
        vcx.run_until_parked();
        store.read_with(vcx, |s, _| assert!(s.prompt.is_none()));
        let mut frames = 0;
        while let Some(height) = height(16, vcx) {
            assert_eq!(height, folded, "frame {frames}");
            frames += 1;
            assert!(frames < 200, "it stays");
        }
        assert!(frames > 3, "seen in {frames} frames");
    }
}

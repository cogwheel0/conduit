//! A question's card folded to the answer given: while that is on its way, and where
//! nothing says whether it arrived. It never says that the answer was taken; the card
//! goes then.

use super::*;
use crate::stores::ui_requests::{ClarifyQuestion, Unconfirmed, is_hermes_question, unconfirmed};

/// What a card says where nothing is known of its answer.
pub fn unconfirmed_words(again: bool, l10n: &L10n) -> String {
    let said = l10n.prompt_answer_unsure();
    if again {
        format!("{said} {}", l10n.prompt_answer_counts_once())
    } else {
        said
    }
}

/// Send Again, for the same answer.
pub fn send_again(id: &str, l10n: &L10n, on_click: impl Fn(&mut App) + 'static) -> ApprovalAction {
    ApprovalAction::new(
        SharedString::from(format!("again-{id}")),
        l10n.prompt_answer_send_again(),
    )
    .primary()
    .shortcut(ALLOW_KEYS)
    .on_click(Rc::new(
        move |_: &ClickEvent, _: &mut Window, cx: &mut App| on_click(cx),
    ))
}

/// Whether the card of `top` folds with the press: a question's does, but for one of
/// several of LibreChat's that the next follows, as they are sent together.
fn folds_at_once(top: &UiRequest) -> bool {
    is_hermes_question(top)
        || matches!(
            card(top),
            Card::LibreChatQuestion(q) if q.progress.is_none_or(|(index, count)| index == count)
        )
}

/// What a folded card shows.
#[derive(Clone)]
pub(super) struct Folded {
    title: String,
    /// In words; none for what was typed as a secret.
    answer: Option<String>,
    icon: IconName,
    note: String,
    /// Nothing says whether the answer arrived.
    last: Option<Unconfirmed>,
}

impl ApprovalsView {
    /// The card of `top`, folded.
    pub(super) fn folded_card(
        &self,
        top: &UiRequest,
        Folded {
            title,
            answer,
            icon,
            note,
            last,
        }: Folded,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> ApprovalCard {
        let id = top.request_id.clone();
        let source = match card(top) {
            Card::LibreChatTool(_) | Card::LibreChatQuestion(_) => l10n.desktop_server_asks(),
            _ => l10n.desktop_hermes_agent(),
        };
        let folded = ApprovalCard::new(
            id.clone(),
            title,
            answer.unwrap_or_default(),
            source,
            ApprovalKind::Message,
        )
        .tile(icon);
        let Some(last) = last else {
            return folded.note(note).actions(vec![]);
        };
        let mut actions = vec![];
        if last.again {
            let this = cx.entity().downgrade();
            actions.push(send_again(&id.clone(), l10n, move |cx| {
                let _ = this.update(cx, |s, cx| s.send_again(&id, cx));
            }));
        }
        folded.alert(note).actions(actions)
    }

    /// What [`Self::folded_card`] shows; none while `top` waits for an answer.
    pub(super) fn fold(
        &self,
        top: &UiRequest,
        answering: bool,
        l10n: &L10n,
        cx: &App,
    ) -> Option<Folded> {
        let last = unconfirmed(top);
        if last.is_none() && !(answering && folds_at_once(top)) {
            return None;
        }
        let (title, answer, icon) = self.folded_to(top, last.as_ref(), l10n, cx)?;
        let last = last.filter(|_| !answering);
        let note = match &last {
            Some(last) => {
                let unsure = unconfirmed_words(last.again, l10n);
                match self.why_not_again(top, last, l10n, cx) {
                    Some(why) => format!("{unsure}\n{why}"),
                    None => unsure,
                }
            }
            None => l10n.prompt_answer_sending(),
        };
        Some(Folded {
            title,
            answer,
            icon,
            note,
            last,
        })
    }

    /// Why sending the `last` answer to `top` again failed, if it did.
    fn why_not_again(
        &self,
        top: &UiRequest,
        last: &Unconfirmed,
        l10n: &L10n,
        cx: &App,
    ) -> Option<String> {
        let requests = self.stores.ui_requests.read(cx);
        let refused = requests.hermes_failed.get(&top.request_id);
        held_back_words(&top.detail, l10n)
            .or_else(|| {
                let error = refused?.as_ref()?;
                Some(hermes_answer_failed(&card(top), Some(error), l10n))
            })
            .or_else(|| last.failed.then(|| l10n.libre_chat_answer_failed()))
    }

    /// The title, the answer in words, and the icon of `top`'s folded card.
    fn folded_to(
        &self,
        top: &UiRequest,
        last: Option<&Unconfirmed>,
        l10n: &L10n,
        cx: &App,
    ) -> Option<(String, Option<String>, IconName)> {
        let given = last.and_then(|l| l.given.clone());
        Some(match card(top) {
            Card::Hermes {
                summary,
                target,
                choices,
                ..
            } => {
                let sandbox = target.is_some();
                let (asked, _) = hermes_cards::sandbox_wording(summary, target, &choices, l10n);
                let label = given.map(|c| hermes_cards::approval_label(&c, sandbox, l10n));
                // The answer first: a long command is cut after a few lines.
                let lines: Vec<_> = label.into_iter().chain([asked]).collect();
                let title = l10n.desktop_approval_required();
                (title, Some(lines.join("\n")), IconName::Bot)
            }
            Card::HermesClarify { questions, .. } => {
                let answers = || {
                    hermes_cards::answers(&questions, |q| self.draft_of(q, cx))
                        .into_iter()
                        .map(|a| a.answer.unwrap_or_else(|| l10n.hermes_clarify_skip()))
                        .collect::<Vec<_>>()
                        .join("\n")
                };
                let title = l10n.hermes_clarification_title();
                let answer = given.unwrap_or_else(answers);
                (title, Some(answer), IconName::MessageSquare)
            }
            Card::HermesSecret { sudo: true, .. } => {
                (l10n.hermes_sudo_title(), None, IconName::Lock)
            }
            Card::HermesSecret { .. } => (l10n.hermes_secret_title(), None, IconName::KeyRound),
            Card::HermesSetup { .. } => {
                let chosen = self.setup.as_ref().filter(|(id, _)| *id == top.request_id);
                let value = given.or_else(|| chosen.map(|(_, value)| value.clone()));
                let label = value.map(|v| match v.as_str() {
                    "approve" => l10n.hermes_set_up(),
                    _ => l10n.hermes_not_now(),
                });
                (l10n.hermes_mcp_setup_title(), label, IconName::Server)
            }
            Card::LibreChatTool(t) => {
                let label = given.map(|given| {
                    let decision = t.allowed.iter().find(|d| d.wire() == given);
                    match decision {
                        Some(LibreChatDecision::Approve) => l10n.hermes_approval_approve_action(),
                        Some(LibreChatDecision::Reject) => l10n.hermes_approval_deny_action(),
                        Some(LibreChatDecision::Edit) => l10n.edit(),
                        _ => given,
                    }
                });
                let title = l10n.libre_chat_approval_run(&librechat_tool_name(&t.tool));
                (title, label, IconName::Bot)
            }
            Card::LibreChatQuestion(q) => {
                let answer = given.or_else(|| self.words_for(&q.question, cx));
                (q.question.text, answer, IconName::MessageSquare)
            }
            _ => return None,
        })
    }

    /// What is picked or typed for LibreChat's `question`, whose choices go by their place.
    fn words_for(&self, question: &ClarifyQuestion, cx: &App) -> Option<String> {
        let (draft, typed) = self.draft_of(question, cx);
        let picked: Vec<_> = (question.choices.iter())
            .filter(|choice| draft.choices.contains(&choice.value))
            .map(|choice| choice.label.clone())
            .collect();
        if picked.is_empty() {
            return draft.answer(question, &typed);
        }
        Some(picked.join(", "))
    }

    /// Sends the last answer to `request_id` once more.
    pub(super) fn send_again(&mut self, request_id: &str, cx: &mut Context<Self>) {
        let Some(request) = self.waiting(request_id, cx) else {
            return;
        };
        if !unconfirmed(&request).is_some_and(|last| last.again) {
            return;
        }
        if is_hermes_question(&request) {
            self.answer_hermes(request_id, vec![], None, cx);
        } else {
            let again = Answer::new(conduit_protocol::ui_request_detail::AGAIN);
            self.answer(request_id, again, false, cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{HermesDecisionResult, HermesDecisionStatus, UiRequestKind, methods};
    use gpui_kit::{TestAppContext, VisualTestContext};
    use serde_json::{Value, json};

    use super::super::answer_tests::{Bench, bench, request};
    use super::*;

    const WORDS: &str = "No confirmation came back. Your answer may or may not have arrived.";
    const ONCE: &str = "You can send the same answer again. It counts only once.";

    fn ask(b: &Bench, request: UiRequest, vcx: &mut VisualTestContext) {
        (b.stores.ui_requests).update(vcx, |u, cx| u.on_request(request, cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
    }

    /// The top card's answer, its line, and whether it can be sent again; none
    /// while the card is open.
    fn shown(b: &Bench, vcx: &mut VisualTestContext) -> Option<(Option<String>, String, bool)> {
        b.view.read_with(vcx, |v, cx| {
            let requests = v.stores.ui_requests.read(cx);
            let top = requests.top().expect("a card").clone();
            let answering = requests.answering.contains(&top.request_id);
            let folded = v.fold(&top, answering, cx.l10n(), cx)?;
            let again = folded.last.is_some_and(|last| last.again);
            Some((folded.answer, folded.note, again))
        })
    }

    fn with(mut detail: Value, more: Value) -> Value {
        let more = more.as_object().unwrap().clone();
        detail.as_object_mut().unwrap().extend(more);
        detail
    }

    /// A question of Hermes's folds to the answer with the press. Refused, it is
    /// open again with what was typed; with nothing known, it stays folded, says so
    /// and sends the very same answer once more.
    #[gpui_kit::test]
    fn a_question_folds_to_its_answer_and_sends_it_again(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        let question = json!({"questions": [{"id": "q0", "text": "Which paint?", "choices": []}]});
        let asked = |more| {
            request(
                "c",
                UiRequestKind::HermesClarify,
                with(question.clone(), more),
            )
        };
        ask(&b, asked(json!({})), vcx);
        assert_eq!(shown(&b, vcx), None);
        let field = (b.view).read_with(vcx, |v, _| v.clarify_inputs["q0"].clone());
        vcx.update(|window, cx| field.update(cx, |i, cx| i.set_value("White", window, cx)));

        let status = |status| HermesDecisionResult { status };
        (b.daemon).returns::<methods::HermesDecisionsAnswer>(status(HermesDecisionStatus::Failed));
        let held = b.daemon.hold::<methods::HermesDecisionsAnswer>();
        b.view.update(vcx, |v, cx| assert!(v.allow(cx)));
        vcx.run_until_parked();
        let white = Some("White".to_string());
        let sending = "Sending your answer…".to_string();
        assert_eq!(shown(&b, vcx), Some((white.clone(), sending, false)));
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            shown(&b, vcx),
            None,
            "a refused answer left the card folded"
        );
        vcx.update(|_, cx| assert_eq!(forms::raw(&field, cx), "White"));

        ask(
            &b,
            asked(json!({"unconfirmed": "again", "given": "White"})),
            vcx,
        );
        let unsure = format!("{WORDS} {ONCE}");
        assert_eq!(shown(&b, vcx), Some((white.clone(), unsure.clone(), true)));
        b.view.update(vcx, |v, cx| assert!(v.deny(cx)));
        vcx.run_until_parked();
        let calls = || b.daemon.calls::<methods::HermesDecisionsAnswer>();
        assert_eq!(calls().len(), 1, "another answer went after the first");
        b.view.update(vcx, |v, cx| assert!(v.allow(cx)));
        vcx.run_until_parked();
        assert_eq!(calls().len(), 2);
        assert_eq!(calls()[1], json!({"requestId": "c", "answers": []}));

        // That it failed then says nothing of the first.
        let failed = json!({"unconfirmed": "again", "given": "White", "failed": true});
        ask(&b, asked(failed), vcx);
        let both = format!("{unsure}\nCouldn't send your answer. Try again.");
        assert_eq!(shown(&b, vcx), Some((white, both, true)));
    }

    /// A question of LibreChat's folds to what was picked or typed, too; one that another
    /// follows is not sent yet, and stays as it is.
    #[gpui_kit::test]
    fn a_librechat_question_folds_to_its_answer(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        (b.stores.navigation).update(vcx, |n, cx| n.open("chat-a", cx));
        let trails = json!([
            {"label": "North Ridge", "value": "north"},
            {"label": "Lake Loop", "value": "lake"},
            {"label": "Old Mill", "value": "mill"},
        ]);
        for (id, progress, options, answer) in [
            ("q1", None, trails.clone(), Some("North Ridge, Lake Loop")),
            ("q2", Some("2/2"), json!([]), Some("Ridge")),
            ("q3", Some("1/2"), trails, None),
        ] {
            let detail = json!({
                "question": "Which trails?", "options": options,
                "multiSelect": answer != Some("Ridge"),
            });
            let mut question = request(id, UiRequestKind::LibreChatQuestion, detail);
            question
                .message_args
                .insert("chatId".into(), "chat-a".into());
            if let Some(progress) = progress {
                question
                    .message_args
                    .insert("progress".into(), progress.into());
            }
            ask(&b, question, vcx);
            assert_eq!(shown(&b, vcx), None, "{id}");
            let field = (b.view).read_with(vcx, |v, _| v.clarify_inputs.values().next().cloned());
            b.view.update_in(vcx, |v, window, cx| match &field {
                Some(field) => field.update(cx, |i, cx| i.set_value("Ridge", window, cx)),
                None => {
                    v.pick(0, "1".into(), window, cx);
                    v.pick(0, "0".into(), window, cx);
                }
            });
            vcx.run_until_parked();
            // The daemon has the answer at once, and settles it once that was sent.
            b.view.update(vcx, |v, cx| assert!(v.allow(cx), "{id}"));
            vcx.run_until_parked();
            let sending = "Sending your answer…".to_string();
            let folded = answer.map(|words| (Some(words.to_string()), sending, false));
            assert_eq!(shown(&b, vcx), folded, "{id}");
            (b.stores.ui_requests).update(vcx, |u, cx| u.on_settled(id, cx));
            vcx.run_until_parked();
        }
    }

    /// What was typed as a secret is on no folded card.
    #[gpui_kit::test]
    fn a_folded_card_never_shows_a_secret(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        ask(&b, request("s", UiRequestKind::HermesSudo, json!({})), vcx);
        let field = b.view.read_with(vcx, |v, _| v.secret.clone());
        vcx.update(|window, cx| field.update(cx, |i, cx| i.set_value("demo-pass", window, cx)));
        let held = b.daemon.hold::<methods::HermesDecisionsAnswer>();
        b.view.update(vcx, |v, cx| assert!(v.allow(cx)));
        vcx.run_until_parked();
        assert_eq!(b.daemon.calls::<methods::HermesDecisionsAnswer>().len(), 1);
        let (answer, _, _) = shown(&b, vcx).expect("a folded card");
        assert_eq!(answer, None);
        drop(held);
    }

    /// An approval nothing is known of offers the same answer again where it counts
    /// once, and nothing at all where it may count twice.
    #[gpui_kit::test]
    fn an_unsure_approval_offers_its_answer_again_or_nothing(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        let approval = |state: &str| {
            let detail = json!({
                "choices": ["once", "deny"], "unconfirmed": state, "given": "once",
            });
            request("h", UiRequestKind::HermesDecision, detail)
        };
        ask(&b, approval("wait"), vcx);
        let (answer, note, again) = shown(&b, vcx).expect("a folded card");
        assert!(answer.unwrap().starts_with("Allow Once\n"));
        assert_eq!((note.as_str(), again), (WORDS, false));
        b.view
            .update(vcx, |v, cx| assert!(v.allow(cx) && v.deny(cx)));
        vcx.run_until_parked();
        assert!(b.daemon.calls::<methods::UiRespond>().is_empty());

        ask(&b, approval("again"), vcx);
        assert!(shown(&b, vcx).is_some_and(|(_, _, again)| again));
        b.view
            .update(vcx, |v, cx| assert!(v.deny(cx) && v.allow(cx)));
        vcx.run_until_parked();
        let sent = b.daemon.calls::<methods::UiRespond>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["choice"], "again");
    }
}

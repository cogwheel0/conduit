//! The prompt's card folded to the answer given.

use super::*;
use crate::views::approvals::folded::send_again;

impl PromptCard {
    /// The answer the card is folded to, and whether nothing says that it arrived.
    pub(super) fn fold(&self, cx: &App) -> Option<(PromptGiven, bool)> {
        let store = self.store.as_ref()?.read(cx);
        let given = store.prompt_given.clone()?;
        let unsure = store.prompt_unsure && !store.prompt_busy;
        (store.prompt_busy || unsure).then_some((given, unsure))
    }

    /// The card folded to the answer `given`.
    pub(super) fn folded(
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

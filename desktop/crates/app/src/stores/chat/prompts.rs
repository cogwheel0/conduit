//! Open WebUI's question or approval waiting in the chat (`chatPrompts.*`).

use super::*;
use crate::stores::rpc::is_unconfirmed;

/// An answer to the waiting prompt.
#[derive(Clone, Debug, PartialEq)]
pub enum PromptGiven {
    Answers(Vec<ChatPromptAnswerItem>),
    Decision(bool),
}

impl ChatStore {
    /// `chatPrompts.get`: the question or approval waiting in this chat (a
    /// saved one is looked up again each time).
    pub fn refresh_prompt(&mut self, cx: &mut Context<Self>) {
        if self.temporary {
            return;
        }
        let call = self.rpc.call::<methods::ChatPromptsGet>(&ChatPromptRef {
            chat_id: self.chat_id.clone(),
        });
        self.prompt_round += 1;
        let round = self.prompt_round;
        self._prompt_fetch = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                if let Ok(state) = call.await {
                    let _ = this.update(cx, |s, cx| {
                        // A `chatPrompts.changed` came after it was asked.
                        if s.prompt_round == round {
                            s.set_prompt(state, cx);
                        }
                    });
                }
            },
        ));
    }

    pub(super) fn set_prompt(&mut self, state: ChatPromptState, cx: &mut Context<Self>) {
        if state.chat_id != self.chat_id {
            return;
        }
        let same = self.prompt.as_ref().map(|p| &p.id) == state.prompt.as_ref().map(|p| &p.id);
        if !same {
            self.prompt_busy = false;
            self.prompt_failed = false;
            self.prompt_unsure = false;
            self.prompt_given = None;
            self.prompt_invalid = None;
        }
        if self.prompt != state.prompt || !same {
            self.prompt = state.prompt;
            cx.notify();
        }
    }

    /// Answers the waiting `askUser` prompt's questions.
    pub fn answer_prompt(&mut self, answers: Vec<ChatPromptAnswerItem>, cx: &mut Context<Self>) {
        if !self.prompt_unsure {
            self.give_prompt(PromptGiven::Answers(answers), cx);
        }
    }

    /// Approves or refuses the waiting approval or confirmation, or
    /// declines the questions.
    pub fn decide_prompt(&mut self, approved: bool, cx: &mut Context<Self>) {
        if !self.prompt_unsure {
            self.give_prompt(PromptGiven::Decision(approved), cx);
        }
    }

    /// Sends the last answer once more, of which nothing is known: Open WebUI takes
    /// one answer to a prompt.
    pub fn give_prompt_again(&mut self, cx: &mut Context<Self>) {
        if self.prompt_unsure
            && let Some(given) = self.prompt_given.clone()
        {
            self.give_prompt(given, cx);
        }
    }

    fn give_prompt(&mut self, given: PromptGiven, cx: &mut Context<Self>) {
        let Some(prompt) = &self.prompt else { return };
        if self.prompt_busy {
            return;
        }
        let (chat_id, prompt_id) = (self.chat_id.clone(), prompt.id.clone());
        self.prompt_given = Some(given.clone());
        match given {
            PromptGiven::Answers(answers) => {
                let call = self
                    .rpc
                    .call::<methods::ChatPromptsAnswer>(&ChatPromptAnswer {
                        chat_id,
                        prompt_id,
                        answers,
                    });
                self.prompt_call(call, cx);
            }
            PromptGiven::Decision(approved) => {
                let call = self
                    .rpc
                    .call::<methods::ChatPromptsDecide>(&ChatPromptDecision {
                        chat_id,
                        prompt_id,
                        approved,
                    });
                self.prompt_call(call, cx);
            }
        }
    }

    /// Answers the waiting MCP server's request: its form accepted with
    /// `values`, declined or cancelled. A value that does not pass leaves
    /// the request waiting, with the field named in `prompt_invalid`.
    pub fn elicit_prompt(
        &mut self,
        action: ChatElicitationAction,
        values: Vec<ChatElicitationValueDto>,
        cx: &mut Context<Self>,
    ) {
        let Some(prompt) = &self.prompt else { return };
        if self.prompt_busy || prompt.kind != ChatPromptKind::Elicitation {
            return;
        }
        let prompt_id = prompt.id.clone();
        let call = self
            .rpc
            .call::<methods::ChatPromptsElicit>(&ChatPromptElicitation {
                chat_id: self.chat_id.clone(),
                prompt_id: prompt_id.clone(),
                action,
                values,
            });
        self.prompt_busy = true;
        self.prompt_failed = false;
        self.prompt_invalid = None;
        cx.notify();
        self._prompt = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // A reply about a request that has since gone says
                    // nothing about the one on screen.
                    if s.prompt.as_ref().map(|p| &p.id) != Some(&prompt_id) {
                        return;
                    }
                    match result {
                        Ok(r) if r.accepted => {}
                        Ok(r) => {
                            s.prompt_busy = false;
                            if r.invalid_field.is_some() {
                                s.prompt_invalid = r.invalid_field;
                                cx.notify();
                            } else {
                                s.refresh_prompt(cx);
                            }
                        }
                        Err(e) => {
                            s.prompt_busy = false;
                            s.prompt_failed = true;
                            s.failed(ChatAction::Prompt, &e, cx);
                            cx.notify();
                        }
                    }
                });
            }),
        );
    }

    fn prompt_call(
        &mut self,
        call: impl std::future::Future<Output = Result<AcceptedResult, RpcError>> + 'static,
        cx: &mut Context<Self>,
    ) {
        self.prompt_busy = true;
        self.prompt_failed = false;
        cx.notify();
        self._prompt = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    // The card goes with `chatPrompts.changed`; until then
                    // it stays busy.
                    Ok(AcceptedResult { accepted: true }) => {}
                    // Already answered (elsewhere, or timed out).
                    Ok(_) => {
                        s.prompt_busy = false;
                        s.refresh_prompt(cx);
                    }
                    Err(e) if is_unconfirmed(&e) => {
                        s.prompt_busy = false;
                        s.prompt_unsure = true;
                        cx.notify();
                    }
                    // One that may have arrived before stays so: that sending it again
                    // failed says nothing of it.
                    Err(e) => {
                        s.prompt_busy = false;
                        s.prompt_failed = true;
                        s.failed(ChatAction::Prompt, &e, cx);
                        cx.notify();
                    }
                });
            }),
        );
    }
}

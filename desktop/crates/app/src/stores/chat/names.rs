//! The names answers go by, asked for again when the models on offer give
//! others (`models.renamed`): the names alone, so nothing of the chat is read
//! again or thrown away.

use super::*;
use conduit_protocol::{AnswerNames, AnswerNamesQuery, AnswerToName};

impl ChatStore {
    /// `chats.answerNames` for what is held; the names of the answers being
    /// written come with them.
    pub(super) fn ask_names(&mut self, cx: &mut Context<Self>) {
        let answer = |id: &str, model: &Option<String>, name: &Option<String>| {
            Some(AnswerToName {
                id: id.to_string(),
                model: model.clone()?,
                model_name: name.clone(),
            })
        };
        let answers: Vec<_> = (self.messages().iter())
            .filter(|m| m.role == "assistant")
            .flat_map(|m| {
                let versions = (m.versions.iter()).map(|v| answer(&v.id, &v.model, &v.model_name));
                std::iter::once(answer(&m.id, &m.model, &m.model_name)).chain(versions)
            })
            .flatten()
            .collect();
        if answers.is_empty() && self.live.is_none() {
            return;
        }
        let told = self.names_told;
        let call = self
            .rpc
            .call::<methods::ChatsAnswerNames>(&AnswerNamesQuery {
                chat_id: self.chat_id.clone(),
                answers,
            });
        self._names = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    // Others were told of since: those are asked for already.
                    Ok(_) if s.names_told != told => {}
                    Ok(names) => s.take_names(names, cx),
                    Err(e) => log::warn!("chats.answerNames: {e}"),
                });
            }),
        );
    }

    /// Messages asked for when `told` was the last word on names are here: if
    /// others were told of meanwhile, they may have been named before.
    pub(super) fn names_read(&mut self, told: u64, cx: &mut Context<Self>) {
        if self.names_told != told {
            self.ask_names(cx);
        }
    }

    fn take_names(&mut self, AnswerNames { names }: AnswerNames, cx: &mut Context<Self>) {
        let name = |id: &str, shown: &mut Option<String>| {
            if let Some(name) = names.get(id) {
                *shown = Some(name.clone());
            }
        };
        for m in self.detail.iter_mut().flat_map(|d| &mut d.messages) {
            if let Some(answer) = &mut m.answer {
                name(&m.id, &mut answer.display_name);
            }
            for v in &mut m.versions {
                name(&v.id, &mut v.display_name);
            }
        }
        for live in self.live.iter_mut().chain(&mut self.companions) {
            name(&live.message_id, &mut live.model_name);
        }
        self.stored_rev += 1;
        self.rebuild(cx);
    }
}

//! The names answers go by, asked for again when the models on offer give
//! others (`models.renamed`): the names alone, so nothing of the chat is read
//! again or thrown away.

use std::collections::HashMap;

use super::*;
use conduit_protocol::{AnswerNames, AnswerNamesQuery, AnswerToName};

/// What an answer is named by: its model and the name stored with it.
type NamedBy = (String, Option<String>);

/// The chat as the daemon last gave it. Only [`ChatStore::take_detail`] puts
/// one here, which asks for its names if they may be old.
#[derive(Default)]
pub struct Held(Option<ChatDetail>);

impl std::ops::Deref for Held {
    type Target = Option<ChatDetail>;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl Held {
    pub(crate) fn get_mut(&mut self) -> Option<&mut ChatDetail> {
        self.0.as_mut()
    }
}

impl ChatStore {
    /// `chats.answerNames` for what is held; the names of the answers being
    /// written come with them.
    pub(super) fn ask_names(&mut self, cx: &mut Context<Self>) {
        let mut asked: Vec<NamedBy> = vec![];
        for m in self.messages().iter().filter(|m| m.role == "assistant") {
            let versions = m.versions.iter().map(|v| (&v.model, &v.model_name));
            for (model, name) in std::iter::once((&m.model, &m.model_name)).chain(versions) {
                if let Some(model) = model {
                    let by = (model.clone(), name.clone());
                    if !asked.contains(&by) {
                        asked.push(by);
                    }
                }
            }
        }
        if asked.is_empty() && self.live.is_none() {
            return;
        }
        let told = self.names_told;
        let written: Vec<_> = (self.live.iter().chain(&self.companions))
            .map(|live| (live.message_id.clone(), live.model.clone()))
            .collect();
        let answers = (asked.iter().cloned())
            .map(|(model, model_name)| AnswerToName { model, model_name })
            .collect();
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
                    Ok(names) => s.take_names(asked, written, names, cx),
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

    /// Shows `detail`, asked for when `told` was the last word on names.
    pub(super) fn take_detail(&mut self, detail: ChatDetail, told: u64, cx: &mut Context<Self>) {
        self.detail.0 = Some(detail);
        self.names_read(told, cx);
    }

    /// `written` are the answers being written when the names were asked for,
    /// with their models: one asked for again since, of another model, is not
    /// the one that was named.
    fn take_names(
        &mut self,
        asked: Vec<NamedBy>,
        written: Vec<(String, Option<String>)>,
        all: AnswerNames,
        cx: &mut Context<Self>,
    ) {
        let names: HashMap<NamedBy, String> = asked.into_iter().zip(all.names).collect();
        let rename = |shown: &mut Option<String>, model: &Option<String>, name: &Option<String>| {
            if let Some(model) = model
                && let Some(now) = names.get(&(model.clone(), name.clone()))
            {
                *shown = Some(now.clone());
            }
        };
        for m in self.detail.0.iter_mut().flat_map(|d| &mut d.messages) {
            if let Some(answer) = &mut m.answer {
                rename(&mut answer.display_name, &m.model, &m.model_name);
            }
            for v in &mut m.versions {
                rename(&mut v.display_name, &v.model, &v.model_name);
            }
        }
        for live in self.live.iter_mut().chain(&mut self.companions) {
            if let Some(now) = all.written.get(&live.message_id)
                && written.contains(&(live.message_id.clone(), live.model.clone()))
            {
                live.model_name = Some(now.clone());
            }
        }
        self.stored_rev += 1;
        self.rebuild(cx);
    }
}

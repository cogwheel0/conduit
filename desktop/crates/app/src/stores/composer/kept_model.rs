//! The model somebody chose for a new chat is stored with its unsent words, and
//! the new chat is for that one again when they are read: after a restart, or back
//! from another chat. Words never go to a model they weren't written for.
//!
//! As with what a draft holds (`lasting.rs`), nothing is noted down as a model is
//! chosen: after every change what the new chat has is compared with what is
//! stored.

use std::collections::HashMap;

use conduit_protocol::{Draft, DraftModelDto, methods};

use super::new_chat_model::{ModelFrom, OwnModel};
use super::*;

/// What is stored of the new chats' drafts read in this run: a model's id, or
/// nothing.
#[derive(Default)]
pub(super) struct KeptModels(HashMap<DraftKey, String>);

impl KeptModels {
    /// Another account.
    pub(super) fn forget(&mut self) {
        self.0.clear();
    }

    fn save(&mut self, key: &DraftKey, id: String) -> bool {
        self.0.insert(key.clone(), id.clone()) != Some(id)
    }
}

impl ComposerStore {
    /// `key`'s draft was read, with the `model` it is for. One chosen meanwhile
    /// counts more: its words came to these.
    pub(super) fn model_read(
        &mut self,
        key: &DraftKey,
        model: Option<DraftModelDto>,
        cx: &mut Context<Self>,
    ) {
        if key.chat_id.is_some() {
            return;
        }
        let stored = model.as_ref().map(|m| m.id.clone()).unwrap_or_default();
        self.kept_models.save(key, stored);
        let Some(model) = model.filter(|_| self.draft.as_ref() == Some(key)) else {
            return;
        };
        let kept = OwnModel {
            id: model.id,
            from: ModelFrom::Hand,
        };
        if self.from_outside() {
            self.aside_was_for(kept);
        } else if self.new_chat_model.own.is_none() {
            self.new_chat_model.own = Some(kept);
            self.refresh_options(cx);
            self.follow_model_options(cx);
            self.model_may_have_come(cx);
            self.release_held(cx);
            cx.notify();
        }
    }

    /// What is to be stored now, and of which new chat, if that can be told.
    fn model_to_keep(&self) -> Option<(DraftKey, String)> {
        let key = self.draft.clone().filter(|key| key.chat_id.is_none())?;
        if self.temporary || self.draft_reading.is_some() || !self.kept_models.0.contains_key(&key)
        {
            return None;
        }
        let model = match self.from_outside() {
            true => self.asides_model()?,
            false if self.draft_unknown => return None,
            false => self.new_chat_model.own.as_ref(),
        };
        Some((key, model.map(|own| own.id.clone()).unwrap_or_default()))
    }

    pub(super) fn keep_new_chats_model(&mut self, cx: &mut Context<Self>) {
        let Some((key, id)) = self.model_to_keep() else {
            return;
        };
        if !self.kept_models.save(&key, id.clone()) {
            return;
        }
        let call = self.model_call(key, id);
        cx.spawn(async move |_, _| {
            if let Err(e) = call.await {
                log::warn!("drafts.save: {e}");
            }
        })
        .detach();
    }

    /// The app quits: a choice whose save the daemon may not have yet.
    pub(super) fn keep_model_on_quit(
        &self,
    ) -> Option<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        use futures::FutureExt as _;
        let (key, id) = self.model_to_keep().filter(|(_, id)| !id.is_empty())?;
        let call = self.model_call(key, id);
        Some(async move { call.await.map(|_| ()) }.boxed())
    }

    fn model_call(
        &self,
        key: DraftKey,
        id: String,
    ) -> impl Future<Output = Result<Draft, RpcError>> + Send + 'static + use<> {
        self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: None,
            folder_id: key.folder_id,
            text: None,
            items: None,
            model: Some(id),
            account: self.accounts.in_charge.clone(),
        })
    }

    /// The model that isn't listed, or not yet, but that the new chat's words are
    /// for: the daemon waits for it, or says that it is gone. None where words for
    /// two models met, which the person has to settle.
    pub(super) fn waits_for_model(&self) -> Option<&str> {
        let new_chat = self.channel.is_none() && self.chat_id().is_none();
        self.missing_model().filter(|id| new_chat && !id.is_empty())
    }

    /// The new chat shown is for a model somebody chose, and that is not offered,
    /// or not yet: its words go to no other by themselves.
    pub(super) fn misses_own_model(&self) -> bool {
        self.chat_id().is_none() && self.missing_model().is_some()
    }
}

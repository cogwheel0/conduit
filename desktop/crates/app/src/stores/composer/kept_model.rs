//! The model somebody chose for a new chat is stored with its unsent words, and
//! the new chat is for that one again when they are read: after a restart, or back
//! from another chat. Words never go to a model they weren't written for.
//!
//! As with what a draft holds (`lasting.rs`), nothing is noted down as a model is
//! chosen: after every change what the new chat has is compared with what its
//! draft is for. The words take that along in their own save, and like them it is
//! owed until the daemon has confirmed it (`owed.rs`).

use std::collections::{HashMap, HashSet};

use conduit_protocol::{Draft, DraftModelDto, methods};

use super::new_chat_model::{ModelFrom, OwnModel};
use super::*;

/// The models of the new chats' drafts read in this run: an id, or nothing.
#[derive(Default)]
pub(super) struct KeptModels {
    /// What each draft is for, stored or not yet.
    of: HashMap<DraftKey, String>,
    /// Those the daemon has not confirmed, each with its last save.
    owed: HashMap<DraftKey, (u64, String)>,
    saves: u64,
    /// The drafts whose model the daemon is told again with their words: it was
    /// chosen here, or went with the words before. One it told us it has already,
    /// and knows whose it is, which an id alone doesn't say.
    told: HashSet<DraftKey>,
    /// The one listed under the id of the draft's own was picked in its place.
    anew: bool,
}

impl KeptModels {
    /// Another account.
    pub(super) fn forget(&mut self) {
        *self = Self::default();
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
        let owed = self.kept_models.owed.get(key).map(|(_, id)| id.clone());
        let kept = match owed {
            // Newer than what was read.
            Some(id) => (!id.is_empty()).then_some(OwnModel {
                id,
                from: ModelFrom::Kept,
                offered: true,
            }),
            None => model.map(|model| OwnModel {
                offered: is_offered(&model),
                id: model.id,
                from: ModelFrom::Kept,
            }),
        };
        let id = kept.as_ref().map(|own| own.id.clone()).unwrap_or_default();
        self.kept_models.of.insert(key.clone(), id);
        if !self.kept_models.owed.contains_key(key) {
            self.kept_models.told.remove(key);
        }
        let Some(kept) = kept.filter(|_| self.draft.as_ref() == Some(key)) else {
            return;
        };
        if self.from_outside() {
            self.aside_was_for(kept);
        } else if self.new_chat_model.own.is_none() {
            self.new_chat_model.own = Some(kept);
            self.own_model_changed(cx);
        }
    }

    fn own_model_changed(&mut self, cx: &mut Context<Self>) {
        self.refresh_options(cx);
        self.follow_model_options(cx);
        self.model_may_have_come(cx);
        self.release_held(cx);
        cx.notify();
    }

    /// The models changed, or the new chat is back: the daemon says once more
    /// whether the one its draft is for is offered. Another Hermes connection can
    /// have one of the same id.
    pub(super) fn ask_kept_model(&mut self, cx: &mut Context<Self>) {
        let own = self.new_chat_model.own.as_ref();
        let named = own.is_some_and(|own| !own.id.is_empty());
        let Some(key) = (self.draft.clone()).filter(|key| named && key.chat_id.is_none()) else {
            return;
        };
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: None,
            folder_id: key.folder_id.clone(),
        });
        let scope = self.scope;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(Draft {
                model: Some(model), ..
            }) = call.await
            else {
                return;
            };
            let _ = this.update(cx, |s, cx| {
                let ours = s.scope == scope && s.draft.as_ref() == Some(&key);
                // Being looked for, it is as it was.
                if !ours || model.state == "looking" || s.kept_models.owed.contains_key(&key) {
                    return;
                }
                if let Some(own) = &mut s.new_chat_model.own
                    && own.id == model.id
                    && own.offered != is_offered(&model)
                {
                    own.offered = is_offered(&model);
                    s.own_model_changed(cx);
                }
            });
        })
        .detach();
    }

    /// What is to be stored now, and of which new chat, if that can be told.
    fn model_to_keep(&self) -> Option<(DraftKey, String)> {
        let key = self.draft.clone().filter(|key| key.chat_id.is_none())?;
        if self.temporary || self.draft_reading.is_some() || !self.kept_models.of.contains_key(&key)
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
        let anew = std::mem::take(&mut self.kept_models.anew);
        if anew || self.kept_models.of.get(&key) != Some(&id) {
            self.save_model(key, id, cx);
        }
    }

    /// A model is picked by hand, over the new chat's own.
    pub(super) fn picked_over_own(&mut self) {
        let own = self.new_chat_model.own.as_ref();
        self.kept_models.anew = own.is_some_and(|own| !own.offered);
    }

    fn save_model(&mut self, key: DraftKey, id: String, cx: &mut Context<Self>) {
        self.kept_models.saves += 1;
        let save = self.kept_models.saves;
        self.kept_models.of.insert(key.clone(), id.clone());
        self.kept_models.told.insert(key.clone());
        let call = self.model_call(&key, id.clone());
        self.kept_models.owed.insert(key, (save, id));
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, _| match result {
                Ok(_) => s.kept_models.owed.retain(|_, (last, _)| *last != save),
                Err(e) => log::warn!("drafts.save: {e}"),
            });
        })
        .detach();
    }

    /// Asks once more for the model `key`'s draft is to be for.
    pub(super) fn save_model_again(&mut self, key: &DraftKey, cx: &mut Context<Self>) {
        if let Some((_, id)) = self.kept_models.owed.get(key).cloned() {
            self.save_model(key.clone(), id, cx);
        }
    }

    pub(super) fn save_owed_models(&mut self, cx: &mut Context<Self>) {
        let keys: Vec<DraftKey> = self.kept_models.owed.keys().cloned().collect();
        for key in keys {
            self.save_model_again(&key, cx);
        }
    }

    /// The model that goes along as words or files of `key`'s draft are saved: they
    /// never stand there for another, whatever became of its own save. None where the
    /// daemon has it, where it isn't known, or the chat has one of its own. `holds`:
    /// the save doesn't empty them.
    pub(super) fn draft_model(&mut self, key: &DraftKey, holds: bool) -> Option<String> {
        if let Some((_, id)) = self.model_to_keep().filter(|(now, _)| now == key)
            && self.kept_models.of.insert(key.clone(), id.clone()) != Some(id)
        {
            self.kept_models.told.insert(key.clone());
        }
        let own = self.new_chat_model.own.as_ref();
        let id = self.kept_models.of.get(key)?.clone();
        // It is another's by its id.
        let gone = own.is_some_and(|own| own.id == id && !own.offered);
        let told = match id.is_empty() {
            true => holds,
            false => !gone && self.kept_models.told.contains(key),
        };
        if !holds {
            // The daemon forgets it with them.
            self.kept_models.told.insert(key.clone());
        }
        told.then_some(id)
    }

    /// The app quits: the choices the daemon has not confirmed, that there is none
    /// any more included.
    pub(super) fn save_models_on_quit(
        &self,
    ) -> Vec<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        use futures::FutureExt as _;
        let owed = self.kept_models.owed.iter();
        owed.map(|(key, (_, id))| {
            let call = self.model_call(key, id.clone());
            async move { call.await.map(|_| ()) }.boxed()
        })
        .collect()
    }

    fn model_call(
        &self,
        key: &DraftKey,
        id: String,
    ) -> impl Future<Output = Result<Draft, RpcError>> + Send + 'static + use<> {
        self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: None,
            folder_id: key.folder_id.clone(),
            text: None,
            items: None,
            model: Some(id),
            account: self.accounts.in_charge.clone(),
        })
    }

    /// The model that isn't listed, or not yet, but that the new chat's words are
    /// for: the daemon waits for it, or says that it is gone. None where the person
    /// has to choose: words for two models met, or another service has a model of
    /// that id, which the daemon would take.
    pub(super) fn waits_for_model(&self) -> Option<&str> {
        let new_chat = self.channel.is_none() && self.chat_id().is_none();
        let listed = |id: &str| (self.models.as_ref()).is_some_and(|l| find_model(l, id).is_some());
        (self.missing_model()).filter(|id| new_chat && !id.is_empty() && !listed(id))
    }

    /// Nothing goes from the new chat before the person has chosen a model.
    pub fn must_choose_model(&self) -> bool {
        self.misses_own_model() && self.waits_for_model().is_none()
    }

    /// The new chat shown is for a model somebody chose, and that is not offered,
    /// or not yet: its words go to no other by themselves.
    pub(super) fn misses_own_model(&self) -> bool {
        self.chat_id().is_none() && self.missing_model().is_some()
    }
}

/// Whether the service the model was picked from offers it: another can have one
/// of the same id.
fn is_offered(model: &DraftModelDto) -> bool {
    model.state == "offered"
}

//! What waited in the last daemon's queues, back in the box that is open.

use super::*;

/// The draft shown as it was asked for: what it was last `saved` as.
pub(super) struct AskedDraft {
    key: DraftKey,
    models: u64,
    saved: DraftWords,
}

impl Owed {
    /// Whether other words are shown for `key`'s draft than the stored ones: what came
    /// back into those isn't seen then, and is kept.
    pub(super) fn shows_other_words(&self, key: &DraftKey) -> bool {
        let saving = (self.saving.as_ref())
            .is_some_and(|(chat, _)| key.chat_id.as_deref() == Some(chat.as_str()));
        saving || self.drafts.contains_key(key)
    }

    pub(super) fn moves_what_came_back(&mut self, old: impl Fn(&DraftKey) -> bool) {
        let moved: Vec<_> = self.came_back.extract_if(|key, _| old(key)).collect();
        for (key, ids) in moved {
            let key = self.now(&key);
            self.came_back.entry(key).or_default().extend(ids);
        }
    }

    /// The messages that came back into `key`'s draft, as far as the daemon is not known
    /// to have heard of it: a save of that draft names them.
    pub(in crate::stores::composer) fn came_back_into(
        &self,
        key: &DraftKey,
    ) -> Option<Vec<String>> {
        self.came_back.get(key).cloned()
    }

    /// The daemon has heard that `ids` are in `key`'s draft.
    pub(in crate::stores::composer) fn knows_what_came_back(
        &mut self,
        key: &DraftKey,
        ids: &[String],
    ) {
        let key = self.now(key);
        if let Some(there) = self.came_back.get_mut(&key) {
            there.retain(|id| !ids.contains(id));
            if there.is_empty() {
                self.came_back.remove(&key);
            }
        }
    }

    /// `key`'s draft is read anew: that has all that the read still out has.
    pub(super) fn reads_waited(&mut self, key: &DraftKey) {
        let key = self.now(key);
        if (self.waited.as_ref()).is_some_and(|asked| self.now(&asked.key) == key) {
            self.waited = None;
        }
    }
}

/// What a save has to be stored in before the draft is read.
const TO_STORE: Duration = Duration::from_millis(500);

enum Waited {
    Asked(Box<Task<Result<conduit_protocol::Draft, RpcError>>>),
    /// The draft is being stored.
    Later,
    Nothing,
}

impl ComposerStore {
    /// Another daemon answers now. What waited in the last one's queues is in the
    /// stored drafts once those are read: words of the draft shown are asked for,
    /// and come above what is in the box; a chat opened later reads its own.
    pub(in crate::stores::composer) fn read_what_waited(&mut self, cx: &mut Context<Self>) {
        self.lasting.may_hold_more();
        self._waited_read = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let mut later = waits();
                let mut again = false;
                loop {
                    let mut owes = false;
                    if again {
                        let wait = later.next().unwrap_or_default();
                        cx.background_executor().timer(wait).await;
                        // A daemon whose account was still signing in has refused them.
                        let saves = this.update(cx, |s, cx| {
                            let key = s
                                .draft
                                .clone()
                                .filter(|key| s.owed.drafts.contains_key(key));
                            key.map(|key| s.save_again(&key, cx)).is_some()
                        });
                        owes = saves.unwrap_or(false);
                        if owes {
                            cx.background_executor().timer(TO_STORE).await;
                        }
                    }
                    again = true;
                    let call = match this.update(cx, |s, cx| s.ask_what_waited(owes, cx)) {
                        Ok(Waited::Asked(call)) => *call,
                        Ok(Waited::Later) => continue,
                        _ => return,
                    };
                    let Ok(draft) = call.await else {
                        continue;
                    };
                    match this.update(cx, |s, cx| s.waited_is_read(draft, cx)) {
                        Ok(false) if owes => {}
                        Ok(false) => later = waits(),
                        _ => return,
                    }
                }
            },
        ));
    }

    /// What the messages `ids` brought is in `key`'s draft here. The daemon keeps them
    /// until it knows.
    pub(super) fn has_come_back(
        &mut self,
        key: &DraftKey,
        ids: Option<Vec<String>>,
        cx: &mut Context<Self>,
    ) {
        if let Some(ids) = ids.filter(|ids| !ids.is_empty()) {
            self.owed.came_back.insert(key.clone(), ids);
            self.name_what_came_back(key, cx);
        }
    }

    fn name_what_came_back(&mut self, key: &DraftKey, cx: &mut Context<Self>) {
        let Some(ids) = self.owed.came_back.get(key).cloned() else {
            return;
        };
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: None,
            mentions: None,
            items: None,
            model: None,
            account: self.accounts.in_charge.clone(),
            returned: Some(ids.clone()),
            ..Default::default()
        });
        let key = key.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                return log::warn!("drafts.save: {e}");
            }
            let _ = this.update(cx, |s, _| s.owed.knows_what_came_back(&key, &ids));
        })
        .detach();
    }

    /// Those that the last daemon was not known to have heard of.
    pub(super) fn name_all_that_came_back(&mut self, cx: &mut Context<Self>) {
        let keys: Vec<_> = self.owed.came_back.keys().cloned().collect();
        for key in keys {
            self.name_what_came_back(&key, cx);
        }
    }

    /// `owes`: its words were saved once more just now. Where they still are not stored,
    /// the answer can only say that nothing is stored there.
    fn ask_what_waited(&mut self, owes: bool, cx: &mut Context<Self>) -> Waited {
        let Some(key) = self.draft.clone().filter(|_| !self.from_outside()) else {
            return Waited::Nothing;
        };
        // Its own read has it all.
        if self.draft_unknown || self.draft_reading.is_some() {
            return Waited::Nothing;
        }
        // Stored after the read, the box would write over what that found.
        let saving =
            self.owed.drafts.contains_key(&key) && !owes || self.owed.sending.contains_key(&key);
        if saving || self.lasting.is_saving() {
            return Waited::Later;
        }
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            ..Default::default()
        });
        self.owed.waited = Some(AskedDraft {
            key,
            models: self.models_now(),
            saved: self.draft_saved.clone(),
        });
        Waited::Asked(Box::new(cx.background_spawn(call)))
    }

    /// Whether that settles it. If not, it is to be asked for again.
    fn waited_is_read(&mut self, draft: conduit_protocol::Draft, cx: &mut Context<Self>) -> bool {
        // Read anew since, or another account's.
        let Some(asked) = self.owed.waited.take() else {
            return true;
        };
        // Where nothing is stored nothing waited: words from there are given back
        // to their box ([`Self::take_returned`]).
        if !draft.stored {
            return true;
        }
        let key = self.owed.now(&asked.key);
        // Left meanwhile: nobody says that the box has them, so they are kept, and
        // in what is read there next.
        if self.draft.as_ref() != Some(&key) {
            return true;
        }
        // Other words were stored since: nobody can say which of them this has.
        if self.draft_saved != asked.saved || self.owed.drafts.contains_key(&key) {
            return false;
        }
        let holds = is_unsent(&draft.text, draft.items.as_deref());
        let stored = DraftWords::new(draft.text, draft.mentions.as_deref().unwrap_or_default());
        let words = stored.under(&asked.saved);
        // Not behind the words of this box: another window has stored its own. What
        // came back is kept until one of the two names it.
        if words.is_none() && *stored != *asked.saved {
            return draft.returned.is_none_or(|ids| ids.is_empty());
        }
        self.has_come_back(&key, draft.returned, cx);
        // First: the words come into a box that is for their model.
        self.model_read(&key, draft.model, holds, asked.models, cx);
        self.items_read(&key, draft.items, cx);
        self.put_unsent_back(cx);
        if let Some(words) = words {
            self.draft_saved = stored;
            self.words_are_back();
            cx.emit(ComposerEvent::DraftLoaded { key, words });
        }
        true
    }
}

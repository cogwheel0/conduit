//! Whether the new chat shown is a temporary one, and by whose word.

use super::*;

impl ComposerStore {
    /// The user made the new chat shown temporary.
    pub(crate) fn asked_temporary(&self) -> bool {
        self.asked_temporary == Some(true)
    }

    /// The new chat shown is temporary by the account's rule alone.
    pub(crate) fn forced_temporary(&self) -> bool {
        self.temporary && self.asked_temporary == Some(false)
    }

    /// Its switch was moved. It stays the same chat ([`Self::set_temporary`]).
    pub(crate) fn ask_temporary(&mut self, on: bool) {
        self.asked_temporary = Some(on);
    }

    /// Nothing typed in a temporary chat is stored. A draft shown in one that is
    /// temporary by the account's rule goes once its words are sent or deleted.
    pub(super) fn may_store(&self, text: &str) -> bool {
        !self.temporary || text.is_empty()
    }

    /// Whether the new chat shown is a temporary one.
    pub(crate) fn is_temporary(&self) -> bool {
        self.temporary
    }

    /// The next message, and its files, would be refused only because its chat
    /// is a temporary one: the model takes them otherwise.
    pub(super) fn refused_as_temporary(&self) -> bool {
        self.route()
            .and_then(|route| route.send_refusal.as_deref())
            .is_some_and(|why| why == "temporaryChatNotAllowed")
    }

    /// What the box holds goes to a temporary chat, and New Chat's draft holds it
    /// no more. As one opened as temporary, that chat has no stored draft until
    /// it is one no longer.
    fn take_draft_along(&mut self, cx: &mut Context<Self>) {
        if self.from_outside() {
            return;
        }
        let read = !self.draft_unknown && self.draft_reading.is_none();
        let stored = std::mem::take(&mut self.draft_saved);
        self._draft = None;
        self._draft_read = None;
        self.draft_unknown = false;
        // One never seen is not in the box: it stays.
        if let Some(key) = self.draft.take() {
            self.own_model_leaves(&key);
            if read && !stored.is_empty() {
                self.save_now(&key, "", cx);
            }
        }
        self.end_draft_read(cx);
    }

    /// The new chat shown becomes a `temporary` one, or no longer is. It is the
    /// same chat: all it holds stays. By the user's word nothing of it is stored
    /// from then on, as its page says, also not what was.
    pub(crate) fn set_temporary(&mut self, temporary: bool, cx: &mut Context<Self>) {
        // The two kinds each keep a pick with the daemon. The model shown goes
        // along whatever the other's is, and is kept there too, for the next
        // new chat. Not a folder's or a handoff's own, nor a coding agent,
        // which no temporary chat takes.
        if let Some(model) = self.selected_model().filter(|_| self.models_settled()) {
            let model = model.clone();
            if !(self.model_from().is_lent() || temporary && model.agent.is_some()) {
                drop(self.rpc.call::<methods::ModelsSelect>(&SelectModel {
                    id: model.id.clone(),
                    chat_id: None,
                    temporary,
                }));
            }
            self.take_model_along();
        }
        let by_hand = temporary && !self.temporary && self.asked_temporary();
        if by_hand {
            self.take_draft_along(cx);
        }
        self.temporary = temporary;
        if by_hand && self.from_outside() {
            self.take_outside_along(cx);
        }
        self.show_folder_pair();
        self.refresh_models(cx);
        // One opened as temporary has the stored draft from now on: at once, or
        // when what came from outside is gone.
        if !temporary && self.draft.is_none() {
            let key = DraftKey {
                chat_id: None,
                folder_id: self.new_chat_folder.clone(),
            };
            self.draft = Some(key.clone());
            if !self.from_outside() {
                self.read_draft(key.clone(), cx);
            }
            // After the read is asked for: what is stored doesn't have it yet.
            self.own_model_comes(&key);
        }
        cx.notify();
    }

    /// Save Chat was asked for `chat`, shown with `words` in its box: they are
    /// the saved chat's, whatever is shown once it is made. Left before that,
    /// the words as they were then ([`Self::left_while_saved`]).
    pub(crate) fn saving(&mut self, chat: &str, words: &str) {
        self.owed.saving = Some((chat.to_string(), self.box_words(words)));
    }

    /// Whether `chat`'s Save Chat is on its way from here.
    pub(crate) fn is_saving(&self, chat: &str) -> bool {
        matches!(&self.owed.saving, Some((saving, _)) if saving == chat)
    }

    /// `chat` was not saved. It is temporary still: nothing of it is stored.
    pub(crate) fn not_saved(&mut self, chat: &str, cx: &mut Context<Self>) {
        self.owed.saving.take_if(|(saving, _)| saving == chat);
        self.drop_unsent_of_unsaved(chat, cx);
    }

    /// The chat shown is left with `words` in its box.
    pub(super) fn left_while_saved(&mut self, words: &DraftWords) {
        // A box still waiting for its draft says nothing.
        if self.draft_reading.is_some() {
            return;
        }
        let shown = self.chat_id();
        if let Some((chat, kept)) = &mut self.owed.saving
            && shown.as_deref() == Some(chat)
        {
            *kept = words.clone();
        }
    }

    /// Save Chat stored the temporary chat shown, `from`, as `to`. The box
    /// keeps all it holds; its `words` are stored from now on (none were).
    pub(crate) fn saved_as(&mut self, from: &str, to: &str, words: &str, cx: &mut Context<Self>) {
        let key = |id: &str| DraftKey {
            chat_id: Some(id.to_string()),
            folder_id: None,
        };
        // The event and the answer both say it.
        if self.draft.as_ref() == Some(&key(to)) {
            return;
        }
        let kept = self.owed.saving.take_if(|(chat, _)| chat == from);
        // Opened again just now, the box takes nothing until its draft is read.
        let reading = self.draft_reading.is_some();
        let words = match kept {
            Some((_, kept)) if reading => kept,
            _ => self.box_words(words),
        };
        self.temporary = false;
        self.draft_unknown = false;
        // One opened as temporary has had no key.
        self.draft.get_or_insert_with(|| key(from));
        self.followed_chat = None;
        self._draft = None;
        if !words.is_empty() {
            self.save_now(&key(to), words.clone(), cx);
        }
        self.draft_saved = words;
        self.rekey_chat(from, to, cx);
        self.lasting.begun(&key(to));
        if reading {
            self.read_draft(key(to), cx);
        }
        self.put_unsent_back(cx);
    }

    /// [`Self::saved_as`] for a chat that is not shown any more.
    pub(super) fn saved_aside(&mut self, from: &str, to: &str, cx: &mut Context<Self>) {
        let Some((_, words)) = self.owed.saving.take_if(|(chat, _)| chat == from) else {
            return;
        };
        let key = DraftKey {
            chat_id: Some(to.to_string()),
            folder_id: None,
        };
        self.lasting.begun(&key);
        if !words.is_empty() {
            self.save_now(&key, words, cx);
        }
        // What was left in its box is stored too.
        cx.notify();
    }
}

#[cfg(test)]
impl ComposerStore {
    /// Sends files with `uploader` from now on.
    pub(crate) fn upload_with_for_test(&mut self, uploader: super::Uploader) {
        self.uploader = Some(uploader);
    }
}

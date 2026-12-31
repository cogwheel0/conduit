//! What is owed to a chat that is deleted: nothing any more, unless its server
//! refused the delete.

use super::*;

impl Owed {
    pub(in super::super) fn is_gone(&self, key: &DraftKey) -> bool {
        (key.chat_id.as_ref()).is_some_and(|id| self.gone.contains(id))
    }

    /// `key`'s chat is opened: a delete the server refused brings one back.
    pub(in super::super) fn is_back(&mut self, key: &DraftKey) {
        if let Some(id) = &key.chat_id {
            self.gone.remove(id);
        }
    }
}

impl ComposerStore {
    /// The chat `id` is deleted: what is held for it goes unsent. What its box
    /// holds, where it shows, stays there unstored until the box shows another
    /// chat, as the server may refuse ([`Self::chat_is_there`]).
    pub fn chat_deleted(&mut self, id: &str, cx: &mut Context<Self>) {
        let of_it = |key: &DraftKey| key.chat_id.as_deref() == Some(id);
        self.owed.gone.insert(id.to_string());
        self.owed.drafts.retain(|key, _| !of_it(key));
        let shown = self.draft.clone().filter(of_it);
        // What is stored of the one shown is there again after a refusal.
        (self.owed.stored).retain(|key, _| !of_it(key) || shown.as_ref() == Some(key));
        self.owed.sending.retain(|key, _| !of_it(key));
        self.owed.below.retain(|key, _| !of_it(key));
        let held: Vec<_> = (self.owed.unsent)
            .extract_if(|home, _| of_it(&home.draft))
            .collect();
        for (_, used) in held {
            self.let_go_left(used, cx);
        }
        if shown.is_none() {
            self.lasting.deleted(of_it);
        }
        self.leave_the_gone(cx);
    }

    /// The box leaves the draft shown: of a deleted chat's nothing is known any more.
    /// After a refusal it is read again, with the files the daemon has kept for it.
    pub(in super::super) fn leave_if_gone(&mut self) {
        if let Some(key) = self.draft.as_ref().filter(|key| self.owed.is_gone(key)) {
            self.lasting.deleted(|other| other == key);
            self.owed.stored.remove(key);
        }
    }

    /// The chat `id` was read, and isn't there: what its message held goes, but
    /// for one deleted here, whose server may not have answered.
    pub fn chat_missing(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.chat_id().as_deref() == Some(id) && !self.owed.gone.contains(id) {
            self.discard_message(cx);
        }
    }

    /// The chat `id` was read, `text` in its box: a refused delete brought it back.
    pub fn chat_is_there(&mut self, id: &str, text: &str, cx: &mut Context<Self>) {
        if self.owed.gone.remove(id) && self.chat_id().as_deref() == Some(id) {
            // Not what was typed or emptied since: that was not stored.
            let stored = self
                .draft
                .as_ref()
                .and_then(|key| self.owed.stored.get(key));
            self.draft_saved = stored.cloned().unwrap_or_default().into();
            self.save_typed(text, cx);
            // Stores what the box holds beside its words.
            cx.notify();
        }
    }
}

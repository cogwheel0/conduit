//! What is owed to a chat that is deleted: nothing any more, unless its server
//! refused the delete.

use super::*;

impl Owed {
    pub(super) fn is_gone(&self, key: &DraftKey) -> bool {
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
    /// The chat `id` is deleted: what is held for it, or shown, goes unsent.
    pub fn chat_deleted(&mut self, id: &str, cx: &mut Context<Self>) {
        let of_it = |key: &DraftKey| key.chat_id.as_deref() == Some(id);
        self.owed.gone.insert(id.to_string());
        self.owed.drafts.retain(|key, _| !of_it(key));
        self.owed.stored.retain(|key, _| !of_it(key));
        self.owed.sending.retain(|key, _| !of_it(key));
        self.owed.below.retain(|key, _| !of_it(key));
        if self.draft.as_ref().is_some_and(of_it) {
            self.discard_message(cx);
        }
        let held: Vec<_> = (self.owed.unsent)
            .extract_if(|home, _| of_it(&home.draft))
            .collect();
        for (_, used) in held {
            self.let_go_left(used, cx);
        }
        self.lasting.deleted(of_it);
        self.leave_the_gone(cx);
    }

    /// The chat `id` was read, `text` in its box: a refused delete brought it back.
    pub fn chat_is_there(&mut self, id: &str, text: &str, cx: &mut Context<Self>) {
        if self.owed.gone.remove(id) && self.chat_id().as_deref() == Some(id) {
            self.draft_saved = DraftWords::default();
            self.save_typed(text, cx);
        }
    }
}

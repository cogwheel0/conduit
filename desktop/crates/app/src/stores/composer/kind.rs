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

    /// Nothing typed in a temporary chat is stored. Its draft, stored before,
    /// goes once its words are sent or deleted.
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

    /// The new chat shown becomes a `temporary` one, or no longer is. It is the
    /// same chat: all it holds stays, its stored draft too.
    pub(crate) fn set_temporary(&mut self, temporary: bool, cx: &mut Context<Self>) {
        // The two kinds each keep a pick with the daemon. The model shown goes
        // along whatever the other's is, and is kept there too, for the next
        // new chat. Not a folder's or a handoff's own, nor a coding agent,
        // which no temporary chat takes.
        if let Some(model) = self.selected_model().filter(|_| self.models_settled()) {
            let model = model.clone();
            let lent = self.new_chat_folder.is_some() || self.from_outside();
            if !(lent && self.draft_model.is_some() || temporary && model.agent.is_some()) {
                drop(self.rpc.call::<methods::ModelsSelect>(&SelectModel {
                    id: model.id.clone(),
                    chat_id: None,
                    temporary,
                }));
            }
            self.draft_model = Some(model.id);
        }
        self.temporary = temporary;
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
                self.read_draft(key, cx);
            }
        }
        cx.notify();
    }

    /// Save Chat stored the temporary chat shown, `from`, as `to`. The box
    /// keeps all it holds; its words are stored from now on (none were).
    pub(crate) fn saved_as(&mut self, from: &str, to: &str, cx: &mut Context<Self>) {
        let key = |id: &str| DraftKey {
            chat_id: Some(id.to_string()),
            folder_id: None,
        };
        if self.draft.as_ref() == Some(&key(to)) {
            return;
        }
        self.temporary = false;
        self.draft_saved = String::new();
        self.draft_unknown = false;
        // One opened as temporary has had no key.
        self.draft.get_or_insert_with(|| key(from));
        self.followed_chat = None;
        self.rekey_chat(from, to, cx);
    }
}

#[cfg(test)]
impl ComposerStore {
    /// Sends files with `uploader` from now on.
    pub(crate) fn upload_with_for_test(&mut self, uploader: super::Uploader) {
        self.uploader = Some(uploader);
    }
}

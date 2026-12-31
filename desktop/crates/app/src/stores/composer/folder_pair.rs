//! A folder's saved comparison (`folders.draftModel`): the two models its new
//! chat starts with, also while Advanced is off and offers no Compare Models.
//!
//! The folder's second model is never kept with a message that waits: the
//! folder is asked again each time. What the person made of it is.

use conduit_protocol::{FolderDraftModel, ModelSummary};
use gpui_kit::Context;

use super::kept_model::WordsFor;
use super::{ComposerEvent, ComposerStore, find_model};

/// Where the folder's second model is: put beside the first once, so one the
/// person took away stays away.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Second {
    /// Not in the list yet, or the chat is a temporary one, is made elsewhere, or
    /// is for a model that somebody chose.
    Waits,
    Beside,
    /// Gone along with a message; back with it if it is refused.
    Used,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct FolderPair {
    ids: [String; 2],
    second: Second,
}

impl ComposerStore {
    /// The folder's answer for its new chat. Quick Ask compares none.
    pub(super) fn take_folder_pair(&mut self, found: &FolderDraftModel, cx: &mut Context<Self>) {
        if self.saves_without_draft {
            return;
        }
        self.folder_pair = match found.model_ids.as_slice() {
            [first, second, ..] if found.compare => Some(FolderPair {
                ids: [first.clone(), second.clone()],
                second: Second::Waits,
            }),
            _ => None,
        };
        if self.is_for_the_folders() {
            // Chosen when the folder started with another one.
            if let Some(first) = found.model_ids.first() {
                self.compare_with.retain(|m| m.id != *first);
            }
            // A temporary chat compares none, whatever the folder saved.
            if found.comparison_fallback && !self.temporary {
                cx.emit(ComposerEvent::FolderModelsLeftOut);
            }
        }
        self.show_folder_pair();
    }

    /// Nobody chose a model for the words of the new chat shown. The folder's two
    /// are no such choice, and never kept as one.
    fn is_for_the_folders(&self) -> bool {
        *self.words_for() == WordsFor::Nobody
    }

    /// Puts the second model beside the first once the list names it, in a new
    /// chat that is stored and has no other model chosen for its message.
    pub(super) fn show_folder_pair(&mut self) {
        let alone = self.temporary || !self.goes_by_its_folder() || !self.is_for_the_folders();
        if alone || self.folder_changed || !self.compare_with.is_empty() {
            return;
        }
        let Some(pair) = (self.folder_pair.as_mut()).filter(|p| p.second == Second::Waits) else {
            return;
        };
        let Some(list) = &self.models else {
            return;
        };
        if let Some(second) = find_model(list, &pair.ids[1]).cloned() {
            pair.second = Second::Beside;
            self.chosen_to_compare(&second);
            self.compare_with.push(second);
        }
    }

    /// Another chat is shown: the folder's two are not compared.
    pub(super) fn drop_folder_pair(&mut self) {
        self.folder_changed = false;
        if let Some(pair) = self.folder_pair.take()
            && pair.second == Second::Beside
        {
            self.compare_with.retain(|m| m.id != pair.ids[1]);
        }
    }

    /// Another folder says the new chat's models now, or none does. What the
    /// person made of the last comparison ends with it, but not where the `first`
    /// one is asked: their words may have come back to the box.
    pub(super) fn folder_pair_of_another(&mut self, first: bool) {
        let changed = first && self.folder_changed();
        self.drop_folder_pair();
        self.folder_changed = changed;
    }

    /// The new chat may be made elsewhere now, or its words be for another model:
    /// outside of the folder, and beside a model somebody chose, there is no
    /// comparison. Put back, or with that choice gone, there is again.
    pub(super) fn folder_pair_follows(&mut self) {
        if self.goes_by_its_folder() && self.is_for_the_folders() {
            return self.show_folder_pair();
        }
        self.folder_changed = self.folder_changed();
        if let Some(pair) = &mut self.folder_pair
            && pair.second == Second::Beside
        {
            pair.second = Second::Waits;
            self.compare_with.retain(|m| m.id != pair.ids[1]);
        }
    }

    /// The new chat shown, one with a stored draft: a folder's own, or New Chat.
    fn new_chat_shown(&self) -> Option<Option<String>> {
        let draft = self.draft.as_ref().filter(|d| d.chat_id.is_none())?;
        Some(draft.folder_id.clone())
    }

    /// Another chat is about to be shown, `text` in the box. The words wait as
    /// the draft; that the second model was taken away waits with them.
    pub(super) fn leave_folder_pair(&mut self, text: &str) {
        let Some(new_chat) = self.new_chat_shown() else {
            return;
        };
        let second = self.folder_pair.as_ref().map(|pair| &pair.ids[1]);
        let beside = self.compare_with.iter().any(|m| Some(&m.id) == second);
        if self.folder_changed() && !beside && !text.trim().is_empty() {
            self.without_second.insert(new_chat);
        }
    }

    /// The chat shown now, its folder's comparison as it was left.
    pub(super) fn return_to_folder_pair(&mut self) {
        if let Some(new_chat) = self.new_chat_shown() {
            self.folder_changed = self.without_second.remove(&new_chat);
        }
    }

    /// The folder's second model is beside the first, with no other.
    fn only_the_folders(&self) -> Option<bool> {
        let pair = self.folder_pair.as_ref()?;
        (pair.second == Second::Beside)
            .then(|| matches!(self.compare_with.as_slice(), [m] if m.id == pair.ids[1]))
    }

    /// The folder's second model, put there by itself, gives way to what the person
    /// had `chosen` for a message that comes back: other models, or none.
    pub(super) fn yield_folder_pair(&mut self, chosen: bool) {
        if chosen && self.only_the_folders() == Some(true) {
            self.compare_with.clear();
        }
    }

    /// The folder names one model twice, and it answers twice, as on the web and
    /// the phones.
    pub(super) fn answers_twice(&self) -> bool {
        self.only_the_folders() == Some(true)
            && self
                .folder_pair
                .as_ref()
                .is_some_and(|pair| pair.ids[0] == pair.ids[1])
    }

    /// Whether the person made something else of the folder's comparison: took
    /// its second model away, or chose others.
    pub(super) fn folder_changed(&self) -> bool {
        self.folder_changed || self.only_the_folders() == Some(false)
    }

    /// The models to compare with that the person chose.
    pub(super) fn chosen_beside(&self) -> Vec<ModelSummary> {
        match self.only_the_folders() {
            Some(true) if !self.folder_changed => vec![],
            _ => self.compare_with.clone(),
        }
    }

    /// The message goes, and the folder's second model with it.
    pub(super) fn folder_pair_used(&mut self) {
        self.folder_changed = self.folder_changed();
        if let Some(pair) = &mut self.folder_pair
            && pair.second == Second::Beside
        {
            pair.second = Second::Used;
        }
    }

    /// A message is back in the box, `changed` as its
    /// [`super::OneShot::folder_changed`] says.
    pub(super) fn keep_folder_choice(&mut self, changed: bool) {
        self.folder_changed |= changed;
        if let Some(pair) = &mut self.folder_pair
            && pair.second == Second::Used
        {
            pair.second = Second::Waits;
        }
        self.show_folder_pair();
    }
}

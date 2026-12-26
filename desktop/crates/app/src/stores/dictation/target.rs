//! Which draft dictation is for.

use conduit_protocol::{DictationTarget, RecordingTarget};

/// Which draft dictation is for, and with which model.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Target {
    pub chat_id: Option<String>,
    pub folder_id: Option<String>,
    pub model_id: Option<String>,
    /// The draft keeps recordings (not a temporary chat, not Quick Ask).
    pub keeps_recordings: bool,
}

impl Target {
    pub(super) fn recordings(&self) -> RecordingTarget {
        RecordingTarget {
            chat_id: self.chat_id.clone(),
            folder_id: self.folder_id.clone(),
            open_chat: false,
        }
    }

    pub(super) fn same_draft(&self, other: &Target) -> bool {
        self.chat_id == other.chat_id
            && self.folder_id == other.folder_id
            && self.keeps_recordings == other.keeps_recordings
    }

    /// Whose backend a dictation asks about: the chat's own, also while its
    /// window shows no model.
    pub(super) fn spoken_to(&self) -> DictationTarget {
        DictationTarget {
            model_id: self.model_id.clone(),
            chat_id: self.chat_id.clone(),
        }
    }
}

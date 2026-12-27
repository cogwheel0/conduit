//! Which draft dictation is for.

use conduit_daemon::http::TranscribeFor;
use conduit_protocol::{DictationTarget, RecordingTarget};

/// Which draft dictation is for, and with which model.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Target {
    pub chat_id: Option<String>,
    pub folder_id: Option<String>,
    pub model_id: Option<String>,
    /// The account in charge of the chats, whose recording it is.
    pub account: Option<String>,
    /// The draft keeps recordings (not a temporary chat, not Quick Ask).
    pub keeps_recordings: bool,
    /// Words for a note, which only its account's Open WebUI server may hear.
    pub note: Option<NoteOf>,
}

/// The account a note is of.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NoteOf {
    pub account: Option<String>,
}

impl Target {
    /// Dictation into a note of `account`.
    pub fn note(account: Option<String>) -> Self {
        Self {
            note: Some(NoteOf { account }),
            ..Self::default()
        }
    }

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
            && self.note == other.note
    }

    /// Whose backend a dictation asks about: the note's, or the chat's own,
    /// also while its window shows no model. One that names neither has none,
    /// and stays on this computer.
    pub(super) fn spoken_to(&self) -> DictationTarget {
        DictationTarget {
            model_id: self.model_id.clone(),
            chat_id: self.chat_id.clone(),
            note: self.note.is_some(),
        }
    }

    /// Whose the recording is, to the same rule.
    pub(super) fn heard_by(&self) -> TranscribeFor<'_> {
        match &self.note {
            Some(note) => TranscribeFor::Note {
                account: note.account.as_deref(),
            },
            None => TranscribeFor::Chat {
                account: self.account.as_deref(),
                model: self.model_id.as_deref(),
                chat_id: self.chat_id.as_deref(),
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a dictation asks with, and what its audio goes out with, name the
    /// same note or chat; one that names nothing says nothing of a server.
    #[test]
    fn asks_and_sends_for_the_same() {
        let note = Target::note(Some("a".into()));
        let asked = serde_json::to_value(note.spoken_to()).unwrap();
        assert_eq!(asked, serde_json::json!({"note": true}));
        assert!(matches!(
            note.heard_by(),
            TranscribeFor::Note { account: Some("a") }
        ));

        let chat = Target {
            chat_id: Some("c1".into()),
            model_id: Some("m".into()),
            account: Some("librechat:a".into()),
            ..Target::default()
        };
        let asked = serde_json::to_value(chat.spoken_to()).unwrap();
        assert_eq!(asked["chatId"], "c1");
        assert_eq!(asked["modelId"], "m");
        assert!(matches!(
            chat.heard_by(),
            TranscribeFor::Chat {
                account: Some("librechat:a"),
                model: Some("m"),
                chat_id: Some("c1")
            }
        ));

        assert!(matches!(
            Target::default().heard_by(),
            TranscribeFor::Chat {
                account: None,
                model: None,
                chat_id: None
            }
        ));
    }
}

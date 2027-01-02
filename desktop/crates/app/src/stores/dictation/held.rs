//! Held to talk: a pause ends nothing while the microphone, or its key, is held.

use super::DictationStore;

impl DictationStore {
    /// Whether what listens now goes on through pauses. A dictation begins without it, as
    /// the last one can have ended by itself, held still; a call says it before it
    /// listens.
    pub fn set_through_pauses(&mut self, on: bool) {
        self.through_pauses = on;
        if let Some(session) = &self.session {
            session.through_pauses(on);
        }
    }

    /// Whether it does.
    pub fn goes_through_pauses(&self) -> bool {
        self.through_pauses
    }
}

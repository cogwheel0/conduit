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

#[cfg(test)]
impl DictationStore {
    /// Listens without a microphone: what its session is told.
    pub(crate) fn listens_for_test(
        &mut self,
    ) -> std::sync::mpsc::Receiver<crate::voice::session::WorkerMsg> {
        let (session, told) = crate::voice::Session::stand_in();
        self.generation += 1;
        self._run = None;
        self.session = Some(session);
        self.phase = super::Phase::Listening {
            since: super::Instant::now(),
        };
        told
    }

    /// Its session hears `words`, and ends with them where they are its last.
    pub(crate) fn hears_for_test(
        &mut self,
        words: &str,
        last: bool,
        cx: &mut gpui_kit::Context<Self>,
    ) {
        let text = words.to_string();
        let event = match last {
            false => super::SessionEvent::Partial(text),
            true => super::SessionEvent::Ended {
                reason: super::EndReason::Stopped,
                text,
                heard: !words.is_empty(),
                pcm: None,
            },
        };
        self.on_event(self.generation, event, cx);
    }
}

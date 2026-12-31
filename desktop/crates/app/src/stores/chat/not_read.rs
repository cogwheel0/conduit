//! A chat whose last read failed: what is on screen stays, and the next good
//! reason reads it again.

use super::*;

impl ChatStore {
    /// Why the chat couldn't be read, while there is nothing of it on screen: its
    /// page says so then. An answer written here counts, stored or not: a new chat
    /// at LibreChat is first stored by the read after its first answer.
    pub fn not_loaded(&self) -> Option<&RpcError> {
        self.load_failed.as_ref().filter(|_| self.rows.is_empty())
    }

    /// What kept the chat from being read may be over: one whose last read failed
    /// is read.
    pub fn read_failed_again(&mut self, cx: &mut Context<Self>) {
        if self.load_failed.is_some() {
            self.fetch(cx);
        }
    }

    /// The read that failed was of a Hermes chat an undo or a restore took turns
    /// from (`staleNotRead`): what it showed before may be gone, so it isn't shown
    /// as current.
    pub(super) fn forget_stale(&mut self) {
        if let Some(detail) = self.detail.get_mut() {
            detail.messages.clear();
        }
        let live = self.live.take_if(|live| !live.streaming());
        let ended = self.finished.take();
        // With its question, which can still be on its way here.
        self.pending.take_if(|asked| {
            asked.answer_id.as_ref().is_some_and(|answer| {
                ended.is_some_and(|ended| ended.is_of(answer))
                    || live.is_some_and(|live| &live.message_id == answer)
            })
        });
        self.companions.retain(LiveTurn::streaming);
    }
}

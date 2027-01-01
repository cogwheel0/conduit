//! What is unsent in Hermes chats belongs to the connection it was written under.

use super::*;
use crate::stores::areas::is_hermes_chat;

fn of_hermes(key: &DraftKey) -> bool {
    key.chat_id.as_deref().is_some_and(is_hermes_chat)
}

/// What a Hermes chat had, asked for or sent before the connection changed last.
#[derive(Default)]
pub(super) struct HermesDrafts {
    /// The number of the save or send that was the last one then.
    until: u64,
    /// Those with a message on its way then: the daemon puts one back that is refused.
    sending: HashSet<DraftKey>,
}

impl ComposerStore {
    /// The connection that `key`'s draft is read and stored under, for a Hermes chat's.
    pub(in crate::stores::composer) fn hermes_of(&self, key: &DraftKey) -> Option<u64> {
        of_hermes(key).then_some(self.owed.hermes.until)
    }

    /// Whether a message for `home` was sent under an earlier connection. Its words and
    /// files are the daemon's to put back into the stored draft, where there still is one.
    pub(super) fn is_of_gone_hermes(
        &self,
        home: Option<&DraftKey>,
        sent: &[(DraftKey, u64)],
    ) -> bool {
        let hermes = home.is_some_and(of_hermes);
        sent.iter()
            .any(|(key, send)| *send <= self.owed.hermes.until && (hermes || of_hermes(key)))
    }

    /// `key`'s draft was read: a message that was on its way as the connection changed
    /// can have come back into it since it was read before.
    pub(super) fn hermes_can_hold_more(&mut self, key: &DraftKey) {
        if self.owed.hermes.sending.contains(key) {
            self.lasting.can_hold_more(key);
        }
    }

    /// Hermes's connection changed, and the daemon can have other drafts for its chats:
    /// another person's, or none after a sign-out. Nothing held for them here is kept or
    /// stored, and the stored ones are read as they are opened. One that is shown is read
    /// at once, so that leaving it stores nothing.
    pub(in crate::stores::composer) fn forget_hermes_drafts(&mut self, cx: &mut Context<Self>) {
        // A message stays where it was written, which can be New Chat.
        self.leave(false, cx, |way, _, owed| of_hermes(&owed.now(&way.home)));
        let owed = &mut self.owed;
        owed.saves += 1;
        owed.hermes.until = owed.saves;
        let sending = owed.sending.extract_if(|key, _| of_hermes(key));
        owed.hermes.sending.extend(sending.map(|(key, _)| key));
        owed.drafts.retain(|key, _| !of_hermes(key));
        owed.stored.retain(|key, _| !of_hermes(key));
        owed.emptied.retain(|key| !of_hermes(key));
        owed.below.retain(|key, _| !of_hermes(key));
        owed.returned.retain(|key, _| !of_hermes(key));
        owed.came_back.retain(|key, _| !of_hermes(key));
        let held = owed.unsent.extract_if(|home, _| of_hermes(&home.draft));
        let held: Vec<_> = held.map(|(_, used)| used).collect();
        let shown = (self.draft.clone()).filter(|key| of_hermes(key) && !self.from_outside());
        for used in held {
            self.let_go_left(used, cx);
        }
        self.lasting.deleted(of_hermes);
        let Some(key) = shown else {
            return;
        };
        (self._draft, self._draft_read, self.owed.waited) = (None, None, None);
        self.end_draft_read(cx);
        (self.draft_saved, self.draft_unknown) = (DraftWords::default(), false);
        self.start_over(cx);
        cx.emit(ComposerEvent::DraftSwitched);
        self.read_draft(key, cx);
    }
}

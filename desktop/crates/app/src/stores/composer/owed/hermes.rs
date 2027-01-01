//! What is unsent in Hermes chats belongs to the connection it was written under.

use super::*;
use crate::stores::areas::is_hermes_chat;

fn of_hermes(key: &DraftKey) -> bool {
    key.chat_id.as_deref().is_some_and(is_hermes_chat)
}

/// What a Hermes chat had, asked for or sent before the connection changed last.
#[derive(Default)]
pub(super) struct HermesDrafts {
    /// How often it changed.
    changes: u64,
    /// Those with a message on its way then: the daemon puts one back that is refused.
    sending: HashSet<DraftKey>,
    /// Its message can have come back since its draft was asked for.
    once_more: Option<DraftKey>,
}

/// The connection in use as something was taken out of a message box, by the changes
/// before it, and whether that box was a Hermes chat's.
#[derive(Clone, Copy, Debug)]
pub(in crate::stores::composer) struct TakenUnder {
    changes: u64,
    in_hermes: bool,
}

impl TakenUnder {
    /// The daemon says so itself, which can come before the change does.
    const LEFT: Self = Self {
        changes: u64::MAX,
        in_hermes: true,
    };

    /// Two messages as one: of the older connection, if they are not of one.
    pub(in crate::stores::composer) fn both(a: Option<Self>, b: Option<Self>) -> Option<Self> {
        match (a, b) {
            (Some(a), Some(b)) => Some(Self {
                changes: a.changes.min(b.changes),
                in_hermes: a.in_hermes || b.in_hermes,
            }),
            (a, b) => a.or(b),
        }
    }
}

impl OneShot {
    /// Refused with `e`: the daemon keeps the words of what a change of Hermes's connection
    /// cut, and says so (`HermesConnectionKey.stale`).
    pub fn refused_by(mut self, e: &RpcError) -> Self {
        let left = e.code == conduit_protocol::ErrorCode::SessionExpired
            && e.args.contains_key("connection");
        if left {
            self.hermes = Some(TakenUnder::LEFT);
        }
        self
    }
}

impl ComposerStore {
    /// For what is taken out of the message box now.
    pub(in crate::stores::composer) fn taken_now(&self) -> TakenUnder {
        let chat = self.chat_id().filter(|_| !self.from_outside());
        TakenUnder {
            changes: self.owed.hermes.changes,
            in_hermes: chat.as_deref().is_some_and(is_hermes_chat),
        }
    }

    /// The connection that `key`'s draft is read and stored under, for a Hermes chat's.
    pub(in crate::stores::composer) fn hermes_of(&self, key: &DraftKey) -> Option<u64> {
        of_hermes(key).then_some(self.owed.hermes.changes)
    }

    /// Whether `used` went with a message for `home` under an earlier connection. Its
    /// words and files are the daemon's to put back into the stored draft, where there
    /// still is one.
    pub fn is_of_gone_hermes(&self, home: Option<&DraftKey>, used: &OneShot) -> bool {
        used.hermes.is_some_and(|taken| {
            taken.changes != self.owed.hermes.changes
                && (taken.in_hermes || home.is_some_and(of_hermes))
        })
    }

    /// The daemon puts a message of an earlier connection back: a box that shows a Hermes
    /// chat by now has read its draft before that.
    pub(super) fn can_be_back_from_hermes(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.draft.clone().filter(of_hermes) else {
            return;
        };
        if self.draft_reading.is_some() || self.draft_unknown {
            self.owed.hermes.once_more = Some(key);
        } else {
            self.read_what_waited(cx);
        }
    }

    /// The draft shown was read.
    pub(super) fn read_once_more(&mut self, cx: &mut Context<Self>) {
        let shown = self.draft.as_ref();
        if (self.owed.hermes.once_more.take_if(|key| shown == Some(key))).is_some() {
            self.read_what_waited(cx);
        }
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
        owed.hermes.changes += 1;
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
            // Quick Ask's: nothing of it is stored.
            let followed = self.followed_chat.as_deref().is_some_and(is_hermes_chat);
            if self.draft.is_none() && followed && !self.from_outside() {
                self.start_over(cx);
                cx.emit(ComposerEvent::DraftSwitched);
            }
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

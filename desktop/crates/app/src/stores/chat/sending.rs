//! A message on its way: its question stands in the transcript once. The
//! daemon can have stored it, and told so, before the send's own answer names
//! it. Until then what came into the chat after the send waits: it may be this
//! very question, and only its id can tell (the same words twice are two).

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use conduit_protocol::{ChatMessageDto, SendTurn, SendTurnAccepted, methods};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ChatAction, ChatStore, EarlierMessages, PendingMessage, Row};
use crate::stores::files::FileRef;
use crate::stores::held_pictures;
use crate::stores::rpc::Rpc;
use conduit_daemon::RpcError;

/// A message that isn't stored yet: when it began, the messages before it, and whether
/// the server has earlier ones.
pub type Unstored<'a> = (i64, &'a [ChatMessageDto], bool);

/// The sends of a chat.
#[derive(Default)]
pub(super) struct Sent {
    /// The newest one's number.
    newest: u64,
    /// The messages known by their ids as that went out (an edit's: the ones
    /// before its question), and those that an answer named since. None: the
    /// chat had not been read.
    known: Option<HashSet<String>>,
    /// By a stored picture's name, the one shown for it as it was sent.
    stand_ins: HashMap<String, FileRef>,
}

impl ChatStore {
    /// What stands for a new chat while its first message, `pending`, is on
    /// its way: only the answer names the chat, so nothing is asked about it.
    pub fn unnamed(rpc: Rpc, pending: PendingMessage, cx: &mut Context<Self>) -> Self {
        let mut store = Self::bare(rpc, Rc::new(|_, _| {}), String::new(), cx);
        store.loading = false;
        store.send_begins(pending, cx);
        store
    }

    /// Stop was pressed while the send was on its way, and has yet to go out.
    pub fn stop_asked(&self) -> bool {
        self.stop_requested
    }

    /// `pending` goes out, and shows at once: the send's number.
    pub(super) fn send_begins(&mut self, pending: PendingMessage, cx: &mut Context<Self>) -> u64 {
        let stored = self.messages().iter().map(|m| m.id.clone());
        let known = match &pending.replaces {
            // Of an edit's chat, only what stands before the question stays.
            Some(edited) => stored.take_while(|id| id != edited).collect(),
            None => {
                let named = self.pending.iter().filter_map(|p| p.message_id.clone());
                let live = self.live.iter().map(|l| l.message_id.clone());
                stored.chain(named).chain(live).collect()
            }
        };
        self.sent.known = self.detail.is_some().then_some(known);
        self.sent.newest += 1;
        self.pending = Some(pending);
        self.awaiting = true;
        self.rebuild(cx);
        self.sent.newest
    }

    /// Send `sent` was taken: its question and its answer have their ids.
    pub(super) fn send_named(
        &mut self,
        sent: u64,
        pending: PendingMessage,
        accepted: &SendTurnAccepted,
        cx: &mut Context<Self>,
    ) {
        if let Some(known) = &mut self.sent.known {
            known.insert(accepted.user_message_id.clone());
            known.insert(accepted.assistant_message_id.clone());
        }
        self.expect_answer(&accepted.assistant_message_id, None);
        // The question of one sent since is the one that is pending.
        if sent == self.sent.newest {
            self.pending = Some(PendingMessage {
                message_id: Some(accepted.user_message_id.clone()),
                answer_id: Some(accepted.assistant_message_id.clone()),
                ..pending
            });
            self.pictures_stored();
            self.answered(true, cx);
        }
    }

    /// The pictures of the question on its way stand for those of its stored
    /// copy, if that is here.
    pub(super) fn pictures_stored(&mut self) {
        let Some(pending) = &self.pending else { return };
        if !self.is_stored(pending) {
            return;
        }
        let mut stored = self.messages().iter();
        let Some(stored) = stored.find(|m| Some(&m.id) == pending.message_id.as_ref()) else {
            return;
        };
        // By their places: a small one comes with its message, unnamed.
        let pairs = pending.files.iter().zip(&stored.files);
        let stand_ins: Vec<_> = pairs
            .filter_map(|(sent, now)| {
                let (sent, now) = (sent.in_chat.as_ref()?, now.in_chat.as_ref()?);
                let held = held_pictures::file(&sent.name)?;
                (sent.size == now.size).then(|| (now.name.clone(), held))
            })
            .collect();
        self.sent.stand_ins.extend(stand_ins);
    }

    /// What this window showed as it was sent for the chat's own picture `name`.
    pub fn stand_in(&self, name: &str) -> Option<FileRef> {
        self.sent.stand_ins.get(name).cloned()
    }

    #[cfg(test)]
    pub fn stands_in(&mut self, name: &str, held: FileRef) {
        self.sent.stand_ins.insert(name.into(), held);
    }

    /// Send `sent` was refused.
    pub(super) fn send_refused(&mut self, sent: u64, cx: &mut Context<Self>) {
        if sent == self.sent.newest {
            self.pending = None;
            self.answered(false, cx);
        }
    }

    /// The question on its way, until the stored copy has it.
    pub(super) fn pending_shown(&self) -> Option<&PendingMessage> {
        self.pending.as_ref().filter(|asked| !self.is_stored(asked))
    }

    /// Whether the stored copy has the question `asked`. Hermes keeps the id of one that is
    /// edited: a copy from before has that too, with the old words. Where it was sent again as
    /// it was, its answer tells the two apart, or the turn after that. An answer that ended
    /// with nothing is in no copy: then nothing follows the question.
    pub(super) fn is_stored(&self, asked: &PendingMessage) -> bool {
        let messages = self.messages();
        let mut from = messages.iter();
        let Some(stored) = from.find(|m| Some(&m.id) == asked.message_id.as_ref()) else {
            return false;
        };
        if asked.message_id != asked.replaces || stored.content != asked.replaces_text {
            return true;
        }
        let Some(live) = &self.live else {
            return true;
        };
        let is_own = asked.answer_id.as_ref() == Some(&live.message_id);
        let after = from.as_slice();
        after
            .iter()
            .any(|m| m.id == live.message_id || Some(&m.id) == asked.answer_id.as_ref())
            || after.is_empty() && stored.content == asked.text && !(is_own && live.streaming())
    }

    /// The stored messages that stay while a question is on its way: an edit
    /// in flight hides the question it replaces and what follows.
    pub(super) fn before_pending(&self) -> &[ChatMessageDto] {
        let messages = self.messages();
        let cut = self
            .pending_shown()
            .and_then(|p| p.replaces.as_ref())
            .and_then(|id| messages.iter().position(|m| &m.id == id))
            .unwrap_or(messages.len())
            .min(self.unnamed_from());
        &messages[..cut]
    }

    /// The question on its way.
    pub fn on_its_way(&self) -> Option<Unstored<'_>> {
        let sent = self.pending_shown()?.sent_ms;
        Some((sent, self.before_pending(), self.remote_has_older))
    }

    /// The stored copy of the answer being written, where there is one: of this very answer,
    /// not of the one it takes the place of.
    pub fn stored_live(&self) -> Option<&ChatMessageDto> {
        let live = self.live.as_ref()?;
        let stored = self.messages().iter().find(|m| m.id == live.message_id)?;
        let is_old = live.stale.as_ref().is_some_and(|old| old.is(stored));
        (live.continued.is_some() || !is_old).then_some(stored)
    }

    /// The answer being written in another one's place, after that one.
    pub fn written_anew(&self) -> Option<(&ChatMessageDto, Unstored<'_>)> {
        let live = self.live.as_ref()?;
        let at = self.replaced_at(live)?;
        let (before, old) = (&self.messages()[..at], &self.messages()[at]);
        Some((old, (live.began_ms, before, self.remote_has_older)))
    }

    /// `page` is about to join the stored messages from above: what in it is
    /// not here did not come after the send on its way. The page can bring the
    /// first message there was again, or as its last question the new one
    /// itself: that is told by its words, as the times of a server can be whole
    /// seconds, or its clock's.
    pub(super) fn older_known(&mut self, page: &[ChatMessageDto]) {
        let Some(sent) = self.pending.as_ref().map(|p| p.text.trim()) else {
            return;
        };
        let held: HashSet<&str> = self.messages().iter().map(|m| m.id.as_str()).collect();
        let new = page
            .iter()
            .rposition(|m| m.role == "user" && !held.contains(m.id.as_str()))
            .filter(|last| page[*last].content.trim() == sent)
            .unwrap_or(page.len());
        let older: Vec<String> = page[..new]
            .iter()
            .filter(|m| !held.contains(m.id.as_str()))
            .map(|m| m.id.clone())
            .collect();
        if let Some(known) = &mut self.sent.known {
            known.extend(older);
        }
    }

    /// Where the stored messages begin that came after the send still on its
    /// way, none of them named yet; their end when there are none.
    pub(super) fn unnamed_from(&self) -> usize {
        let messages = self.messages();
        let Some(known) = self.sent.known.as_ref().filter(|_| self.awaiting) else {
            return messages.len();
        };
        if known.is_empty() {
            return 0;
        }
        messages
            .iter()
            .rposition(|m| known.contains(&m.id))
            .map_or(messages.len(), |last| last + 1)
    }

    /// A message sent from here has not been answered for yet.
    pub fn send_is_out(&self) -> bool {
        self.awaiting
    }

    /// `turns.send` or `turns.edit` came back: the waiting row gives way to
    /// the turn's overlay (or to nothing, if it was refused). A Stop
    /// pressed while it was on its way goes out now.
    fn answered(&mut self, accepted: bool, cx: &mut Context<Self>) {
        self.awaiting = false;
        if std::mem::take(&mut self.stop_requested) && accepted {
            self.stop(cx);
        }
    }

    /// The answer being written, or on its way, was asked for in this window.
    pub fn asked_here(&self) -> bool {
        self.awaiting
            || self.live.as_ref().is_some_and(|live| {
                live.asked_here
                    || live.awaiting_id
                    || self.asked.contains(&live.message_id)
                    || self.retried_at.contains_key(&live.message_id)
            })
    }

    /// Whether the live answer is one whose question isn't here: another device asked, and
    /// the news of the answer came first. It is drawn once the chat is read again, with
    /// its question, or without one if it has none.
    pub fn lacks_question(&self) -> bool {
        let read = self.live.as_ref().and_then(|live| live.question_by);
        read.is_some_and(|read| self.shown_read < read)
    }

    /// [`Self::lacks_question`] of an answer that has no row in the stored chat, which is
    /// read again for it once.
    pub(super) fn awaits_question(&mut self, cx: &mut Context<Self>) -> bool {
        let asked = self.asked_here() || self.pending.is_some();
        let is_there = self
            .messages()
            .last()
            .is_none_or(|last| last.role == "user");
        if asked || is_there {
            self.question_unread();
        } else if let Some(live) = self.live.as_mut()
            && live.question_by.is_none()
            && live.replaces.is_none()
        {
            live.question_by = Some(self.generation + 1);
            self.fetch(cx);
        }
        self.lacks_question()
    }

    /// The question of the live answer isn't waited for: the answer is drawn.
    pub(super) fn question_unread(&mut self) {
        if let Some(live) = self.live.as_mut() {
            live.question_by = Some(0);
        }
    }

    /// The row of the answer being written, or on its way.
    pub fn answer_written(&self) -> Option<String> {
        if !self.is_streaming() || self.lacks_question() {
            return None;
        }
        let writes = |row: &Row| match row {
            Row::Stored(at) => self.messages()[*at].streaming,
            Row::Live | Row::Waiting | Row::Pending => true,
        };
        let row = self.rows().iter().rev().copied().find(writes);
        row.or(self.rows().last().copied())
            .map(|row| self.row_key(row))
    }

    /// The message a row shows, once it has an id.
    pub fn message_of(&self, row: Row) -> Option<String> {
        match row {
            Row::Pending => self.pending_shown()?.message_id.clone(),
            Row::Waiting => None,
            row => Some(self.message_key(row)),
        }
    }

    /// Opened, and not read yet: an answer that is already told shows with the chat it is
    /// in, not alone at the page's top. One asked for here shows at once, and what shows
    /// stays.
    pub(super) fn is_unread(&self) -> bool {
        let asked = self.pending.is_some() || self.awaiting;
        self.loading && self.detail.is_none() && !asked && self.rows.is_empty()
    }

    /// How much the last answer says, as it is shown.
    pub fn last_says(&self) -> usize {
        let stored = || self.messages().last().map_or(0, |last| last.content.len());
        self.live
            .as_ref()
            .map_or_else(stored, |live| live.text.len())
    }

    /// An answer is being written, or the daemon says so of the chat: a turn runs in it, or
    /// its server lists it as answering.
    pub fn is_busy(&self) -> bool {
        self.is_streaming() || (self.detail.as_ref()).is_some_and(|d| d.summary.answering)
    }

    /// The chat's last row is an answer with something in it, which isn't being written.
    pub fn is_answered(&self) -> bool {
        let Some(Row::Stored(at)) = self.rows().last() else {
            return false;
        };
        let last = &self.messages()[*at];
        let says = !last.content.trim().is_empty() || !last.blocks.is_empty();
        last.role == "assistant" && !last.streaming && (says || last.error_code.is_some())
    }

    /// Sends a message in this chat. The message shows at once; the task
    /// resolves with the daemon's answer (the composer restores its text
    /// on an error).
    pub fn send(
        &mut self,
        mut turn: SendTurn,
        mut pending: PendingMessage,
        cx: &mut Context<Self>,
    ) -> Task<Result<SendTurnAccepted, RpcError>> {
        turn.chat_id = Some(self.chat_id.clone());
        // Now, not when it was written: the user may have been asked since.
        pending.sent_ms = chrono::Local::now().timestamp_millis();
        let sent = self.send_begins(pending.clone(), cx);
        let call = self.rpc.call::<methods::TurnsSend>(&turn);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match &result {
                    Ok(accepted) => s.send_named(sent, pending, accepted, cx),
                    Err(e) => {
                        s.send_refused(sent, cx);
                        // A refusal that names a file is the composer's to say,
                        // on that file's chip, and one to be asked about is the
                        // window's to ask; the sender says it otherwise.
                        if !e.args.contains_key("fileId") && EarlierMessages::of(&e.args).is_none()
                        {
                            s.failed(ChatAction::Send, e, cx);
                            // Its owner allows no replies any more.
                            if e.args
                                .get("reason")
                                .is_some_and(|why| why == "sharedReplies")
                            {
                                s.fetch(cx);
                            }
                        }
                    }
                }
                s.rebuild(cx);
            });
            result
        })
    }
}

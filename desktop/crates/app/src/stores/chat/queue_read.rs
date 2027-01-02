//! `queue.get`: the one answer to whether a reply runs in the chat, and
//! whether it may be stopped. And `queue.retry`.

use super::*;

/// How often one question is asked in quick succession, and how long after
/// each later one until it is answered.
const TRIES: u8 = 3;
pub(super) const LATER: std::time::Duration = std::time::Duration::from_secs(30);

/// One turn of an answer: its id, and the store's read as it started. Each
/// end reads the chat again, so the next turn under that id has a later one.
type Turn = (String, u64);

/// An answer's id, its stored text, and its error where it failed.
type MissedEnd = (String, String, Option<MessageBlockDto>);

fn turn_of(turn: &LiveTurn) -> Turn {
    (turn.message_id.clone(), turn.since)
}

impl ChatStore {
    /// A comparison's other answers are over, their ends heard or missed: the
    /// first keeps its overlay only while one is written. True for a missed one.
    pub(super) fn companions_over(&mut self) -> bool {
        let mut missed = false;
        for c in self.companions.iter_mut().filter(|c| c.streaming()) {
            c.phase = LivePhase::Completed;
            c.missed = true;
            missed = true;
        }
        missed
    }

    /// A reply runs that is known not to be this account's to stop
    /// (`queue.stop`). Where nothing is known, a reply keeps its Stop, the only
    /// way out of one a crash left streaming.
    pub fn answer_waits(&self) -> bool {
        self.is_streaming() && !self.writes() && !self.queue.stop && self.queue.answering
    }

    /// Another device's answer runs that the daemon only told of: the chat is not read
    /// for it yet.
    pub fn told_of(&self) -> bool {
        self.told && self.queue.stop && !self.is_streaming()
    }

    /// A message typed now would be queued behind the running answer. Behind
    /// one that waits in the outbox (sent while offline) it is sent, and waits
    /// there too, unless the daemon offers the queue then: to a Direct model it
    /// would go at once.
    pub fn queue_offered(&self) -> bool {
        self.queue.offer
            && (self.is_streaming()
                || self.told_of()
                || self.answer_queued()
                || self.question_held())
    }

    /// Stop stops something.
    pub fn stoppable(&self) -> bool {
        self.told_of() || self.is_streaming() && !self.answer_waits()
    }

    /// A message waits to be sent in the chat: here, or at the Desktop Gateway of a
    /// Hermes chat (the core's `activeChatHasWaitingMessageProvider`).
    pub fn message_waits(&self, cx: &App) -> bool {
        !self.queue.drafts.is_empty()
            || (self.hermes.read(cx).queue()).is_some_and(|queue| !queue.is_empty())
    }

    pub(super) fn set_queue(&mut self, queue: QueueState, cx: &mut Context<Self>) {
        if queue.chat_id != self.chat_id {
            return;
        }
        self.queue_told += 1;
        self.queue_idle &= !queue.answering;
        if !queue.answering || !self.queue.answering {
            self.told = queue.answering && !self.is_streaming();
        }
        if queue != self.queue {
            self.queue = queue;
            self.drop_undo_of_queued();
            cx.notify();
        }
    }

    /// Asks for the chat's queue as the daemon has it now, until it answers.
    /// The last answer stands until this one comes. A read that fails leaves
    /// nothing known of whose reply runs, so that reply keeps its Stop, unless
    /// the daemon told of the queue meanwhile. An answer that crossed with
    /// such word may be the older of the two, so it is not taken.
    pub fn refresh_queue(&mut self, cx: &mut Context<Self>) {
        if self.temporary {
            return;
        }
        self.ask_about_stored_reply();
        self._queue = Some(cx.spawn(async move |this, cx| {
            let mut failed = 0;
            loop {
                let call = this.update(cx, |s, _| {
                    s.ask_about_stored_reply();
                    // A turn that starts after this was asked is not in its
                    // answer, one that goes on under the same id included.
                    let running: Vec<Turn> = (s.live.iter().filter(|l| l.heard))
                        .chain(&s.companions)
                        .filter(|l| l.streaming())
                        .map(turn_of)
                        .collect();
                    let id = s.chat_id.clone();
                    let call = s.rpc.call::<methods::QueueGet>(&ChatRef { id });
                    (s.queue_told, running, call)
                });
                let Ok((told, running, call)) = call else {
                    return;
                };
                let answer = call.await;
                let answered = this.update(cx, |s, cx| {
                    let crossed = s.queue_told != told;
                    match answer {
                        Ok(queue) if !crossed => {
                            let idle = !queue.answering;
                            s.set_queue(queue, cx);
                            if s.queue_idle != idle {
                                s.queue_idle = idle;
                                cx.notify();
                            }
                            s.end_missed(&running, cx);
                            return true;
                        }
                        Ok(_) => {}
                        Err(_) => {
                            failed = TRIES.min(failed + 1);
                            // What the daemon told of stands until it says otherwise.
                            if !crossed && !s.told_of() {
                                (s.queue.answering, s.queue.stop) = (false, false);
                                s.queue_idle = false;
                            }
                            cx.notify();
                        }
                    }
                    false
                });
                if answered.unwrap_or(true) {
                    return;
                }
                let wait = if failed < TRIES { BEHIND_RETRY } else { LATER };
                cx.background_executor().timer(wait).await;
            }
        }));
    }

    fn ask_about_stored_reply(&mut self) {
        let about = self.reply_in_question();
        if self.queue_about != about {
            (self.queue_about, self.queue_idle) = (about, false);
        }
    }

    /// The stored reply shown is over, by the daemon's last word on it.
    pub(super) fn known_over(&self) -> bool {
        self.queue_idle && self.queue_about == self.reply_in_question()
    }

    /// Asks again once the stored copy shows another reply than the last
    /// question was about, or the same one in another state.
    pub(super) fn follow_stored_reply(&mut self, cx: &mut Context<Self>) {
        if self.queue_about != self.reply_in_question() {
            self.refresh_queue(cx);
        }
    }

    /// The stored reply that `queue.get` is asked about: the one that runs,
    /// which others may wait behind, or else the last.
    fn reply_in_question(&self) -> Option<(String, bool)> {
        (self.messages().iter())
            .find(|m| m.streaming && m.queued.is_none())
            .map(|m| (m.id.clone(), false))
            .or_else(|| self.stored_reply())
    }

    /// The last stored reply where it has not ended, and whether it waits in
    /// the outbox.
    fn stored_reply(&self) -> Option<(String, bool)> {
        let last = self.messages().last()?;
        (last.streaming || last.queued.is_some()).then(|| (last.id.clone(), last.queued.is_some()))
    }

    /// Ends the answers `running` once the daemon says that none of them
    /// does: their own end was missed. `queue.stop` alone does not say so
    /// (the newest reply can be another person's), but once an answer after
    /// theirs waits last in the chat, they have ended.
    fn end_missed(&mut self, running: &[Turn], cx: &mut Context<Self>) {
        let another_waits = !self.queue.stop
            && (self.stored_reply())
                .is_some_and(|(id, waits)| waits && !running.iter().any(|r| r.0 == id));
        if self.queue.answering && !another_waits {
            return;
        }
        let mut ended = false;
        for turn in self.live.iter_mut().chain(&mut self.companions) {
            if turn.streaming() && running.contains(&turn_of(turn)) {
                turn.phase = LivePhase::Completed;
                turn.missed = true;
                ended = true;
            }
        }
        if ended {
            self.fetch(cx);
            self.rebuild(cx);
        }
    }

    /// The answers waited for whose ends were missed, as stored: the text,
    /// and the error of one that failed. Only one the stored copy has whole,
    /// as far as was heard here, and of this attempt: the rest are not told.
    pub(super) fn missed_ends(&self) -> Vec<MissedEnd> {
        (self.live.iter().chain(&self.companions))
            .filter(|t| t.missed && self.expected.contains(&t.message_id))
            .filter_map(|turn| {
                let id = &turn.message_id;
                let messages = self.messages();
                let (text, failed, blocks, versions) = match messages.iter().find(|m| m.id == *id) {
                    Some(m) if m.streaming || m.queued.is_some() => return None,
                    Some(m) => (
                        &m.content,
                        m.error_code.is_some(),
                        &m.blocks,
                        m.versions.len(),
                    ),
                    // The last under its id: those before it are its own.
                    None => messages.iter().find_map(|m| {
                        let mut versions = m.versions.iter().enumerate();
                        let (at, v) = versions.rfind(|(_, v)| v.id == *id && !v.streaming)?;
                        Some((&v.content, v.error_code.is_some(), &v.blocks, at))
                    })?,
                };
                let mut old = turn.stale.iter().chain(&turn.before);
                if old.any(|old| old.is_after(versions, text))
                    || text.trim_end().len() < turn.text.trim_end().len()
                    || (!failed && text.trim().is_empty())
                {
                    return None;
                }
                let shown = blocks.iter().find(|b| b.kind == MessageBlockKind::Error);
                let error = failed.then(|| {
                    (shown.cloned()).unwrap_or_else(|| empty_block(MessageBlockKind::Error))
                });
                Some((id.clone(), text.clone(), error))
            })
            .collect()
    }

    /// Tells of `ends`, each once: an event that comes after all finds its
    /// answer waited for no more.
    pub(super) fn tell_missed(&mut self, ends: Vec<MissedEnd>, cx: &mut Context<Self>) {
        for (id, text, error) in ends {
            if error.is_none() {
                self.tell_finished(&id, text, cx);
            } else if self.expected.remove(&id) {
                self.tell_failed(&id, error, cx);
            }
        }
    }
}

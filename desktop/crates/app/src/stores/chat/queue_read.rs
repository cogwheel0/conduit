//! `queue.get`: the one answer to whether a reply runs in the chat, and
//! whether it may be stopped.

use super::*;

/// How often one question is asked in quick succession, and how long after
/// each later one until it is answered.
const TRIES: u8 = 3;
pub(super) const LATER: std::time::Duration = std::time::Duration::from_secs(30);

/// One turn of an answer: its id, and the store's read as it started. Each
/// end reads the chat again, so the next turn under that id has a later one.
type Turn = (String, u64);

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
            missed = true;
        }
        missed
    }

    /// Asks for the chat's queue as the daemon has it now. The last answer
    /// stands until this one comes. A read that fails leaves nothing known
    /// of whose reply runs, so that reply keeps its Stop, unless the daemon
    /// told of the queue meanwhile. An answer that crossed with such word may
    /// be the older of the two, so it is not taken: the question goes again.
    pub fn refresh_queue(&mut self, cx: &mut Context<Self>) {
        if self.temporary {
            return;
        }
        let about = self.stored_reply();
        self.queue_about = Some(about.clone());
        // A turn that starts after this was asked is not in its answer, one
        // that goes on under the same id included.
        let running: Vec<Turn> = (self.live.iter().filter(|l| l.heard))
            .chain(&self.companions)
            .filter(|l| l.streaming())
            .map(turn_of)
            .collect();
        let told = self.queue_told;
        self._queue = Some(cx.spawn(async move |this, cx| {
            let mut tries = 0;
            loop {
                let call = this.update(cx, |s, _| {
                    let id = s.chat_id.clone();
                    let call = s.rpc.call::<methods::QueueGet>(&ChatRef { id });
                    (s.queue_told, call)
                });
                let Ok((asked_at, call)) = call else { return };
                let answer = call.await;
                let known = this.update(cx, |s, cx| match answer {
                    Ok(_) if s.queue_told != asked_at => false,
                    Ok(queue) => {
                        s.queue_about = Some(about.clone());
                        s.set_queue(queue, cx);
                        s.end_missed(&running, cx);
                        true
                    }
                    Err(_) => {
                        s.queue_about = None;
                        if s.queue_told == told {
                            (s.queue.answering, s.queue.stop) = (false, false);
                        }
                        cx.notify();
                        false
                    }
                });
                if known.unwrap_or(true) {
                    return;
                }
                tries = TRIES.min(tries + 1);
                let wait = if tries < TRIES { BEHIND_RETRY } else { LATER };
                cx.background_executor().timer(wait).await;
            }
        }));
    }

    /// Asks again once the stored copy shows another reply than the last
    /// question was about, or the same one in another state.
    pub(super) fn follow_stored_reply(&mut self, cx: &mut Context<Self>) {
        if self.queue_about != Some(self.stored_reply()) {
            self.refresh_queue(cx);
        }
    }

    /// The stored reply that has not ended, and whether it waits in the
    /// outbox.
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
                ended = true;
            }
        }
        if ended {
            self.fetch(cx);
            self.rebuild(cx);
        }
    }

    /// Tells of each answer waited for whose end was missed, once the stored
    /// copy has it and nothing stands over it here: finished with its stored
    /// text, or failed. One whose end was heard is waited for no more.
    pub(super) fn tell_missed_ends(&mut self, cx: &mut Context<Self>) {
        if self.expected.is_empty() {
            return;
        }
        let missed = |id: &String| {
            self.expected.contains(id)
                && self.live.as_ref().is_none_or(|l| l.message_id != *id)
                && !(self.companions.iter()).any(|c| c.message_id == *id && c.streaming())
        };
        let mut over = vec![];
        for m in self.messages() {
            if !m.streaming && m.queued.is_none() && missed(&m.id) {
                over.push((&m.id, &m.content, m.error_code.is_some(), &m.blocks));
            }
            for v in m.versions.iter().filter(|v| !v.streaming && missed(&v.id)) {
                over.push((&v.id, &v.content, v.error_code.is_some(), &v.blocks));
            }
        }
        let over: Vec<_> = (over.into_iter())
            .filter(|(_, text, failed, _)| *failed || !text.trim().is_empty())
            .map(|(id, text, failed, blocks)| {
                let shown = blocks.iter().find(|b| b.kind == MessageBlockKind::Error);
                let error = failed.then(|| {
                    (shown.cloned()).unwrap_or_else(|| empty_block(MessageBlockKind::Error))
                });
                (id.clone(), text.clone(), error)
            })
            .collect();
        for (id, text, error) in over {
            if error.is_some() {
                self.expected.remove(&id);
                self.tell_failed(&id, error, cx);
            } else {
                self.tell_finished(&id, text, cx);
            }
        }
    }
}

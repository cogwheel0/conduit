//! The stored copy of an answer that keeps its id as it is written again (Direct
//! does): the old one until the new answer is synced, which can say just the same.

use super::*;
use conduit_protocol::{AnswerPresentationDto, ChatMessageVersionDto};

/// What the stored copy of such an answer was before it.
#[derive(Clone, Debug, PartialEq)]
pub struct Stale {
    /// The old words. More than one where the answer before this one had ended, but
    /// had no stored copy yet: the copy can still be either.
    texts: Vec<String>,
    /// How many versions the last of them has: the new answer has one more, the
    /// old one itself.
    versions: usize,
    /// When the old one was written, where the new one has no version more that tells
    /// them apart ([`ChatStore::keeps_replaced`]).
    written_ms: Option<i64>,
}

impl Stale {
    pub fn of(stored: &ChatMessageDto) -> Self {
        Self {
            texts: vec![stored.content.clone()],
            versions: stored.versions.len(),
            written_ms: None,
        }
    }

    /// Before the answer after `ended`, which kept its id and is not stored yet.
    fn after(ended: &LiveTurn) -> Option<Self> {
        let mut stale = ended.stale.clone()?;
        // The stored copy can be of either.
        stale.written_ms = None;
        stale.texts.push(ended.text.clone());
        // Continue Response makes no version.
        stale.versions += usize::from(ended.continued.is_none());
        Some(stale)
    }

    /// Whether `stored` is still an old answer. By its versions first: the new one
    /// can say the same.
    pub fn is(&self, stored: &ChatMessageDto) -> bool {
        self.written_ms.is_none_or(|ms| ms == stored.timestamp_ms)
            && self.is_after(stored.versions.len(), &stored.content)
    }

    /// [`Self::is`] of an answer that says `text`, with `versions` before it.
    pub fn is_after(&self, versions: usize, text: &str) -> bool {
        versions <= self.versions && self.texts.iter().any(|t| t.trim_end() == text.trim_end())
    }

    pub fn versions(&self) -> usize {
        self.versions
    }
}

/// Whether the stored copy of the finished answer `live` is one that was saved while it
/// was written: its text a strict beginning of the answer's, or its words of those it
/// shows. The text alone doesn't say it where a thought or a tool stands before the
/// words: until the answer has ended, it is stored as one that isn't over.
pub fn stored_behind(messages: &[ChatMessageDto], live: &LiveTurn) -> bool {
    let stored = messages.iter().find(|m| m.id == live.message_id);
    stored.is_some_and(|m| only_begins(m, &live.text, &live.blocks))
}

/// Whether `stored` has only the beginning of the answer that says `text` in `blocks`.
pub(super) fn only_begins(stored: &ChatMessageDto, text: &str, blocks: &[MessageBlockDto]) -> bool {
    fn words(blocks: &[MessageBlockDto]) -> String {
        let texts = blocks.iter().filter(|b| b.kind == MessageBlockKind::Text);
        texts.filter_map(|b| b.markdown.as_deref()).collect()
    }
    let begins = |stored: &str, live: &str| {
        let (stored, live) = (stored.trim_end(), live.trim_end());
        stored.len() < live.len() && live.starts_with(stored)
    };
    fn calls(block: &MessageBlockDto) -> Vec<String> {
        let calls = block.calls.iter().flatten();
        calls.map(|call| call.id.clone()).collect()
    }
    let extent = |blocks: &[MessageBlockDto]| {
        let bodies = blocks.iter().filter_map(|b| b.body.as_deref());
        let called: usize = blocks.iter().map(|b| calls(b).len()).sum();
        let thought: usize = bodies.map(|body| body.trim_end().len()).sum();
        (blocks.len(), thought, called)
    };
    // Without a word yet, it is the beginning where its thoughts and tools are: an answer
    // of its own can have no words, either.
    let same_so_far = |stored: &[MessageBlockDto]| {
        let mut shown = blocks.iter();
        stored.iter().all(|s| {
            shown.next().is_some_and(|b| {
                let (said, all) = (s.body.as_deref(), b.body.as_deref());
                b.kind == s.kind
                    && all
                        .unwrap_or_default()
                        .trim_end()
                        .starts_with(said.unwrap_or_default().trim_end())
                    && calls(b).starts_with(&calls(s))
            })
        })
    };
    let (said, all) = (words(&stored.blocks), words(blocks));
    begins(&stored.content, text)
        || match said.trim_end().is_empty() {
            false => begins(&said, &all),
            // The same thoughts and tools are the whole of it, not its beginning.
            true => same_so_far(&stored.blocks) && extent(&stored.blocks) != extent(blocks),
        }
}

/// An answer that has ended while the next one is written already.
pub(super) struct Finished {
    answer: LiveTurn,
    /// Its question, where that isn't stored yet either.
    question: Option<ChatMessageDto>,
    /// The question that one was edited from, and its words: a copy from before the edit has
    /// it, with what came after.
    edited: Option<(String, String)>,
    /// It stands in the place of the answer it was written anew for.
    anew: bool,
}

impl Finished {
    pub(super) fn is_of(&self, message_id: &str) -> bool {
        self.answer.message_id == message_id
    }

    /// Where `messages` are from before its question was edited: the place of the old one.
    /// `next` is the answer after this one.
    fn old_turn_at(&self, messages: &[ChatMessageDto], next: Option<&String>) -> Option<usize> {
        let ((old, words), question) = (self.edited.as_ref()?, self.question.as_ref()?);
        let at = messages.iter().position(|m| &m.id == old)?;
        let is_new = match *old == question.id {
            true => messages[at].content != *words,
            false => messages.iter().any(|m| m.id == question.id),
        };
        let mut after = messages[at + 1..].iter();
        let goes_on = after.any(|m| self.is_of(&m.id) || Some(&m.id) == next);
        (!is_new && !goes_on).then_some(at)
    }
}

/// A message that no stored copy has yet, without its words. The wire leaves out what is
/// left out here.
fn stand_in(id: &str, role: &str, timestamp_ms: i64) -> Option<ChatMessageDto> {
    let message = serde_json::json!({
        "id": id, "role": role, "content": "", "timestampMs": timestamp_ms,
    });
    serde_json::from_value(message).ok()
}

/// What is known of an answer by its name: what can be done with it, the stored copy says.
fn named(display_name: Option<String>) -> AnswerPresentationDto {
    AnswerPresentationDto {
        question: None,
        display_name,
        matched_model_id: None,
        can_regenerate: false,
        footer_actions: vec![],
        inline_action_ids: None,
        more_action_ids: None,
    }
}

/// The answer `id`, written anew in the place of `old`, without its words: a new message with
/// that one among its versions, and in the column of that one.
fn in_place_of(old: &ChatMessageDto, id: &str) -> Option<ChatMessageDto> {
    let mut new = stand_in(id, "assistant", old.timestamp_ms)?;
    new.parent_id = old.parent_id.clone();
    new.slot = old.slot;
    new.model = old.model.clone();
    new.answer = Some(named(answer_name(old)));
    new.versions = old.versions.clone();
    new.versions.push(ChatMessageVersionDto {
        id: old.id.clone(),
        content: old.content.clone(),
        shown_text: old.shown_text.clone(),
        timestamp_ms: old.timestamp_ms,
        model: old.model.clone(),
        model_name: old.model_name.clone(),
        display_name: answer_name(old),
        sources: old.sources.clone(),
        usage: old.usage.clone(),
        blocks: old.blocks.clone(),
        artifacts: old.artifacts.clone(),
        slot: old.slot,
        merged: old.merged.clone(),
        streaming: false,
        error_code: old.error_code.clone(),
        open_web_ui_links: old.open_web_ui_links,
    });
    new.comparison = old.comparison.clone();
    // Under its old id the order says nothing: the versions are counted then.
    if id != old.id {
        for slot in &mut new.comparison {
            if slot.answer_ids.contains(&old.id) {
                slot.answer_ids.push(id.to_string());
            }
        }
        if !old.sibling_ids.is_empty() {
            new.sibling_ids = [old.sibling_ids.as_slice(), &[id.to_string()]].concat();
        }
    }
    Some(new)
}

impl ChatStore {
    /// Another answer takes the overlay. The one that has just ended stays as it is until
    /// the stored copy has it, which may be empty yet, or without the whole turn.
    pub(super) fn keep_finished(&mut self) {
        // Told by the answer that goes now.
        let asked = self.pending_shown().cloned();
        let ended = (self.live.take()).filter(|l| !l.streaming() && !l.ended_with_nothing());
        let Some(answer) = ended else {
            return;
        };
        let asked = asked
            .as_ref()
            .filter(|asked| asked.answer_id.as_ref() == Some(&answer.message_id));
        let edited =
            asked.and_then(|asked| Some((asked.replaces.clone()?, asked.replaces_text.clone())));
        let question = asked.and_then(|asked| {
            let mut stored = stand_in(asked.message_id.as_ref()?, "user", asked.sent_ms)?;
            stored.content = asked.text.clone();
            stored.files = asked.files.clone();
            Some(stored)
        });
        self.finished = Some(Finished {
            answer,
            question,
            edited,
            anew: false,
        });
        self.lay_finished();
    }

    /// Puts that answer over its stored copy, if that is behind it, or where it will be.
    pub(super) fn lay_finished(&mut self) {
        let next = self.live.as_ref().map(|live| &live.message_id);
        if let (Some(ended), Some(detail)) = (&self.finished, self.detail.get_mut())
            && let Some(old) = ended.old_turn_at(&detail.messages, next)
        {
            detail.messages.truncate(old);
        }
        let Some(Finished { answer, .. }) = &self.finished else {
            return;
        };
        let own = (self.messages().iter()).position(|m| m.id == answer.message_id);
        let at = own.or_else(|| self.replaced_at(answer));
        let stale = answer.stale.as_ref().filter(|_| answer.continued.is_none());
        let is_old = |at: usize| stale.is_some_and(|old| old.is(&self.messages()[at]));
        let anew = at.is_some() && own.is_none_or(is_old);
        // Without a row for it a copy is only late, however often: what was sent stays. One
        // that has the next turn says that it is gone.
        let next = self.live.as_ref().map(|live| &live.message_id);
        let is_gone = own.is_none() && self.messages().iter().any(|m| Some(&m.id) == next);
        let mut at = at.unwrap_or(self.messages().len());
        let keeps_replaced = self.keeps_replaced();
        let (Some(ended), Some(detail)) = (&mut self.finished, self.detail.get_mut()) else {
            return;
        };
        let (messages, answer) = (&mut detail.messages, &mut ended.answer);
        let stale = answer.stale.as_ref().filter(|_| answer.continued.is_none());
        let is_stored = stored_has_answer(messages, &answer.message_id, stale)
            && !stored_behind(messages, answer);
        let is_over = own.is_some() && answer.behind >= BEHIND_TRIES;
        if is_stored || is_gone || is_over {
            self.finished = None;
            return;
        }
        answer.behind += u8::from(own.is_some());
        ended.anew = anew;
        if let Some(question) = &ended.question
            && !messages.iter().any(|m| m.id == question.id)
        {
            messages.insert(at, question.clone());
            at += 1;
        }
        if at == messages.len() {
            messages.extend(stand_in(&answer.message_id, "assistant", answer.began_ms));
        }
        let Some(m) = messages.get_mut(at) else {
            return;
        };
        if anew && let Some(new) = in_place_of(m, &answer.message_id) {
            *m = new;
            if !keeps_replaced {
                m.versions.clear();
            }
        }
        m.id = answer.message_id.clone();
        m.streaming = false;
        if answer.model.is_some() {
            m.model = answer.model.clone();
            m.answer.get_or_insert_with(|| named(None)).display_name = answer.model_name.clone();
        }
        m.content = answer.text.clone();
        m.blocks = answer.display_blocks();
        let sources = m
            .blocks
            .iter()
            .find(|b| b.kind == MessageBlockKind::Sources);
        if let Some(sources) = sources.and_then(|block| block.sources.clone()) {
            m.sources = sources;
        }
        m.artifacts = answer.artifacts.clone();
        m.open_web_ui_links = answer.open_web_ui_links;
        if let LivePhase::Failed { code, .. } = &answer.phase {
            m.error_code = Some(code.clone());
        }
    }

    /// Whether an answer written anew has its question asked again, which has the time of that
    /// then, in the core as at Hermes: no time is above the answer.
    pub fn asks_again(&self) -> bool {
        (self.detail.as_ref()).is_some_and(|detail| detail.hermes.is_some())
    }

    /// Message `at`, if it is the question asked again for an answer that isn't stored yet.
    pub fn asked_again(&self, at: usize) -> Option<Unstored<'_>> {
        let messages = self.messages();
        let live = self.live.as_ref().filter(|live| live.continued.is_none());
        let live = live.filter(|_| self.stored_live().is_none());
        let live = live.and_then(|live| Some((live, self.replaced_at(live)?)));
        let ended = self.finished.as_ref().filter(|ended| ended.anew);
        let ended = ended.map(|ended| &ended.answer).and_then(|answer| {
            let mut stands = messages.iter();
            Some((answer, stands.position(|m| m.id == answer.message_id)?))
        });
        let asks = |m: &ChatMessageDto| m.role == "user" && m.server_written.is_none() && !m.hidden;
        let mut answers = live.into_iter().chain(ended).filter(|_| self.asks_again());
        let (answer, _) =
            answers.find(|(_, place)| messages[..*place].iter().rposition(asks) == Some(at))?;
        Some((answer.began_ms, &messages[..at], self.remote_has_older))
    }

    /// Message `at`, if it stands in for one that isn't stored yet, and whether that is an
    /// answer written anew: whether it has a time above it is not known then.
    pub fn stood_in(&self, at: usize) -> Option<(Unstored<'_>, bool)> {
        let ended = self.finished.as_ref()?;
        let messages = self.messages();
        let message = messages.get(at)?;
        let (ms, anew) = if Some(message) == ended.question.as_ref() {
            (message.timestamp_ms, false)
        } else if ended.anew && !self.asks_again() && message.id == ended.answer.message_id {
            (ended.answer.began_ms, true)
        } else {
            return None;
        };
        Some(((ms, &messages[..at], self.remote_has_older), anew))
    }

    /// Where the stored copy has the answer whose place `live` takes. One that isn't stored
    /// yet took the place of another, and goes by the same row.
    pub(super) fn replaced_at(&self, live: &LiveTurn) -> Option<usize> {
        let old = live.replaces.as_deref()?;
        let key = |id: &str| {
            let key = self.row_keys.get(id);
            key.map_or(id, String::as_str).to_string()
        };
        let messages = self.messages();
        let by_id = messages.iter().position(|m| m.id == old);
        by_id.or_else(|| {
            let row = key(old);
            // Not one that another has among its versions: that is no row of its own.
            let is_version = |id: &str| {
                let mut others = messages.iter().filter(|m| m.id != id);
                others.any(|m| m.versions.iter().any(|v| v.id == id))
            };
            messages
                .iter()
                .position(|m| key(&m.id) == row && !is_version(&m.id))
        })
    }

    /// The [`Stale`] of an answer asked for now in place of `old`.
    pub(super) fn stale_before(&self, old: &str) -> Option<Stale> {
        let ended = self.live.as_ref().filter(|l| l.message_id == old);
        ended.and_then(Stale::after).or_else(|| {
            let stored = self.messages().iter().find(|m| m.id == old)?;
            let written_ms = (!self.keeps_replaced()).then_some(stored.timestamp_ms);
            Some(Stale {
                written_ms,
                ..Stale::of(stored)
            })
        })
    }

    /// Whether an answer that was asked for again is among the versions of the new one.
    /// Hermes's gateway keeps none, and is where its chats are read from. Its chats are
    /// those that go out as JSON alone.
    pub(super) fn keeps_replaced(&self) -> bool {
        !(self.detail.as_ref())
            .is_some_and(|detail| detail.hermes.is_some() && detail.abilities.export_json_only)
    }
}

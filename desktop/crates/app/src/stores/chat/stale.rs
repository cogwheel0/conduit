//! The stored copy of an answer that keeps its id as it is written again (Direct
//! does): the old one until the new answer is synced, which can say just the same.

use super::*;

/// What the stored copy of such an answer was before it.
#[derive(Clone, Debug, PartialEq)]
pub struct Stale {
    /// The old words. More than one where the answer before this one had ended, but
    /// had no stored copy yet: the copy can still be either.
    texts: Vec<String>,
    /// How many versions the last of them has: the new answer has one more, the
    /// old one itself.
    versions: usize,
}

impl Stale {
    pub fn of(stored: &ChatMessageDto) -> Self {
        Self {
            texts: vec![stored.content.clone()],
            versions: stored.versions.len(),
        }
    }

    /// Before the answer after `ended`, which kept its id and is not stored yet.
    fn after(ended: &LiveTurn) -> Option<Self> {
        let mut stale = ended.stale.clone()?;
        stale.texts.push(ended.text.clone());
        // Continue Response makes no version.
        stale.versions += usize::from(ended.continued.is_none());
        Some(stale)
    }

    /// Whether `stored` is still an old answer. By its versions first: the new one
    /// can say the same.
    pub fn is(&self, stored: &ChatMessageDto) -> bool {
        self.is_after(stored.versions.len(), &stored.content)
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
    fn words(blocks: &[MessageBlockDto]) -> String {
        let texts = blocks.iter().filter(|b| b.kind == MessageBlockKind::Text);
        texts.filter_map(|b| b.markdown.as_deref()).collect()
    }
    let begins = |stored: &str, live: &str| {
        let (stored, live) = (stored.trim_end(), live.trim_end());
        stored.len() < live.len() && live.starts_with(stored)
    };
    messages.iter().any(|m| {
        m.id == live.message_id
            && (begins(&m.content, &live.text) || begins(&words(&m.blocks), &words(&live.blocks)))
    })
}

impl ChatStore {
    /// Another answer takes the overlay. The one that has just ended stays as it is until
    /// the stored copy has it, which may be empty yet.
    pub(super) fn keep_finished(&mut self) {
        let ended = (self.live.take()).filter(|l| !l.streaming() && !l.ended_with_nothing());
        if ended.is_some() {
            self.finished = ended;
            self.lay_finished();
        }
    }

    /// Puts that answer over its stored copy, if that is behind it.
    pub(super) fn lay_finished(&mut self) {
        let (Some(ended), Some(detail)) = (&mut self.finished, self.detail.get_mut()) else {
            return;
        };
        let messages = &mut detail.messages;
        let stale = ended.stale.as_ref().filter(|_| ended.continued.is_none());
        let is_stored = stored_has_answer(messages, &ended.message_id, stale)
            && !stored_behind(messages, ended);
        if is_stored || ended.behind >= BEHIND_TRIES {
            self.finished = None;
            return;
        }
        ended.behind += 1;
        if let Some(m) = messages.iter_mut().find(|m| m.id == ended.message_id) {
            m.streaming = false;
            m.content = ended.text.clone();
            m.blocks = ended.display_blocks();
            m.artifacts = ended.artifacts.clone();
            m.open_web_ui_links = ended.open_web_ui_links;
            if let LivePhase::Failed { code, .. } = &ended.phase {
                m.error_code = Some(code.clone());
            }
        }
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
            let stored = self.messages().iter().find(|m| m.id == old);
            stored.map(Stale::of)
        })
    }
}

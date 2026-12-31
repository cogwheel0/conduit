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
    // Without a word yet, it is the beginning where its thoughts and tools are: an answer
    // of its own can have no words, either.
    let same_so_far = |stored: &[MessageBlockDto]| {
        let mut shown = blocks.iter();
        stored.iter().all(|s| {
            shown.next().is_some_and(|b| {
                let (said, all) = (s.body.as_deref(), b.body.as_deref());
                let calls = |b: &MessageBlockDto| {
                    let calls = b.calls.iter().flatten();
                    calls.map(|c| c.id.clone()).collect::<Vec<_>>()
                };
                b.kind == s.kind
                    && all
                        .unwrap_or_default()
                        .trim_end()
                        .starts_with(said.unwrap_or_default().trim_end())
                    && calls(b).starts_with(&calls(s))
            })
        })
    };
    let said = words(&stored.blocks);
    begins(&stored.content, text)
        || begins(&said, &words(blocks)) && (!said.is_empty() || same_so_far(&stored.blocks))
}

impl ChatStore {
    /// The [`Stale`] of an answer asked for now in place of `old`.
    pub(super) fn stale_before(&self, old: &str) -> Option<Stale> {
        let ended = self.live.as_ref().filter(|l| l.message_id == old);
        ended.and_then(Stale::after).or_else(|| {
            let stored = self.messages().iter().find(|m| m.id == old);
            stored.map(Stale::of)
        })
    }
}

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

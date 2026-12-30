//! What was typed for an account that was left before the daemon had it: it takes a
//! draft only for the account that has the chats. It goes into that account's own
//! draft once that is read again, and never into another's.

use std::collections::HashMap;

use super::*;

/// Words of a draft that the daemon has not confirmed.
pub(super) struct Left {
    pub(super) words: DraftWords,
    /// What was stored in their place, as far as is known.
    pub(super) over: Option<String>,
}

impl Left {
    /// The draft, `stored` by now, with these words in it. What came behind the ones
    /// they take the place of stays behind them; a draft that is another by now
    /// loses nothing.
    fn onto(self, stored: DraftWords) -> DraftWords {
        let there = !self.words.is_empty() && stored.behind(&self.words).is_some();
        if there || *stored == *self.words {
            return stored;
        }
        match self.over.and_then(|over| stored.behind(&over)) {
            Some(rest) => self.words.above(rest),
            None => stored.above(self.words),
        }
    }
}

/// By the account they are for.
#[derive(Default)]
pub(super) struct LeftBehind(HashMap<String, HashMap<DraftKey, Left>>);

impl ComposerStore {
    /// The account is left: what the daemon has not confirmed stays for it.
    pub(super) fn leave_behind(&mut self) {
        let typing = self._draft.take().and_then(|typing| typing.words);
        let words = self.owed.unconfirmed(typing);
        if let Some(account) = self.accounts.in_charge.clone()
            && !words.is_empty()
        {
            self.left_behind.0.entry(account).or_default().extend(words);
        }
    }

    /// Only of accounts that are signed in: a sign-out deletes the drafts.
    pub fn keep_left_behind_of(&mut self, is_signed_in: impl Fn(&str) -> bool) {
        self.left_behind
            .0
            .retain(|account, _| is_signed_in(account));
    }

    /// The account in charge has its chats again: what was left of it goes into its
    /// drafts. The one shown is read already.
    pub fn take_up_left_behind(&mut self, cx: &mut Context<Self>) {
        let account = self.accounts.in_charge.as_ref();
        let left = account.and_then(|account| self.left_behind.0.get(account));
        let keys: Vec<DraftKey> = (left.into_iter().flat_map(HashMap::keys))
            .filter(|key| self.draft.as_ref() != Some(*key))
            .cloned()
            .collect();
        for key in keys {
            self.get_draft(&key, cx).detach();
        }
    }

    /// `key`'s draft was read as `words`: what was left of it goes in.
    pub(super) fn with_left_behind(
        &mut self,
        key: &DraftKey,
        words: &mut DraftWords,
        cx: &mut Context<Self>,
    ) {
        let account = self.accounts.in_charge.as_ref();
        let left = account.and_then(|account| self.left_behind.0.get_mut(account));
        let Some(left) = left.and_then(|left| left.remove(key)) else {
            return;
        };
        let whole = left.onto(words.clone());
        if whole != *words {
            self.save_now(key, whole.clone(), cx);
            *words = whole;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_left_behind_go_into_what_is_stored_by_now() {
        for (over, words, stored, whole) in [
            (Some("One"), "One two", "One", "One two"),
            (Some("One"), "One two", "One\n\nWaited", "One two\n\nWaited"),
            (Some(""), "One", "", "One"),
            (Some(""), "One", "Waited", "One\n\nWaited"),
            // They were stored after all.
            (Some("One"), "One two", "One two", "One two"),
            (
                Some("One"),
                "One two",
                "One two\n\nWaited",
                "One two\n\nWaited",
            ),
            // The box was emptied.
            (Some("One"), "", "One", ""),
            (Some("One"), "", "One\n\nWaited", "Waited"),
            // Another draft by now, or none that is known.
            (Some("One"), "One two", "Oneself", "Oneself\n\nOne two"),
            (Some("One"), "One two", "Three", "Three\n\nOne two"),
            (None, "One two", "Three", "Three\n\nOne two"),
            (Some("One"), "", "Three", "Three"),
        ] {
            let left = Left {
                words: words.into(),
                over: over.map(str::to_string),
            };
            let now = left.onto(stored.into());
            assert_eq!(now, whole, "{over:?} {words:?} {stored:?}");
        }
    }
}

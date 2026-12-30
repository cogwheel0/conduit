//! What was typed for an account that was left before the daemon had it: it takes a
//! draft only for the account that has the chats. It goes into that account's own
//! draft once that is read again, and never into another's.
//!
//! For each draft there is a list of it, the oldest first, and one after the other goes
//! into what is stored by then:
//!
//! * The words take the place of what they were typed over, or of themselves where they
//!   got through after all: of the longer one that the stored draft begins with, as one
//!   can begin with the other. What came behind stays behind them.
//! * If it begins with neither, or was never read, they go below it. In doubt both are
//!   kept: twice is better than lost.
//! * Only what deletes the drafts ends what is kept: a sign-out, the local data
//!   cleared, or that the account's stored drafts are others now. Which they are comes with
//!   each one that is read (`Draft.kept_in`), so nothing goes in before that is known.

use std::collections::{HashMap, HashSet};

use super::*;

/// Words of a draft that the daemon has not confirmed.
pub(super) struct Left {
    pub(super) words: DraftWords,
    /// What they were typed over. None where that was never read.
    pub(super) over: Option<String>,
}

impl Left {
    fn onto(self, stored: DraftWords) -> DraftWords {
        let begins = [self.over.as_deref(), Some(&*self.words)]
            .into_iter()
            .flatten();
        let behind = begins.filter_map(|start| Some((start.len(), stored.behind(start)?)));
        match behind.max_by_key(|(length, _)| *length) {
            Some((_, rest)) => self.words.above(rest),
            None => stored.above(self.words),
        }
    }
}

/// What is kept of one account.
#[derive(Default)]
struct Kept {
    /// Which stored drafts it was typed for. None where none was read by then, and
    /// empty once that can't be found out any more.
    kept_in: Option<String>,
    drafts: HashMap<DraftKey, Vec<Left>>,
}

#[derive(Default)]
pub(super) struct LeftBehind {
    /// By the account they are for.
    words: HashMap<String, Kept>,
    /// Which stored drafts the account in charge has, as far as one was read.
    kept_in: Option<String>,
    /// The accounts whose drafts were deleted: nothing is kept for one until it has the
    /// chats anew, whenever the box lets go of it.
    signed_out: HashSet<String>,
}

impl ComposerStore {
    /// The account is left: what the daemon has not confirmed stays for it.
    pub(super) fn leave_behind(&mut self) {
        let words = self.owed.unconfirmed(self._draft.take());
        let kept_in = self.left_behind.kept_in.take();
        let Some(account) = self.accounts.in_charge.clone() else {
            return;
        };
        if self.left_behind.signed_out.contains(&account) {
            return;
        }
        let kept = self.left_behind.words.entry(account).or_default();
        if kept_in.is_some() && kept.kept_in.is_some() && kept_in != kept.kept_in {
            *kept = Kept::default();
        }
        kept.kept_in = kept_in.or(kept.kept_in.take());
        // What the chats' ids are now is known only until the account is let go of. What
        // was kept under an old one is older.
        let mut before: Vec<_> = std::mem::take(&mut kept.drafts).into_iter().collect();
        before.sort_by_key(|(key, _)| self.owed.now(key) == *key);
        for (key, words) in before.into_iter().chain(words) {
            let key = self.owed.now(&key);
            kept.drafts.entry(key).or_default().extend(words);
        }
    }

    /// Account `id` has no session now. Which stored drafts it had, if none was read, can't
    /// be told any more once it has one again.
    pub fn session_ended(&mut self, id: &str) {
        if let Some(kept) = self.left_behind.words.get_mut(id) {
            kept.kept_in.get_or_insert_default();
        }
        if self.accounts.in_charge.as_deref() == Some(id) {
            self.left_behind.kept_in.get_or_insert_default();
        }
    }

    /// `account` was signed out of, which deletes its drafts. Only that ends what is kept
    /// of one: a list can be without its session, or without it, for a moment.
    pub fn signed_out(&mut self, account: &str) {
        self.left_behind.words.remove(account);
        self.left_behind.signed_out.insert(account.to_string());
    }

    /// Every account was but those `left`, or the local data of all of them is gone.
    pub fn signed_out_of_all(&mut self, left: &[String]) {
        (self.left_behind.words).retain(|account, _| left.contains(account));
        let shown = self.accounts.in_charge.clone();
        let gone = shown.filter(|account| !left.contains(account));
        self.left_behind.signed_out.extend(gone);
    }

    /// The account in charge has its chats again: what was left of it goes into its
    /// drafts. The one shown is read already.
    pub fn take_up_left_behind(&mut self, cx: &mut Context<Self>) {
        let Some(account) = &self.accounts.in_charge else {
            return;
        };
        self.left_behind.signed_out.remove(account);
        let left = self.left_behind.words.get(account);
        let keys: Vec<DraftKey> = (left.into_iter().flat_map(|kept| kept.drafts.keys()))
            .filter(|key| self.draft.as_ref() != Some(*key))
            .cloned()
            .collect();
        for key in keys {
            self.get_draft(&key, cx).detach();
        }
    }

    /// `key`'s draft was read as `words`, one of those `kept_in`: what was left of it goes
    /// in.
    pub(super) fn with_left_behind(
        &mut self,
        key: &DraftKey,
        words: &mut DraftWords,
        kept_in: Option<String>,
        cx: &mut Context<Self>,
    ) {
        if kept_in.is_some() {
            self.left_behind.kept_in.clone_from(&kept_in);
        }
        let Some(account) = &self.accounts.in_charge else {
            return;
        };
        let Some(kept) = self.left_behind.words.get_mut(account) else {
            return;
        };
        match (&kept.kept_in, &kept_in) {
            // It waits.
            (Some(_), None) => return,
            (Some(typed_for), Some(now)) if typed_for != now => {
                self.left_behind.words.remove(account);
                return;
            }
            _ => {}
        }
        let kept = &mut kept.drafts;
        // The chat can have another id since: what was kept under an old one is older.
        let its = kept.extract_if(|at, _| self.owed.now(at) == *key);
        let mut its: Vec<_> = its.collect();
        its.sort_by_key(|(at, _)| at == key);
        let left = its.into_iter().flat_map(|(_, left)| left);
        let whole = left.fold(words.clone(), |stored, left| left.onto(stored));
        if whole != *words {
            self.save_now(key, whole.clone(), cx);
            *words = whole;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use gpui_kit::{Entity, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// What the daemon stores of the account in charge's one draft, and whether it takes
    /// a save.
    type Kept = Arc<Mutex<(String, bool)>>;

    fn on_a_draft(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>, Kept) {
        let daemon = FakeDaemon::new();
        let kept = Kept::new(Mutex::new((String::new(), true)));
        let there = kept.clone();
        daemon.on::<methods::DraftsGet>(move |_| {
            Ok(serde_json::json!({"text": there.lock().unwrap().0}))
        });
        let there = kept.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            let mut there = there.lock().unwrap();
            if !there.1 {
                return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
            }
            there.0 = p["text"].as_str().unwrap_or_default().into();
            Ok(serde_json::json!({"text": p["text"]}))
        });
        let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
        (daemon, store, kept)
    }

    fn draft(chat: Option<&str>) -> Option<DraftKey> {
        Some(DraftKey {
            chat_id: chat.map(str::to_string),
            folder_id: None,
        })
    }

    /// `account` has the chats from now on, and `chat` is open; its draft is `stored`.
    fn opens(
        account: &str,
        chat: Option<&str>,
        stored: &str,
        (store, kept): (&Entity<ComposerStore>, &Kept),
        cx: &mut TestAppContext,
    ) {
        *kept.lock().unwrap() = (stored.into(), true);
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.accounts.in_charge = Some(account.into());
            s.switch_draft(draft(chat), "", cx);
        });
        cx.run_until_parked();
    }

    /// `words` are typed, and refused.
    fn types_refused(
        words: &str,
        (store, kept): (&Entity<ComposerStore>, &Kept),
        cx: &mut TestAppContext,
    ) {
        kept.lock().unwrap().1 = false;
        store.update(cx, |s, cx| s.save_typed(words, cx));
        cx.run_until_parked();
    }

    /// A chat that got another id meanwhile: its words still take the place of the ones
    /// they were typed over.
    #[gpui_kit::test]
    fn words_left_behind_know_their_chat_under_its_new_id(cx: &mut TestAppContext) {
        let (_daemon, store, kept) = on_a_draft(cx);
        let both = (&store, &kept);
        opens("a", Some("c1"), "One", both, cx);
        store.update(cx, |s, cx| s.rekey_chat("c1", "c9", cx));
        types_refused("One two", both, cx);
        opens("b", None, "", both, cx);
        opens("a", Some("c9"), "One", both, cx);
        store.read_with(cx, |s, _| assert_eq!(s.draft_saved, "One two"));
        assert_eq!(kept.lock().unwrap().0, "One two");
    }

    /// A save that is answered once another account has the chats says nothing of that
    /// one's draft in the same place.
    #[gpui_kit::test]
    fn an_answer_for_the_last_account_is_not_the_next_ones(cx: &mut TestAppContext) {
        let (daemon, store, kept) = on_a_draft(cx);
        let both = (&store, &kept);
        opens("a", None, "", both, cx);
        let saving = daemon.hold::<methods::DraftsSave>();
        store.update(cx, |s, cx| s.save_typed("Peas", cx));
        opens("b", None, "Beans", both, cx);
        saving.release();
        cx.run_until_parked();
        types_refused("Beans too", both, cx);
        opens("a", None, "", both, cx);
        opens("b", None, "Beans", both, cx);
        store.read_with(cx, |s, _| assert_eq!(s.draft_saved, "Beans too"));
    }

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
            // A paragraph was deleted, or added: the longer beginning says which.
            (Some("One\n\nTwo"), "One", "One\n\nTwo", "One"),
            (
                Some("One\n\nTwo"),
                "One",
                "One\n\nTwo\n\nWaited",
                "One\n\nWaited",
            ),
            (Some("One"), "One\n\nTwo", "One\n\nTwo", "One\n\nTwo"),
            (Some("One"), "One\n\nTwo", "One", "One\n\nTwo"),
            (Some(""), "One", "One\n\nWaited", "One\n\nWaited"),
        ] {
            let left = Left {
                words: words.into(),
                over: over.map(str::to_string),
            };
            let now = left.onto(stored.into());
            assert_eq!(now, whole, "{over:?} {words:?} {stored:?}");
        }
    }

    /// The words are the same, but not what is picked in them.
    #[test]
    fn a_pick_changed_last_counts() {
        let skill = |id: &str| ComposerMentionDto {
            start: 0,
            end: 6,
            id: id.into(),
            label: "Tides".into(),
            id_type: "M".into(),
            kind: conduit_protocol::MentionKind::Skill,
        };
        let picked = |id: &str| DraftWords::new("$Tides", &[skill(id)]);
        for words in [picked("new"), "$Tides".into()] {
            let left = Left {
                words: words.clone(),
                over: Some("$Tides".into()),
            };
            assert_eq!(left.onto(picked("old")), words);
        }
    }

    /// A chat that gets another id while its draft is read again, once its account is
    /// back: what was kept under either id is all there, the oldest first.
    #[gpui_kit::test]
    fn words_left_behind_are_found_under_the_id_of_now(cx: &mut TestAppContext) {
        for (left_again, leaves) in [(false, false), (true, false), (false, true), (true, true)] {
            let (daemon, store, kept) = on_a_draft(cx);
            let both = (&store, &kept);
            opens("a", Some("c1"), "One", both, cx);
            types_refused("One two", both, cx);
            opens("b", None, "", both, cx);
            let reading = daemon.hold::<methods::DraftsGet>();
            opens("a", Some("c1"), "One", both, cx);
            store.update(cx, |s, cx| s.rekey_chat("c1", "c9", cx));
            if left_again {
                store.update(cx, |s, _| {
                    let kept = s.left_behind.words.get_mut("a").expect("the account's");
                    let three = Left {
                        words: "Three".into(),
                        over: None,
                    };
                    kept.drafts.insert(draft(Some("c9")).unwrap(), vec![three]);
                });
            }
            // The account is left once more before the read is over.
            if leaves {
                opens("b", None, "", both, cx);
            }
            reading.release();
            cx.run_until_parked();
            if leaves {
                opens("a", Some("c9"), "One", both, cx);
            }
            let whole = if left_again {
                "One two\n\nThree"
            } else {
                "One two"
            };
            store.read_with(cx, |s, _| assert_eq!(s.draft_saved, whole));
            assert_eq!(kept.lock().unwrap().0, whole);
        }
    }

    /// Left twice, the second time with words in a box whose draft could not be read:
    /// neither takes the other's place.
    #[gpui_kit::test]
    fn words_left_behind_twice_are_all_kept(cx: &mut TestAppContext) {
        let (daemon, store, kept) = on_a_draft(cx);
        let both = (&store, &kept);
        opens("a", None, "One", both, cx);
        types_refused("One two", both, cx);
        opens("b", None, "", both, cx);
        daemon.once::<methods::DraftsGet>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
        opens("a", None, "One", both, cx);
        store.update(cx, |s, cx| s.draft_changed("Three", vec![], cx));
        opens("b", None, "", both, cx);
        opens("a", None, "One", both, cx);
        store.read_with(cx, |s, _| assert_eq!(s.draft_saved, "One two\n\nThree"));
    }

    /// A draft that was read once, and could not be the next time: what is typed then
    /// doesn't take its place.
    #[gpui_kit::test]
    fn words_left_behind_over_a_draft_not_read_again_go_below_it(cx: &mut TestAppContext) {
        let (daemon, store, kept) = on_a_draft(cx);
        let both = (&store, &kept);
        opens("a", None, "One", both, cx);
        store.update(cx, |s, cx| s.switch_draft(draft(Some("c1")), "One", cx));
        cx.run_until_parked();
        daemon.once::<methods::DraftsGet>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
        store.update(cx, |s, cx| s.switch_draft(draft(None), "", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.draft_changed("Three", vec![], cx));
        opens("b", None, "", both, cx);
        opens("a", None, "One", both, cx);
        store.read_with(cx, |s, _| assert_eq!(s.draft_saved, "One\n\nThree"));
    }
}

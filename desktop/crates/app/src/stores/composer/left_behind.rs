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
//! * Each knows which stored drafts it was typed for, and goes into none but those. A
//!   draft that is read says which it is one of (`Draft.kept_in`); where it doesn't, all
//!   wait. What was typed before any was read is for those that are read next, unless the
//!   account's session ended by then, or the window went: that can't be told any more,
//!   and it ends.
//! * A new chat's know the model they are for, too. They bring it along: alone in the
//!   draft it is for that one, and beside words for another somebody has to say which. A
//!   model picked last, over words that are stored, is kept by itself.
//! * What deletes the drafts ends it too: a sign-out, or the local data cleared.
//!
//! It outlasts the window it was typed in: what is in the box as that goes is left behind
//! like that of an account, and the next window's box takes it up.

use std::collections::{HashMap, HashSet};

use super::kept_model::WordsFor;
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

/// What is kept for one draft of an account.
struct Kept {
    left: Left,
    /// The model of a new chat's.
    words_for: Option<WordsFor>,
    /// Only the model: the words are stored.
    is_pick: bool,
    /// Which stored drafts it was typed for, as [`LeftBehind::kept_in`] says. None gets
    /// the next that are read; nothing changes it after that.
    typed_for: Option<String>,
}

impl Kept {
    /// The draft with this in it, and what it is for then. It is `stored` by now, for
    /// `now`.
    fn onto(self, stored: DraftWords, now: WordsFor) -> (DraftWords, WordsFor) {
        if self.is_pick {
            let same = *stored == *self.left.words && !stored.trim().is_empty();
            return (stored, self.words_for.filter(|_| same).unwrap_or(now));
        }
        let own = self.left.words.clone();
        let whole = self.left.onto(stored.clone());
        let words_for = match self.words_for {
            _ if own.trim().is_empty() => now,
            None => now,
            // It is all that is unsent there.
            Some(its) if *whole == *own => its,
            Some(its) if *whole == *stored || its.said() == now.said() => now,
            Some(_) => WordsFor::Undecided,
        };
        (whole, words_for)
    }
}

/// What is left behind, by the account it is for.
#[derive(Default)]
struct Words(HashMap<String, OfAccount>);

type OfAccount = HashMap<DraftKey, Vec<Kept>>;

impl gpui_kit::Global for Words {}

/// Which stored drafts it was typed for can't be told any more where it isn't known by now.
fn end_unknown(kept: &mut OfAccount) {
    for kept in kept.values_mut().flatten() {
        kept.typed_for.get_or_insert_default();
    }
}

#[derive(Default)]
pub(super) struct LeftBehind {
    /// Which stored drafts the account in charge has. None until one was read, and empty
    /// where its session ended before that.
    kept_in: Option<String>,
    /// The accounts whose drafts were deleted: nothing is kept for one until it has the
    /// chats anew, whenever the box lets go of it.
    signed_out: HashSet<String>,
}

impl LeftBehind {
    /// Whether the drafts of the account in charge were read from the stored ones `now`.
    pub(super) fn are_from(&self, now: &str) -> bool {
        self.kept_in.as_deref() == Some(now)
    }
}

impl owed::Owed {
    /// What the daemon has not confirmed, by the draft it is for, with `typing`, which it
    /// was not asked for yet. Not of a message on its way: that has its words.
    pub(super) fn unconfirmed(&self, typing: Option<Typing>) -> HashMap<DraftKey, Vec<Left>> {
        let owed = (self.drafts.iter())
            .filter(|(key, _)| !self.sending.contains_key(key))
            .map(|(key, (_, words))| (key.clone(), words.clone()));
        let unread = typing.as_ref().is_some_and(|typing| typing.unread);
        let typed = typing.and_then(|typing| typing.words);
        let (below, typed) = if unread { (typed, None) } else { (None, typed) };
        // All that is in the box takes the place of what was owed for it.
        let whole = owed
            .chain(typed)
            .map(|(key, words)| (self.now(&key), words));
        let whole: HashMap<_, _> = whole.collect();
        let mut left = HashMap::<_, Vec<_>>::new();
        for (key, words) in whole {
            let over = self.stored.get(&key).cloned();
            left.entry(key).or_default().push(Left { words, over });
        }
        let kept = (self.below.iter()).map(|(key, words)| (key.clone(), words.clone()));
        for (key, words) in kept.chain(below) {
            let over = None;
            left.entry(self.now(&key))
                .or_default()
                .push(Left { words, over });
        }
        left
    }
}

impl ComposerStore {
    /// The window goes with `text` in the box. A session that ends from here on is seen by
    /// nobody.
    pub fn window_goes(&mut self, text: &str, cx: &mut Context<Self>) {
        let shown = self.accounts.in_charge.as_ref();
        let signed_out = shown.is_some_and(|id| self.left_behind.signed_out.contains(id));
        if !signed_out {
            for save in self.save_on_leaving(text, cx) {
                cx.background_spawn(save).detach();
            }
        }
        self.left_behind.kept_in.get_or_insert_default();
        let words = &mut cx.default_global::<Words>().0;
        words.values_mut().for_each(end_unknown);
        self.leave_behind(cx);
    }

    /// The window or the account goes with `text` in the box: the saves to wait for. None
    /// while it isn't sure which drafts there are; it is owed then.
    pub fn save_on_leaving(
        &mut self,
        text: &str,
        cx: &mut Context<Self>,
    ) -> Vec<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        if self.is_unsure_of_drafts() {
            self.save_typed(text, cx);
            return vec![];
        }
        self.save_on_quit(text, cx)
    }

    /// The account is left: what the daemon has not confirmed stays for it.
    pub(super) fn leave_behind(&mut self, cx: &mut Context<Self>) {
        let mut words = self.owed.unconfirmed(self._draft.take());
        for typed in self.unstored_aside() {
            let its = words.entry(aside::NEW_CHAT.clone()).or_default();
            its.push(Left {
                words: typed,
                over: None,
            });
        }
        let picks = self.picks_left(&words);
        let models: HashMap<DraftKey, WordsFor> = (words.keys())
            .filter(|key| key.chat_id.is_none())
            .map(|key| (key.clone(), self.draft_is_for(key).clone()))
            .collect();
        let typed_for = self.left_behind.kept_in.take();
        self.same_drafts = Default::default();
        let Some(account) = self.accounts.in_charge.clone() else {
            return;
        };
        if self.left_behind.signed_out.contains(&account) {
            return;
        }
        let kept = cx.default_global::<Words>().0.entry(account).or_default();
        // What the chats' ids are now is known only until the account is let go of. What
        // was kept under an old one is older.
        let mut before: Vec<_> = std::mem::take(kept).into_iter().collect();
        before.sort_by_key(|(key, _)| self.owed.now(key) == *key);
        for (key, words) in before {
            kept.entry(self.owed.now(&key)).or_default().extend(words);
        }
        for (key, words) in words {
            let words = words.into_iter().map(|left| Kept {
                left,
                words_for: models.get(&key).cloned(),
                is_pick: false,
                typed_for: typed_for.clone(),
            });
            kept.entry(self.owed.now(&key)).or_default().extend(words);
        }
        for (key, stored, words_for) in picks {
            kept.entry(key).or_default().push(Kept {
                left: Left {
                    words: stored.into(),
                    over: None,
                },
                words_for: Some(words_for),
                is_pick: true,
                typed_for: typed_for.clone(),
            });
        }
    }

    /// The models of new chats' drafts that the daemon has not confirmed, but for those
    /// that go with `words`; each with the words it has.
    fn picks_left(
        &self,
        words: &HashMap<DraftKey, Vec<Left>>,
    ) -> Vec<(DraftKey, String, WordsFor)> {
        let owed = self.owed_models().into_iter();
        let alone = owed.filter(|key| !words.contains_key(key));
        let picks = alone.filter_map(|key| {
            let stored = self.owed.stored.get(&key)?.clone();
            let words_for = self.draft_is_for(&key).clone();
            Some((key, stored, words_for))
        });
        picks.collect()
    }

    /// Account `id` has no session now. Which stored drafts it had, if none was read, can't
    /// be told any more once it has one again.
    pub fn session_ended(&mut self, id: &str, cx: &mut Context<Self>) {
        if let Some(kept) = cx.default_global::<Words>().0.get_mut(id) {
            end_unknown(kept);
        }
        if self.accounts.in_charge.as_deref() == Some(id) {
            self.left_behind.kept_in.get_or_insert_default();
            self.has_no_session(cx);
        }
    }

    /// `account` was signed out of, which deletes its drafts. Only that ends what is kept
    /// of one: a list can be without its session, or without it, for a moment.
    pub fn signed_out(&mut self, account: &str, cx: &mut Context<Self>) {
        cx.default_global::<Words>().0.remove(account);
        self.left_behind.signed_out.insert(account.to_string());
    }

    /// Every account was but those `left`, or the local data of all of them is gone.
    pub fn signed_out_of_all(&mut self, left: &[String], cx: &mut Context<Self>) {
        let words = &mut cx.default_global::<Words>().0;
        words.retain(|account, _| left.contains(account));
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
        let left = cx.default_global::<Words>().0.get(account);
        let keys: Vec<DraftKey> = (left.into_iter().flat_map(HashMap::keys))
            .filter(|key| self.draft.as_ref() != Some(*key))
            .cloned()
            .collect();
        for key in keys {
            self.get_draft(&key, cx).detach();
        }
    }

    /// A draft is about to be shown, one of those `kept_in`. It couldn't be told which the
    /// box is of: of these, if it holds nothing yet.
    pub(super) fn first_read_from(&mut self, kept_in: &Option<String>) {
        let holds = self._draft.is_some()
            || !self.owed.is_nothing()
            || !self.attachments.is_empty()
            || !self.knowledge.is_empty()
            || !self.context.is_empty()
            || !self.parked.is_empty()
            || self.aside.is_some()
            || self.outside.is_some();
        if !holds && kept_in.is_some() && self.left_behind.are_from("") {
            self.left_behind.kept_in.clone_from(kept_in);
        }
    }

    /// What was left of the draft shown goes into the box, that was read from those `now`
    /// before it could be told.
    pub(super) fn take_up_into_the_box(&mut self, now: String, cx: &mut Context<Self>) {
        let read = !self.draft_unknown && self.draft_reading.is_none() && !self.from_outside();
        let Some(key) = self.draft.clone().filter(|_| read) else {
            return;
        };
        let typed = self._draft.as_ref().and_then(|typing| typing.words.clone());
        let shown = typed.map_or(self.draft_saved.clone(), |(_, words)| words);
        let mut words = shown.clone();
        // The words are in the box already: what was chosen for those is for them.
        self.with_left_behind(&key, &mut words, Some(now), u64::MAX, cx);
        if words != shown {
            self._draft = None;
            self.draft_saved = words.clone();
            let (text, mentions) = words.into_parts();
            cx.emit(ComposerEvent::DraftBack(text, mentions));
        }
    }

    /// `key`'s draft was read as `words`, one of those `kept_in`: what was left of it goes
    /// in. The read was `asked` for at that moment: a model chosen since is for all of it.
    pub(super) fn with_left_behind(
        &mut self,
        key: &DraftKey,
        words: &mut DraftWords,
        kept_in: Option<String>,
        asked: u64,
        cx: &mut Context<Self>,
    ) {
        // It can't be told, or only that question itself says it ([`same_drafts`]): all
        // wait.
        let Some(now) = kept_in.filter(|_| !self.is_unsure_of_drafts()) else {
            return;
        };
        self.left_behind.kept_in = Some(now.clone());
        self.drafts_were_read(&now, cx);
        let Some(account) = &self.accounts.in_charge else {
            return;
        };
        let Some(kept) = cx.default_global::<Words>().0.get_mut(account) else {
            return;
        };
        for words in kept.values_mut() {
            words.retain_mut(|kept| *kept.typed_for.get_or_insert_with(|| now.clone()) == now);
        }
        // The chat can have another id since: what was kept under an old one is older.
        let its = kept.extract_if(|at, _| self.owed.now(at) == *key);
        let mut its: Vec<_> = its.collect();
        its.sort_by_key(|(at, _)| at == key);
        let left = its.into_iter().flat_map(|(_, kept)| kept);
        let left: Vec<_> = left.collect();
        if left.is_empty() {
            return;
        }
        let is_for = self.draft_is_for(key).clone();
        let (whole, is_for) = (left.into_iter())
            .fold((words.clone(), is_for), |(stored, now), kept| {
                kept.onto(stored, now)
            });
        // First: the words are stored for it.
        if key.chat_id.is_none() && !self.chosen_since(key, asked) {
            self.left_model_is_back(key, is_for, cx);
        }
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
    type Stored = Arc<Mutex<(String, bool)>>;

    fn on_a_draft(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>, Stored) {
        let daemon = FakeDaemon::new();
        let kept = Stored::new(Mutex::new((String::new(), true)));
        reads_say(Some("1"), &daemon, &kept);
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

    /// From now on a draft that is read says it is one of those `id`.
    fn reads_say(id: Option<&'static str>, daemon: &FakeDaemon, kept: &Stored) {
        let there = kept.clone();
        daemon.on::<methods::DraftsGet>(move |_| {
            Ok(serde_json::json!({"text": there.lock().unwrap().0, "keptIn": id}))
        });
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
        (store, kept): (&Entity<ComposerStore>, &Stored),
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
        (store, kept): (&Entity<ComposerStore>, &Stored),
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
                store.update(cx, |_, cx| {
                    let words = cx.default_global::<Words>();
                    let kept = words.0.get_mut("a").expect("the account's");
                    let three = Left {
                        words: "Three".into(),
                        over: None,
                    };
                    let three = Kept {
                        left: three,
                        words_for: None,
                        is_pick: false,
                        typed_for: Some("1".into()),
                    };
                    kept.insert(draft(Some("c9")).unwrap(), vec![three]);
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

    /// Two drafts kept before any was read: the first one read says which they are all of,
    /// for good.
    #[gpui_kit::test]
    fn words_left_behind_are_all_of_the_drafts_first_read(cx: &mut TestAppContext) {
        for (now, ends, whole) in [
            ("1", false, "Beans"),
            ("1", true, "Beans"),
            ("2", false, ""),
            ("2", true, ""),
        ] {
            let (daemon, store, kept) = on_a_draft(cx);
            let both = (&store, &kept);
            reads_say(None, &daemon, &kept);
            opens("a", Some("c1"), "", both, cx);
            types_refused("Peas", both, cx);
            store.update(cx, |s, cx| s.switch_draft(draft(Some("c2")), "Peas", cx));
            cx.run_until_parked();
            types_refused("Beans", both, cx);
            opens("b", None, "", both, cx);
            store.read_with(cx, |_, cx| {
                let kept = &cx.global::<Words>().0["a"];
                assert_eq!(kept.len(), 2);
                assert!(kept.values().flatten().all(|kept| kept.typed_for.is_none()));
            });
            reads_say(Some("1"), &daemon, &kept);
            opens("a", Some("c1"), "", both, cx);
            store.read_with(cx, |s, _| assert_eq!(s.draft_saved, "Peas"));
            // The account stays in charge.
            if ends {
                store.update(cx, |s, cx| s.session_ended("a", cx));
            }
            reads_say(Some(now), &daemon, &kept);
            kept.lock().unwrap().0.clear();
            store.update(cx, |s, cx| s.switch_draft(draft(Some("c2")), "Peas", cx));
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(s.draft_saved, whole, "{now}, {ends}"));
            assert_eq!(kept.lock().unwrap().0, whole, "{now}, {ends}");
        }
    }

    /// The account's session ends before a draft of it says again which they are: what is
    /// known to be for them stays, and what is typed then goes into none.
    #[gpui_kit::test]
    fn words_left_behind_outlast_a_session_that_ends(cx: &mut TestAppContext) {
        for typed in [None, Some("Beans")] {
            let (daemon, store, kept) = on_a_draft(cx);
            let both = (&store, &kept);
            opens("a", Some("c1"), "One", both, cx);
            types_refused("One two", both, cx);
            opens("b", None, "", both, cx);
            reads_say(None, &daemon, &kept);
            opens("a", Some("c2"), "", both, cx);
            store.update(cx, |s, cx| s.session_ended("a", cx));
            if let Some(typed) = typed {
                types_refused(typed, both, cx);
            }
            opens("b", None, "", both, cx);
            reads_say(Some("1"), &daemon, &kept);
            for (chat, whole) in [("c2", ""), ("c1", "One two")] {
                let stored = if chat == "c1" { "One" } else { "" };
                opens("a", Some(chat), stored, both, cx);
                store.read_with(cx, |s, _| assert_eq!(s.draft_saved, whole, "{typed:?}"));
            }
        }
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

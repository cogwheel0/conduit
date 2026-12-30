//! Drafts on their way to the daemon. What a chat's draft is to hold is owed
//! until the daemon has confirmed it: asked again after a reconnect and before
//! that draft is read, and shown instead of an older stored copy.

use std::collections::{HashMap, HashSet};

use conduit_protocol::DraftItemDto;

use super::aside::NEW_CHAT;
use super::lasting::Held;
use super::*;

mod waited;

/// Whose message something is. In New Chat what came from outside has the box
/// beside the draft ([`aside`]).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Home {
    draft: DraftKey,
    outside: bool,
}

impl From<DraftKey> for Home {
    fn from(draft: DraftKey) -> Self {
        Self {
            draft,
            outside: false,
        }
    }
}

/// What a stored draft is to hold, and which save asked for it last.
#[derive(Default)]
pub(super) struct Owed {
    pub(super) drafts: HashMap<DraftKey, (u64, DraftWords)>,
    saves: u64,
    /// What the daemon last said it has of each.
    pub(super) stored: HashMap<DraftKey, String>,
    /// The drafts last stored as none.
    emptied: HashSet<DraftKey>,
    /// The drafts whose message is being sent, with the number of that send (of
    /// more than one, the one whose words are stored). They
    /// are shown as empty; what is stored of them stays until it is known whether
    /// the message was taken, or newer words are stored there. The daemon has it
    /// from there meanwhile.
    pub(super) sending: HashMap<DraftKey, u64>,
    /// What was typed for drafts that could not be read, and left: it goes
    /// below them once they can be.
    pub(super) below: HashMap<DraftKey, DraftWords>,
    /// What went with the words of unsent messages, for chats that are not
    /// open: a message left there, or one that was not sent. What of it outlasts
    /// the app is stored apart ([`lasting`]).
    unsent: HashMap<Home, OneShot>,
    /// The ids chats had before: what was asked under one goes on under the
    /// chat's own.
    moved: HashMap<String, String>,
    /// The chats deleted in this run: nothing is stored or held for one any
    /// more, whatever was typed in it last or comes back unsent.
    gone: HashSet<String>,
    /// What came back to chats that store none and is in their box, until the daemon
    /// knows: it gives it until then.
    returned: HashMap<DraftKey, (String, Vec<DraftItemDto>)>,
    /// The temporary chat Save Chat is on its way for, and the words of its box.
    pub(super) saving: Option<(String, DraftWords)>,
    /// Messages whose home is to be stored with them, each with the number of the last
    /// save before that ([`ComposerStore::let_go_once_stored`]).
    leaving: Vec<(WayHome, u64)>,
    /// The draft whose read after a new daemon is still out ([`waited`]).
    waited: Option<waited::AskedDraft>,
    /// The messages that came back into a draft (`Draft.returned`), until the daemon
    /// knows that this one has them: each save of the draft names them.
    came_back: HashMap<DraftKey, Vec<String>>,
}

/// The seconds until a draft that could not be read is asked for again; the
/// last one from then on.
const WAITS: [u64; 3] = [2, 5, 10];

pub(super) fn waits() -> impl Iterator<Item = Duration> {
    let last = WAITS[WAITS.len() - 1];
    let waits = WAITS.into_iter().chain(std::iter::repeat(last));
    waits.map(Duration::from_secs)
}

pub(super) fn joined(stored: impl Into<DraftWords>, typed: impl Into<DraftWords>) -> DraftWords {
    stored.into().above(typed.into())
}

/// Whether `stored` has `words` in it as [`joined`] puts them: lines of their own.
fn holds(stored: &str, words: &str) -> bool {
    let apart = |text: &str| format!("\n\n{}\n\n", text.trim());
    words.trim().is_empty() || apart(stored).contains(&apart(words))
}

impl Owed {
    /// Another account: nothing of the last one's is saved there.
    pub(super) fn forget(&mut self) {
        self.drafts.clear();
        self.stored.clear();
        self.emptied.clear();
        self.sending.clear();
        self.below.clear();
        self.moved.clear();
        self.gone.clear();
        self.returned.clear();
        self.saving = None;
        self.leaving.clear();
        self.waited = None;
        self.came_back.clear();
    }

    /// No words are owed, and nothing waits that was not sent.
    pub(super) fn is_nothing(&self) -> bool {
        self.drafts.is_empty() && self.below.is_empty() && self.unsent.is_empty()
    }

    /// A chat's id moved: what is owed for it goes to its new one.
    pub(super) fn rekey(&mut self, from: &str, to: &str) {
        if from == to {
            return;
        }
        self.moved.remove(to);
        self.moved.insert(from.to_string(), to.to_string());
        let old = |key: &DraftKey| key.chat_id.as_deref() == Some(from);
        for (key, typed) in self.below.extract_if(|key, _| old(key)).collect::<Vec<_>>() {
            let key = self.now(&key);
            let there = self.below.entry(key).or_default();
            *there = joined(std::mem::take(there), typed);
        }
        for (mut home, used) in self
            .unsent
            .extract_if(|home, _| old(&home.draft))
            .collect::<Vec<_>>()
        {
            home.draft = self.now(&home.draft);
            self.unsent.insert(home, used);
        }
        for (key, send) in self
            .sending
            .extract_if(|key, _| old(key))
            .collect::<Vec<_>>()
        {
            let key = self.now(&key);
            self.sending.insert(key, send);
        }
        for (key, owed) in self
            .drafts
            .extract_if(|key, _| old(key))
            .collect::<Vec<_>>()
        {
            let key = self.now(&key);
            self.drafts.insert(key, owed);
        }
        self.moves_what_came_back(old);
        let stored = self.stored.extract_if(|key, _| old(key));
        for (key, words) in stored.collect::<Vec<_>>() {
            self.stored.insert(self.now(&key), words);
        }
    }

    fn is_gone(&self, key: &DraftKey) -> bool {
        (key.chat_id.as_ref()).is_some_and(|id| self.gone.contains(id))
    }

    /// `key`'s chat is opened: a delete the server refused brings one back.
    pub(super) fn is_back(&mut self, key: &DraftKey) {
        if let Some(id) = &key.chat_id {
            self.gone.remove(id);
        }
    }

    /// `key` under the id its chat has by now.
    pub(super) fn now(&self, key: &DraftKey) -> DraftKey {
        let mut key = key.clone();
        while let Some(to) = key.chat_id.as_ref().and_then(|id| self.moved.get(id)) {
            key.chat_id = Some(to.clone());
        }
        key
    }
}

impl OneShot {
    /// The message was refused with `e`, for one of its files: that is marked here,
    /// before the message goes to wherever its home is by now, and says why there.
    /// For [`ComposerStore::file_refused`]; none where no file here is the one, or
    /// nothing is wrong with it.
    pub fn refused_with(&mut self, e: &RpcError) -> Option<RefusedFile> {
        let mut refusal = UploadError::from_rpc(e);
        let named = e.args.get("fileId")?;
        let file = (self.attachments.iter_mut()).find(|a| a.held_id().as_ref() == Some(named))?;
        if refusal.reason.as_deref() == Some("heldFileGone") {
            file.state = UploadState::Failed {
                error: refusal.message,
                retry: file.bytes.is_some(),
            };
            return Some(RefusedFile {
                scope: self.scope,
                id: file.local_id,
                held: None,
                says: ComposerEvent::AttachmentFailed {
                    id: Some(file.local_id),
                    name: file.name.clone(),
                    https_only: None,
                    said: None,
                },
            });
        }
        refusal.reason.as_ref()?;
        // The model was changed elsewhere: in its box it is held anew for that one.
        if refusal.reason.as_deref() == Some("heldForAnother") {
            file.held_for = None;
            return None;
        }
        refusal.retry = Retry::Manual;
        Some(RefusedFile {
            scope: self.scope,
            id: file.local_id,
            held: Some(named.clone()),
            says: file.refuse_away(refusal),
        })
    }

    /// What was picked for one message gives way to what `newer` has of its kind.
    fn leaves_picks_of(&mut self, newer: &Self) {
        if !newer.knowledge.is_empty() {
            self.knowledge.clear();
        }
        if !newer.context.is_empty() {
            self.context.clear();
        }
        if newer.mention.is_some() {
            self.mention = None;
        }
        if !newer.compare_with.is_empty() {
            self.compare_with.clear();
        }
    }

    fn holds_nothing(&self) -> bool {
        self.attachments.is_empty()
            && self.knowledge.is_empty()
            && self.context.is_empty()
            && self.mention.is_none()
            && self.compare_with.is_empty()
    }
}

/// Where a message that was not sent goes ([`ComposerStore::way_home`]).
#[derive(Clone, Debug)]
pub struct WayHome {
    home: DraftKey,
    text: String,
    /// Its home has these words already, as far as they were stored.
    has: bool,
    /// The other drafts that it went out from, each with the number of that send.
    from: Vec<(DraftKey, u64)>,
}

/// A file that was refused as its message was sent or queued
/// ([`OneShot::refused_with`]).
pub struct RefusedFile {
    /// Whose it is, as in [`OneShot`].
    scope: u64,
    pub(super) id: u64,
    /// Held by the daemon still: its Try Again holds it anew.
    pub(super) held: Option<String>,
    pub(super) says: ComposerEvent,
}

impl ComposerStore {
    /// Lets go of what the daemon holds of it, and says why where its box can't:
    /// it isn't in this one, or that doesn't know yet where its message goes.
    pub fn file_refused(&mut self, refused: RefusedFile, cx: &mut Context<Self>) {
        self.release_held_ids(refused.held.iter().cloned().collect(), cx);
        // The last account's is named to nobody in this one.
        if refused.scope != self.scope {
            return;
        }
        self.judge_refused(cx);
        let file = self.attachments.iter().find(|a| a.local_id == refused.id);
        let judged = file.is_some_and(|a| refused.held.is_some() && a.refused_away.is_none());
        if !judged {
            cx.emit(refused.says);
        }
    }

    /// `key`'s draft is `words` from now on (empty: none).
    pub(super) fn save_now(
        &mut self,
        key: &DraftKey,
        words: impl Into<DraftWords>,
        cx: &mut Context<Self>,
    ) {
        let words = words.into();
        if self.owed.is_gone(key) {
            return;
        }
        self.owed.sending.remove(key);
        if words.is_empty() {
            self.owed.emptied.insert(key.clone());
        } else {
            self.owed.emptied.remove(key);
        }
        self.owed.saves += 1;
        let save = self.owed.saves;
        self.owed.drafts.insert(key.clone(), (save, words.clone()));
        if self.is_unsure_of_drafts() {
            return;
        }
        let (home, saved, scope) = (key.clone(), words.to_string(), self.scope);
        // They are in these words, or were taken out of them.
        let returned = self.owed.came_back.get(key).cloned().unwrap_or_default();
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: Some(words.to_string()),
            mentions: words.picked(),
            items: None,
            model: None,
            account: self.accounts.in_charge.clone(),
            returned: Some(returned.clone()).filter(|ids| !ids.is_empty()),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                // Another account's by now.
                Ok(_) if s.scope != scope => {}
                // Words nothing stores stay owed, which keeps them while the app
                // runs: another person's chat. Not a temporary one, which leaves
                // nothing behind.
                Ok(draft) => {
                    s.owed.knows_what_came_back(&home, &returned);
                    (s.owed.drafts).retain(|key, (last, words)| {
                        let id = key.chat_id.as_deref();
                        let on_server = id.is_some_and(|id| !id.starts_with("local:"));
                        *last != save || !draft.stored && !words.is_empty() && on_server
                    });
                    if draft.stored {
                        s.owed.stored.insert(s.owed.now(&home), saved.clone());
                        s.is_stored(&home, save, &saved, cx);
                    }
                }
                Err(e) => log::warn!("drafts.save: {e}"),
            });
        })
        .detach();
    }

    /// The message in `key`'s draft goes out: that is empty here from now on. For
    /// [`Self::draft_settled`]. `words`: it has some stored.
    pub(super) fn send_draft(&mut self, key: &DraftKey, words: bool) -> (DraftKey, u64) {
        self.owed.saves += 1;
        let send = self.owed.saves;
        if !words {
            // What is stored can be the words of a message still on its way.
            self.owed.sending.entry(key.clone()).or_insert(send);
        } else {
            self.owed.sending.insert(key.clone(), send);
            let emptied = (send, DraftWords::default());
            self.owed.drafts.insert(key.clone(), emptied);
            self.owed.emptied.insert(key.clone());
        }
        (key.clone(), send)
    }

    /// The message with `along` was `taken`, and its draft is stored as empty;
    /// or it was not, and that is still as it was.
    pub(crate) fn draft_settled(&mut self, along: &Along, taken: bool, cx: &mut Context<Self>) {
        if taken {
            // What came into this draft before it was sent went along.
            self.leave(true, cx, |way, before, owed| {
                let home = owed.now(&way.home);
                let mut sent = along.sending.iter();
                sent.any(|(key, send)| *send > before && owed.now(key) == home)
            });
        }
        let out = self.still_out(along);
        for key in &out {
            self.owed.sending.remove(key);
            if taken {
                self.save_now(key, "", cx);
            } else {
                self.owed.drafts.remove(key);
                self.owed.emptied.remove(key);
            }
        }
        if !out.is_empty() {
            self.store_items(cx);
        }
    }

    /// The drafts that the message with `along` went out from, and that hold no more
    /// than its words: nothing was stored there since.
    fn still_out(&self, along: &Along) -> Vec<DraftKey> {
        let sent = along.sending.iter();
        sent.map(|(key, send)| (self.owed.now(key), send))
            .filter(|(key, send)| self.owed.sending.get(key) == Some(send))
            .map(|(key, _)| key)
            .collect()
    }

    /// The draft that a message for `key`'s chat goes back to if it is not sent: that
    /// chat's, or once that is deleted the one it was written in, also with newer words.
    /// None where neither is there.
    pub fn home_of(&self, key: &DraftKey, along: &Along) -> Option<DraftKey> {
        let from = along.sending.iter().map(|(key, _)| key);
        let mut homes = std::iter::once(key)
            .chain(from)
            .map(|key| self.owed.now(key));
        homes.find(|key| !self.owed.is_gone(key))
    }

    /// The way of `text`, a message that was not sent, to its `home`
    /// ([`Self::home_of`]). The other drafts that `along` went out from go on standing
    /// as they are stored.
    pub fn way_home(&self, home: &DraftKey, text: &str, along: &mut Along) -> WayHome {
        let home = self.owed.now(home);
        let has = self.still_out(along).contains(&home);
        let (own, from) = (std::mem::take(&mut along.sending).into_iter())
            .partition(|(key, _)| self.owed.now(key) == home);
        along.sending = own;
        WayHome {
            home,
            text: text.to_string(),
            has,
            from,
        }
    }

    /// The box shown, of the message's home, has it, and holds `text`.
    pub fn box_has(&mut self, way: WayHome, text: &str, cx: &mut Context<Self>) {
        if way.from.is_empty() {
            return;
        }
        self.let_go_once_stored(way, cx);
        // Of a draft that wasn't read yet, once it is.
        self.save_typed(text, cx);
    }

    /// The box was left before it got the message `text`, with what that `used`.
    pub fn box_left(&mut self, way: WayHome, text: &str, used: OneShot, cx: &mut Context<Self>) {
        if self.takes_back(&used) {
            // It can have its server's id by now.
            let (home, has) = (self.owed.now(&way.home), way.has);
            self.let_go_once_stored(way, cx);
            self.keep(home, text, used, has, cx);
        }
    }

    /// The drafts a message went out from let go of its words once its home is stored
    /// anew, with them ([`Self::is_stored`]). Until then, and if Conduit quits before,
    /// they stand there.
    pub fn let_go_once_stored(&mut self, way: WayHome, cx: &mut Context<Self>) {
        if !way.from.is_empty() {
            self.owed.leaving.push((way, self.owed.saves));
            // It can be deleted already.
            self.leave_the_gone(cx);
        }
    }

    /// Messages whose home is deleted stay where they were written.
    fn leave_the_gone(&mut self, cx: &mut Context<Self>) {
        self.leave(false, cx, |way, _, owed| owed.is_gone(&owed.now(&way.home)));
    }

    /// `key`'s draft is stored as `text`, by the save of that number. One that has not
    /// a message's words can be confirmed after it was refused, too: asked for once
    /// more, or before the words are merged into the draft.
    fn is_stored(&mut self, key: &DraftKey, save: u64, text: &str, cx: &mut Context<Self>) {
        let key = self.owed.now(key);
        self.leave(true, cx, |way, before, owed| {
            save > before && owed.now(&way.home) == key && holds(text, &way.text)
        });
    }

    /// The drafts that messages went out from let go of their words, or have them
    /// again, for each on the way that `is_over`.
    fn leave(
        &mut self,
        let_go: bool,
        cx: &mut Context<Self>,
        is_over: impl Fn(&WayHome, u64, &Owed) -> bool,
    ) {
        let leaving = std::mem::take(&mut self.owed.leaving).into_iter();
        let (over, on): (Vec<_>, Vec<_>) =
            leaving.partition(|(way, before)| is_over(way, *before, &self.owed));
        self.owed.leaving = on;
        for (way, _) in over {
            let along = Along {
                sending: way.from,
                ..Along::default()
            };
            let again = (self.still_out(&along).into_iter())
                .find(|key| !let_go && self.draft.as_ref() == Some(key) && !self.from_outside());
            self.draft_settled(&along, let_go, cx);
            // The box shown was empty meanwhile.
            if let Some(key) = again {
                self._draft = None;
                self.read_draft(key, cx);
            }
        }
    }

    /// The box holds `text`, and may be gone before typing has stopped long
    /// enough ([`Self::draft_changed`]): it is saved now.
    pub fn save_typed(&mut self, text: &str, cx: &mut Context<Self>) {
        if self.from_outside() {
            self.save_outside(text, cx);
            return;
        }
        let Some(key) = self.draft.clone().filter(|_| self.may_store(text)) else {
            return;
        };
        let known = self.draft_reading.is_none() && !self.draft_unknown;
        let words = self.box_words(text);
        if known && words != self.draft_saved {
            self._draft = None;
            self.save_now(&key, words.clone(), cx);
            self.draft_saved = words;
        }
    }

    /// The app quits, or the account is about to be left, with `text` in the box: the
    /// saves the daemon has not confirmed, to wait for before that. Asked here once more, as
    /// [`Self::save_now`]'s own tasks no longer run by then.
    pub fn save_on_quit(
        &mut self,
        text: &str,
        cx: &mut Context<Self>,
    ) -> Vec<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        use futures::FutureExt as _;
        self.save_typed(text, cx);
        let sending = &self.owed.sending;
        let owed = (self.owed.drafts.iter()).filter(|(key, _)| !sending.contains_key(key));
        owed.map(|(key, (_, words))| {
            let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
                chat_id: key.chat_id.clone(),
                folder_id: key.folder_id.clone(),
                text: Some(words.to_string()),
                mentions: words.picked(),
                items: None,
                model: None,
                account: self.accounts.in_charge.clone(),
                returned: self.owed.came_back.get(key).cloned(),
            });
            async move { call.await.map(|_| ()) }.boxed()
        })
        .chain(self.store_items_on_quit())
        .collect()
    }

    /// The message `used` went with was not sent: the stored draft it took is
    /// stored again, unless a newer one is by now, and shown where it is open.
    pub(crate) fn put_draft_back(&mut self, used: &OneShot, cx: &mut Context<Self>) {
        let Some((key, words)) = used.along.draft.clone() else {
            return;
        };
        let from = used.ticket();
        if from.scope != self.scope || !self.owed.emptied.contains(&key) {
            return;
        }
        self.save_now(&key, words.clone(), cx);
        // Its own composition gets the words back from the message.
        if self.holds(from) {
            self.draft_saved = words;
        } else if !self.stored_aside(from, &words)
            && self.draft.as_ref() == Some(&key)
            && !self.from_outside()
        {
            self._draft = None;
            self.read_draft(key, cx);
        }
    }

    /// Asks once more for what `key`'s draft is to hold, but for one whose message
    /// is being sent: that is stored as it settles.
    fn save_again(&mut self, key: &DraftKey, cx: &mut Context<Self>) {
        if self.owed.sending.contains_key(key) {
            return;
        }
        if let Some((_, words)) = self.owed.drafts.get(key).cloned() {
            self.save_now(key, words, cx);
        }
    }

    pub(crate) fn save_owed(&mut self, cx: &mut Context<Self>) {
        let keys: Vec<DraftKey> = self.owed.drafts.keys().cloned().collect();
        for key in keys {
            self.save_again(&key, cx);
        }
        self.name_all_that_came_back(cx);
    }

    /// The draft shown could not be read: it is asked for until it is, and then
    /// shown above what was typed meanwhile.
    pub(super) fn read_again(&mut self, cx: &mut Context<Self>) {
        self._draft_read = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                for wait in waits() {
                    cx.background_executor().timer(wait).await;
                    let asked = this.update(cx, |s, cx| {
                        let key = s.unread_key()?;
                        Some(s.get_draft(&key, cx))
                    });
                    let Ok(Some(call)) = asked else {
                        return;
                    };
                    let Ok(words) = call.await else {
                        continue;
                    };
                    let _ = this.update(cx, |s, cx| {
                        let Some(key) = s.unread_key() else {
                            return;
                        };
                        s.draft_unknown = false;
                        s.draft_saved = words.clone();
                        cx.emit(ComposerEvent::DraftLoaded { key, words });
                        s.put_unsent_back(cx);
                    });
                    return;
                }
            },
        ));
    }

    /// The draft shown, when it could not be read and is not being read.
    fn unread_key(&self) -> Option<DraftKey> {
        let unread = self.draft_unknown && self.draft_reading.is_none() && !self.from_outside();
        self.draft.clone().filter(|_| unread)
    }

    /// `typed` was left in `key`'s chat, whose draft could not be read: it is
    /// stored below that draft once it can be.
    pub(super) fn save_below(&mut self, key: DraftKey, typed: DraftWords, cx: &mut Context<Self>) {
        if typed.trim().is_empty() || self.owed.is_gone(&key) {
            return;
        }
        let above = self.owed.below.remove(&key).unwrap_or_default();
        self.owed.below.insert(key.clone(), joined(above, typed));
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            for wait in waits() {
                cx.background_executor().timer(wait).await;
                let asked = this.update(cx, |s, cx| {
                    let key = s.owed.now(&key);
                    let owed = s.owed.below.contains_key(&key);
                    owed.then(|| s.get_draft(&key, cx))
                });
                let Ok(Some(call)) = asked else {
                    return;
                };
                let _ = call.await;
                // What is held for a chat is stored there once that one is read.
                let _ = this.update(cx, |s, cx| s.store_items(cx));
            }
        })
        .detach();
    }

    /// `text`, meant for `key`'s chat, was not sent, and that is not the one
    /// shown: it goes into its draft, and what it `used` is held until it is
    /// opened.
    pub fn keep_unsent(
        &mut self,
        key: DraftKey,
        text: &str,
        used: OneShot,
        cx: &mut Context<Self>,
    ) {
        let has = self.still_out(&used.along).contains(&self.owed.now(&key));
        self.keep(key, text, used, has, cx);
    }

    /// [`Self::keep_unsent`]; `has`: its draft has these words already, as far as they
    /// were stored.
    fn keep(
        &mut self,
        key: DraftKey,
        text: &str,
        used: OneShot,
        has: bool,
        cx: &mut Context<Self>,
    ) {
        // What is picked in them is stored with the words.
        let words = DraftWords::new(text, &used.mentions);
        let mut used = used.with_mentions(vec![]).with_along(Along::default());
        // What was chosen there since is newer, and stays.
        let home = Home::from(key.clone());
        if let Some(newer) = self.owed.unsent.get(&home) {
            used.leaves_picks_of(newer);
        }
        self.hold_unsent(home, used, cx);
        if has {
            self.save_now(&self.owed.now(&key), words, cx);
        } else {
            self.save_below(key, words, cx);
        }
        self.store_items(cx);
    }

    fn hold_unsent(&mut self, home: Home, used: OneShot, cx: &mut Context<Self>) {
        if self.owed.is_gone(&home.draft) {
            return self.let_go_left(used, cx);
        }
        let used = match self.owed.unsent.remove(&home) {
            Some(held) => OneShot::merge("", held, "", used).1,
            None => used,
        };
        self.owed.unsent.insert(home, used);
    }

    /// What waits for the chats that are not open: from `outside`, or theirs.
    pub(super) fn unsent_held(&self, outside: bool) -> impl Iterator<Item = (&DraftKey, Held<'_>)> {
        let of_it = move |(home, _): &(&Home, &OneShot)| home.outside == outside;
        let unsent = self.owed.unsent.iter().filter(of_it);
        unsent.map(|(home, used)| (&home.draft, used.into()))
    }

    /// `used` came back with the stored draft `key`.
    pub(super) fn hold_stored(&mut self, key: &DraftKey, used: OneShot, cx: &mut Context<Self>) {
        match self.aside_of(key) {
            Some(aside) => {
                let later = std::mem::take(aside);
                let draft = later.draft;
                *aside = OneShot::merge("", used, "", later).1;
                aside.draft = draft;
            }
            None => self.hold_unsent(key.clone().into(), used, cx),
        }
    }

    /// None for a chat opened as temporary, whose words are kept nowhere either,
    /// unless Save Chat is on its way for it. What came from outside waits for
    /// New Chat, wherever it was shown, as its words do.
    fn home(&self) -> Option<Home> {
        if self.from_outside() {
            return Some(Home {
                draft: NEW_CHAT.clone(),
                outside: true,
            });
        }
        let saved_soon = || {
            let chat = self.chat_id().filter(|chat| self.is_saving(chat));
            chat.map(|id| DraftKey {
                chat_id: Some(id),
                folder_id: None,
            })
        };
        self.draft.clone().or_else(saved_soon).map(Home::from)
    }

    /// Another chat is about to be shown: what the box holds beside its words is
    /// held for the one it shows. Every file goes along, those still on their
    /// way too ([`ComposerStore::take_draft`]). A new chat that is temporary by
    /// the account's rule keeps no more than what is stored of it.
    pub(super) fn leave_message(&mut self, cx: &mut Context<Self>) {
        let home = self.home();
        let mut used = self.take_draft(cx);
        // One that is being saved keeps it all, for the saved chat.
        let saved_soon = self.chat_id().is_some_and(|chat| self.is_saving(&chat));
        if let Some(home) = home.as_ref().filter(|home| self.temporary && !home.outside)
            && self.draft.is_some()
            && !saved_soon
        {
            let gone = self.part_unstored(&home.draft, &mut used);
            self.let_go_left(gone, cx);
        }
        match home {
            Some(home) if !used.holds_nothing() => self.hold_unsent(home, used, cx),
            _ => self.let_go_left(used, cx),
        }
    }

    /// `chat` stays temporary: what is held for it is back if it is shown, and
    /// goes if not. One that has a draft keeps it as before.
    pub(super) fn drop_unsent_of_unsaved(&mut self, chat: &str, cx: &mut Context<Self>) {
        let shown = self.chat_id().as_deref() == Some(chat);
        if shown && self.draft.is_some() {
            return;
        }
        let of_it = |home: &Home| home.draft.chat_id.as_deref() == Some(chat);
        let held: Vec<_> = (self.owed.unsent)
            .extract_if(|home, _| of_it(home))
            .collect();
        for (_, used) in held {
            if shown {
                self.put_draft(used, cx);
            } else {
                self.let_go_left(used, cx);
            }
        }
    }

    /// The chat `id` is deleted: what is held for it, or shown, goes unsent.
    pub fn chat_deleted(&mut self, id: &str, cx: &mut Context<Self>) {
        let of_it = |key: &DraftKey| key.chat_id.as_deref() == Some(id);
        self.owed.gone.insert(id.to_string());
        self.owed.drafts.retain(|key, _| !of_it(key));
        self.owed.stored.retain(|key, _| !of_it(key));
        self.owed.sending.retain(|key, _| !of_it(key));
        self.owed.below.retain(|key, _| !of_it(key));
        if self.draft.as_ref().is_some_and(of_it) {
            self.discard_message(cx);
        }
        let held: Vec<_> = (self.owed.unsent)
            .extract_if(|home, _| of_it(&home.draft))
            .collect();
        for (_, used) in held {
            self.let_go_left(used, cx);
        }
        self.lasting.deleted(of_it);
        self.leave_the_gone(cx);
    }

    /// The chat `id` was read, `text` in its box: a refused delete brought it back.
    pub fn chat_is_there(&mut self, id: &str, text: &str, cx: &mut Context<Self>) {
        if self.owed.gone.remove(id) && self.chat_id().as_deref() == Some(id) {
            self.draft_saved = DraftWords::default();
            self.save_typed(text, cx);
        }
    }

    /// [`Self::let_go`] for a message whose files may be on their way: those are
    /// parked as they are by now.
    fn let_go_left(&mut self, mut used: OneShot, cx: &mut Context<Self>) {
        for file in &mut used.attachments {
            if let Some(at) = (self.parked.iter()).position(|p| p.local_id == file.local_id) {
                *file = self.parked.remove(at);
            }
        }
        self.let_go(&used, cx);
    }

    /// The draft shown is open: what is held for it is back, with its words
    /// and not before them, which come as the draft is read. What came from
    /// outside has its own at once, while it has the box.
    pub(super) fn put_unsent_back(&mut self, cx: &mut Context<Self>) {
        let Some(home) = self.home() else {
            return;
        };
        if !home.outside && (self.draft_reading.is_some() || self.draft_unknown) {
            return;
        }
        if let Some(held) = self.owed.unsent.remove(&home) {
            self.put_draft(held, cx);
        }
    }

    /// An unsent message goes, with what it `used`: nothing holds its files on.
    pub fn let_go(&self, used: &OneShot, cx: &mut Context<Self>) {
        if self.takes_back(used) {
            self.release_unsent(&used.attachments, cx);
        } else {
            // A copy on a server is the last account's to delete.
            let held = used.attachments.iter().filter_map(Attachment::held_id);
            self.release_held_ids(held.collect(), cx);
        }
    }

    /// Whether `used` is of the account in charge.
    pub fn takes_back(&self, used: &OneShot) -> bool {
        used.scope == self.scope
    }

    /// Another account: nothing owed in the last one is saved or shown there.
    pub(super) fn drop_owed(&mut self, cx: &mut Context<Self>) {
        self.leave_behind(cx);
        for used in std::mem::take(&mut self.owed.unsent).values() {
            self.let_go(used, cx);
        }
        self.owed.forget();
        self.lasting.forget();
    }

    /// The account and the draft shown, for [`Self::ask_returned_words`].
    pub(crate) fn sent_from(&self) -> Option<(u64, DraftKey)> {
        Some((self.scope, self.draft.clone()?))
    }

    /// A send in another person's chat is over, the one of `sent_from`: the read
    /// before it may have shown that an earlier reply did not arrive, whose words
    /// go into that chat's box.
    pub(crate) fn ask_returned_words(
        &mut self,
        (scope, key): (u64, DraftKey),
        cx: &mut Context<Self>,
    ) {
        if self.scope != scope {
            return;
        }
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(draft) = call.await else { return };
            if draft.stored {
                return;
            }
            let _ = this.update(cx, |s, cx| {
                if s.scope != scope {
                    return;
                }
                let text = s.take_returned(&key, draft.text, draft.items.unwrap_or_default(), cx);
                if s.draft.as_ref() == Some(&key) && s.draft_reading.is_none() {
                    if !text.is_empty() {
                        let words = text.into();
                        cx.emit(ComposerEvent::DraftLoaded { key, words });
                    }
                    s.put_unsent_back(cx);
                } else if !text.is_empty() {
                    // Left, or just opened again: behind what is kept for it.
                    let kept = s.owed.drafts.get(&key).map(|(_, words)| words.clone());
                    let words = joined(kept.unwrap_or_default(), text);
                    s.save_now(&key, words, cx);
                }
            });
        })
        .detach();
    }

    /// `text` and `items` came back to `key`'s chat, which stores none. The words that
    /// weren't in its box yet; the items go there. The daemon is told that all of it
    /// is here.
    fn take_returned(
        &mut self,
        key: &DraftKey,
        text: String,
        items: Vec<DraftItemDto>,
        cx: &mut Context<Self>,
    ) -> String {
        if text.is_empty() && items.is_empty() {
            return text;
        }
        // It can have been here already: the daemon hasn't heard of it then. More
        // comes behind that.
        let had = self.owed.returned.get(key).and_then(|(words, had)| {
            let more = text.strip_prefix(words.as_str())?;
            let more = match more.is_empty() || words.is_empty() {
                true => more,
                false => more.strip_prefix("\n\n")?,
            };
            items
                .starts_with(had)
                .then(|| (more.to_string(), had.len()))
        });
        let (words, from) = had.unwrap_or_else(|| (text.clone(), 0));
        self.items_back(key, &items[from..], cx);
        let all = (text, items);
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: Some(all.0.clone()),
            mentions: None,
            items: Some(all.1.clone()),
            model: None,
            account: self.accounts.in_charge.clone(),
            returned: None,
        });
        self.owed.returned.insert(key.clone(), all.clone());
        let key = key.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                log::warn!("drafts.save: {e}");
                return;
            }
            let _ = this.update(cx, |s, _| {
                if s.owed.returned.get(&key) == Some(&all) {
                    s.owed.returned.remove(&key);
                }
            });
        })
        .detach();
        words
    }

    /// `key`'s draft: what is owed for it, else the stored one.
    pub(super) fn get_draft(
        &mut self,
        key: &DraftKey,
        cx: &mut Context<Self>,
    ) -> Task<Result<DraftWords, RpcError>> {
        self.owed.reads_waited(key);
        self.save_again(key, cx);
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
        });
        let key = key.clone();
        let scope = self.scope;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let read = call.await;
            // From where nothing is stored come words the core gave back.
            let returned = matches!(&read, Ok(draft) if !draft.stored);
            let kept_in = read.as_ref().ok().and_then(|draft| draft.kept_in.clone());
            let (mut stored, items, back_again) = match read {
                Ok(draft) => {
                    let picked = draft.mentions.unwrap_or_default();
                    let words = DraftWords::new(draft.text, &picked);
                    (Ok(words), draft.items, draft.returned)
                }
                Err(e) => (Err(e), None, None),
            };
            let _ = this.update(cx, |s, cx| {
                // Another account's by now.
                if s.scope != scope {
                    return;
                }
                let key = s.owed.now(&key);
                s.first_read_from(&kept_in);
                match (&mut stored, returned) {
                    (Ok(words), true) => {
                        let text = words.to_string();
                        let new = s.take_returned(&key, text, items.unwrap_or_default(), cx);
                        *words = new.into();
                    }
                    _ => s.items_read(&key, items, cx),
                }
                let back = stored
                    .as_ref()
                    .map_or_else(|_| DraftWords::default(), Clone::clone);
                let nothing_back = back.is_empty();
                if stored.is_ok() {
                    s.owed.stored.insert(key.clone(), back.to_string());
                }
                if !s.owed.shows_other_words(&key) {
                    s.has_come_back(&key, back_again, cx);
                }
                if let Some((_, owed)) = s.owed.drafts.get(&key) {
                    stored = Ok(match returned {
                        true => joined(owed.clone(), back),
                        false => owed.clone(),
                    });
                }
                // The daemon keeps them no longer.
                if returned
                    && !nothing_back
                    && let Ok(words) = &stored
                {
                    s.save_now(&key, words.clone(), cx);
                }
                if let Ok(words) = &mut stored {
                    s.with_left_behind(&key, words, kept_in, cx);
                }
                if let Some((chat, words)) = &s.owed.saving
                    && key.chat_id.as_deref() == Some(chat)
                {
                    stored = Ok(words.clone());
                }
                if let Ok(words) = &mut stored
                    && let Some(typed) = s.owed.below.remove(&key)
                {
                    *words = joined(std::mem::take(words), typed);
                    s.save_now(&key, words.clone(), cx);
                }
            });
            stored
        })
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use gpui_kit::{Entity, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Whether saves are refused, and what is stored for chat `a`.
    type Kept = Arc<std::sync::Mutex<(bool, String)>>;

    fn chat(id: &str) -> Option<DraftKey> {
        Some(DraftKey {
            chat_id: Some(id.into()),
            folder_id: None,
        })
    }

    /// A composer on chat `a`, whose stored draft is "Old words". Saves are
    /// refused as long as the flag says so.
    fn on_a_stored_draft(
        cx: &mut TestAppContext,
    ) -> (Entity<ComposerStore>, Kept, Rc<RefCell<String>>) {
        let daemon = FakeDaemon::new();
        let kept = Arc::new(std::sync::Mutex::new((false, "Old words".to_string())));
        daemon.on::<methods::DraftsSave>({
            let kept = kept.clone();
            move |p| {
                let mut kept = kept.lock().unwrap();
                if kept.0 {
                    return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
                }
                if p["chatId"] == "a" {
                    kept.1 = p["text"].as_str().unwrap().to_string();
                }
                Ok(serde_json::json!({"text": p["text"]}))
            }
        });
        daemon.on::<methods::DraftsGet>({
            let kept = kept.clone();
            move |p| {
                let a = p["chatId"] == "a";
                let text = if a {
                    kept.lock().unwrap().1.clone()
                } else {
                    String::new()
                };
                Ok(serde_json::json!({"text": text}))
            }
        });
        let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
        let read = Rc::new(RefCell::new(String::new()));
        cx.update(|cx| {
            let read = read.clone();
            cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
                if let ComposerEvent::DraftLoaded { words, .. } = e {
                    *read.borrow_mut() = words.to_string();
                }
            })
            .detach();
        });
        store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
        cx.run_until_parked();
        assert_eq!(*read.borrow(), "Old words");
        (store, kept, read)
    }

    /// A message that is being sent is in its stored draft until the daemon has
    /// it, also as the app quits; not taken, it stays there.
    #[gpui_kit::test]
    fn a_sent_draft_is_stored_until_its_message_is_taken(cx: &mut TestAppContext) {
        for taken in [true, false] {
            let (store, kept, read) = on_a_stored_draft(cx);
            let along = store.update(cx, |s, cx| s.clear_draft(cx));
            store.update(cx, |s, cx| {
                assert!(s.save_on_quit("", cx).is_empty());
                s.reconnected(cx);
                s.switch_draft(chat("b"), "", cx);
            });
            cx.run_until_parked();
            assert_eq!(kept.lock().unwrap().1, "Old words");
            store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
            cx.run_until_parked();
            assert_eq!(*read.borrow(), "", "it is in the chat meanwhile");

            store.update(cx, |s, cx| s.draft_settled(&along, taken, cx));
            cx.run_until_parked();
            let left = if taken { "" } else { "Old words" };
            assert_eq!(kept.lock().unwrap().1, left);
        }
    }

    /// Of two messages sent one after the other the first one's words are stored:
    /// they go, or stay, with that one alone, whichever is settled first.
    #[gpui_kit::test]
    fn a_second_message_leaves_the_firsts_stored_words(cx: &mut TestAppContext) {
        for (taken, other_taken, other_first) in (0..8).map(|n| (n & 1 > 0, n & 2 > 0, n & 4 > 0)) {
            let (store, kept, _) = on_a_stored_draft(cx);
            let along = store.update(cx, |s, cx| s.clear_draft(cx));
            let other = store.update(cx, |s, cx| s.clear_draft(cx));
            if other_first {
                store.update(cx, |s, cx| s.draft_settled(&other, other_taken, cx));
                cx.run_until_parked();
                assert_eq!(kept.lock().unwrap().1, "Old words", "still on its way");
            }
            store.update(cx, |s, cx| s.draft_settled(&along, taken, cx));
            if !other_first {
                store.update(cx, |s, cx| s.draft_settled(&other, other_taken, cx));
            }
            cx.run_until_parked();
            let left = if taken { "" } else { "Old words" };
            assert_eq!(
                kept.lock().unwrap().1,
                left,
                "{taken} {other_taken} {other_first}"
            );
        }
    }

    /// The stored copy of a sent draft could not be cleared: its words are not
    /// shown again, and it is cleared when its draft is read or the daemon is
    /// back.
    #[gpui_kit::test]
    fn a_draft_is_cleared_though_clearing_it_failed(cx: &mut TestAppContext) {
        for by_reconnect in [true, false] {
            let (store, kept, read) = on_a_stored_draft(cx);
            kept.lock().unwrap().0 = true;
            store.update(cx, |s, cx| {
                let along = s.clear_draft(cx);
                s.draft_settled(&along, true, cx);
                s.switch_draft(chat("b"), "", cx);
            });
            cx.run_until_parked();
            store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
            cx.run_until_parked();
            assert_eq!(*read.borrow(), "", "the old words came back");
            assert_eq!(kept.lock().unwrap().1, "Old words");

            kept.lock().unwrap().0 = false;
            store.update(cx, |s, cx| match by_reconnect {
                true => s.reconnected(cx),
                false => {
                    s.switch_draft(chat("b"), "", cx);
                    s.switch_draft(chat("a"), "", cx);
                }
            });
            cx.run_until_parked();
            assert_eq!(kept.lock().unwrap().1, "");
        }
    }

    /// Only the newest words are owed, and nothing once they are stored.
    #[gpui_kit::test]
    fn newer_words_take_the_place_of_those_owed(cx: &mut TestAppContext) {
        let (store, kept, read) = on_a_stored_draft(cx);
        kept.lock().unwrap().0 = true;
        for words in ["First", "Second"] {
            store.update(cx, |s, cx| s.save_now(&chat("a").unwrap(), words, cx));
        }
        cx.run_until_parked();
        kept.lock().unwrap().0 = false;
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(kept.lock().unwrap().1, "Second");

        kept.lock().unwrap().1 = "Written since".into();
        store.update(cx, |s, cx| {
            s.reconnected(cx);
            s.switch_draft(chat("b"), "Old words", cx);
            s.switch_draft(chat("a"), "", cx);
        });
        cx.run_until_parked();
        assert_eq!(*read.borrow(), "Written since");
    }

    /// Words left in a chat whose draft could not be read go below that draft
    /// under the id the chat has by then, whether its id moved while the next
    /// read was awaited or while it was on its way.
    #[gpui_kit::test]
    fn words_left_follow_their_chat_to_its_new_id(cx: &mut TestAppContext) {
        for on_its_way in [true, false] {
            let daemon = FakeDaemon::new();
            daemon.once::<methods::DraftsGet>(Err(RpcError::new(
                conduit_protocol::ErrorCode::Timeout,
            )));
            daemon.on::<methods::DraftsGet>(|p| {
                let text = if p["chatId"] == "b" { "" } else { "Old words" };
                Ok(serde_json::json!({"text": text}))
            });
            daemon.on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"]})));
            let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
            cx.run_until_parked();
            store.update(cx, |s, cx| s.switch_draft(chat("b"), "typed", cx));
            cx.run_until_parked();

            let read = on_its_way.then(|| daemon.hold::<methods::DraftsGet>());
            if on_its_way {
                cx.executor().advance_clock(Duration::from_secs(2));
                cx.run_until_parked();
            }
            store.update(cx, |s, cx| s.rekey_chat("a", "new-a", cx));
            if let Some(read) = read {
                read.release();
            } else {
                cx.executor().advance_clock(Duration::from_secs(2));
            }
            cx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::DraftsSave>(),
                vec![serde_json::json!({
                    "chatId": "new-a", "text": "Old words\n\ntyped"
                })],
                "on its way: {on_its_way}"
            );
        }
    }

    /// Words of a chat that stores none, as another person's shared with
    /// replies: there again after a look at another chat, gone once sent. Not
    /// those of a temporary chat.
    #[gpui_kit::test]
    fn words_nothing_stores_stay_while_the_app_runs(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
        daemon.on::<methods::DraftsSave>(|p| {
            Ok(serde_json::json!({"text": p["text"], "stored": false}))
        });
        let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
        let mut left_and_back = |id: &str, typed: &str| {
            for (id, words) in [(id, ""), ("b", typed), (id, "")] {
                store.update(cx, |s, cx| s.switch_draft(chat(id), words, cx));
                cx.run_until_parked();
            }
            store.read_with(cx, |s, _| s.draft_saved.clone())
        };
        assert_eq!(left_and_back("a", "And storks?"), "And storks?");
        assert_eq!(left_and_back("a", ""), "");
        assert_eq!(left_and_back("local:t1", "And storks?"), "");
        assert!(store.read_with(cx, |s, _| s.owed.drafts.is_empty()));

        // What is picked in them, too.
        let skill = ComposerMentionDto {
            start: 4,
            end: 10,
            id: "tide-tables".into(),
            label: "Tides".into(),
            id_type: "M".into(),
            kind: conduit_protocol::MentionKind::Skill,
        };
        let typed = "Ask $Tides now";
        store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.draft_changed(typed, vec![skill.clone()], cx);
            s.switch_draft(chat("b"), typed, cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
        cx.run_until_parked();
        let kept = store.read_with(cx, |s, _| s.draft_saved.clone());
        assert_eq!(kept, DraftWords::new(typed, &[skill]));
    }

    /// Words the core gives back to a chat that stores none, of a reply that did
    /// not arrive, come once: they go behind what is kept, and stay.
    #[gpui_kit::test]
    fn words_given_back_once_stay(cx: &mut TestAppContext) {
        for typed in ["", "Or egrets?"] {
            let daemon = FakeDaemon::new();
            daemon.on::<methods::DraftsSave>(|p| {
                Ok(serde_json::json!({"text": p["text"], "stored": false}))
            });
            daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft {
                text: String::new(),
                stored: false,
                items: None,
                ..Default::default()
            });
            let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
            let open = |id: &str, words: &str, cx: &mut TestAppContext| {
                store.update(cx, |s, cx| s.switch_draft(chat(id), words, cx));
                cx.run_until_parked();
                store.read_with(cx, |s, _| s.draft_saved.clone())
            };
            open("a", "", cx);
            open("b", typed, cx);
            let tides = conduit_protocol::DraftFileDto {
                name: "Tides.pdf".into(),
                size: 3,
                kept: None,
                file_id: Some("tides".into()),
                destination: Some("openWebUi".into()),
                account: None,
                failed: false,
                error: None,
            };
            daemon.once::<methods::DraftsGet>(Ok(conduit_protocol::Draft {
                text: "And storks?".into(),
                stored: false,
                items: Some(vec![conduit_protocol::DraftItemDto {
                    file: Some(tides),
                    context: None,
                }]),
                ..Default::default()
            }));
            let files = |cx: &mut TestAppContext| {
                store.read_with(cx, |s, _| {
                    let files = s.attachments.iter();
                    files
                        .map(|f| (f.name.clone(), f.state.clone()))
                        .collect::<Vec<_>>()
                })
            };
            let done = UploadState::Done {
                file_id: "tides".into(),
            };
            let both = joined(typed, "And storks?");
            assert_eq!(open("a", "", cx), both);
            assert_eq!(files(cx), [("Tides.pdf".to_string(), done.clone())]);
            open("b", &both, cx);
            assert_eq!(files(cx), []);
            assert_eq!(open("a", "", cx), both);
            assert_eq!(files(cx), [("Tides.pdf".to_string(), done)]);
        }
    }

    /// A daemon that has "And storks?" and a file for chat `a`, given back until a save
    /// names both; None once that came. Saves are refused as long as the flag says so.
    type Given = Arc<std::sync::Mutex<(bool, Option<conduit_protocol::Draft>)>>;

    fn gives_back(text: &str, daemon: &FakeDaemon) -> Given {
        let draft = conduit_protocol::Draft {
            text: text.into(),
            stored: false,
            items: Some(vec![conduit_protocol::DraftItemDto {
                file: Some(conduit_protocol::DraftFileDto {
                    name: "Tides.pdf".into(),
                    size: 3,
                    kept: None,
                    file_id: Some("tides".into()),
                    destination: Some("openWebUi".into()),
                    account: None,
                    failed: false,
                    error: None,
                }),
                context: None,
            }]),
            ..Default::default()
        };
        let given: Given = Arc::new(std::sync::Mutex::new((false, Some(draft))));
        let has = given.clone();
        daemon.on::<methods::DraftsGet>(move |p| {
            let of_it = p["chatId"] == "a";
            let has = has.lock().unwrap().1.clone().filter(|_| of_it);
            Ok(
                has.map_or(serde_json::json!({"text": "", "stored": false}), |draft| {
                    serde_json::to_value(draft).unwrap()
                }),
            )
        });
        let has = given.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            let mut has = has.lock().unwrap();
            if has.0 {
                return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
            }
            let all = has.1.as_ref().is_some_and(|draft| {
                let draft = serde_json::to_value(draft).unwrap();
                p["text"] == draft["text"] && p["items"] == draft["items"]
            });
            if all {
                has.1 = None;
            }
            Ok(serde_json::json!({"text": p["text"], "stored": false}))
        });
        given
    }

    fn file_names(store: &Entity<ComposerStore>, cx: &TestAppContext) -> Vec<String> {
        store.read_with(cx, |s, _| {
            s.attachments.iter().map(|f| f.name.clone()).collect()
        })
    }

    /// Words given back are the daemon's until the window has them, whatever becomes of
    /// the answer, and are in the box once.
    #[gpui_kit::test]
    fn words_given_back_wait_for_the_window(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let given = gives_back("And storks?", &daemon);
        let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
        let open = |id: &str, words: &str, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.switch_draft(chat(id), words, cx));
            cx.run_until_parked();
            store.read_with(cx, |s, _| s.draft_saved.clone())
        };
        let waits = || given.lock().unwrap().1.is_some();
        // Left before the answer is here.
        let held = daemon.hold::<methods::DraftsGet>();
        open("a", "", cx);
        open("b", "", cx);
        held.release();
        cx.run_until_parked();
        assert!(waits(), "nobody has them");
        // The word that they are here can be lost, too.
        given.lock().unwrap().0 = true;
        for _ in 0..2 {
            assert_eq!(open("a", "", cx), "And storks?");
            assert_eq!(file_names(&store, cx), ["Tides.pdf"]);
            assert!(waits());
            open("b", "And storks?", cx);
        }
        given.lock().unwrap().0 = false;
        assert_eq!(open("a", "", cx), "And storks?");
        assert_eq!(file_names(&store, cx), ["Tides.pdf"]);
        assert!(!waits(), "the window has them");
    }

    /// Who stays in the chat has the files at once, also of a reply without words.
    #[gpui_kit::test]
    fn files_given_back_are_in_the_box_shown(cx: &mut TestAppContext) {
        for text in ["And storks?", ""] {
            let daemon = FakeDaemon::new();
            daemon
                .on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
            let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
            cx.run_until_parked();
            let given = gives_back(text, &daemon);
            store.update(cx, |s, cx| {
                let from = s.sent_from().unwrap();
                s.ask_returned_words(from, cx);
            });
            cx.run_until_parked();
            assert_eq!(file_names(&store, cx), ["Tides.pdf"], "{text:?}");
            assert!(given.lock().unwrap().1.is_none(), "{text:?}");
        }
    }
}

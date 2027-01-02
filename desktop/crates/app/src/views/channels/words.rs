//! What is written in a channel and not sent: its box, its threads' box, and
//! a message being edited, with their files and mentions.
//!
//! A channel's pane goes as soon as something else is shown. Its words stay in
//! the window ([`KeptWords`]) for the channel, under the account they were
//! typed in and for the person signed in to it, and are there again when it is. What
//! of them outlasts the app is kept on the device ([`super::kept_boxes`]).

pub mod kept_edits;

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use gpui_kit::prelude::*;
use gpui_kit::{App, Context, Entity, WeakEntity, Window};

use conduit_protocol::{AccountSummary, NoticeLevel};

use super::kept_boxes::KeptBoxes;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::UploadAccounts;
use crate::stores::channel::ChannelStore;
use crate::stores::channel::edits::WaitingEdit;
use crate::stores::channel::sending::Sending;
use crate::stores::composer::{
    ComposerEvent, ComposerPrefs, ComposerStore, OneShot, UploadError, Uploader,
};
use crate::stores::toasts::ToastStore;
use crate::stores::unsaved::{Typist, person};
use crate::views::chat::composer::{ChatComposer, composer_notice, composer_notice_about};
use crate::views::chat_pane::daemon_uploader;

/// Who types in the Open WebUI account in use ([`Typist::in_open_web_ui`]).
pub struct Now {
    pub typist: Typist,
    /// Not where a LibreChat account has the chats.
    pub has_chats: bool,
}

pub struct ChannelWords {
    /// The account they were typed in.
    pub account: Option<String>,
    /// Who types here.
    typist: Typist,
    /// The name the account had, whoever's that was.
    listed: Option<String>,
    pub composer_store: Entity<ComposerStore>,
    pub composer: Entity<ChatComposer>,
    pub thread_store: Entity<ComposerStore>,
    pub thread_composer: Entity<ChatComposer>,
    /// The thread the thread composer holds words for, and the words (with
    /// what they would send) left in the other threads opened here.
    pub(super) thread_parent: Option<String>,
    pub(super) thread_drafts: HashMap<String, (String, OneShot)>,
    /// Both, as the device keeps them.
    pub(super) boxes: KeptBoxes,
    /// The message being edited as the pane went, with the words in its field.
    pub edit: Option<(String, bool, Option<String>)>,
    /// Words of edits that wait for a field ([`ChannelStore::waiting_edits`]).
    pub waiting_edits: Vec<WaitingEdit>,
    /// The message the next post answers, likewise.
    pub replying_to: Option<String>,
    /// The channel as it is shown over these, while it is.
    pub shown: Option<WeakEntity<ChannelStore>>,
    /// Posts still out: refused, they come back here.
    posting: usize,
    /// Messages that weren't sent, while nothing shows them.
    unsent: Vec<Sending>,
    /// Another account is in use: no file goes out from here meanwhile, as it
    /// would go to that one's server.
    pub(super) away: Arc<AtomicBool>,
    /// They went with their account or their person ([`Self::stays`]): nothing
    /// goes out from here any more, and nothing comes back.
    pub(super) gone: bool,
}

impl ChannelWords {
    pub fn new(
        stores: &Stores,
        channel_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let rpc = stores.connection.read(cx).rpc();
        let away = Arc::new(AtomicBool::new(false));
        let make_store = |cx: &mut Context<Self>| {
            let uploader = uploader_unless(away.clone(), daemon_uploader());
            let accounts = UploadAccounts::now(stores.accounts.read(cx));
            cx.new(|_| {
                let mut s = ComposerStore::new(rpc.clone(), Some(uploader)).for_channel(channel_id);
                s.accounts = accounts;
                s
            })
        };
        let composer_store = make_store(cx);
        let thread_store = make_store(cx);
        for store in [&composer_store, &thread_store] {
            say_why_not_taken(store, stores.toasts.clone(), cx);
        }
        let make_composer =
            |store: &Entity<ComposerStore>, window: &mut Window, cx: &mut Context<Self>| {
                cx.new(|cx| {
                    let mut c = ChatComposer::new(store.clone(), window, cx);
                    c.channel_mode = true;
                    c.inline_model = false;
                    c.compare_ui = false;
                    c.edit_last = false;
                    c.new_chat = false;
                    c
                })
            };
        let composer = make_composer(&composer_store, window, cx);
        let thread_composer = make_composer(&thread_store, window, cx);
        for (composer, in_thread) in [(&composer, false), (&thread_composer, true)] {
            let input = composer.read(cx).input.clone();
            cx.observe(&input, move |w, _, cx| w.box_changed(in_thread, cx))
                .detach();
        }
        let accounts = stores.accounts.read(cx);
        let mut this = Self {
            account: accounts.active_in_session(),
            typist: Typist::in_open_web_ui(accounts, cx),
            listed: accounts.active().and_then(person),
            composer_store,
            composer,
            thread_store,
            thread_composer,
            thread_parent: None,
            thread_drafts: HashMap::new(),
            boxes: KeptBoxes::new(rpc.clone(), channel_id),
            edit: None,
            waiting_edits: vec![],
            replying_to: None,
            shown: None,
            posting: 0,
            unsent: vec![],
            away,
            gone: false,
        };
        let edits = kept_edits::take(&this.place(channel_id), cx);
        (this.edit, this.waiting_edits) = (edits.open, edits.waiting);
        this.read_box(None, window, cx);
        this
    }

    /// Whose they are, and of which channel.
    pub(super) fn place(&self, channel_id: &str) -> (Typist, String) {
        (self.typist.clone(), channel_id.to_string())
    }

    /// They are shown: with the settings and the models as they are now.
    pub fn refresh(&mut self, stores: &Stores, cx: &mut Context<Self>) {
        let prefs = ComposerPrefs::from_settings(stores.app_settings.read(cx).settings());
        for store in [&self.composer_store, &self.thread_store] {
            store.update(cx, |c, cx| {
                c.set_prefs(prefs.clone(), cx);
                c.refresh_models(cx);
            });
        }
    }

    /// `active` is in use now.
    pub fn follow(&self, active: Option<&str>) {
        let away = self.gone || self.account.as_deref() != active;
        self.away.store(away, Ordering::Relaxed);
    }

    /// Whether these may stay, with `listed` the accounts there are: not once
    /// theirs is removed, or it can be somebody else who is signed in to it.
    /// A session that ran out still names its person, who can come back to
    /// them; a sign-out names nobody. One not known yet is learned while the
    /// sign-in lasts.
    pub fn stays(&mut self, listed: &[AccountSummary], now: &Now, cx: &mut App) -> bool {
        if !self.gone && !self.are_theirs(listed, now, cx) {
            self.gone = true;
            self.away.store(true, Ordering::Relaxed);
        }
        !self.gone
    }

    fn are_theirs(&mut self, listed: &[AccountSummary], now: &Now, cx: &mut App) -> bool {
        let Some(id) = &self.account else {
            return true;
        };
        let Some(account) = listed.iter().find(|a| a.id == *id) else {
            return false;
        };
        if self.typist.person.is_some() {
            return self.typist.person == person(account);
        }
        if now.typist.scope == self.account {
            let name = person(account);
            // Where no sign-in is told of, another name tells of somebody else.
            let is_waiting = !now.has_chats && self.typist.sitting.is_some();
            if self.typist.is_another(&now.typist) || (is_waiting && name != self.listed) {
                return false;
            }
            self.listed = name;
            if !is_waiting {
                kept_edits::moves(&self.typist, Some(&now.typist), cx);
                self.typist = now.typist.clone();
                self.take_edits(cx);
            }
        }
        account.has_session
    }

    /// Whether anything here would be missed.
    fn holds_any(&self, cx: &App) -> bool {
        self.posting > 0
            || !self.unsent.is_empty()
            || self.edit.is_some()
            || !self.waiting_edits.is_empty()
            || self.replying_to.is_some()
            || !self.thread_drafts.is_empty()
            || box_holds_any(&self.composer, cx)
            || box_holds_any(&self.thread_composer, cx)
            || self.owes_any(cx)
    }

    /// Another thread (or none) is open: the thread composer's words stay
    /// with the thread they were typed for, and that thread's come back.
    pub fn open_thread(
        &mut self,
        parent: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.thread_parent == parent {
            return;
        }
        let text = self.thread_composer.read(cx).text(cx);
        let mentions = self.thread_composer.read(cx).mentions(cx);
        let used = self.thread_store.update(cx, |c, cx| c.take_draft(cx));
        let left = self.thread_parent.take();
        if let Some(left) = left.clone()
            && (!text.trim().is_empty() || !used.attachments.is_empty())
        {
            self.thread_drafts
                .insert(left, (text, used.with_mentions(mentions)));
        }
        self.thread_composer
            .update(cx, |c, cx| c.set_text("", window, cx));
        if let Some((text, used)) = parent.as_ref().and_then(|p| self.thread_drafts.remove(p)) {
            self.put_thread_draft(text, used, window, cx);
        }
        self.thread_parent = parent.clone();
        if left.is_some() {
            self.keep(&left, cx);
        }
        if parent.is_some() {
            self.read_box(parent, window, cx);
        }
    }

    /// `text` and what it would send, back in the thread composer.
    fn put_thread_draft(
        &mut self,
        text: String,
        used: OneShot,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let mentions = used.mentions.clone();
        if self.thread_store.update(cx, |c, cx| c.put_draft(used, cx)) {
            self.thread_composer
                .update(cx, |c, cx| c.restore_with(&text, &mentions, window, cx));
        }
    }

    /// Whether a file added now would stay here.
    #[cfg(test)]
    pub fn sends_no_file(&self) -> bool {
        self.away.load(Ordering::Relaxed)
    }

    pub fn posts(&mut self) {
        self.posting += 1;
    }

    pub fn posted(&mut self) {
        self.posting = self.posting.saturating_sub(1);
    }

    /// A message that wasn't sent, whose channel was left: it stands among the
    /// messages again as that is shown, or at once where it is.
    pub fn not_sent(&mut self, unsent: Vec<Sending>, cx: &mut Context<Self>) {
        if self.gone {
            return;
        }
        match self.shown.as_ref().and_then(|s| s.upgrade()) {
            Some(shown) => shown.update(cx, |s, cx| s.take_back(unsent, cx)),
            None => self.unsent.extend(unsent),
        }
    }

    /// Those, for the channel as it is shown.
    pub fn take_unsent(&mut self) -> Vec<Sending> {
        std::mem::take(&mut self.unsent)
    }
}

/// Whether `composer` holds words or a file.
pub fn box_holds_any(composer: &Entity<ChatComposer>, cx: &App) -> bool {
    let composer = composer.read(cx);
    !composer.text(cx).trim().is_empty() || !composer.composer.read(cx).attachments.is_empty()
}

/// Says why the server took no file of `store`'s, where that is known: the
/// file's chip has no room for it. Not under another account, which it is
/// nothing to: the chip keeps the reason.
fn say_why_not_taken(
    store: &Entity<ComposerStore>,
    toasts: Entity<ToastStore>,
    cx: &mut Context<ChannelWords>,
) {
    cx.subscribe(store, move |words, store, event, cx| {
        let about = composer_notice_about(store.entity_id(), event);
        match event {
            ComposerEvent::FileGone { .. } => {
                toasts.update(cx, |t, cx| t.dismiss_about(&about, cx))
            }
            ComposerEvent::AttachmentFailed {
                https_only: Some(_),
                ..
            }
            | ComposerEvent::AttachmentFailed { said: Some(_), .. }
                if !words.away.load(Ordering::Relaxed) =>
            {
                if let Some(text) = composer_notice(&cx.l10n().clone(), event) {
                    toasts.update(cx, |t, cx| {
                        t.show_about(NoticeLevel::Warning, about, text, cx)
                    });
                }
            }
            _ => {}
        }
    })
    .detach();
}

/// `uploader`, which sends nothing while `away`: the file waits in its box
/// with Try Again.
fn uploader_unless(away: Arc<AtomicBool>, uploader: Uploader) -> Uploader {
    Arc::new(move |request| {
        if away.load(Ordering::Relaxed) {
            return Box::pin(async { Err(UploadError::manual("another account is in use")) });
        }
        uploader(request)
    })
}

/// The words of the channels not shown, by account and channel.
#[derive(Default)]
pub struct KeptWords(HashMap<(Option<String>, String), Entity<ChannelWords>>);

impl KeptWords {
    /// Channel `id` goes: what is written in it is kept, if there is any.
    /// `active` is the account in use by now.
    pub fn keep(
        &mut self,
        id: String,
        words: Entity<ChannelWords>,
        active: Option<&str>,
        cx: &App,
    ) {
        // Those whose last post went, too.
        self.0.retain(|_, words| words.read(cx).holds_any(cx));
        if words.read(cx).holds_any(cx) {
            let account = words.read(cx).account.clone();
            words.read(cx).follow(active);
            self.0.insert((account, id), words);
        }
    }

    pub fn all(&self) -> Vec<Entity<ChannelWords>> {
        self.0.values().cloned().collect()
    }

    pub fn by_channel(&self) -> impl Iterator<Item = (&str, &Entity<ChannelWords>)> {
        self.0.iter().map(|((_, id), words)| (id.as_str(), words))
    }

    /// Channel `id` is shown again under `account`, or was left.
    pub fn take(&mut self, account: Option<String>, id: &str) -> Option<Entity<ChannelWords>> {
        self.0.remove(&(account, id.to_string()))
    }

    /// `active` is in use now, of the accounts `listed`: another one's files
    /// stay here, and what was written in an account goes with it, or with the
    /// person ([`ChannelWords::stays`]).
    pub fn follow_accounts(
        &mut self,
        active: Option<&str>,
        listed: &[AccountSummary],
        now: &Now,
        cx: &mut App,
    ) {
        self.0.retain(|_, words| {
            words.read(cx).follow(active);
            words.update(cx, |w, cx| {
                let stays = w.stays(listed, now, cx);
                // What couldn't be stored while another account was in use.
                w.keep_all(cx);
                stays
            })
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;

    use super::*;
    use crate::stores::composer::{UploadRequest, UploadTo};

    /// A file read while its account was in use, and ready once another one is.
    #[test]
    fn no_file_goes_out_while_another_account_is_in_use() {
        let sent = Arc::new(AtomicUsize::new(0));
        let away = Arc::new(AtomicBool::new(false));
        let count = sent.clone();
        let uploader = uploader_unless(
            away.clone(),
            Arc::new(move |_| {
                count.fetch_add(1, Ordering::Relaxed);
                Box::pin(async { Err(UploadError::manual("test")) })
            }),
        );
        let request = || UploadRequest {
            name: "slipway.pdf".into(),
            content_type: None,
            bytes: vec![1],
            progress: Arc::new(|_, _| {}),
            attempt: 1,
            channel_id: Some("c1".into()),
            account: None,
            to: UploadTo::OpenWebUi,
            hold: None,
            direct: None,
            model: None,
        };
        let _ = futures::executor::block_on(uploader(request()));
        assert_eq!(sent.load(Ordering::Relaxed), 1);
        away.store(true, Ordering::Relaxed);
        assert!(futures::executor::block_on(uploader(request())).is_err());
        assert_eq!(sent.load(Ordering::Relaxed), 1);
    }
}

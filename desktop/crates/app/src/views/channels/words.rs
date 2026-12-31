//! What is written in a channel and not sent: its box, its threads' box, and
//! a message being edited, with their files and mentions.
//!
//! A channel's pane goes as soon as something else is shown. Its words stay in
//! the window ([`KeptWords`]) for the channel, under the account they were
//! typed in and for the person signed in to it, and are there again when it is. As the phone's, they live as long
//! as the app does.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use gpui_kit::prelude::*;
use gpui_kit::{App, Context, Entity, WeakEntity, Window};

use conduit_protocol::{AccountSummary, NoticeLevel};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::UploadAccounts;
use crate::stores::channel::ChannelStore;
use crate::stores::channel::edits::WaitingEdit;
use crate::stores::channel::sending::Unsent;
use crate::stores::composer::{
    ComposerEvent, ComposerPrefs, ComposerStore, OneShot, UploadError, Uploader,
};
use crate::stores::toasts::ToastStore;
use crate::views::chat::composer::{ChatComposer, composer_notice, composer_notice_about};
use crate::views::chat_pane::daemon_uploader;

pub struct ChannelWords {
    /// The account they were typed in.
    pub account: Option<String>,
    /// Who was signed in to it, once known: somebody else can sign in to it
    /// later.
    person: Option<String>,
    pub composer_store: Entity<ComposerStore>,
    pub composer: Entity<ChatComposer>,
    pub thread_store: Entity<ComposerStore>,
    pub thread_composer: Entity<ChatComposer>,
    /// The thread the thread composer holds words for, and the words (with
    /// what they would send) left in the other threads opened here.
    thread_parent: Option<String>,
    thread_drafts: HashMap<String, (String, OneShot)>,
    /// The message being edited as the pane went, with the words in its field.
    pub edit: Option<(String, bool, Option<String>)>,
    /// Words of edits that wait for a field ([`ChannelStore::waiting_edits`]).
    pub waiting_edits: Vec<WaitingEdit>,
    /// The message the next post answers, likewise.
    pub replying_to: Option<String>,
    /// How often a reply was chosen or taken back
    /// ([`ChannelStore::reply_choices`]).
    pub reply_choices: u64,
    /// The channel as it is shown over these, while it is.
    pub shown: Option<WeakEntity<ChannelStore>>,
    /// Posts still out: refused, their words come back here.
    posting: usize,
    /// Those that came back while nothing shows them ([`Self::put_back`]).
    unsent: Vec<Unsent>,
    /// Another account is in use: no file goes out from here meanwhile, as it
    /// would go to that one's server.
    away: Arc<AtomicBool>,
    /// They went with their account or their person ([`Self::stays`]): nothing
    /// goes out from here any more, and nothing comes back.
    gone: bool,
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
        let account = stores.accounts.read(cx).active();
        Self {
            account: account.map(|a| a.id.clone()),
            person: account.and_then(person),
            composer_store,
            composer,
            thread_store,
            thread_composer,
            thread_parent: None,
            thread_drafts: HashMap::new(),
            edit: None,
            waiting_edits: vec![],
            replying_to: None,
            reply_choices: 0,
            shown: None,
            posting: 0,
            unsent: vec![],
            away,
            gone: false,
        }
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
    pub fn stays(&mut self, listed: &[AccountSummary]) -> bool {
        if !self.gone && !self.are_theirs(listed) {
            self.gone = true;
            self.away.store(true, Ordering::Relaxed);
        }
        !self.gone
    }

    fn are_theirs(&mut self, listed: &[AccountSummary]) -> bool {
        let Some(id) = &self.account else {
            return true;
        };
        let Some(account) = listed.iter().find(|a| a.id == *id) else {
            return false;
        };
        let now = person(account);
        if self.person.is_some() {
            return self.person == now;
        }
        self.person = now;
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
        if let Some(left) = self.thread_parent.take()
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
        self.thread_parent = parent;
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

    /// A message that wasn't sent, whose channel is shown no more: it goes back
    /// where it was written as that is shown again ([`Self::put_back`]).
    pub fn not_sent(&mut self, unsent: Unsent) {
        if !self.gone {
            self.unsent.push(unsent);
        }
    }

    /// The messages that weren't sent, in their boxes: behind what stands there,
    /// a thread's in its own. The next message answers what the last one did,
    /// unless a reply was chosen or taken back since.
    pub fn put_back(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        for unsent in std::mem::take(&mut self.unsent) {
            let Unsent {
                written,
                answers,
                choices,
            } = unsent;
            let (text, used) = (written.text, written.used.with_mentions(written.mentions));
            match written.parent_id {
                None => {
                    match self.shown.as_ref().and_then(|s| s.upgrade()) {
                        Some(shown) => shown.update(cx, |s, cx| {
                            if s.reply_choices == choices {
                                s.reply_to(answers, cx)
                            }
                        }),
                        None if self.reply_choices == choices => self.replying_to = answers,
                        None => {}
                    }
                    let (store, composer) = (&self.composer_store, &self.composer);
                    put_behind(store, composer, &text, used, window, cx);
                }
                Some(parent) if self.thread_parent.as_ref() == Some(&parent) => {
                    let (store, composer) = (&self.thread_store, &self.thread_composer);
                    put_behind(store, composer, &text, used, window, cx);
                }
                Some(parent) => {
                    let both = match self.thread_drafts.remove(&parent) {
                        Some((typed, kept)) if kept.same_account(&used) => {
                            OneShot::merge(&typed, kept, &text, used)
                        }
                        Some(kept) => kept,
                        None => (text, used),
                    };
                    self.thread_drafts.insert(parent, both);
                }
            }
        }
    }
}

/// `text` and what it would send, behind what `composer` holds.
fn put_behind(
    store: &Entity<ComposerStore>,
    composer: &Entity<ChatComposer>,
    text: &str,
    used: OneShot,
    window: &mut Window,
    cx: &mut Context<ChannelWords>,
) {
    let typed = composer.read(cx).text(cx);
    let mentions = composer.read(cx).mentions(cx);
    // Its files stay in the store, which puts the others with them.
    let there = store.read(cx).text_only().with_mentions(mentions);
    if !there.same_account(&used) {
        return;
    }
    let (text, used) = OneShot::merge(&typed, there, text, used);
    let mentions = used.mentions.clone();
    if store.update(cx, |c, cx| c.put_draft(used, cx)) {
        composer.update(cx, |c, cx| {
            c.set_text("", window, cx);
            c.restore_with(&text, &mentions, window, cx)
        });
    }
}

/// Whether `composer` holds words or a file.
pub fn box_holds_any(composer: &Entity<ChatComposer>, cx: &App) -> bool {
    let composer = composer.read(cx);
    !composer.text(cx).trim().is_empty() || !composer.composer.read(cx).attachments.is_empty()
}

/// Who `account` is, once known. The list has no id for the person.
fn person(account: &AccountSummary) -> Option<String> {
    let user = account.user.as_ref()?;
    let email = user.email.as_ref().map(|email| email.to_lowercase());
    email.or_else(|| user.name.clone())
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

    /// Channel `id` is shown again under `account`.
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
        cx: &mut App,
    ) {
        self.0.retain(|_, words| {
            words.read(cx).follow(active);
            words.update(cx, |w, _| w.stays(listed))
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

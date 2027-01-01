//! Messages for a chat's queue, from Send until the queue has them. The pane
//! holds them, sends a chat's one at a time in their order, and gives back
//! what is refused: every unsent message takes the one way there is
//! ([`ChatPane::goes_home`]).

use conduit_daemon::RpcError;
use conduit_protocol::{ChatFileDto, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp, Context, WeakEntity, Window};

use super::ChatPane;
use crate::l10n::ActiveL10n as _;
use crate::stores::areas::is_hermes_chat;
use crate::stores::chat::TurnOptions;
use crate::stores::composer::{Along, DraftKey, DraftWords, OneShot};
use crate::stores::toasts::Retry;
use crate::views::chat::rows::queued::{https_helps, use_https_address};

/// A message as the composer gave it.
pub(super) struct NextMessage {
    pub text: String,
    pub files: Vec<ChatFileDto>,
    pub options: TurnOptions,
    /// Given back with the text when the queue does not take it.
    pub used: OneShot,
}

/// Where an unsent message goes back to: its chat, or New Chat (in `folder`).
pub(super) struct Home {
    pub chat_id: Option<String>,
    pub folder: Option<String>,
    /// It stores nothing.
    pub temporary: bool,
}

/// Words that left the message box with a call other than a send.
pub(super) struct WentOut {
    home: Home,
    text: String,
    pub used: OneShot,
}

impl WentOut {
    /// As they stood in the box.
    pub(super) fn text(&self) -> &str {
        &self.text
    }
}

enum Step {
    ToGo(Box<TurnOptions>),
    /// Its `queue.add` is out.
    Out,
    /// Goes back with the others of its chat, once those are answered too: the
    /// file it was refused for says why then.
    Refused(Option<RpcError>),
}

/// A message for `chat_id`'s queue.
pub(super) struct Queueing {
    number: u64,
    account: Option<String>,
    chat_id: String,
    temporary: bool,
    text: String,
    used: OneShot,
    step: Step,
}

impl ChatPane {
    /// `messages` go into `chat_id`'s queue, behind those on their way there.
    pub(super) fn queue_all(
        &mut self,
        chat_id: String,
        temporary: bool,
        messages: impl IntoIterator<Item = NextMessage>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        for message in messages {
            self.queued += 1;
            self.queueing.push(Queueing {
                number: self.queued,
                account: self.account.clone(),
                chat_id: chat_id.clone(),
                temporary,
                text: message.text,
                used: message.used,
                step: Step::ToGo(Box::new(message.options)),
            });
        }
        self.queue_next(&chat_id, window, cx);
    }

    /// The next message for `chat_id` goes out once the one before it is
    /// answered; after the last one, those refused go back.
    fn queue_next(&mut self, chat_id: &str, window: &mut Window, cx: &mut Context<Self>) {
        // A chat gets its server's id meanwhile.
        let router = self.stores.router.read(cx);
        let chat_id = router.resolve(chat_id);
        for message in &mut self.queueing {
            message.chat_id = router.resolve(&message.chat_id);
        }
        let mut here = self.queueing.iter_mut().filter(|m| m.chat_id == chat_id);
        if here.any(|m| matches!(m.step, Step::Out)) {
            return;
        }
        let next = (self.queueing.iter_mut())
            .find(|m| m.chat_id == chat_id && matches!(m.step, Step::ToGo(_)));
        let Some(message) = next else {
            return self.refused_go_back(chat_id, window, cx);
        };
        let Step::ToGo(options) = std::mem::replace(&mut message.step, Step::Out) else {
            return;
        };
        let (number, text) = (message.number, message.text.clone());
        // Never in another account's name ([`Self::unsent_of_last_account`]).
        debug_assert!(message.account == self.account);
        let add = options.into_queued(text, chat_id.clone());
        let queued = if self.shows(&chat_id, cx)
            && let Some(chat) = &self.chat
        {
            chat.store.update(cx, |s, cx| s.queue_add(add, cx))
        } else {
            let rpc = self.stores.connection.read(cx).rpc();
            let call = rpc.call::<methods::QueueAdd>(&add);
            cx.spawn(async move |_, _| {
                (call.await.map(|queue| queue.kept))
                    .inspect_err(|e| log::warn!("queue.add (chat not shown): {e}"))
            })
        };
        cx.spawn_in(window, async move |this, cx| {
            let queued = queued.await;
            if queued.is_err() {
                Self::accounts_settled(&this, cx).await;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                this.queue_answered(number, queued, window, cx)
            });
        })
        .detach();
    }

    /// Whether the queue took message `number`. What it refused is said at once,
    /// but for a file.
    fn queue_answered(
        &mut self,
        number: u64,
        queued: Result<bool, RpcError>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(at) = self.queueing.iter().position(|m| m.number == number) else {
            return;
        };
        let chat_id = self.queueing[at].chat_id.clone();
        let ours = self.queueing[at].account == self.account;
        match queued {
            Err(e) if ours => {
                let of_file = e.args.contains_key("fileId");
                if !of_file {
                    self.say_queue_refused(&chat_id, &e, cx);
                }
                self.queueing[at].step = Step::Refused(of_file.then_some(e));
            }
            Err(_) => {
                let message = self.queueing.remove(at);
                return self.not_sent(vec![message.used], cx);
            }
            Ok(kept) => {
                let message = self.queueing.remove(at);
                self.composer
                    .update(cx, |c, cx| c.message_taken(&message.used, cx));
                if ours && self.queue_noted.insert(kept) {
                    let note = match kept {
                        true => cx.l10n().queued_drafts_kept_note(),
                        false => cx.l10n().queued_drafts_session_note(),
                    };
                    self.toast(NoticeLevel::Info, note, cx);
                }
            }
        }
        if ours {
            self.queue_next(&chat_id, window, cx);
        }
    }

    /// Says what failed in the open chat: not what a change of the account ends
    /// with it.
    pub(super) fn tell_failure(&mut self, text: String, https: bool, cx: &mut Context<Self>) {
        if !self.stores.accounts.read(cx).changing() {
            let of_hermes =
                (self.chat.as_ref()).is_some_and(|c| is_hermes_chat(c.store.read(cx).chat_id()));
            if of_hermes && self.stores.hermes_admin.read(cx).switching() {
                return self.tell_once_switched(text, cx);
            }
            return self.tell_refusal(text, https, cx);
        }
        let account = self.account.clone();
        cx.spawn(async move |this, cx| {
            Self::accounts_settled(&this, cx).await;
            let _ = this.update(cx, |this, cx| {
                if this.account == account {
                    this.tell_refusal(text, https, cx);
                }
            });
        })
        .detach();
    }

    /// Says `text` of the open Hermes chat once the switch on its way has ended, if the
    /// chat is still open. It goes with its connection as a rule. One that stays can be
    /// asked for more, and may have switched to its connection itself to do it.
    fn tell_once_switched(&mut self, text: String, cx: &mut Context<Self>) {
        let Some(asked) = self.chat.as_ref().map(|c| c.store.entity_id()) else {
            return;
        };
        let pane = cx.entity().downgrade();
        let say = move |cx: &mut App| {
            let _ = pane.update(cx, |this, cx| {
                if this.chat.as_ref().map(|c| c.store.entity_id()) == Some(asked) {
                    this.toast(NoticeLevel::Warning, text, cx);
                }
            });
        };
        (self.stores.hermes_admin).update(cx, |a, _| a.once_switched(Box::new(say)));
    }

    /// Says why something was refused. With Use https where that was for the
    /// server's `http` address (`https`), as long as it is in use: what was refused
    /// is sent again by hand. Pressed once another account is, it moves nothing.
    pub(super) fn tell_refusal(&self, text: String, https: bool, cx: &mut App) {
        let refused = https_helps(cx).filter(|id| https && self.account.as_ref() == Some(id));
        if refused.is_none() {
            return self.toast(NoticeLevel::Warning, text, cx);
        }
        // The button is there: nothing sends the person to Settings.
        let text = cx.l10n().queued_needs_https();
        let label = cx.l10n().server_https_offer_accept();
        // Pressed, its window is the active one, and busy until the press is over.
        let run = Retry::new(move |cx| {
            let refused = refused.clone();
            cx.defer(move |cx| {
                let Some(window) = cx.active_window().filter(|_| https_helps(cx) == refused) else {
                    return;
                };
                let _ = window.update(cx, |_, window, cx| use_https_address(window, cx, |_| {}));
            })
        });
        self.stores.toasts.update(cx, |t, cx| {
            t.show_with_action(NoticeLevel::Warning, text, label, run, "use-https", cx)
        });
    }

    /// The daemon refuses what the last account sent as it changes the account,
    /// before the window hears of the new one: whose a refused message was is
    /// known once that change is over.
    pub(super) async fn accounts_settled(this: &WeakEntity<Self>, cx: &mut AsyncApp) {
        let settled = this.update(cx, |this, cx| {
            this.stores.accounts.update(cx, |a, _| a.settled())
        });
        if let Ok(Some(settled)) = settled {
            let _ = settled.await;
        }
    }

    fn say_queue_refused(&self, chat_id: &str, e: &RpcError, cx: &mut Context<Self>) {
        if self.shows(chat_id, cx)
            && let Some(chat) = &self.chat
        {
            chat.store.update(cx, |s, cx| s.queue_refused(e, cx));
        }
    }

    fn refused_go_back(&mut self, chat_id: String, window: &mut Window, cx: &mut Context<Self>) {
        let mut refused: Vec<_> = (self.queueing)
            .extract_if(.., |m| m.chat_id == chat_id)
            .collect();
        let mut files = vec![];
        for message in &mut refused {
            let Step::Refused(Some(e)) = &message.step else {
                continue;
            };
            match message.used.refused_with(e) {
                Some(file) => files.push(file),
                None => self.say_queue_refused(&chat_id, e, cx),
            }
        }
        let home = Home {
            temporary: refused.iter().any(|m| m.temporary),
            chat_id: Some(chat_id),
            folder: None,
        };
        let mut refused = refused.into_iter().map(|m| (m.text, m.used));
        if let Some(first) = refused.next() {
            let (text, used) = self.one_unsent(first, refused, cx);
            self.goes_home(home, &text, used, window, cx);
        }
        for file in files {
            (self.composer_store).update(cx, |c, cx| c.file_refused(file, cx));
        }
    }

    fn shows(&self, chat_id: &str, cx: &App) -> bool {
        let router = self.stores.router.read(cx);
        (self.chat.as_ref())
            .is_some_and(|chat| router.resolve(chat.store.read(cx).chat_id()) == chat_id)
    }

    /// The home of what is in the message box now.
    pub(super) fn home_here(&self, cx: &App) -> Home {
        match &self.chat {
            Some(chat) => {
                let store = chat.store.read(cx);
                Home {
                    chat_id: Some(store.chat_id().to_string()),
                    folder: None,
                    temporary: store.is_temporary(),
                }
            }
            None => Home {
                chat_id: None,
                folder: (self.stores.navigation.read(cx).new_chat_folder()).map(str::to_string),
                temporary: self.composer_store.read(cx).is_temporary(),
            },
        }
    }

    /// `text`, with what it `used`, leaves the message box with a call.
    pub(super) fn went_out(&self, text: String, used: OneShot, cx: &App) -> WentOut {
        WentOut {
            home: self.home_here(cx),
            text,
            used,
        }
    }

    /// Their call failed with `e`: [`Self::goes_home`].
    pub(super) fn refused_come_home(
        &mut self,
        mut words: WentOut,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        words.used = words.used.refused_by(e);
        self.come_home(words, window, cx)
    }

    /// Nothing came of their call: [`Self::goes_home`].
    pub(super) fn come_home(
        &mut self,
        words: WentOut,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        self.goes_home(words.home, &words.text, words.used, window, cx)
    }

    /// `text`, with what it `used`, was not sent. It goes back into the message
    /// box where its home is shown, before what was typed since, and else into
    /// the home's draft. What has no home left is said to be lost: false then.
    pub(super) fn goes_home(
        &mut self,
        home: Home,
        text: &str,
        mut used: OneShot,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let chat = DraftKey {
            chat_id: home.chat_id,
            folder_id: home.folder,
        };
        if (self.composer_store.read(cx)).is_of_gone_hermes(Some(&chat), &used) {
            self.leave_to_the_daemon(&used, cx);
            return false;
        }
        let Some(key) = self.composer_store.read(cx).home_of(&chat, &used.along) else {
            self.not_sent(vec![used], cx);
            return false;
        };
        // One saved meanwhile is a stored chat: it has no `local:` id any more.
        let still = (key.chat_id.as_ref()).is_none_or(|id| id.starts_with("local:"));
        let temporary = home.temporary && still;
        let shown = (key.chat_id.as_ref()).is_some_and(|chat_id| self.shows(chat_id, cx));
        let store = self.composer_store.read(cx);
        // Words of a temporary chat are stored nowhere: they go to no box that is.
        let unstored = !temporary || key == chat || store.is_temporary();
        let in_box = unstored && store.finds_back(&key, shown, temporary, &mut used);
        if !in_box && (temporary || !store.takes_back(&used)) {
            self.not_sent(vec![used], cx);
            return false;
        }
        // Others let go of it only once it is stored there.
        let way = (!temporary).then(|| store.way_home(&key, text, &mut used.along));
        if in_box {
            (self.composer).update(cx, |c, cx| c.give_home(text, used, way, window, cx));
            return true;
        }
        // First: it knows by the draft's send which words are there.
        self.composer_store.update(cx, |c, cx| {
            if let Some(way) = way {
                c.let_go_once_stored(way, cx);
            }
            c.keep_unsent(key, text, used.clone(), cx)
        });
        self.composer.update(cx, |c, cx| c.message_kept(&used, cx));
        true
    }

    /// What `used` went with was cut as Hermes's connection changed. Its words are the
    /// daemon's, and nothing is said of them under the next connection.
    fn leave_to_the_daemon(&mut self, used: &OneShot, cx: &mut Context<Self>) {
        self.composer.update(cx, |c, cx| c.message_kept(used, cx));
        self.composer_store.update(cx, |c, cx| c.let_go(used, cx));
    }

    /// `text` was refused with `e`: [`Self::goes_home`], with a file it was refused
    /// for marked. True where that says why, or nothing is to be said.
    pub(super) fn refused_goes_home(
        &mut self,
        home: Home,
        text: &str,
        used: OneShot,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let mut used = used.unresolved(e).refused_by(e);
        let chat = DraftKey {
            chat_id: home.chat_id.clone(),
            folder_id: home.folder.clone(),
        };
        if (self.composer_store.read(cx)).is_of_gone_hermes(Some(&chat), &used) {
            self.leave_to_the_daemon(&used, cx);
            return true;
        }
        let refused = used.refused_with(e);
        self.goes_home(home, text, used, window, cx);
        let Some(file) = refused else {
            return false;
        };
        (self.composer_store).update(cx, |c, cx| c.file_refused(file, cx));
        true
    }

    /// `text`, sent to `chat_id` from Quick Ask with what it `used` there, was refused
    /// with `e` after that had gone on to a new chat: [`Self::refused_goes_home`]. False,
    /// with nothing taken, where that chat has no message box any more.
    pub fn take_unsent(
        &mut self,
        chat_id: &str,
        text: &str,
        used: OneShot,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let chat = DraftKey {
            chat_id: Some(self.stores.router.read(cx).resolve(chat_id)),
            folder_id: None,
        };
        let home = self
            .composer_store
            .read(cx)
            .home_of(&chat, &Along::default());
        if home.is_none() || self.stores.accounts.read(cx).is_another(&self.account) {
            return false;
        }
        let used = self.composer_store.update(cx, |c, _| c.take_over(used));
        let home = Home {
            chat_id: chat.chat_id,
            folder: None,
            temporary: false,
        };
        self.refused_goes_home(home, text, used, e, window, cx);
        true
    }

    /// Unsent messages with no place to go back to, by what they `used`.
    pub(super) fn not_sent(&mut self, used: Vec<OneShot>, cx: &mut Context<Self>) {
        if used.is_empty() {
            return;
        }
        for used in &used {
            self.composer.update(cx, |c, cx| c.message_kept(used, cx));
            self.composer_store.update(cx, |c, cx| c.let_go(used, cx));
        }
        self.tell_not_sent(cx);
    }

    pub(super) fn tell_not_sent(&mut self, cx: &mut Context<Self>) {
        let text = cx.l10n().desktop_channel_send_failed();
        // One notice, whatever comes to it of one switch.
        self.stores.toasts.update(cx, |t, cx| {
            t.outlasting(|t| t.show_about(NoticeLevel::Warning, "not-sent", text, cx))
        });
    }

    /// Another account is in charge: what still waited in the last one goes
    /// nowhere. One whose `queue.add` is out is told of with its answer.
    pub(super) fn unsent_of_last_account(&mut self, cx: &mut Context<Self>) {
        self.first = None;
        self.first_over.clear();
        let behind = std::mem::take(&mut self.behind_first).into_iter();
        let mut unsent: Vec<OneShot> = (behind.flat_map(|next| next.take()))
            .map(|message| message.used)
            .collect();
        let waited = (self.queueing).extract_if(.., |m| !matches!(m.step, Step::Out));
        unsent.extend(waited.map(|m| m.used));
        self.not_sent(unsent, cx);
    }

    /// Unsent messages, `first` and those `later`, as one in their order.
    pub(super) fn one_unsent(
        &mut self,
        (mut text, mut used): (String, OneShot),
        later: impl IntoIterator<Item = (String, OneShot)>,
        cx: &mut Context<Self>,
    ) -> (String, OneShot) {
        for (next, mut kept) in later {
            let along = std::mem::take(&mut used.along);
            let draft = along.draft.or(kept.along.draft.take());
            let sending = [along.sending, std::mem::take(&mut kept.along.sending)].concat();
            // Each message's recordings stay by themselves.
            self.composer.update(cx, |c, cx| c.message_kept(&kept, cx));
            kept.along = Along::default();
            (text, used) = OneShot::merge(&text, used, &next, kept);
            used.along = Along {
                recordings: along.recordings,
                draft: draft.map(|(key, _)| (key, DraftWords::new(&*text, &used.mentions))),
                sending,
            };
        }
        (text, used)
    }
}

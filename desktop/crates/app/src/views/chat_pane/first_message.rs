//! A new chat's first message on its way. Only the answer to its send names
//! the chat, which can take long: where a server's proxy lets no live
//! updates through, the core waits for them first. Until then the pane shows
//! the question in a transcript of its own, and what is sent after it waits
//! here for the chat to queue it in.

use std::cell::RefCell;
use std::rc::Rc;

use conduit_protocol::{ComposerMentionDto, QueuedDraftDto, StopTurn, methods};
use futures::channel::oneshot;
use gpui_kit::prelude::*;
use gpui_kit::{App, AsyncApp, Context, Entity, WeakEntity, Window};

use super::ChatPane;
use super::unsent::NextMessage;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{ChatStore, PendingMessage};
use crate::stores::composer::{CompositionTicket, OneShot};
use crate::stores::navigation::Selection;
use crate::views::chat::rows::{RowHost, RowSink};
use crate::views::chat::transcript::Transcript;

/// The messages sent after it, in order.
pub(super) type Next = Rc<RefCell<Vec<NextMessage>>>;

/// The first message on its way, and what stands for its chat meanwhile.
#[derive(Clone)]
pub(super) struct FirstMessage {
    /// The composition it was sent from: it shows, and holds another send
    /// back, only while that is the one shown.
    pub ticket: CompositionTicket,
    pub store: Entity<ChatStore>,
    pub transcript: Entity<Transcript>,
    pub next: Next,
}

impl ChatPane {
    /// The first message on its way, while its new chat is the one shown.
    pub(super) fn first_shown(&self, cx: &App) -> Option<&FirstMessage> {
        self.first
            .as_ref()
            .filter(|first| self.chat.is_none() && self.composer_store.read(cx).holds(first.ticket))
    }

    /// The chat shown, or what stands for it.
    pub(super) fn shown_store(&self, cx: &App) -> Option<Entity<ChatStore>> {
        let chat = self.chat.as_ref().map(|chat| chat.store.clone());
        chat.or_else(|| Some(self.first_shown(cx)?.store.clone()))
    }

    pub(super) fn shown_transcript(&self, cx: &App) -> Option<Entity<Transcript>> {
        let chat = self.chat.as_ref().map(|chat| chat.transcript.clone());
        chat.or_else(|| Some(self.first_shown(cx)?.transcript.clone()))
    }

    /// `pending` goes out as a new chat's first message, and shows at once.
    pub(super) fn first_begins(
        &mut self,
        pending: PendingMessage,
        model: Option<String>,
        compare: Vec<String>,
        temporary: bool,
        cx: &mut Context<Self>,
    ) -> FirstMessage {
        let rpc = self.stores.connection.read(cx).rpc();
        let store = cx.new(|cx| {
            let mut store = ChatStore::unnamed(rpc, pending, cx);
            store.model_hint = model;
            store.compare_hint = compare;
            store.temporary = temporary;
            store
        });
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::Pane(cx.entity().downgrade()),
            server_id: self.server_id(cx),
            composer: Some(self.composer_store.downgrade()),
        };
        let first = FirstMessage {
            ticket: self.composer_store.read(cx).ticket(),
            transcript: cx.new(|cx| {
                let mut transcript = Transcript::new(store.clone(), host, cx);
                transcript.pin_sent(true, cx);
                transcript
            }),
            store,
            next: Next::default(),
        };
        self.behind_first.push(first.next.clone());
        self.first = Some(first.clone());
        self.sync_first(cx);
        first
    }

    /// `first` was answered. One sent since stays.
    pub(super) fn first_ends(&mut self, first: &FirstMessage, cx: &mut Context<Self>) {
        self.behind_first
            .retain(|next| !Rc::ptr_eq(next, &first.next));
        if self
            .first
            .as_ref()
            .is_some_and(|now| now.ticket == first.ticket)
        {
            self.first = None;
        }
        self.first_over.clear();
        self.sync_first(cx);
    }

    /// New Chat while a first message is on its way: that one keeps what waits
    /// behind it, and its chat is made without being opened. The composition
    /// shown from now is another, with what is typed in the message box.
    pub(super) fn leave_first(&mut self, cx: &mut Context<Self>) {
        if self.first_shown(cx).is_none() {
            return;
        }
        self.handoff = None;
        self.queue_edit = None;
        self.composer_store
            .update(cx, |c, cx| c.begin_beside_first(cx));
        self.keep_box_for_new_chat(cx);
        self.sync_first(cx);
        self.follow_temporary_rule(cx);
        cx.notify();
    }

    /// What is typed goes along to the new chat now selected in the same folder,
    /// also where only one of the two is temporary: the box changes its kind in
    /// place, as by the Temporary switch, and isn't another draft's.
    fn keep_box_for_new_chat(&mut self, cx: &mut Context<Self>) {
        let navigation = self.stores.navigation.read(cx);
        let Selection::New { temporary } = *navigation.selection() else {
            return;
        };
        let store = self.composer_store.read(cx);
        if navigation.new_chat_folder() != store.new_chat_folder() || !self.box_begun(cx) {
            return;
        }
        let asked = self.asks_temporary(temporary, self.temporary_chosen, cx);
        self.temporary_by_setting = asked && !temporary;
        self.composer_store
            .update(cx, |c, _| c.ask_temporary(asked));
        self.show_temporary(asked || self.temporary_fixed(cx), cx);
    }

    /// `first` was refused. A new chat begun since whose own first message is on
    /// its way holds New Chat's box, and takes what is in it along: ends once
    /// that is over, or another chat is shown.
    pub(super) async fn next_first_over(
        this: &WeakEntity<Self>,
        first: &FirstMessage,
        cx: &mut AsyncApp,
    ) {
        loop {
            let over = this.update(cx, |this, cx| {
                (this.first_shown(cx)).filter(|shown| shown.ticket != first.ticket)?;
                let (sender, over) = oneshot::channel();
                this.first_over.push(sender);
                Some(over)
            });
            let Ok(Some(over)) = over else {
                return;
            };
            let _ = over.await;
        }
    }

    /// The composer behind a first message on its way is one behind an
    /// answer: Stop, and Queue where the chat will take it.
    pub(super) fn sync_first(&mut self, cx: &mut Context<Self>) {
        if self.chat.is_some() {
            return;
        }
        let on = self.first_shown(cx).is_some();
        // Hermes takes a message into its own running turn, which there is
        // none of yet.
        let queue = on && !self.composer_store.read(cx).options.steer;
        self.composer.update(cx, |c, cx| {
            if (c.streaming, c.queue_offer) != (on, queue) {
                (c.streaming, c.queue_offer) = (on, queue);
                cx.notify();
            }
        });
    }

    /// Words sent while they can go nowhere: back in the message box, with
    /// what was their draft's.
    pub(super) fn keep_words(
        &mut self,
        text: &str,
        mentions: &[ComposerMentionDto],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let unsent = self.composer_store.read(cx).text_only();
        self.composer.update(cx, |c, cx| {
            let held = c.take_along();
            c.message_kept(&unsent.with_along(held), cx);
            c.restore_with(text, mentions, window, cx)
        });
    }

    /// `message` waits for the first one's chat, and shows as queued.
    pub(super) fn first_queues(&mut self, mut message: NextMessage, cx: &mut Context<Self>) {
        let Some(first) = self.first_shown(cx).cloned() else {
            return;
        };
        // Written in New Chat: the draft of the chat it goes to is another.
        message.options.from_draft = false;
        first.next.borrow_mut().push(message);
        self.show_next(&first, cx);
    }

    fn show_next(&mut self, first: &FirstMessage, cx: &mut Context<Self>) {
        let drafts = first
            .next
            .borrow()
            .iter()
            .enumerate()
            .map(|(i, message)| QueuedDraftDto {
                id: i.to_string(),
                text: message.text.clone(),
                shown_text: None,
                files: message.files.clone(),
                context: message.options.context.clone(),
                frozen: false,
                attachments: vec![],
                readiness: conduit_protocol::QueueDraftReadiness::Ready,
            })
            .collect();
        first.store.update(cx, |s, _| s.queue.drafts = drafts);
        cx.notify();
    }

    /// Takes a waiting message out, by its place: to change it, its words go
    /// back to the message box.
    pub(super) fn first_unqueues(
        &mut self,
        draft_id: &str,
        window: Option<&mut Window>,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(first) = self.first_shown(cx).cloned() else {
            return false;
        };
        let place = draft_id.parse::<usize>().ok();
        let Some(place) = place.filter(|i| *i < first.next.borrow().len()) else {
            return false;
        };
        let message = first.next.borrow_mut().remove(place);
        let (removed, files) = (window.is_none(), message.used.clone());
        self.composer.update(cx, |c, cx| match window {
            Some(window) => c.give_back(&message.text, message.used, window, cx),
            None => c.message_taken(&message.used, cx),
        });
        if removed {
            self.composer_store.update(cx, |c, cx| c.let_go(&files, cx));
        }
        self.show_next(&first, cx);
        true
    }

    /// No chat came of `first`, `text` with what it `used`: what waited for
    /// it is not sent either, and goes back as one with it.
    pub(super) fn first_gives_back(
        &mut self,
        first: &FirstMessage,
        text: String,
        used: OneShot,
        cx: &mut Context<Self>,
    ) -> (String, OneShot) {
        let next = first.next.take().into_iter().map(|m| (m.text, m.used));
        self.one_unsent((text, used), next, cx)
    }

    /// `first`'s chat is `chat_id`: a Stop pressed meanwhile goes out, and what
    /// waited for it is queued there. The Stop names no answer (`turns.stop`
    /// takes one of a comparison only), so it goes before the queue could
    /// begin another.
    pub(super) fn first_hands_over(
        &mut self,
        first: &FirstMessage,
        chat_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // It can have its server's id by now.
        let chat_id = self.stores.router.read(cx).resolve(&chat_id);
        let store = first.store.read(cx);
        let (stop, temporary) = (store.stop_asked(), store.temporary);
        if stop {
            let rpc = self.stores.connection.read(cx).rpc();
            let call = rpc.call::<methods::TurnsStop>(&StopTurn {
                chat_id: chat_id.clone(),
                message_id: None,
            });
            let asked = self.asked_under(cx);
            cx.spawn(async move |this, cx| {
                if let Err(e) = call.await {
                    log::warn!("turns.stop (new chat): {e}");
                    let _ = this.update(cx, |this: &mut Self, cx| {
                        let text = cx.l10n().chat_stop_response_failed();
                        this.toast_of(&asked, conduit_protocol::NoticeLevel::Warning, text, cx);
                    });
                }
            })
            .detach();
        }
        self.queue_all(chat_id, temporary, first.next.take(), window, cx);
    }
}

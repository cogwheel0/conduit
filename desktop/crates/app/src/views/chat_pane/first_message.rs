//! A new chat's first message on its way. Only the answer to its send names
//! the chat, which can take long: where a server's proxy lets no live
//! updates through, the core waits for them first. Until then the pane shows
//! the question in a transcript of its own, and what is sent after it waits
//! here for the chat to queue it in.

use std::cell::RefCell;
use std::rc::Rc;

use conduit_protocol::{ChatFileDto, ComposerMentionDto, QueuedDraftDto, StopTurn, methods};
use gpui_kit::prelude::*;
use gpui_kit::{App, Context, Entity, Window};

use super::ChatPane;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{ChatStore, PendingMessage, TurnOptions};
use crate::stores::composer::{Along, CompositionTicket, OneShot};
use crate::views::chat::rows::{RowHost, RowSink};
use crate::views::chat::transcript::Transcript;

/// The messages sent after it, in order.
type Next = Rc<RefCell<Vec<NextMessage>>>;

/// One of them, as the composer gave it.
pub(super) struct NextMessage {
    pub text: String,
    pub files: Vec<ChatFileDto>,
    pub options: TurnOptions,
    /// Given back with the text when the queue does not take it.
    pub used: OneShot,
}

/// The first message on its way, and what stands for its chat meanwhile.
#[derive(Clone)]
pub(super) struct FirstMessage {
    /// The composition it was sent from: it shows, and holds another send
    /// back, only while that is the one shown.
    pub ticket: CompositionTicket,
    pub store: Entity<ChatStore>,
    pub transcript: Entity<Transcript>,
    next: Next,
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
            transcript: cx.new(|cx| Transcript::new(store.clone(), host, cx)),
            store,
            next: Next::default(),
        };
        self.first = Some(first.clone());
        self.sync_first(cx);
        first
    }

    /// `first` was answered. One sent since stays.
    pub(super) fn first_ends(&mut self, first: &FirstMessage, cx: &mut Context<Self>) {
        if self
            .first
            .as_ref()
            .is_some_and(|now| now.ticket == first.ticket)
        {
            self.first = None;
        }
        self.sync_first(cx);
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
    pub(super) fn first_queues(&mut self, message: NextMessage, cx: &mut Context<Self>) {
        let Some(first) = self.first_shown(cx).cloned() else {
            return;
        };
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
        self.composer.update(cx, |c, cx| match window {
            Some(window) => c.give_back(&message.text, message.used, window, cx),
            None => c.message_taken(&message.used, cx),
        });
        self.show_next(&first, cx);
        true
    }

    /// No chat came of `first`, `text` with what it `used`: what waited for
    /// it is not sent either, and goes back as one with it.
    pub(super) fn first_gives_back(
        &mut self,
        first: &FirstMessage,
        mut text: String,
        mut used: OneShot,
        cx: &mut Context<Self>,
    ) -> (String, OneShot) {
        for mut message in first.next.take() {
            let (along, kept) = (std::mem::take(&mut used.along), &mut message.used.along);
            let draft = along.draft.or(kept.draft.take());
            // Each message's recordings stay by themselves.
            self.composer
                .update(cx, |c, cx| c.message_kept(&message.used, cx));
            message.used.along = Default::default();
            (text, used) = OneShot::merge(&text, used, &message.text, message.used);
            used.along = Along {
                recordings: along.recordings,
                draft: draft.map(|(key, _)| (key, text.clone())),
            };
        }
        (text, used)
    }

    /// `first`'s chat is `chat_id`: what waited for it is queued there, and
    /// a Stop pressed meanwhile goes out.
    pub(super) fn first_hands_over(
        &mut self,
        first: &FirstMessage,
        chat_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let next = first.next.take();
        let store = first.store.read(cx);
        let (stop, temporary) = (store.stop_asked(), store.temporary);
        if next.is_empty() && !stop {
            return;
        }
        let rpc = self.stores.connection.read(cx).rpc();
        cx.spawn_in(window, async move |this, cx| {
            for mut message in next {
                let Ok(queued) = this.update(cx, |this, cx| {
                    let id = this.stores.router.read(cx).resolve(&chat_id);
                    let add = message
                        .options
                        .into_queued(message.text.clone(), id.clone());
                    let shown = this.chat.as_ref().map(|chat| chat.store.clone());
                    match shown.filter(|store| store.read(cx).chat_id() == id) {
                        Some(store) => {
                            let composer = this.composer_store.read(cx);
                            message.used = composer.retaken(std::mem::take(&mut message.used));
                            store.update(cx, |s, cx| s.queue_add(add, cx))
                        }
                        None => {
                            let call = rpc.call::<methods::QueueAdd>(&add);
                            cx.spawn(async move |_, _| {
                                call.await
                                    .inspect_err(|e| log::warn!("queue.add (new chat): {e}"))
                                    .is_ok()
                            })
                        }
                    }
                }) else {
                    return;
                };
                let queued = queued.await;
                let _ = this.update_in(cx, |this, window, cx| {
                    // A temporary chat stores nothing.
                    if !queued && !temporary {
                        let id = this.stores.router.read(cx).resolve(&chat_id);
                        this.composer_store.update(cx, |c, cx| {
                            c.keep_in_chat(id, &message.text, &message.used, cx)
                        });
                    }
                    this.queue_answered(queued, &message.text, message.used, window, cx)
                });
            }
            if stop {
                let _ = this.update(cx, |this, cx| {
                    let stop = StopTurn {
                        chat_id: this.stores.router.read(cx).resolve(&chat_id),
                        message_id: None,
                    };
                    let call = rpc.call::<methods::TurnsStop>(&stop);
                    cx.spawn(async move |this, cx| {
                        if let Err(e) = call.await {
                            log::warn!("turns.stop (new chat): {e}");
                            let _ = this.update(cx, |this: &mut Self, cx| {
                                let text = cx.l10n().desktop_action_failed();
                                this.toast(conduit_protocol::NoticeLevel::Warning, text, cx);
                            });
                        }
                    })
                    .detach();
                });
            }
        })
        .detach();
    }
}

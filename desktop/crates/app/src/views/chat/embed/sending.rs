//! The message that a tool's page asks to send (`input:prompt:submit`), as a
//! chart's does: the person is asked each time ([`page_message`]), and nothing
//! in the message box goes with it.

use conduit_protocol::EmbedKind;
use gpui_kit::{App, Context, Entity, WeakEntity, Window};

use super::EmbedView;
use crate::views::chat::page_message;
use crate::views::chat::rows::{AssistantRow, RowHost};

/// Where a page's message goes.
pub(super) struct Sender {
    host: RowHost,
    /// The answer takes a follow-up.
    may: bool,
}

impl Sender {
    /// A message may go now: a row out of sight isn't told of a reply that
    /// started since.
    fn can_send(&self, cx: &App) -> bool {
        let chat = self.host.store.upgrade();
        self.may
            && chat.is_some_and(|chat| !chat.read(cx).is_streaming())
            && self.host.pane.takes_words(cx)
    }
}

impl AssistantRow {
    /// Has `view`'s page ask to send where this answer takes a follow-up.
    pub(in crate::views::chat) fn lets_send(
        &self,
        view: &Entity<EmbedView>,
        cx: &mut Context<Self>,
    ) {
        let sender = Sender {
            host: self.host.clone(),
            may: self.takes_message(),
        };
        view.update(cx, |v, _| v.sender = Some(sender));
    }
}

impl EmbedView {
    /// Whether its page may ask at all: one a tool returned, never a page by
    /// its address.
    pub(super) fn asks_to_send(&self) -> bool {
        self.embed.kind == EmbedKind::Html && self.sender.is_some()
    }

    fn can_send(&self, cx: &App) -> bool {
        self.sender.as_ref().is_some_and(|s| s.can_send(cx))
    }

    fn chat(&self, cx: &App) -> Option<String> {
        self.sender.as_ref()?.host.chat_on_screen(cx)
    }

    /// The page asks to send `text` as the person's next message.
    pub(super) fn asked(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if !self.asks_to_send() {
            return;
        }
        let chat = self.chat(cx);
        let source = self.embed.source.as_deref().unwrap_or_default();
        let holds = [self.embed.args_text.as_str(), source];
        let page = page_message::name_of(chat.as_deref(), &self.id, &holds);
        let can_send = self.can_send(cx);
        let question = page_message::app(|m| m.ask(&page, Some(text), chat.as_deref(), can_send));
        let Some(question) = question else {
            return;
        };
        let run = self.run;
        let agreed = question.put(window, cx);
        cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
            let agreed = agreed.await;
            let sending = this.update_in(cx, |v, window, cx| {
                // Another page by now, or none, is not the one that asked.
                let chat = v.chat(cx).filter(|_| run == v.run);
                let can_send = v.can_send(cx);
                let words =
                    page_message::app(|m| m.answered(question, agreed, chat.as_deref(), can_send));
                let pane = v.sender.as_ref()?.host.pane.clone();
                pane.send_alone(words?, window, cx)
            });
            // It goes out only while this waits for it.
            if let Ok(Some(sending)) = sending {
                sending.await;
            }
        })
        .detach();
    }
}

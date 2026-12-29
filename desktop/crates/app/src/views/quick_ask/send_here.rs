//! Sends into the panel's chat, as `chat_pane::send_here` does.

use super::*;
use crate::stores::chat::TurnOptions;
use crate::stores::composer::OneShot;
use crate::views::chat_pane::earlier::ask_to_run_again;

impl QuickAskView {
    pub fn stores(&self) -> &crate::stores::Stores {
        &self.stores
    }

    /// Sends `text`, a suggestion of the transcript's, as the next message, with
    /// the chat's model and tools. The composer keeps what it holds.
    pub fn send_suggestion(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        // The words wait in the field, unless that is in use: then the
        // suggestion is still there to click.
        let sending = self.send_alone(text.clone(), window, cx);
        if let Some(sending) = sending {
            sending.detach();
        } else {
            let free = self.composer_store.read(cx).holds_nothing();
            self.composer_store
                .update(cx, |c, cx| c.ask_list_again(true, cx));
            if free && self.composer.read(cx).text(cx).trim().is_empty() {
                self.composer
                    .update(cx, |c, cx| c.restore_with(&text, &[], window, cx));
            }
        }
    }

    /// Sends `text` as [`Self::send_suggestion`] does, or nothing while the
    /// chat's own list has not answered: the turn would name another chat's
    /// model. What it gives says whether the chat took it.
    pub fn send_alone(
        &mut self,
        text: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui_kit::Task<bool>> {
        let composer = self.composer_store.read(cx);
        if self.chat.is_none() || !composer.can_name_model() {
            return None;
        }
        let options = composer.words_alone();
        let model = composer.selected_model().map(|m| m.name.clone());
        self.notice = None;
        let pending = PendingMessage::new(text);
        Some(self.send_here(options, pending, model, None, window, cx))
    }

    /// [`ChatStoreEvent::AsksEarlier`], as the main window asks.
    pub(super) fn ask_again(
        &self,
        store: &Entity<ChatStore>,
        event: &ChatStoreEvent,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        if let ChatStoreEvent::AsksEarlier { earlier, again } = event {
            let asker = Asker::new(&self.stores, cx);
            let (earlier, again) = (earlier.clone(), again.clone());
            ask_to_run_again(asker, store, earlier, again, window.window_handle(), cx);
        }
    }

    /// Sends `pending` in the panel's chat. Refused, what it `used` goes back
    /// to the composer, as in the main window. Gives whether the chat took it.
    pub(super) fn send_here(
        &mut self,
        options: TurnOptions,
        pending: PendingMessage,
        model: Option<String>,
        used: Option<OneShot>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui_kit::Task<bool> {
        let Some(chat) = &self.chat else {
            return gpui_kit::Task::ready(false);
        };
        let text = pending.text.clone();
        let turn = options.into_turn(text.clone(), None, false);
        let task = chat.store.update(cx, |s, cx| {
            s.model_hint = model;
            s.send(turn.clone(), pending.clone(), cx)
        });
        let (asker, store) = (Asker::new(&self.stores, cx), chat.store.clone());
        chat.transcript.update(cx, |t, cx| t.scroll_to_end(cx));
        let composer = self.composer.downgrade();
        let models = self.composer_store.downgrade();
        cx.spawn_in(window, async move |this, cx| {
            let sent = send_asking(&asker, store, turn, pending, task, cx).await;
            if let (Err(e), Some(used)) = (&sent, &used) {
                // Not after New Chat or another account (give_back). One
                // notice: on the file's chip, else the send's own.
                let marked = composer
                    .update_in(cx, |c, window, cx| {
                        c.send_failed(&text, used.clone(), e, window, cx)
                    })
                    .unwrap_or(false);
                if !marked && e.args.contains_key("fileId") {
                    let _ = this.update(cx, |v, cx| {
                        let models = v.composer_store.read(cx).models.clone();
                        v.notice = Some(send_failure_text(&e.args, models.as_ref(), cx.l10n()));
                        cx.notify();
                    });
                }
            }
            // The daemon may have picked the model just now.
            let _ = models.update(cx, |m, cx| m.refresh_models(cx));
            sent.is_ok()
        })
    }
}

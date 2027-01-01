//! Sends into the panel's chat, as `chat_pane::send_here` does.

use super::*;
use crate::stores::chat::TurnOptions;
use crate::stores::composer::OneShot;
use crate::views::chat_pane::earlier::ask_to_run_again;
use conduit_daemon::RpcError;

/// Whether `e` says that the chat itself wasn't found: it names the chat, or is Hermes's
/// own answer for a session. A model or a file that is gone is NotFound too.
fn chat_not_found(e: &RpcError) -> bool {
    e.code == conduit_protocol::ErrorCode::NotFound
        && (e.args.contains_key("chatId") || e.args.contains_key("status"))
}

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

    /// Whether [`Self::send_alone`] sends now. Not while the chat's own list has
    /// not answered: the turn would name another chat's model.
    pub fn takes_words(&self, cx: &App) -> bool {
        self.chat.is_some() && self.composer_store.read(cx).can_name_model()
    }

    /// Sends `text` as [`Self::send_suggestion`] does, or nothing where it can't
    /// go now ([`Self::takes_words`]). What it gives says whether the chat took it.
    pub fn send_alone(
        &mut self,
        text: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui_kit::Task<bool>> {
        if !self.takes_words(cx) {
            return None;
        }
        let composer = self.composer_store.read(cx);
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

    /// `text` was refused with `e`: it is in the box again with what it `used`,
    /// after New Chat too, and the notice says why.
    pub(super) fn not_sent(
        &mut self,
        text: &str,
        used: OneShot,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let used = self.composer_store.read(cx).for_this_box(used);
        // A file the daemon refused says so on its own chip.
        let marked = (self.composer).update(cx, |c, cx| c.send_failed(text, used, e, window, cx));
        if !marked {
            let models = self.composer_store.read(cx).models.clone();
            let said = send_failure_text(&e.args, models.as_ref(), cx.l10n());
            let reason = e.args.get("reason").map(String::as_str);
            self.notice = Some(or_by_code(said, Some(&e.code), reason, cx.l10n()));
        }
        cx.notify();
    }

    /// `text` was refused with `e` after New Chat: it goes into the message box of
    /// `chat`, where it was sent, and the notice says so once it is there. Where it
    /// can't, it is [`Self::not_sent`]: that chat is stored nowhere or deleted, another
    /// account is in charge, or there is no main window, which has that box.
    fn goes_to_its_chat(
        &mut self,
        chat: &Entity<ChatStore>,
        text: &str,
        used: &OneShot,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let store = chat.read(cx);
        // Deleted elsewhere, the windows may not have heard of it yet.
        let gone = store.missing || chat_not_found(e);
        let stored = !store.is_temporary() && !gone;
        let id = store.chat_id().to_string();
        let main = cx
            .try_global::<crate::AppState>()
            .and_then(|app| app.main_window.zip(app.main_view.clone()))
            .filter(|_| {
                let used = used.clone().refused_by(e);
                stored && self.composer_store.read(cx).takes_back(&used)
            });
        let Some((main_window, main)) = main else {
            return self.not_sent(text, used.clone(), e, window, cx);
        };
        let (text, used, e) = (text.to_string(), used.clone(), e.clone());
        let (panel, this) = (window.window_handle(), cx.entity());
        cx.defer(move |cx| {
            let taken = main_window.update(cx, |_, window, cx| {
                let pane = main.read(cx).chat_pane.clone();
                pane.update(cx, |p, cx| {
                    p.take_unsent(&id, &text, used.clone(), &e, window, cx)
                })
            });
            let _ = panel.update(cx, |_, window, cx| {
                this.update(cx, |v, cx| {
                    if !taken.unwrap_or(false) {
                        return v.not_sent(&text, used, &e, window, cx);
                    }
                    v.composer.update(cx, |c, cx| c.message_kept(&used, cx));
                    v.notice = Some(cx.l10n().desktop_quick_ask_not_sent_in_chat());
                    cx.notify();
                })
            });
        });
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
        let (generation, its_chat) = (self.generation, chat.store.clone());
        cx.spawn_in(window, async move |this, cx| {
            let sent = send_asking(&asker, store, turn, pending, task, |_| {}, cx).await;
            let moved_on = this.read_with(cx, |v, _| v.generation != generation);
            if let (Err(e), Some(used), Ok(true)) = (&sent, &used, &moved_on) {
                let _ = this.update_in(cx, |v, window, cx| {
                    v.goes_to_its_chat(&its_chat, &text, used, e, window, cx)
                });
            } else if let (Err(e), Some(used)) = (&sent, &used) {
                // One notice: on the file's chip, else the send's own.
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

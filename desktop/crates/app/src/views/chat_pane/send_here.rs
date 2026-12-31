//! Sends into the open chat: the composer's own message, and a suggested
//! follow-up, whose words go alone.

use super::*;
use crate::stores::chat::TurnOptions;
use crate::stores::composer::OneShot;

impl ChatPane {
    /// Sends `text`, a suggestion of the transcript's, as the next message, with
    /// the chat's model and tools. The composer keeps what it holds, a file
    /// that failed too.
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
        let pending = PendingMessage::new(text);
        Some(self.send_here(options, pending, model, None, window, cx))
    }

    /// Sends `pending` in the open chat. Refused, what it `used` goes back to
    /// the composer with its words; none for a message the composer had no part
    /// in, whose chat says why. Refused as another account takes over, either
    /// is only said not to have been sent: that chat is gone. Gives whether the
    /// chat took it.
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
        let compare = options.compare_models.clone();
        let turn = options.into_turn(text.clone(), None, false);
        let task = chat.store.update(cx, |s, cx| {
            s.model_hint = model;
            s.compare_hint = compare;
            s.send(turn.clone(), pending.clone(), cx)
        });
        let asker = earlier::Asker::new(&self.stores, cx);
        let store = chat.store.clone();
        let (chat_id, temporary) = {
            let store = store.read(cx);
            (store.chat_id().to_string(), store.is_temporary())
        };
        let replied = (store.read(cx).takes_replies())
            .then(|| self.composer_store.read(cx).sent_from())
            .flatten();
        chat.transcript.update(cx, |t, cx| t.pin_sent(false, cx));
        let transcript = chat.transcript.downgrade();
        let composer = self.composer.downgrade();
        let models = self.composer_store.downgrade();
        let account = self.account.clone();
        cx.spawn_in(window, async move |this, cx| {
            let pin = move |cx: &mut App| {
                let _ = transcript.update(cx, |t, cx| t.pin_sent(false, cx));
            };
            let sent = earlier::send_asking(&asker, store, turn, pending, task, pin, cx).await;
            if sent.is_err() {
                Self::accounts_settled(&this, cx).await;
                let ours = this.update(cx, |p, _| p.account == account);
                if !ours.unwrap_or(false) {
                    let _ = this.update(cx, |p, cx| match used {
                        Some(used) => p.not_sent(vec![used], cx),
                        None => p.tell_not_sent(cx),
                    });
                    return false;
                }
            }
            if let (Err(e), Some(used)) = (&sent, &used) {
                // One notice: on the file's chip, else the send's own.
                let marked = this
                    .update_in(cx, |p, window, cx| {
                        let home = unsent::Home {
                            chat_id: Some(p.stores.router.read(cx).resolve(&chat_id)),
                            folder: None,
                            temporary,
                        };
                        p.refused_goes_home(home, &text, used.clone(), e, window, cx)
                    })
                    .unwrap_or(false);
                if !marked && e.args.contains_key("fileId") {
                    let _ = this.update(cx, |p, cx| {
                        let models = p.composer_store.read(cx).models_to_name();
                        let text =
                            send_refusal::send_failure_text(&e.args, models.as_ref(), cx.l10n());
                        p.toast(NoticeLevel::Warning, text, cx);
                    });
                }
            } else if let Some(used) = &used {
                let _ = composer.update(cx, |c, cx| c.message_taken(used, cx));
            }
            // `turns.send` with no model lets the daemon pick (and keep)
            // one: the label shows it without opening the picker.
            let _ = models.update(cx, |m, cx| {
                m.refresh_models(cx);
                if let Some(from) = replied {
                    m.ask_returned_words(from, cx);
                }
            });
            sent.is_ok()
        })
    }
}

//! The messages waiting in the open chat: editing, removing and sending one,
//! and the same for a Hermes chat's queue, which its gateway holds.

use conduit_components::announce::{Priority, announce};
use conduit_protocol::NoticeLevel;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{App, Context, Entity, Task, Window};

use super::ChatPane;
use super::earlier::Asker;
use super::send_refusal::queue_refusal_text;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::EarlierMessages;
use crate::stores::chat::queue_calls::QueueRemoved;
use crate::stores::hermes_admin::Opened;
use crate::views::chat::queue::{HermesQueueEditing, QueueEditing};

/// A name of its own for an edit of Hermes's queue.
fn new_edit_id() -> String {
    use std::hash::{BuildHasher as _, Hasher as _, RandomState};
    let half = || RandomState::new().build_hasher().finish();
    format!("{:016x}{:016x}", half(), half())
}

impl ChatPane {
    // ── The queue ───────────────────────────────────────────────────────

    pub fn edit_queued(
        &mut self,
        draft_id: &str,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.first_unqueues(draft_id, Some(&mut *window), cx) {
            return self.focus_composer(window, cx);
        }
        let text = text.to_string();
        let input = cx.new(|cx| {
            let mut s = InputState::new(window, cx);
            s.set_value(text, window, cx);
            s
        });
        input.update(cx, |s, cx| s.focus(window, cx));
        self._subscriptions.push(cx.subscribe_in(
            &input,
            window,
            |this, _, e: &InputEvent, window, cx| {
                if matches!(e, InputEvent::PressEnter { .. }) {
                    this.save_queue_edit(window, cx);
                }
            },
        ));
        self.queue_edit = Some(QueueEditing {
            draft_id: draft_id.to_string(),
            input,
        });
        cx.notify();
    }

    /// Saves the inline edit. The editor, with what was typed, stays until
    /// `queue.edit` takes it; a refusal (a message already going out) is
    /// said by the chat's failure notice and leaves the text to try again.
    pub fn save_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (Some(edit), Some(chat)) = (&self.queue_edit, &self.chat) else {
            return;
        };
        let text = edit.input.read(cx).value().trim().to_string();
        if text.is_empty() {
            self.queue_edit = None;
            self.focus_composer(window, cx);
            cx.notify();
            return;
        }
        let draft_id = edit.draft_id.clone();
        let input = edit.input.entity_id();
        let task = chat
            .store
            .update(cx, |s, cx| s.queue_edit(&draft_id, &text, cx));
        cx.spawn_in(window, async move |this, cx| {
            let saved = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                // The editor that asked, still holding what was saved: text
                // typed while the save was out stays to be saved again.
                let same = this.queue_edit.as_ref().is_some_and(|e| {
                    e.draft_id == draft_id
                        && e.input.entity_id() == input
                        && e.input.read(cx).value().trim() == text
                });
                if saved && same {
                    this.queue_edit = None;
                    this.focus_composer(window, cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    pub fn cancel_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.queue_edit = None;
        self.focus_composer(window, cx);
        cx.notify();
    }

    pub fn remove_queued(&mut self, draft_id: &str, cx: &mut Context<Self>) {
        // Waiting for the chat itself, it has no Undo.
        if self.first_unqueues(draft_id, None, cx) {
            let text = cx.l10n().queued_draft_removed();
            self.toast(NoticeLevel::Info, text, cx);
            return;
        }
        let Some(chat) = &self.chat else {
            return;
        };
        let task = chat.store.update(cx, |s, cx| s.queue_remove(draft_id, cx));
        self.say_removed(task, cx);
    }

    /// Says that a message is out of the queue, once it is.
    fn say_removed(&self, task: Task<Option<QueueRemoved>>, cx: &mut Context<Self>) {
        let asked = self.asked_under(cx);
        cx.spawn(async move |this, cx| {
            let Some(removed) = task.await else {
                return;
            };
            let _ = this.update(cx, |this, cx| {
                if this.is_anothers(&asked, cx) {
                    return;
                }
                let text = cx.l10n().queued_draft_removed();
                if removed.undo {
                    // The card says it, beside Undo.
                    announce(text, Priority::Medium, cx);
                } else {
                    this.toast(NoticeLevel::Info, text, cx);
                }
            });
        })
        .detach();
    }

    /// Puts back a message just removed.
    pub fn restore_queued(&mut self, draft_id: &str, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            (chat.store).update(cx, |s, cx| s.queue_restore(draft_id, cx));
        }
    }

    /// Takes one file out of a queued message.
    pub fn remove_queued_file(&mut self, draft_id: &str, key: &str, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            let task = (chat.store).update(cx, |s, cx| s.queue_remove_file(draft_id, key, cx));
            self.say_removed(task, cx);
        }
    }

    /// Stop & Send: the answer stops and this message goes now.
    pub fn send_queued_now(&mut self, draft_id: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(chat) = &self.chat else {
            return;
        };
        let store = chat.store.clone();
        let asker = Asker::new(&self.stores, cx);
        let task = store.update(cx, |s, cx| s.queue_send_now(draft_id, cx));
        let draft_id = draft_id.to_string();
        cx.spawn_in(window, async move |this, cx| {
            let outcome = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                let l10n = cx.l10n().clone();
                let message = match outcome.as_deref() {
                    Some("admitted") | None => return,
                    Some("stopFailed") => l10n.queued_draft_stop_failed(),
                    Some("blockedByUpload") => l10n.queued_draft_uploading(),
                    Some("admissionFailed") => {
                        let queue = &store.read(cx).queue;
                        let refusal = queue.refusal_args.as_ref();
                        // It waits for a yes: asked as Try Again asks.
                        if refusal.and_then(EarlierMessages::of).is_some() {
                            if asker.in_use(cx) {
                                Self::retry_queue_of(asker, store, Some(draft_id), window, cx);
                            }
                            return;
                        }
                        queue_refusal_text(queue, &l10n)
                    }
                    _ => l10n.queued_drafts_send_failed(),
                };
                this.toast(NoticeLevel::Warning, message, cx);
            });
        })
        .detach();
    }

    // ── A Hermes chat's queue (the gateway's) ───────────────────────────

    /// The Hermes chat shown, with its work: its queue comes with it.
    pub(super) fn hermes_shown(
        &self,
        cx: &App,
    ) -> Option<(String, Entity<crate::stores::hermes_work::HermesWorkStore>)> {
        let hermes = self.chat.as_ref()?.store.read(cx).hermes.clone();
        let chat_id = hermes.read(cx).chat_id().to_string();
        Some((chat_id, hermes))
    }

    /// Drops `chat_id`'s edit when it was begun on another Hermes connection
    /// than the one whose queue is shown: its turn is that connection's.
    fn drop_stale_hermes_edit(&mut self, chat_id: &str, cx: &App) {
        let Some((shown, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        let now = hermes.read(cx).queue_connection();
        if shown == chat_id
            && self
                .hermes_queue_edits
                .get(chat_id)
                .is_some_and(|e| now.is_some() && e.connection.is_some() && e.connection != now)
        {
            self.hermes_queue_edits.remove(chat_id);
        }
    }

    /// A queued turn's editor field holding `text`, focused; Return saves
    /// it.
    fn hermes_editor(
        &mut self,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<InputState> {
        let text = text.to_string();
        let input = cx.new(|cx| {
            let mut s = InputState::new(window, cx);
            s.set_value(text, window, cx);
            s
        });
        input.update(cx, |s, cx| s.focus(window, cx));
        self._subscriptions.push(cx.subscribe_in(
            &input,
            window,
            |this, _, e: &InputEvent, window, cx| {
                if matches!(e, InputEvent::PressEnter { .. }) {
                    this.save_hermes_queue_edit(window, cx);
                }
            },
        ));
        input
    }

    /// Edits queued turn `turn_id` in place. Only one edit at a time per
    /// chat: one already open stays.
    pub fn edit_hermes_queued(
        &mut self,
        turn_id: &str,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        self.drop_stale_hermes_edit(&chat_id, cx);
        if self.hermes_queue_edits.contains_key(&chat_id) {
            return;
        }
        let input = self.hermes_editor(text, window, cx);
        let connection = hermes.read(cx).queue_connection();
        self.hermes_queue_edits.insert(
            chat_id,
            HermesQueueEditing {
                turn_id: turn_id.to_string(),
                input,
                connection,
                opened: self.opened(cx),
                edit_id: None,
                edit_text: None,
                saving: None,
            },
        );
        cx.notify();
    }

    /// Sends the shown chat's edit to the gateway. The queue has it at once where the
    /// gateway is in reach, in the editor's place; else the editor stays, and cannot be
    /// saved again, until the gateway answers.
    pub fn save_hermes_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        self.drop_stale_hermes_edit(&chat_id, cx);
        let Some(edit) = self.hermes_queue_edits.get_mut(&chat_id) else {
            cx.notify();
            return;
        };
        if edit.saving.is_some() {
            return;
        }
        let text = edit.input.read(cx).value().trim().to_string();
        if text.is_empty() {
            self.hermes_queue_edits.remove(&chat_id);
            self.focus_composer(window, cx);
            cx.notify();
            return;
        }
        edit.saving = Some(text.clone());
        // An earlier try's id goes only with the words sent under it: the
        // gateway answers that id with the edit it made of those words.
        let edit_id = edit
            .edit_id
            .clone()
            .filter(|_| edit.edit_text.as_deref() == Some(text.as_str()))
            .unwrap_or_else(new_edit_id);
        // Kept from here on: where no answer comes at all, none names it.
        edit.edit_id = Some(edit_id.clone());
        edit.edit_text = Some(text.clone());
        let call = hermes.read(cx).edit_queued(
            &chat_id,
            &edit.turn_id,
            &text,
            Some(edit_id),
            edit.connection.clone(),
        );
        let input = edit.input.entity_id();
        self.focus_composer(window, cx);
        cx.notify();
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                this.hermes_edit_answered(&chat_id, input, &text, result, window, cx);
            });
        })
        .detach();
    }

    /// What the gateway did with an edit of `chat_id`'s queue. The words
    /// are never dropped: a saved edit closes (anything typed while it was
    /// out goes to the message box); one the gateway could not use goes to
    /// the message box, with why, once its chat is shown; one whose outcome
    /// is not known stays to be saved again under the same id. Only another
    /// Hermes connection drops it, as it does the queue.
    fn hermes_edit_answered(
        &mut self,
        chat_id: &str,
        input: gpui_kit::EntityId,
        saved: &str,
        result: Result<conduit_protocol::HermesQueueResult, conduit_daemon::RpcError>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use conduit_protocol::HermesQueueOutcome as Outcome;
        // On screen: not while another chat is shown, nor while this one is
        // kept loaded behind another area's item or in a hidden window.
        let shown =
            self.chat_on_screen && self.hermes_shown(cx).is_some_and(|(id, _)| id == chat_id);
        // Cancelled while it was out: the user set it aside.
        let Some(edit) = self
            .hermes_queue_edits
            .get_mut(chat_id)
            .filter(|e| e.input.entity_id() == input)
        else {
            return;
        };
        edit.saving = None;
        let id = edit.edit_id.take();
        let opened = &edit.opened.clone();
        let typed = edit.input.read(cx).value().trim().to_string();
        let l10n = cx.l10n().clone();
        let words_back =
            |this: &mut Self, message: String, window: &mut Window, cx: &mut Context<Self>| {
                this.hermes_queue_edits.remove(chat_id);
                this.composer
                    .update(cx, |c, cx| c.restore(&typed, window, cx));
                this.focus_composer(window, cx);
                this.toast_of_hermes(opened, NoticeLevel::Warning, message, cx);
            };
        match result {
            Ok(answer) => match answer.outcome {
                // Words typed while the save was out were not sent: they go
                // to the message box, or wait in this editor (its turn now
                // replaced) while another chat is shown.
                Outcome::Done if !shown && typed != saved => {
                    edit.edit_id = None;
                    edit.edit_text = None;
                }
                Outcome::Done => {
                    self.hermes_queue_edits.remove(chat_id);
                    // Shown (an answer for a chat not on screen moves nothing
                    // the user is doing in the one that is).
                    if shown && typed != saved {
                        self.composer
                            .update(cx, |c, cx| c.restore(&typed, window, cx));
                        self.focus_composer(window, cx);
                    }
                }
                Outcome::Unknown => {
                    edit.edit_id = answer.edit_id;
                    edit.edit_text = Some(saved.to_string());
                    let text = l10n.hermes_queue_edit_unknown();
                    self.toast_of_hermes(opened, NoticeLevel::Warning, text, cx);
                }
                outcome if shown => {
                    let message = match outcome {
                        Outcome::Started => l10n.hermes_queue_edit_started(),
                        Outcome::Unsupported => l10n.hermes_queue_edit_unsupported(),
                        _ => l10n.hermes_queue_edit_gone(),
                    };
                    words_back(self, message, window, cx);
                }
                // Another chat is shown: the editor waits for it, saying the
                // turn is no longer queued.
                _ => {}
            },
            // The daemon's answer once another Hermes connection is in use
            // (it refuses the call with this code): the edit was of that
            // connection's turn, and goes with its queue.
            Err(e) if e.code == conduit_protocol::ErrorCode::SessionExpired => {
                self.hermes_queue_edits.remove(chat_id);
            }
            Err(e) => {
                log::warn!("hermes.work.editQueued: {e}");
                let text = if crate::stores::rpc::outcome_unknown(&e) {
                    edit.edit_id = id;
                    l10n.hermes_queue_edit_unknown()
                } else {
                    l10n.desktop_channel_edit_failed()
                };
                self.toast_of_hermes(opened, NoticeLevel::Warning, text, cx);
            }
        }
        cx.notify();
    }

    pub fn cancel_hermes_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some((chat_id, _)) = self.hermes_shown(cx) {
            self.hermes_queue_edits.remove(&chat_id);
        }
        self.focus_composer(window, cx);
        cx.notify();
    }

    /// Puts side task `id` away.
    pub(super) fn dismiss_side_task(
        &mut self,
        hermes: &Entity<crate::stores::hermes_work::HermesWorkStore>,
        id: &str,
        cx: &mut Context<Self>,
    ) {
        let done = hermes.update(cx, |h, cx| h.dismiss(id, cx));
        let opened = self.opened(cx);
        cx.spawn(async move |this, cx| {
            if let Err(e) = done.await {
                log::warn!("hermes.work.dismiss: {e}");
                let _ = this.update(cx, |this: &mut Self, cx| {
                    let message = cx
                        .l10n()
                        .named_action_failed(&cx.l10n().desktop_release_dismiss());
                    this.toast_of_hermes(&opened, NoticeLevel::Warning, message, cx);
                });
            }
        })
        .detach();
    }

    /// Takes a queued turn out at the gateway, as an Open WebUI chat's
    /// queue does: the notice says what the gateway did.
    pub fn remove_hermes_queued(&mut self, turn_id: &str, cx: &mut Context<Self>) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        let connection = hermes.read(cx).queue_connection();
        let call = hermes.read(cx).remove_queued(&chat_id, turn_id, connection);
        let opened = self.opened(cx);
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                this.hermes_removal_answered(result, &opened, cx)
            });
        })
        .detach();
    }

    fn hermes_removal_answered(
        &mut self,
        result: Result<conduit_protocol::HermesQueueResult, conduit_daemon::RpcError>,
        opened: &Opened,
        cx: &mut Context<Self>,
    ) {
        use conduit_protocol::HermesQueueOutcome as Outcome;
        let l10n = cx.l10n().clone();
        let failed = || l10n.named_action_failed(&l10n.desktop_remove_from_queue());
        let (level, message) = match result.map(|answer| answer.outcome) {
            Ok(Outcome::Done) => (NoticeLevel::Info, l10n.queued_draft_removed()),
            Ok(Outcome::Started) => (NoticeLevel::Warning, l10n.hermes_queue_remove_started()),
            Ok(Outcome::Gone) => (NoticeLevel::Info, l10n.hermes_queue_remove_gone()),
            Ok(Outcome::Unknown) => (NoticeLevel::Warning, l10n.hermes_queue_remove_unknown()),
            Ok(Outcome::Unsupported) => (NoticeLevel::Warning, failed()),
            Err(e) => {
                log::warn!("hermes.work.removeQueued: {e}");
                (NoticeLevel::Warning, failed())
            }
        };
        self.toast_of_hermes(opened, level, message, cx);
    }
}

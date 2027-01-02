//! A chat whose list names no model: when the lists are asked for again, and
//! what Send says then.

use std::time::Duration;

use conduit_protocol::{RefreshModels, methods};
use gpui_kit::{AppContext as _, Context, Task};

use super::{Attachment, ComposerEvent, ComposerStore, CompositionTicket, UploadState};

/// The daemon answers after five seconds at most; this is for one that is stuck.
const ASK_LIMIT: Duration = Duration::from_secs(10);

/// Why a new chat has no model, for whoever pressed Send.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoModel {
    /// There are some to choose from.
    NotChosen,
    /// The account's couldn't be read: trying again may help.
    Unread,
    NoneOffered,
}

/// The servers are asked for a new chat's model.
pub(super) struct ModelAsk {
    ticket: CompositionTicket,
    session: u64,
    /// Somebody has a message to send, and hears why it can't go.
    had_message: bool,
    /// The servers have answered, and the list that says so is on its way.
    answered: bool,
    /// That list has come, or its read failed.
    listed: bool,
    _task: Task<()>,
}

/// What a message is made of besides its words.
#[derive(Clone, Debug, PartialEq)]
pub struct Composed {
    ticket: CompositionTicket,
    folder: Option<String>,
    temporary: bool,
    files: Vec<u64>,
    along: Vec<String>,
    /// The model somebody chose for it. Not the one the list names: that is what the
    /// message may be waiting for.
    chosen: Option<String>,
}

impl ComposerStore {
    /// Send, or a follow-up, while the open chat's list read has failed:
    /// asks for it again. One still on its way is waited for. In a new chat
    /// without a model the servers are asked for one, and if there was a message
    /// to send, it is said why none came. A chat whose own model is gone sends, and
    /// is told so, but not while a file waits for a model: it is told the same here.
    pub fn ask_list_again(&mut self, had_message: bool, cx: &mut Context<Self>) {
        if self.needs_a_model() {
            self.ask_for_model(had_message, cx);
        } else if had_message
            && self.shows_no_model()
            && self.attachments.iter().any(Attachment::waiting)
        {
            self.ask_servers_for_models(true, cx);
            self.said_no_model = true;
            cx.emit(ComposerEvent::OwnModelGone);
        } else if self.channel.is_none()
            && !self.list_answered()
            && self.list_failed.as_ref() == Some(&self.list_query())
        {
            self.refresh_models(cx);
        }
    }

    /// A new chat that can't send for want of a model: its list names none, or
    /// its read failed.
    pub fn needs_a_model(&self) -> bool {
        let failed =
            || !self.list_answered() && self.list_failed.as_ref() == Some(&self.list_query());
        self.lacks_model() || self.channel.is_none() && self.chat_id().is_none() && failed()
    }

    fn ask_for_model(&mut self, had_message: bool, cx: &mut Context<Self>) {
        let ticket = self.ticket();
        if self.asks_for_model() {
            if let Some(ask) = &mut self.model_ask {
                ask.had_message |= had_message;
            }
            return;
        }
        let read = self.rpc.call_with_timeout::<methods::ModelsRefresh>(
            &RefreshModels {
                asked: true,
                wait: true,
                ..Default::default()
            },
            ASK_LIMIT,
        );
        let task = cx.spawn(async move |this, cx| {
            if let Err(e) = read.await {
                log::warn!("models.refresh: {e}");
            }
            let _ = this.update(cx, |s, cx| {
                if let Some(ask) = &mut s.model_ask {
                    ask.answered = true;
                }
                s.refresh_models(cx);
            });
        });
        self.model_ask = Some(ModelAsk {
            ticket,
            session: self.session,
            had_message,
            answered: false,
            listed: false,
            _task: task,
        });
        cx.notify();
    }

    /// Whether the servers are asked for the model of the new chat shown.
    pub fn asks_for_model(&self) -> bool {
        (self.model_ask.as_ref())
            .is_some_and(|ask| ask.ticket == self.ticket() && ask.session == self.session)
    }

    /// A new daemon session: the last one's answer never comes, so this one is asked.
    pub(super) fn ask_this_daemon(&mut self, cx: &mut Context<Self>) {
        if let Some(ask) = self.model_ask.take()
            && ask.ticket == self.ticket()
        {
            self.ask_for_model(ask.had_message, cx);
        }
    }

    /// The list came, or its read failed.
    pub(super) fn model_ask_listed(&mut self, cx: &mut Context<Self>) {
        if let Some(ask) = &mut self.model_ask {
            ask.listed = ask.answered;
        }
        self.model_ask_over(cx);
    }

    /// The chat is left for another area: nobody hears any more why its message
    /// couldn't go.
    pub fn message_left(&mut self) {
        if let Some(ask) = &mut self.model_ask {
            ask.had_message = false;
        }
    }

    /// Once the servers have been asked, the list after that has come, and the folder's
    /// model is known, that is the answer.
    pub(super) fn model_ask_over(&mut self, cx: &mut Context<Self>) {
        let here = self.asks_for_model();
        if here && self.folder_model_out() {
            return;
        }
        let unread = self.list_failed.as_ref() == Some(&self.list_query());
        let Some(ask) = self.model_ask.take_if(|ask| ask.listed) else {
            return;
        };
        if here && ask.had_message && self.lacks_model() {
            let list = self.models.as_ref();
            let why = if list.is_some_and(|l| !l.models.is_empty() || !l.agents.is_empty()) {
                NoModel::NotChosen
            } else if unread || list.is_some_and(|l| l.account_unread) {
                NoModel::Unread
            } else {
                NoModel::NoneOffered
            };
            self.said_no_model = true;
            cx.emit(ComposerEvent::NoModelChosen(why));
        }
        cx.notify();
    }

    /// What goes with the words, to tell whether a message is still the one that
    /// was sent.
    pub fn composed(&self) -> Composed {
        let along = (self.knowledge.iter().map(|k| &k.id))
            .chain(self.context.iter().map(|c| &c.id))
            .chain(self.mention.iter().map(|m| &m.id))
            .chain(self.compare_with.iter().map(|m| &m.id));
        Composed {
            ticket: self.ticket(),
            folder: self.new_chats_folder(),
            temporary: self.temporary,
            files: self.attachments.iter().map(|a| a.local_id).collect(),
            along: along.cloned().collect(),
            chosen: self.own_model().map(|own| own.id.clone()),
        }
    }

    /// Whether nothing is here that would go along with words put into the
    /// field.
    pub fn holds_nothing(&self) -> bool {
        self.attachments.is_empty()
            && self.context.is_empty()
            && self.knowledge.is_empty()
            && self.mention.is_none()
            && self.compare_with.is_empty()
    }

    /// A new chat whose list answered and names no model for it, as while the
    /// account's own can't be read.
    pub(super) fn lacks_model(&self) -> bool {
        self.shows_no_model() && !self.keeps_own_model()
    }

    /// The chat's list answered and names no model for it.
    fn shows_no_model(&self) -> bool {
        self.channel.is_none()
            && self.list_answered()
            && self.next_model().is_none()
            && !self.folder_model_out()
    }

    /// Without a model a file waits for one, unless the account may add none:
    /// the + menu, a paste and a drop all go by this.
    pub(super) fn refused_before_model(&self) -> bool {
        self.route().is_some_and(|r| r.destination == "pending")
            && self.answered_options().is_some_and(|o| {
                let offered = &o.attachments;
                !offered.files && !offered.images
            })
    }

    /// Files taken before the options said that the account may add none are
    /// refused once they do.
    pub(super) fn refuse_what_waits(&mut self, cx: &mut Context<Self>) {
        if !self.refused_before_model() {
            return;
        }
        let waits: Vec<u64> = (self.attachments.iter())
            .filter(|a| a.to.is_none())
            .filter(|a| matches!(a.state, UploadState::Reading | UploadState::Converting))
            .map(|a| a.local_id)
            .collect();
        for id in &waits {
            self.remove_attachment(*id, cx);
        }
        if !waits.is_empty() {
            cx.emit(ComposerEvent::FilesNotAllowed);
        }
    }

    pub fn new_chat_folder(&self) -> Option<&str> {
        self.new_chat_folder.as_deref()
    }

    /// New Chat, or the network is back: a new chat without a model has the
    /// servers' lists read again. Nothing asks again by itself after that; the
    /// daemon does when it next syncs the chats.
    pub fn look_for_model(&mut self, cx: &mut Context<Self>) {
        if self.lacks_model() {
            self.ask_servers_for_models(false, cx);
        } else if self.channel.is_none() && !self.list_answered() {
            // Only the list on its way tells whether it lacks one.
            self.looks_for_model = true;
        }
    }

    /// A model may have come: what Send said without one is taken back.
    pub(super) fn model_may_have_come(&mut self, cx: &mut Context<Self>) {
        if self.said_no_model && self.list_answered() && !self.shows_no_model() {
            self.said_no_model = false;
            cx.emit(ComposerEvent::ModelChosen);
        }
    }

    /// `models.refresh`: `models.changed` tells what it brought. Not `asked`
    /// for by the person, the daemon reads only what is a minute old, or where
    /// the account's server shows no model.
    pub(super) fn ask_servers_for_models(&self, asked: bool, cx: &mut Context<Self>) {
        let read = self.rpc.call::<methods::ModelsRefresh>(&RefreshModels {
            asked,
            ..Default::default()
        });
        cx.background_spawn(read).detach();
    }

    /// New Chat: the account's server is asked for its default model, which an
    /// administrator can have changed. What is known is shown meanwhile, and
    /// `models.changed` tells of another one.
    pub fn ask_default_again(&mut self, cx: &mut Context<Self>) {
        if self.channel.is_some() || self.chat_id().is_some() {
            return;
        }
        let ask = self.rpc.call::<methods::ModelsRefresh>(&RefreshModels {
            new_chat: true,
            ..Default::default()
        });
        cx.background_spawn(ask).detach();
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use conduit_protocol::{ComposerOptions, ModelList};
    use gpui_kit::TestAppContext;

    use super::super::tests::{events, model, store, verdicts_with};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A new chat without a model, as while the account's own can't be read:
    /// New Chat, Send and the network's return each ask the servers once, Send
    /// says what to do, and that goes with the model that comes. An answer
    /// that brings none asks nothing.
    #[gpui_kit::test]
    fn a_new_chat_without_a_model_has_the_servers_asked_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |selected: Option<&str>| ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: selected.map(str::to_string),
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(list(None));
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        let seen = events(&store, cx);
        let told = move || {
            let said = std::mem::take(&mut *seen.lock().unwrap());
            said.into_iter()
                .filter_map(|e| match e {
                    ComposerEvent::NoModelChosen(why) => Some(format!("{why:?}")),
                    ComposerEvent::ModelChosen => Some("chosen".into()),
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        let asked = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            let all = daemon.calls::<methods::ModelsRefresh>();
            let lists = all.iter().filter(|a| a["newChat"] != true);
            lists.map(|a| a["asked"] == true).collect::<Vec<_>>()
        };

        // New Chat, once; the lists that follow bring nothing.
        store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
        assert_eq!(asked(cx), [false]);
        for _ in 0..3 {
            store.update(cx, |s, cx| s.models_changed(cx));
        }
        assert_eq!(asked(cx), [false]);
        // New Chat again in the same one, or the network's return.
        store.update(cx, |s, cx| s.look_for_model(cx));
        assert_eq!(asked(cx), [false, false]);
        assert!(told().is_empty());

        // Send with nothing written says nothing.
        store.update(cx, |s, cx| s.ask_list_again(false, cx));
        cx.run_until_parked();
        assert!(told().is_empty());
        store.update(cx, |s, cx| s.ask_list_again(true, cx));
        assert_eq!(asked(cx), [false, false, true, true]);
        assert_eq!(told(), ["NotChosen"]);

        // The server is back, and the account's own model with it.
        daemon.returns::<methods::ModelsList>(list(Some("k")));
        store.update(cx, |s, cx| s.models_changed(cx));
        cx.run_until_parked();
        assert_eq!(told(), ["chosen"]);
        store.update(cx, |s, cx| {
            assert!(s.can_name_model());
            s.look_for_model(cx);
            s.ask_list_again(true, cx);
        });
        assert_eq!(asked(cx).len(), 4);
        assert!(told().is_empty());
    }

    /// New Chat asks for the server's default once, in a folder and temporary, too, and
    /// shows the one that comes of it. An open chat, the list that follows and the
    /// network's return ask for none.
    #[gpui_kit::test]
    fn new_chat_asks_for_the_servers_default(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |selected: &str| ModelList {
            models: vec![model("k", "Kestrel"), model("w", "Wren")],
            selected_id: Some(selected.into()),
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(list("k"));
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        let asked = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            let all = daemon.calls::<methods::ModelsRefresh>();
            all.iter().filter(|a| a["newChat"] == true).count()
        };
        let shown = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.selected_model().map(|m| m.id.clone()))
        };
        store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
        assert_eq!(asked(cx), 1);
        assert_eq!(shown(cx).as_deref(), Some("k"));
        daemon.returns::<methods::ModelsList>(list("w"));
        store.update(cx, |s, cx| {
            s.models_changed(cx);
            s.look_for_model(cx);
        });
        assert_eq!(asked(cx), 1);
        assert_eq!(shown(cx).as_deref(), Some("w"));

        let open = crate::stores::composer::DraftKey {
            chat_id: Some("c1".into()),
            folder_id: None,
        };
        store.update(cx, |s, cx| s.switch_draft(Some(open), "", cx));
        assert_eq!(asked(cx), 1);
        store.update(cx, |s, cx| {
            s.switch_new_chat(Some("f1".into()), false, false, "", cx)
        });
        assert_eq!(asked(cx), 2);
        store.update(cx, |s, cx| s.switch_new_chat(None, true, true, "", cx));
        assert_eq!(asked(cx), 3);
    }

    /// The network's return, or New Chat, before the list has answered counts
    /// once it has.
    #[gpui_kit::test]
    fn the_networks_return_waits_for_the_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            ..Default::default()
        });
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        let asked = || daemon.calls::<methods::ModelsRefresh>().len();
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| {
            s.reconnected(cx);
            s.look_for_model(cx);
        });
        cx.run_until_parked();
        assert_eq!(asked(), 0);
        held.release();
        cx.run_until_parked();
        assert_eq!(asked(), 1);
        store.update(cx, |s, cx| s.models_changed(cx));
        cx.run_until_parked();
        assert_eq!(asked(), 1);
    }

    /// A model from elsewhere than a list (a handoff's, a folder's own) takes
    /// back what Send said; a coding agent is one to choose, too.
    #[gpui_kit::test]
    fn any_model_that_comes_takes_back_what_send_said(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            agents: vec![model("k", "Kestrel")],
            ..Default::default()
        });
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::FoldersDraftModel>(|_| {
            Ok(serde_json::json!({"folderId": "f1", "modelIds": ["k"]}))
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        let seen = events(&store, cx);
        let told = move || {
            let said = std::mem::take(&mut *seen.lock().unwrap());
            said.into_iter()
                .filter_map(|e| match e {
                    ComposerEvent::NoModelChosen(why) => Some(why == NoModel::NotChosen),
                    ComposerEvent::ModelChosen => Some(false),
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        for folder in [false, true] {
            store.update(cx, |s, cx| s.switch_new_chat(None, folder, false, "", cx));
            cx.run_until_parked();
            told();
            store.update(cx, |s, cx| s.ask_list_again(true, cx));
            cx.run_until_parked();
            assert_eq!(told(), [true], "folder: {folder}");
            store.update(cx, |s, cx| match folder {
                true => s.go_by_folder(Some("f1".into()), cx),
                false => s.suggest_model("k", cx),
            });
            store.update(cx, |s, _| s.filed_in = folder.then(|| "f1".into()));
            cx.run_until_parked();
            assert_eq!(told(), [false], "folder: {folder}");
        }
    }

    /// While the list is asked for again, an answer from before says nothing
    /// about a model: what Send said stays until the list is there.
    #[gpui_kit::test]
    fn what_send_said_stays_until_the_list_answers(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList::default());
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
        cx.run_until_parked();
        let seen = events(&store, cx);
        let taken_back = move || {
            let said = std::mem::take(&mut *seen.lock().unwrap());
            said.iter().any(|e| matches!(e, ComposerEvent::ModelChosen))
        };
        store.update(cx, |s, cx| s.ask_list_again(true, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(s.said_no_model);
            s.models_for = None;
            s.model_may_have_come(cx);
        });
        cx.run_until_parked();
        assert!(!taken_back());
    }
}

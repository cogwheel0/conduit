//! Which model a new chat starts on, and where that comes from: one of its own,
//! else its folder's default, else the account's. Each is kept apart, so that
//! none is taken for another.
//!
//! Only what somebody chose is remembered: by hand, or a handoff. The rest is
//! worked out from where the chat is made ([`NewChatPlace`]).

use conduit_protocol::methods;

use super::*;
use crate::stores::navigation::NewChatPlace;

/// Where the model of a new chat comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ModelFrom {
    /// The user picked it for this new chat.
    Hand,
    /// The account's: its last pick, or its default.
    Account,
    /// The default of the folder the chat goes in.
    Folder,
    /// A handoff, or a link, asked for it.
    Handoff,
}

impl ModelFrom {
    /// Whether the account never chose it: it is not stored as its choice.
    pub(super) fn is_lent(self) -> bool {
        matches!(self, Self::Folder | Self::Handoff)
    }
}

/// A model somebody chose for the new chat: by hand, or a handoff.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct OwnModel {
    pub(super) id: String,
    pub(super) from: ModelFrom,
}

/// The default model of the folder that says the new chat's.
#[derive(Default)]
enum FolderModel {
    /// None does, or that one names none.
    #[default]
    None,
    /// Not known yet.
    Asked {
        _task: Task<()>,
    },
    Is(String),
}

#[derive(Default)]
pub(super) struct NewChatModel {
    pub(super) own: Option<OwnModel>,
    /// The folder whose model it is on without one of its own. A chat put
    /// elsewhere by hand stays on the last one's.
    by: Option<String>,
    folder: FolderModel,
    /// The account's model went along as the chat turned temporary or back: each
    /// kind has one.
    along: Option<String>,
    place: NewChatPlace,
}

/// Where a call goes ([`ComposerStore::call_goes_to`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallGoesTo {
    pub folder_id: Option<String>,
    pub model: Option<String>,
}

impl ComposerStore {
    /// The model the new chat names, while this account is offered it. None: the
    /// account's.
    pub(super) fn new_chats_model(&self) -> Option<(&ModelSummary, ModelFrom)> {
        let list = self.models.as_ref()?;
        let chat = &self.new_chat_model;
        let offered = |id: &str, from| Some((find_model(list, id)?, from));
        if let Some(own) = &chat.own {
            return offered(&own.id, own.from);
        }
        let folders = match &chat.folder {
            FolderModel::Is(id) => offered(id, ModelFrom::Folder),
            _ => None,
        };
        folders.or_else(|| offered(chat.along.as_ref()?, ModelFrom::Account))
    }

    /// Where the model shown comes from.
    pub(super) fn model_from(&self) -> ModelFrom {
        self.new_chats_model()
            .map_or(ModelFrom::Account, |(_, from)| from)
    }

    /// The model the new chat goes to waits for its folder's default: nothing is
    /// sent, and no file goes anywhere, before that is known.
    pub(super) fn folder_model_out(&self) -> bool {
        self.new_chat_model.own.is_none()
            && matches!(self.new_chat_model.folder, FolderModel::Asked { .. })
    }

    /// The folder the new chat is made in; none in an open chat.
    pub(super) fn new_chats_folder(&self) -> Option<String> {
        self.filed_in.clone().filter(|_| self.chat_id().is_none())
    }

    /// The folder and the model a call from the chat shown takes: those of a
    /// message sent from there. None while its folder's model is still asked
    /// for. Before the list has answered, only one that is this new chat's is named:
    /// the one shown may be the last chat's.
    pub fn call_goes_to(&self) -> Option<CallGoesTo> {
        if self.folder_model_out() {
            return None;
        }
        let model = if self.list_answered() {
            self.selected_model().map(|m| m.id.as_str())
        } else {
            match (&self.new_chat_model.own, &self.new_chat_model.folder) {
                (Some(own), _) => Some(own.id.as_str()),
                (None, FolderModel::Is(id)) => Some(id.as_str()),
                _ => self.new_chat_model.along.as_deref(),
            }
        };
        Some(CallGoesTo {
            folder_id: self.new_chats_folder(),
            model: model.map(str::to_string),
        })
    }

    /// `model` was picked by hand. The own model before is back when the daemon
    /// refuses it ([`Self::pick_refused`]).
    pub(super) fn picked_by_hand(&mut self, model: &str) -> Option<OwnModel> {
        self.new_chat_model.own.replace(OwnModel {
            id: model.to_string(),
            from: ModelFrom::Hand,
        })
    }

    pub(super) fn pick_refused(&mut self, model: &str, before: Option<OwnModel>) {
        let own = self.new_chat_model.own.as_ref();
        if own.is_some_and(|own| own.id == model && own.from == ModelFrom::Hand) {
            self.new_chat_model.own = before;
        }
    }

    /// What a first message says of the pick made in its box
    /// (`SendTurn::picked`): the model, or none. Where New Chat shows the
    /// account's model, nothing: a pick that waits is its own.
    pub(super) fn picked_here(&self) -> Option<String> {
        if self.chat_id().is_some() {
            return None;
        }
        let own_page = self.new_chat_folder.is_some();
        match (&self.new_chat_model.own, self.new_chats_model()) {
            (_, Some((model, ModelFrom::Hand))) => Some(model.id.clone()),
            (None, None | Some((_, ModelFrom::Account))) if !own_page => None,
            // A folder's or a handoff's, a pick that is gone, or a folder's page.
            _ => Some(String::new()),
        }
    }

    /// The new chat turns temporary or back, and the model shown goes along.
    pub(super) fn take_model_along(&mut self) {
        if self.model_from() == ModelFrom::Account {
            self.new_chat_model.along = self.selected_model().map(|m| m.id.clone());
        }
    }

    /// Where the new chat shown is made. Another one, or one that goes where new
    /// chats go, is on its folder's model, and so is one put elsewhere once they
    /// go to another folder. Put elsewhere by hand, it stays on the model shown.
    pub fn file_new_chat(&mut self, place: NewChatPlace, cx: &mut Context<Self>) {
        let last = std::mem::replace(&mut self.new_chat_model.place, place.clone());
        let another = last.id != place.id || last.usual != place.usual;
        if !another && self.filed_in == place.folder {
            return;
        }
        self.filed_in = place.folder.clone();
        if another || place.usually {
            self.new_chat_model.along = None;
            self.go_by_folder(place.folder, cx);
        } else if self.model_from() != ModelFrom::Folder {
            self.go_by_folder(None, cx);
        }
        self.folder_pair_follows();
        self.refresh_options(cx);
        cx.notify();
    }

    /// The new chat is made in the folder whose model it is on.
    pub(super) fn goes_by_its_folder(&self) -> bool {
        self.filed_in.is_some() && self.filed_in == self.new_chat_model.by
    }

    /// The new chat is on the default model of `folder` without one of its own.
    pub(super) fn go_by_folder(&mut self, folder: Option<String>, cx: &mut Context<Self>) {
        let known = !matches!(self.new_chat_model.folder, FolderModel::None);
        if self.new_chat_model.by == folder && (known || folder.is_none()) {
            return;
        }
        let first = self.new_chat_model.by.is_none();
        self.new_chat_model.by = folder.clone();
        self.folder_pair_of_another(first);
        self.new_chat_model.folder = FolderModel::None;
        if let Some(folder) = folder {
            self.ask_folder_model(folder, cx);
        }
    }

    fn ask_folder_model(&mut self, folder_id: String, cx: &mut Context<Self>) {
        let folder = conduit_protocol::FolderRef {
            folder_id: folder_id.clone(),
        };
        let call = self.rpc.call::<methods::FoldersDraftModel>(&folder);
        let asked = cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                let still =
                    s.chat_id().is_none() && s.new_chat_model.by.as_deref() == Some(&folder_id);
                let found = match result {
                    Ok(found) if still => {
                        s.take_folder_pair(&found, cx);
                        found.model_ids.into_iter().next()
                    }
                    Ok(_) => None,
                    Err(e) => {
                        log::info!("folders.draftModel: {e}");
                        None
                    }
                };
                s.new_chat_model.folder = found.map_or(FolderModel::None, FolderModel::Is);
                if still {
                    s.refresh_options(cx);
                    s.follow_model_options(cx);
                    s.model_may_have_come(cx);
                }
                s.release_held(cx);
                cx.notify();
            });
        });
        self.new_chat_model.folder = FolderModel::Asked { _task: asked };
    }
}

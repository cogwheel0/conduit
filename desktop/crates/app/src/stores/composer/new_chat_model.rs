//! Which model a new chat starts on, and where that comes from: one of its own,
//! else its folder's default, else the account's. Each is kept apart, so that
//! none is taken for another.
//!
//! Only what somebody chose is remembered: by hand, or a handoff. The rest is
//! worked out anew once new chats go to another folder, or another chat was
//! shown in between. Until then the model shown goes along when the chat turns
//! temporary or back, or is taken out of its folder.

use conduit_protocol::methods;

use super::*;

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

/// What the new chat shown has of its own.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) enum OwnModel {
    /// Nothing: its folder says, else the account.
    #[default]
    None,
    /// The one picked by hand. The daemon keeps that, so its list names it.
    Picked,
    /// This one, whatever its folder and the list say by now.
    Kept { id: String, from: ModelFrom },
}

/// The default model of the folder the new chat goes in.
#[derive(Default)]
enum FolderModel {
    /// It goes in none, or in one that names none.
    #[default]
    None,
    /// Not known yet.
    Asked {
        _task: Task<()>,
    },
    Is(String),
}

impl OwnModel {
    /// It, if somebody chose it.
    pub(super) fn if_chosen(self) -> Self {
        match self {
            Self::Kept {
                from: ModelFrom::Account | ModelFrom::Folder,
                ..
            } => Self::None,
            chosen => chosen,
        }
    }
}

#[derive(Default)]
pub(super) struct NewChatModel {
    pub(super) own: OwnModel,
    folder: FolderModel,
    /// Where new chats went as this one was filed.
    usual: Option<String>,
}

/// Where a call goes ([`ComposerStore::call_goes_to`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallGoesTo {
    pub folder_id: Option<String>,
    pub model: Option<String>,
}

impl NewChatModel {
    /// The model named here; none: the account's.
    fn named(&self) -> Option<(&str, ModelFrom)> {
        match (&self.own, &self.folder) {
            (OwnModel::Kept { id, from }, _) => Some((id, *from)),
            (OwnModel::None, FolderModel::Is(id)) => Some((id, ModelFrom::Folder)),
            _ => None,
        }
    }

    fn is_by_hand(&self) -> bool {
        matches!(
            self.own,
            OwnModel::Picked
                | OwnModel::Kept {
                    from: ModelFrom::Hand,
                    ..
                }
        )
    }
}

impl ComposerStore {
    /// The model the new chat names, while this account is offered it.
    pub(super) fn new_chats_model(&self) -> Option<(&ModelSummary, ModelFrom)> {
        let (id, from) = self.new_chat_model.named()?;
        Some((find_model(self.models.as_ref()?, id)?, from))
    }

    /// Where the model shown comes from.
    pub(super) fn model_from(&self) -> ModelFrom {
        match self.new_chats_model() {
            Some((_, from)) => from,
            None if self.new_chat_model.is_by_hand() => ModelFrom::Hand,
            None => ModelFrom::Account,
        }
    }

    /// The model the new chat goes to waits for its folder's default: nothing is
    /// sent, and no file goes anywhere, before that is known.
    pub(super) fn folder_model_out(&self) -> bool {
        self.new_chat_model.own == OwnModel::None
            && matches!(self.new_chat_model.folder, FolderModel::Asked { .. })
    }

    /// The folder the new chat is made in; none in an open chat.
    pub(super) fn new_chats_folder(&self) -> Option<String> {
        self.filed_in.clone().filter(|_| self.chat_id().is_none())
    }

    /// The folder and the model a call from the chat shown takes: those of a
    /// message sent from there. None while its folder's model is still asked
    /// for. Before the list has answered, only the new chat's own or its folder's
    /// is named: the one shown may be the last chat's.
    pub fn call_goes_to(&self) -> Option<CallGoesTo> {
        if self.folder_model_out() {
            return None;
        }
        let model = if self.list_answered() {
            self.selected_model().map(|m| m.id.as_str())
        } else {
            self.new_chat_model.named().map(|(id, _)| id)
        };
        Some(CallGoesTo {
            folder_id: self.new_chats_folder(),
            model: model.map(str::to_string),
        })
    }

    /// What is remembered of the new chat's model wherever it goes: the one that
    /// somebody chose, by its id, as the list may name a later pick by then.
    pub(super) fn chosen_model(&self) -> OwnModel {
        match (&self.new_chat_model.own, self.selected_model()) {
            (OwnModel::Picked, Some(model)) => OwnModel::Kept {
                id: model.id.clone(),
                from: ModelFrom::Hand,
            },
            (own, _) => own.clone().if_chosen(),
        }
    }

    /// The new chat keeps the model it shows, and where that came from.
    pub(super) fn keep_model(&mut self) {
        if let Some(model) = self.selected_model() {
            let (id, from) = (model.id.clone(), self.model_from());
            self.new_chat_model.own = OwnModel::Kept { id, from };
        }
    }

    /// The new chat shown is to be made in `folder`: where new chats go,
    /// `usually`, on that folder's model unless one was picked by hand, or where
    /// this one was put, on the model it has: until new chats go elsewhere than
    /// the `usual` folder.
    pub fn file_new_chat_in(
        &mut self,
        folder: Option<String>,
        usual: Option<String>,
        usually: bool,
        cx: &mut Context<Self>,
    ) {
        let elsewhere = self.new_chat_model.usual != usual;
        let same = self.filed_in == folder;
        if same && !elsewhere {
            return;
        }
        self.new_chat_model.usual = usual;
        self.filed_in = folder.clone();
        if usually || elsewhere {
            let own = std::mem::take(&mut self.new_chat_model.own);
            self.new_chat_model.own = own.if_chosen();
            self.aside_keeps_what_was_chosen();
        }
        if !usually
            && !same
            && let FolderModel::Is(id) = &self.new_chat_model.folder
            && (self.models.as_ref()).is_some_and(|list| find_model(list, id).is_some())
        {
            // One that isn't offered is not the model shown.
            let kept = OwnModel::Kept {
                id: id.clone(),
                from: ModelFrom::Folder,
            };
            self.aside_keeps(&kept);
            if self.new_chat_model.own == OwnModel::None {
                self.new_chat_model.own = kept;
            }
        }
        if usually || !same {
            self.new_chat_model.folder = FolderModel::None;
        }
        if usually && let Some(folder) = folder {
            self.resolve_folder_model(folder, cx);
        }
        self.refresh_options(cx);
        cx.notify();
    }

    /// Asks for the default model of `folder_id`, which the new chat goes in.
    pub(super) fn resolve_folder_model(&mut self, folder_id: String, cx: &mut Context<Self>) {
        let folder = conduit_protocol::FolderRef {
            folder_id: folder_id.clone(),
        };
        let call = self.rpc.call::<methods::FoldersDraftModel>(&folder);
        let asked = cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                let still = s.chat_id().is_none() && s.filed_in.as_deref() == Some(&folder_id);
                let found = match result {
                    Ok(found) if still => found.model_ids.into_iter().next(),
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

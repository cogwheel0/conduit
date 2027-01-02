//! Which model a new chat starts on, and where that comes from: one of its own,
//! else its folder's default, else the account's. Each is kept apart, so that
//! none is taken for another.
//!
//! Only what somebody chose is remembered: by hand, or a handoff, for as long as
//! words wait for it ([`super::kept_model`]). The rest is worked out from where the
//! chat is made ([`NewChatPlace`]).

use conduit_protocol::methods;

use super::kept_model::WordsFor;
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
    /// The new chat's stored words are for it, whoever chose it.
    Kept,
}

impl ModelFrom {
    /// Whether the account never chose it: it is not stored as its choice.
    pub(super) fn is_lent(self) -> bool {
        matches!(self, Self::Folder | Self::Handoff | Self::Kept)
    }
}

/// What the daemon last said of a model that a new chat is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Said {
    /// Nothing yet: it was chosen from the list here.
    Chosen,
    Offered,
    /// It is asked, or could not find out.
    Looking,
    /// Also where another service has one of that id.
    Gone,
}

impl Said {
    /// `DraftModelDto::state`.
    pub(super) fn first(state: &str) -> Self {
        match state {
            "offered" => Self::Offered,
            "looking" => Self::Looking,
            _ => Self::Gone,
        }
    }
}

/// A model somebody chose for the new chat: by hand, or a handoff.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct OwnModel {
    pub(super) id: String,
    pub(super) from: ModelFrom,
    pub(super) said: Said,
}

impl OwnModel {
    /// It, as `list` offers it. The one place that says so. Only the list knows the
    /// coding agents, which the daemon calls gone.
    pub(super) fn listed<'a>(&self, list: &'a ModelList) -> Option<&'a ModelSummary> {
        find_model(list, &self.id).filter(|_| {
            matches!(self.said, Said::Chosen | Said::Offered)
                || list.agents.iter().any(|agent| agent.id == self.id)
        })
    }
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
    /// The folder has none of its own: the account's, until the models change.
    Account(String),
}

#[derive(Default)]
pub(super) struct NewChatModel {
    /// The folder whose model it is on without one of its own. A chat put
    /// elsewhere by hand stays on the last one's.
    by: Option<String>,
    folder: FolderModel,
    /// The folder is asked once more, as the models changed. What it said stands
    /// meanwhile.
    asked_again: Option<Task<()>>,
    /// The account's model went along as the chat turned temporary or back: each
    /// kind has one.
    along: Option<String>,
    place: NewChatPlace,
}

/// What New Chat was on last, whatever is shown since: it names that until its own list
/// has come.
#[derive(Default)]
pub(super) struct UsualModel {
    model: Option<ModelSummary>,
    /// It was picked in New Chat, which no other chat's pick changes until a message
    /// takes it.
    is_picked: bool,
    /// What New Chat was on before that, where a Default Model is set: the next one is
    /// on it again.
    default: Option<ModelSummary>,
}

/// Where a call goes ([`ComposerStore::call_goes_to`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallGoesTo {
    pub folder_id: Option<String>,
    pub model: Option<String>,
}

/// Whether `model` is not the account's, nor the Default Model.
fn is_of_another_service(list: &ModelList, model: &ModelSummary) -> bool {
    (model.from_device || is_hermes_agent(model))
        && list.default_id.as_deref() != Some(model.id.as_str())
}

impl ComposerStore {
    /// The model the new chat names, while this account is offered it. None: the
    /// account's.
    pub(super) fn new_chats_model(&self) -> Option<(&ModelSummary, ModelFrom)> {
        let list = self.models.as_ref()?;
        let chat = &self.new_chat_model;
        let offered = |id: &str, from| Some((find_model(list, id)?, from));
        if let Some(own) = self.own_model()
            && let Some(model) = own.listed(list)
        {
            return Some((model, own.from));
        }
        if self.misses_own_model() {
            return None;
        }
        let folders = match &chat.folder {
            FolderModel::Is(id) => offered(id, ModelFrom::Folder),
            _ => None,
        };
        // Over a list that is another chat's still, it is the one it was.
        let begun = || match self.begun_under()? {
            begun if self.list_answered() => offered(&begun.id, ModelFrom::Account),
            begun => Some((begun, ModelFrom::Account)),
        };
        let begun = || begun().filter(|(model, _)| !self.is_not_the_folders(list, model));
        let accounts = || match &chat.folder {
            FolderModel::Account(id) => offered(id, ModelFrom::Account),
            _ => None,
        };
        (folders.or_else(begun).or_else(accounts))
            .or_else(|| offered(chat.along.as_ref()?, ModelFrom::Account))
    }

    /// What `list` has selected for the chat shown. A new chat whose own list is
    /// still out names what New Chat was on last, never the model of the chat
    /// before, whose list is there meanwhile.
    pub(super) fn daemons_selection<'a>(&'a self, list: &'a ModelList) -> Option<&'a ModelSummary> {
        let of_a_chat = |asked: &conduit_protocol::ModelListQuery| asked.chat_id.is_some();
        if self.chat_id().is_none() && self.models_for.as_ref().is_some_and(of_a_chat) {
            // That list may be another service's alone.
            return (self.usual_model.model.as_ref()).filter(|m| !self.is_not_the_folders(list, m));
        }
        find_model(list, list.selected_id.as_deref()?).filter(|m| !self.is_not_the_folders(list, m))
    }

    /// The new chat is made in a folder, which is the account's, and `model` is of
    /// another service: picked last in some other chat, it is no choice for this one.
    /// As the Default Model it is.
    fn is_not_the_folders(&self, list: &ModelList, model: &ModelSummary) -> bool {
        self.goes_by_its_folder() && self.chat_id().is_none() && is_of_another_service(list, model)
    }

    /// The model New Chat is on is no choice for the folder the new chat is made in, and
    /// no other is known: nothing is sent.
    pub(super) fn folder_has_no_model(&self) -> bool {
        self.new_chats_model().is_none()
            && self.models.as_ref().is_some_and(|list| {
                (list
                    .selected_id
                    .as_deref()
                    .and_then(|id| find_model(list, id)))
                .is_some_and(|model| self.is_not_the_folders(list, model))
            })
    }

    /// `list` is about to be shown. What was begun is for the model shown until now.
    pub(super) fn note_usual_model(
        &mut self,
        list: &ModelList,
        asked: &conduit_protocol::ModelListQuery,
    ) {
        self.begin_once_shown();
        if asked.chat_id.is_none() && !asked.temporary {
            let selected = list.selected_id.as_deref();
            let usual = selected.and_then(|id| find_model(list, id).cloned());
            let id = |model: &Option<ModelSummary>| model.as_ref().map(|m| m.id.clone());
            self.usual_model.is_picked &= id(&usual) == id(&self.usual_model.model);
            self.usual_model.model = usual;
        }
    }

    /// The daemon took a pick in the chat `asked` names, and `list` is its answer, in that
    /// `order`: it counts also where that chat was left since. With no Default
    /// Model, New Chat is on what was picked last in any chat, but for a coding agent
    /// and a model that is only listed for its chat.
    pub(super) fn note_pick(
        &mut self,
        list: &ModelList,
        asked: &conduit_protocol::ModelListQuery,
        order: (u64, i64, u64),
    ) {
        if self.list_query() == *asked && !self.newer_answer(asked, order) {
            return;
        }
        if asked.chat_id.is_none() {
            if !asked.temporary {
                if !self.usual_model.is_picked {
                    let usual = self.usual_model.model.take();
                    self.usual_model.default = usual.filter(|_| list.default_id.is_some());
                }
                self.note_usual_model(list, asked);
                self.usual_model.is_picked = true;
            }
            return;
        }
        if self.usual_model.is_picked || list.default_id.is_some() {
            return;
        }
        let in_the_picker = |id: &str| {
            let mut more = list.more_sections.iter().flat_map(|section| &section.ids);
            list.featured_ids.iter().any(|one| one == id) || more.any(|one| one == id)
        };
        let picked = (list.selected_id.as_deref()).filter(|id| in_the_picker(id));
        if let Some(model) = picked.and_then(|id| find_model(list, id))
            && model.agent.is_none()
        {
            self.usual_model.model = Some(model.clone());
        }
    }

    /// The first message of the new chat shown went. The daemon hands New Chat's pick on
    /// with it, unless that box had one of its own, or is a temporary chat's.
    pub(super) fn usual_pick_sent(&mut self) {
        let usual = self.usual_model.model.as_ref().map(|m| m.id.as_str());
        let takes = |picked: String| usual == Some(picked.as_str());
        if !self.list_query().temporary && self.picked_here().is_none_or(takes) {
            let default = self.usual_model.default.take();
            if std::mem::take(&mut self.usual_model.is_picked) && default.is_some() {
                self.usual_model.model = default;
            }
        }
    }

    /// Where the model shown comes from.
    pub(super) fn model_from(&self) -> ModelFrom {
        self.new_chats_model()
            .map_or(ModelFrom::Account, |(_, from)| from)
    }

    /// The model the new chat goes to waits for its folder's default: nothing is
    /// sent, and no file goes anywhere, before that is known.
    pub(super) fn folder_model_out(&self) -> bool {
        self.own_model().is_none()
            && matches!(self.new_chat_model.folder, FolderModel::Asked { .. })
    }

    /// A message of the new chat can't go before its folder has said the model.
    pub fn waits_for_folder(&self) -> bool {
        self.channel.is_none()
            && self.chat_id().is_none()
            && self.mention.is_none()
            && self.folder_model_out()
    }

    /// The new chat's own list is on its way: not failed, which [`Self::needs_a_model`]
    /// tells.
    pub fn waits_for_list(&self) -> bool {
        self.channel.is_none()
            && self.chat_id().is_none()
            && !self.list_answered()
            && self.list_failed.as_ref() != Some(&self.list_query())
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
            // One that is gone is named all the same: the call says so.
            (self.selected_model().map(|m| m.id.as_str())).or_else(|| self.missing_model())
        } else {
            match (self.own_model(), &self.new_chat_model.folder) {
                (Some(own), _) => Some(own.id.as_str()),
                (None, FolderModel::Is(id) | FolderModel::Account(id)) => Some(id.as_str()),
                _ => self.new_chat_model.along.as_deref(),
            }
        };
        Some(CallGoesTo {
            folder_id: self.new_chats_folder(),
            model: model.map(str::to_string),
        })
    }

    /// `model` was picked by hand. What the chat was for before is back when the daemon
    /// refuses it ([`Self::pick_refused`]).
    pub(super) fn picked_by_hand(&mut self, model: &str) -> WordsFor {
        self.choose_own(WordsFor::Model(OwnModel {
            id: model.to_string(),
            from: ModelFrom::Hand,
            said: Said::Chosen,
        }))
    }

    pub(super) fn pick_refused(&mut self, model: &str, before: WordsFor) {
        let own = self.own_model();
        if own.is_some_and(|own| own.id == model && own.from == ModelFrom::Hand) {
            self.choose_own(before);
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
        // Another box's pick waits for New Chat meanwhile, and is not this one's.
        let usual = self
            .models
            .as_ref()
            .and_then(|list| list.selected_id.as_ref());
        let others = self
            .begun_under()
            .is_some_and(|begun| Some(&begun.id) != usual);
        match (self.own_model(), self.new_chats_model()) {
            (_, Some((model, ModelFrom::Hand))) => Some(model.id.clone()),
            // New Chat's pick is not this chat's.
            (None, _) if matches!(self.new_chat_model.folder, FolderModel::Account(_)) => {
                Some(String::new())
            }
            (None, None | Some((_, ModelFrom::Account))) if !own_page && !others => None,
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
            // One of another service that nobody picked here stays out of the account's
            // folders.
            let stays = self.model_from() != ModelFrom::Account
                || !(self.models.as_ref().zip(self.selected_model()))
                    .is_some_and(|(list, model)| is_of_another_service(list, model));
            self.go_by_folder(place.folder.filter(|_| !stays), cx);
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
        self.new_chat_model.asked_again = None;
        if let Some(folder) = folder {
            let asked = self.ask_folder_model(folder, cx);
            self.new_chat_model.folder = FolderModel::Asked { _task: asked };
        }
    }

    /// The models changed, or which of them is the default: a folder without a model of
    /// its own may go by another one of the account's now.
    pub(super) fn ask_folder_again(&mut self, cx: &mut Context<Self>) {
        let goes_by_accounts = matches!(
            self.new_chat_model.folder,
            FolderModel::None | FolderModel::Account(_)
        );
        if let Some(folder) = self.new_chat_model.by.clone().filter(|_| goes_by_accounts) {
            self.new_chat_model.asked_again = Some(self.ask_folder_model(folder, cx));
        }
    }

    fn ask_folder_model(&mut self, folder_id: String, cx: &mut Context<Self>) -> Task<()> {
        let folder = conduit_protocol::FolderRef {
            folder_id: folder_id.clone(),
        };
        let call = self.rpc.call::<methods::FoldersDraftModel>(&folder);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                let still =
                    s.chat_id().is_none() && s.new_chat_model.by.as_deref() == Some(&folder_id);
                let found = match result {
                    Ok(found) if still => {
                        s.take_folder_pair(&found, cx);
                        match found.model_ids.into_iter().next() {
                            Some(id) if found.from_account => FolderModel::Account(id),
                            Some(id) => FolderModel::Is(id),
                            None => FolderModel::None,
                        }
                    }
                    Ok(_) => FolderModel::None,
                    Err(e) => {
                        log::info!("folders.draftModel: {e}");
                        match std::mem::take(&mut s.new_chat_model.folder) {
                            last @ FolderModel::Account(_) if still => last,
                            _ => FolderModel::None,
                        }
                    }
                };
                s.new_chat_model.folder = found;
                if still {
                    s.refresh_options(cx);
                    s.follow_model_options(cx);
                    s.model_may_have_come(cx);
                    s.model_ask_over(cx);
                }
                s.release_held(cx);
                cx.notify();
            });
        })
    }
}

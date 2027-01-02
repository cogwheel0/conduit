//! The model a new chat's words are for. It is stored with them, and the new chat is
//! for that one again when they are read: after a restart, or back from another
//! chat. Words never go to a model they weren't written for.
//!
//! There is one record for each draft, and nothing else remembers any of it: what
//! the page shows, what a turn names, and what a save says are all read from that
//! of the draft shown. Leaving a chat changes none. Only the person does, by
//! another pick, by sending, or the daemon, by what it has stored.
//!
//! A save of words or files always takes the model along, and the daemon keeps the
//! one it has under that id: it knows whose that is, which an id doesn't say. A save
//! of the model alone is a pick, and takes the one listed now.

use std::collections::HashMap;

use conduit_protocol::{Draft, DraftModelDto, methods};

use super::aside::NEW_CHAT;
use super::new_chat_model::{ModelFrom, OwnModel, Said};
use super::*;

/// Whose record it is.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Place {
    Draft(DraftKey),
    /// The page's, where it keeps no draft (Quick Ask, a chat made temporary): it
    /// ends with that.
    Page,
    /// The composition's from outside, which has New Chat's box for a while
    /// ([`aside`]).
    Outside,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) enum WordsFor {
    /// Nobody chose one: for the folder's, or the account's.
    #[default]
    Nobody,
    Model(OwnModel),
    /// Words for two models met: somebody has to say which.
    Undecided,
}

impl WordsFor {
    fn model(&self) -> Option<&OwnModel> {
        match self {
            Self::Model(own) => Some(own),
            _ => None,
        }
    }

    /// As a save says it. None: an id can't, and the daemon leaves it as it is.
    pub(super) fn said(&self) -> Option<&str> {
        match self {
            Self::Nobody => Some(""),
            Self::Model(own) => Some(&own.id),
            Self::Undecided => None,
        }
    }
}

/// How the daemon stands to a record.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
enum Saved {
    /// What it has was never read.
    #[default]
    Unread,
    /// It is to be told, whatever it has.
    Due,
    /// It has this, or was asked to, and has not confirmed the save of that number.
    As(Option<String>, Option<u64>),
}

#[derive(Clone, Debug, Default)]
struct Record {
    words_for: WordsFor,
    saved: Saved,
    /// When the person changed it last.
    changed: u64,
}

impl Record {
    /// The daemon may not have it yet.
    fn is_owed(&self) -> bool {
        matches!(self.saved, Saved::Due | Saved::As(_, Some(_)))
    }
}

struct Begun {
    model: ModelSummary,
    /// Something was in the box. Else only what is stored for it, not read yet, may be.
    sure: bool,
}

#[derive(Default)]
pub(super) struct KeptModels {
    records: HashMap<Place, Record>,
    /// The model each box was begun under, which nobody chose
    /// ([`ComposerStore::begun_under`]).
    begun: HashMap<Place, Begun>,
    clock: u64,
}

impl KeptModels {
    /// Another account.
    pub(super) fn forget(&mut self) {
        self.records.clear();
        self.begun.clear();
    }

    fn change(&mut self, place: Place, words_for: WordsFor) -> &mut Record {
        self.clock += 1;
        let record = self.records.entry(place).or_default();
        // Nobody chose one, still: there is nothing to tell.
        let told = record.words_for == WordsFor::Nobody && words_for == WordsFor::Nobody;
        record.words_for = words_for;
        record.changed = self.clock;
        if record.saved != Saved::Unread && !told {
            record.saved = Saved::Due;
        }
        record
    }
}

impl ComposerStore {
    /// Whose record the new chat shown goes by. None in an open chat or a channel.
    fn place(&self) -> Option<Place> {
        if self.channel.is_some() || self.chat_id().is_some() {
            return None;
        }
        Some(match &self.draft {
            _ if self.from_outside() => Place::Outside,
            Some(key) => Place::Draft(key.clone()),
            None => Place::Page,
        })
    }

    pub(super) fn words_for(&self) -> &WordsFor {
        let record = self
            .place()
            .and_then(|place| self.kept_models.records.get(&place));
        record.map_or(&WordsFor::Nobody, |record| &record.words_for)
    }

    /// The model somebody chose for the new chat shown.
    pub(super) fn own_model(&self) -> Option<&OwnModel> {
        self.words_for().model()
    }

    /// The person has the new chat shown be for `words_for`. What it was for.
    pub(super) fn choose_own(&mut self, words_for: WordsFor) -> WordsFor {
        let before = self.words_for().clone();
        if let Some(place) = self.place() {
            self.kept_models.change(place, words_for);
            self.folder_pair_follows();
        }
        before
    }

    /// A composition from outside begins on the model shown.
    pub(super) fn outside_takes_own(&mut self) {
        let words_for = match self.words_for() {
            WordsFor::Model(own) => WordsFor::Model(own.clone()),
            _ => WordsFor::Nobody,
        };
        self.kept_models.change(Place::Outside, words_for);
    }

    /// The next one from outside, over a handoff that went, is on the draft's again.
    pub(super) fn outside_is_on_the_drafts(&mut self) {
        let under = self.draft.clone().map_or(Place::Page, Place::Draft);
        let record = self.kept_models.records.get(&under);
        let own = record.and_then(|record| record.words_for.model()).cloned();
        let words_for = own.map_or(WordsFor::Nobody, WordsFor::Model);
        self.kept_models.change(Place::Outside, words_for);
        self.folder_pair_follows();
    }

    /// The new chat shown was made into a chat, with its words.
    pub(super) fn own_model_sent(&mut self) {
        self.usual_pick_sent();
        self.box_sent = None;
        let Some(place) = self.place() else {
            return;
        };
        self.kept_models.begun.remove(&place);
        let record = self.kept_models.change(place, WordsFor::Nobody);
        if record.saved != Saved::Unread {
            // Its draft is stored as empty, and the daemon forgets the model with it.
            record.saved = Saved::As(Some(String::new()), None);
        }
    }

    /// The chat shown is left with `text` in its box. A pick over an empty one ends
    /// with that: the next read says so, but for one that was never told.
    pub(super) fn untold_pick_ends(&mut self, text: &str) {
        let items =
            !self.attachments.is_empty() || !self.knowledge.is_empty() || !self.context.is_empty();
        if text.trim().is_empty()
            && !items
            && let Some(place) = self.place()
        {
            // Not read, the words it was begun with may be stored in it.
            let unread = self.draft_reading.is_some() || self.draft_unknown;
            let begun = &mut self.kept_models.begun;
            if !unread || begun.get(&place).is_some_and(|begun| !begun.sure) {
                begun.remove(&place);
            }
        }
        if self.box_holds() || !text.trim().is_empty() {
            return;
        }
        if let Some(place @ Place::Draft(_)) = self.place()
            && let Some(record) = self.kept_models.records.get(&place)
            && record.saved == Saved::Unread
        {
            self.kept_models.records.remove(&place);
        }
    }

    /// The page without a draft ends, or another begins.
    pub(super) fn end_page(&mut self) {
        self.box_sent = None;
        self.kept_models.records.remove(&Place::Page);
        self.kept_models.begun.remove(&Place::Page);
    }

    /// The draft `key` is in a temporary chat from now on: its model with it.
    pub(super) fn own_model_leaves(&mut self, key: &DraftKey) {
        let place = Place::Draft(key.clone());
        let own = self.kept_models.records.get(&place);
        let words_for = own.map(|record| record.words_for.clone());
        self.kept_models
            .change(Place::Page, words_for.unwrap_or_default());
        self.kept_models.change(place.clone(), WordsFor::Nobody);
        self.begun_moves(place, Place::Page);
    }

    fn begun_moves(&mut self, from: Place, to: Place) {
        let begun = &mut self.kept_models.begun;
        if let Some(one) = begun.remove(&from) {
            begun.insert(to, one);
        }
    }

    /// The temporary chat shown is one no longer: it has the draft `key`, and the
    /// model chosen in it goes along.
    pub(super) fn own_model_comes(&mut self, key: &DraftKey) {
        let page = self.kept_models.records.remove(&Place::Page);
        if let Some(WordsFor::Model(own)) = page.map(|record| record.words_for) {
            let record = (self.kept_models).change(Place::Draft(key.clone()), WordsFor::Model(own));
            record.saved = Saved::Due;
        }
        self.begun_moves(Place::Page, Place::Draft(key.clone()));
    }

    // ── What the box holds ─────────────────────────────────────────────

    /// Whether anything unsent is in the box: a model somebody chose binds only then.
    /// While its draft is read, there may be. What was in it goes on binding while it
    /// is sent, and until it is back if it was refused.
    fn box_holds(&self) -> bool {
        self.from_outside()
            || self.draft_reading.is_some()
            || self.box_sent.is_some()
            || self.box_has_words
            || !self.draft_saved.is_empty()
            || !self.attachments.is_empty()
            || !self.knowledge.is_empty()
            || !self.context.is_empty()
    }

    /// The box holds `text`.
    pub(super) fn box_says(&mut self, text: &str, cx: &mut Context<Self>) {
        let words = !text.trim().is_empty();
        if words {
            self.box_fills();
        }
        self.box_has_words = words;
        if words {
            self.box_sent = None;
            if let Some(begun) = (self.place()).and_then(|p| self.kept_models.begun.get_mut(&p)) {
                begun.sure = true;
            }
        }
        self.box_emptied(cx);
    }

    /// Something left the box. With the last of it the model that it was begun under
    /// gives way, and the one shown then is asked what it takes.
    pub(super) fn box_emptied(&mut self, cx: &mut Context<Self>) {
        if self.box_holds() {
            return;
        }
        let place = self.place();
        let Some(begun) = place.and_then(|place| self.kept_models.begun.get_mut(&place)) else {
            return;
        };
        begun.sure = false;
        if self.models_settled() {
            self.ask_shown_models_options(cx);
        }
    }

    /// Words that were stored are on their way into the box: no new ones.
    pub(super) fn words_are_back(&mut self) {
        self.box_has_words = true;
    }

    /// Send takes what is in the box. Before anything of it is gone.
    pub(super) fn box_goes_out(&mut self) {
        self.box_sent = self.box_holds().then_some(None);
        self.box_has_words = false;
    }

    /// The number of the send that emptied the box.
    pub(super) fn box_goes_out_as(&mut self, send: u64) {
        if let Some(number) = &mut self.box_sent {
            *number = Some(send);
        }
    }

    /// The sends of those numbers were taken. The one that emptied the box: it is
    /// empty for good. Not one before it, out of the same box or another.
    pub(super) fn are_taken(&mut self, mut sends: impl Iterator<Item = u64>) {
        if let Some(Some(number)) = self.box_sent
            && sends.any(|send| send == number)
        {
            self.box_sent = None;
        }
    }

    /// Something comes into the box. Over an empty one a model that isn't offered gave
    /// way, so it is for the one shown, also once the other is back. Not where its
    /// draft couldn't be read: what comes joins that.
    pub(super) fn box_fills(&mut self) {
        if !self.box_holds() {
            self.begin_under_shown(true);
        }
        if !self.box_holds()
            && !self.draft_unknown
            && self.list_answered()
            && self.unoffered().is_some()
        {
            let shown = self.selected_model().map(|model| OwnModel {
                id: model.id.clone(),
                from: ModelFrom::Kept,
                said: Said::Chosen,
            });
            self.choose_own(shown.map_or(WordsFor::Nobody, WordsFor::Model));
        }
    }

    /// The model that the new chat shown was begun under, without one of its own, while
    /// something is in its box: no default that comes later takes its place. The phones
    /// have the same rule (the core's `newChatKeepsItsModel`), and it can't wait for the
    /// daemon, which doesn't know of the words yet.
    pub(super) fn begun_under(&self) -> Option<&ModelSummary> {
        let begun = self.kept_models.begun.get(&self.place()?)?;
        (self.box_holds() && self.own_model().is_none()).then_some(&begun.model)
    }

    /// What comes into the box is for the model shown. Where none is known yet, the
    /// first that is shown over it ([`Self::begin_once_shown`]).
    fn begin_under_shown(&mut self, sure: bool) {
        let Some(place) = self.place() else {
            return;
        };
        self.kept_models.begun.remove(&place);
        if self.list_answered()
            && !self.folder_model_out()
            && self.model_from() == ModelFrom::Account
            && let Some(model) = self.selected_model().cloned()
        {
            self.kept_models.begun.insert(place, Begun { model, sure });
        }
    }

    pub(super) fn begin_once_shown(&mut self) {
        // A pick that is still out can be refused, and it is for that one again.
        if self.own_model().is_some() && self.selecting.is_some() {
            return;
        }
        if self.box_holds() && self.begun_under().is_none() {
            self.begin_under_shown(self.draft_reading.is_none() && !self.draft_unknown);
        }
    }

    /// The model chosen for the new chat, where this account isn't offered it, or not
    /// yet.
    fn unoffered(&self) -> Option<&OwnModel> {
        let (list, own) = (self.models.as_ref()?, self.own_model()?);
        own.listed(list).is_none().then_some(own)
    }

    /// The model the new chat's words are for, if this account isn't offered it, or not
    /// yet; empty where the person has to say which. Unlike a folder's, no other
    /// takes its place.
    pub(super) fn missing_model(&self) -> Option<&str> {
        if !self.box_holds() {
            return None;
        }
        match self.words_for() {
            WordsFor::Undecided => Some(""),
            _ => self.unoffered().map(|own| own.id.as_str()),
        }
    }

    /// The model that isn't listed, or not yet, but that the new chat's words are
    /// for: the daemon waits for it, or says that it is gone. None where the person
    /// has to choose: words for two models met, or another service has a model of
    /// that id, which the daemon would take.
    pub(super) fn waits_for_model(&self) -> Option<&str> {
        let listed = |id: &str| (self.models.as_ref()).is_some_and(|l| find_model(l, id).is_some());
        (self.missing_model()).filter(|id| !id.is_empty() && !listed(id))
    }

    /// Nothing goes from the new chat before the person has chosen a model.
    pub fn must_choose_model(&self) -> bool {
        self.misses_own_model() && self.waits_for_model().is_none()
    }

    /// The new chat's words are for a model that is not offered, or not yet: they go
    /// to no other by themselves.
    pub(super) fn misses_own_model(&self) -> bool {
        self.missing_model().is_some()
    }

    /// Whether a turn may go without a model though the list names none: in an
    /// open chat, and in a new one with a pick (its `revision`). Theirs may be
    /// gone, and the daemon says so.
    pub(super) fn keeps_own_model(&self) -> bool {
        self.chat_id().is_some()
            || self.models.as_ref().is_some_and(|l| l.revision > 0)
                && !self.misses_own_model()
                && !self.folder_has_no_model()
    }

    /// Whether a turn would name a model: the `@` one, or the model the
    /// open chat's own list shows. Until that list answered (still out, or
    /// failed) the composer does not send. A chat that keeps its own model
    /// and shows none sends naming none: the daemon knows it, or says that it
    /// is gone. So does a new chat whose own model isn't listed, naming it
    /// ([`Self::waits_for_model`]). A comparison needs a first model. A new chat
    /// waits for its folder's.
    /// A channel's message names no model.
    pub fn can_name_model(&self) -> bool {
        self.channel.is_some()
            || (self.list_answered()
                && (self.mention.is_some()
                    || !self.folder_model_out()
                        && (self.selected_model().is_some()
                            || ((self.keeps_own_model() || self.waits_for_model().is_some())
                                && self.compare_with.is_empty()))))
    }

    /// Whether the list shown is the open chat's own, from this daemon
    /// session: what every new turn waits for.
    pub fn list_answered(&self) -> bool {
        self.models_for.as_ref() == Some(&self.list_query())
    }

    /// Whether the options shown are the answer for the chat and model on
    /// screen. Until they are (still out, or failed), what depends on them
    /// is unknown.
    pub fn options_answered(&self) -> bool {
        self.options_for.as_ref() == Some(&self.options_key())
    }

    // ── What the daemon has ────────────────────────────────────────────

    /// The moment a read of the drafts is asked for.
    pub(super) fn models_now(&self) -> u64 {
        self.kept_models.clock
    }

    /// `key`'s draft was read, with the `model` it is for, as `asked` at that moment.
    /// `holds`: something is unsent in it.
    /// What the person changed since counts more, and so does what the daemon has not
    /// confirmed.
    pub(super) fn model_read(
        &mut self,
        key: &DraftKey,
        model: Option<DraftModelDto>,
        holds: bool,
        asked: u64,
        cx: &mut Context<Self>,
    ) {
        if key.chat_id.is_some() {
            return;
        }
        let shown = self.draft.as_ref() == Some(key);
        let opened = !shown || self.draft_reading.is_some() || self.draft_unknown;
        let place = Place::Draft(key.clone());
        let outside = self.from_outside();
        let record = self.kept_models.records.entry(place).or_default();
        if record.is_owed() || record.changed > asked {
            if record.saved == Saved::Unread {
                record.saved = Saved::Due;
            }
            return;
        }
        let words_for = match model {
            Some(model) if model.id.is_empty() => WordsFor::Undecided,
            Some(model) => WordsFor::Model(match record.words_for.model() {
                Some(own) if own.id == model.id => own.clone().told(&model.state),
                _ => OwnModel::kept(model),
            }),
            // A pick over a box that is still empty is no draft's yet.
            None if !opened && !holds => return,
            // Picked while the draft couldn't be read: it was never told.
            None if record.saved == Saved::Unread && record.words_for.model().is_some() => {
                record.saved = Saved::Due;
                return;
            }
            // Nor is one under a text from outside.
            None if outside && record.saved != Saved::Unread => return,
            None => WordsFor::Nobody,
        };
        record.saved = Saved::As(words_for.said().map(str::to_string), None);
        if record.words_for != words_for {
            record.words_for = words_for;
            if shown {
                self.own_model_changed(cx);
            }
        }
    }

    pub(super) fn own_model_changed(&mut self, cx: &mut Context<Self>) {
        self.folder_pair_follows();
        self.refresh_options(cx);
        self.follow_model_options(cx);
        self.model_may_have_come(cx);
        self.release_held(cx);
        cx.notify();
    }

    /// The models changed, or the new chat is back: the daemon says once more
    /// whether the one its draft is for is offered. Another Hermes connection can
    /// have one of the same id.
    pub(super) fn ask_kept_model(&mut self, cx: &mut Context<Self>) {
        self.ask_folder_again(cx);
        let Some(key) = self.draft.clone().filter(|key| key.chat_id.is_none()) else {
            return;
        };
        let place = Place::Draft(key);
        let record = self.kept_models.records.get(&place);
        let (Place::Draft(key), Some(_)) = (&place, record.and_then(|r| r.words_for.model()))
        else {
            return;
        };
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: None,
            folder_id: key.folder_id.clone(),
            ..Default::default()
        });
        let scope = self.scope;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(Draft {
                model: Some(model), ..
            }) = call.await
            else {
                return;
            };
            let _ = this.update(cx, |s, cx| {
                let record = (s.kept_models.records.get_mut(&place)).filter(|_| s.scope == scope);
                let Some(record) = record.filter(|record| !record.is_owed()) else {
                    return;
                };
                if let WordsFor::Model(own) = &mut record.words_for
                    && own.id == model.id
                {
                    let told = own.clone().told(&model.state);
                    if *own != told {
                        *own = told;
                        s.own_model_changed(cx);
                    }
                }
            });
        })
        .detach();
    }

    // ── What is saved ──────────────────────────────────────────────────

    /// What `key`'s stored draft is for. New Chat's holds the words from outside while
    /// they are in front of an empty one.
    pub(super) fn draft_is_for(&self, key: &DraftKey) -> &WordsFor {
        let place = match *key == NEW_CHAT && self.outside_is_the_draft() {
            true => Place::Outside,
            false => Place::Draft(key.clone()),
        };
        let record = self.kept_models.records.get(&place);
        record.map_or(&WordsFor::Nobody, |record| &record.words_for)
    }

    /// The model that goes along as words or files of `key`'s draft are saved. None
    /// where that can't be said, the chat has one of its own, or nobody's goes with
    /// nothing. `holds`: the save doesn't empty them.
    pub(super) fn draft_model(&self, key: &DraftKey, holds: bool) -> Option<String> {
        let record = (self.kept_models.records).get(&Place::Draft(key.clone()))?;
        let id = self.draft_is_for(key).said()?;
        let known = record.saved != Saved::Unread;
        (!id.is_empty() || known && holds).then(|| id.to_string())
    }

    /// After every change: the daemon is told of a model that its draft isn't stored
    /// with.
    pub(super) fn keep_new_chats_model(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.draft.clone().filter(|key| key.chat_id.is_none()) else {
            return;
        };
        let read = match self.from_outside() {
            true => self.aside_is_read(),
            false => !self.draft_unknown,
        };
        if self.temporary || self.draft_reading.is_some() || !read {
            return;
        }
        let is_for = self.draft_is_for(&key).said().map(str::to_string);
        let record = self.kept_models.records.get(&Place::Draft(key.clone()));
        let due = match record.map(|record| &record.saved) {
            None | Some(Saved::Unread) => false,
            Some(Saved::Due) => true,
            Some(Saved::As(what, _)) => *what != is_for,
        };
        if due {
            self.save_model(key, cx);
        }
    }

    fn save_model(&mut self, key: DraftKey, cx: &mut Context<Self>) {
        let is_for = self.draft_is_for(&key).said().map(str::to_string);
        self.kept_models.clock += 1;
        let save = self.kept_models.clock;
        let place = Place::Draft(key.clone());
        let unsure = self.is_unsure_of_drafts();
        let Some(record) = self.kept_models.records.get_mut(&place) else {
            return;
        };
        // It is owed until it is sure which drafts there are ([`same_drafts`]).
        if unsure {
            record.saved = Saved::Due;
            return;
        }
        let Some(id) = is_for else {
            record.saved = Saved::As(None, None);
            return;
        };
        record.saved = Saved::As(Some(id.clone()), Some(save));
        let call = self.model_call(&key, id);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, _| match result {
                Ok(_) => {
                    if let Some(record) = s.kept_models.records.get_mut(&place)
                        && let Saved::As(_, out) = &mut record.saved
                        && *out == Some(save)
                    {
                        *out = None;
                    }
                }
                Err(e) => log::warn!("drafts.save: {e}"),
            });
        })
        .detach();
    }

    /// The new chats' drafts whose model the daemon may not have.
    pub(super) fn owed_models(&self) -> Vec<DraftKey> {
        let records = self.kept_models.records.iter();
        records
            .filter(|(_, record)| record.is_owed())
            .filter_map(|(place, _)| match place {
                Place::Draft(key) => Some(key.clone()),
                _ => None,
            })
            .collect()
    }

    /// Whether the person chose a model for `key`'s draft after that moment
    /// ([`Self::models_now`]).
    pub(super) fn chosen_since(&self, key: &DraftKey, asked: u64) -> bool {
        let record = (self.kept_models.records).get(&Place::Draft(key.clone()));
        record.is_some_and(|record| record.changed > asked && record.words_for.model().is_some())
    }

    /// `key`'s draft, just read, is `words_for`: that was left with its account.
    pub(super) fn left_model_is_back(
        &mut self,
        key: &DraftKey,
        words_for: WordsFor,
        cx: &mut Context<Self>,
    ) {
        if self.draft_is_for(key).said() == words_for.said() {
            return;
        }
        let place = Place::Draft(key.clone());
        self.kept_models.change(place, words_for).saved = Saved::Due;
        self.save_model(key.clone(), cx);
        if self.draft.as_ref() == Some(key) {
            self.own_model_changed(cx);
        }
    }

    /// Asks once more for the model `key`'s draft is to be for.
    pub(super) fn save_model_again(&mut self, key: &DraftKey, cx: &mut Context<Self>) {
        if self.owed_models().contains(key) {
            self.save_model(key.clone(), cx);
        }
    }

    pub(super) fn save_owed_models(&mut self, cx: &mut Context<Self>) {
        for key in self.owed_models() {
            self.save_model(key, cx);
        }
    }

    /// The app quits: the choices the daemon has not confirmed, that there is none
    /// any more included.
    pub(super) fn save_models_on_quit(
        &self,
    ) -> Vec<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        use futures::FutureExt as _;
        let owed = self.owed_models().into_iter();
        owed.filter_map(|key| {
            let id = self.draft_is_for(&key).said()?.to_string();
            let call = self.model_call(&key, id);
            Some(async move { call.await.map(|_| ()) }.boxed())
        })
        .collect()
    }

    fn model_call(
        &self,
        key: &DraftKey,
        id: String,
    ) -> impl Future<Output = Result<Draft, RpcError>> + Send + 'static + use<> {
        self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: None,
            folder_id: key.folder_id.clone(),
            text: None,
            mentions: None,
            items: None,
            model: Some(id),
            account: self.accounts.in_charge.clone(),
            returned: None,
            ..Default::default()
        })
    }
}

impl OwnModel {
    /// One that a stored draft is for.
    fn kept(model: DraftModelDto) -> Self {
        let said = Said::first(&model.state);
        Self {
            id: model.id,
            from: ModelFrom::Kept,
            said,
        }
    }

    /// It, as the daemon says of it now. Being looked for, one that was offered is still.
    fn told(mut self, state: &str) -> Self {
        let now = Said::first(state);
        if now != Said::Looking || self.said == Said::Gone {
            self.said = now;
        }
        self
    }
}

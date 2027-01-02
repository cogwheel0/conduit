//! The open edits of the chats, for whoever typed them.

use std::collections::{HashMap, HashSet};

use gpui_kit::{App, Context};

use super::ChatStore;
use crate::stores::unsaved::{Typist, goes_with, is_gone, is_of};

/// The edits open in each chat, by chat id, kept while another chat is
/// shown: a chat opened again gets them back. When another account takes charge
/// they wait for theirs ([`held_edits_follow`]).
#[derive(Default)]
pub struct HeldEdits {
    pub(super) edits: HashMap<String, Edits>,
    /// Who types now, once known.
    typist: Option<Typist>,
    others: HashMap<Typist, HashMap<String, Edits>>,
    /// Bumped by each account change: a store made before it (one still
    /// open, or a save still out) holds nothing for the account now in
    /// charge.
    pub(super) epoch: u64,
    /// The ones before in which the same person typed: a chat open since then is theirs.
    earlier: HashSet<u64>,
    /// Those of who may come back.
    left: HashMap<Typist, HashSet<u64>>,
}

impl gpui_kit::Global for HeldEdits {}

impl HeldEdits {
    /// Whether a store made in `epoch` is of who types now.
    pub(super) fn takes(&self, epoch: u64) -> bool {
        epoch == self.epoch || self.earlier.contains(&epoch)
    }

    fn start_over(&mut self) {
        self.earlier.clear();
        self.epoch += 1;
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Edits {
    answer: Option<String>,
    answer_target: Option<String>,
    answer_original: Option<String>,
    answer_draft: Option<String>,
    answer_caret: Option<EditCaret>,
    /// The words of a save that is out.
    answer_saving: Option<String>,
    question: Option<(String, String)>,
    parked_questions: HashMap<String, String>,
    question_originals: HashMap<String, String>,
    question_carets: HashMap<String, EditCaret>,
}

/// The cursor or the selection in an edit's field, in bytes of its words.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct EditCaret {
    pub range: std::ops::Range<usize>,
    /// The cursor is at the selection's start.
    pub reversed: bool,
}

impl Edits {
    /// The words that aren't saved, by message: others than its field opened with, and not
    /// on their way.
    fn typed(&self) -> impl Iterator<Item = (&String, &String)> {
        let answer = (self.answer.as_ref()).zip(self.answer_draft.as_ref());
        let answer = answer.filter(|(_, draft)| {
            let draft = Some(*draft);
            draft != self.answer_original.as_ref() && draft != self.answer_saving.as_ref()
        });
        let open = self.question.iter().map(|(key, text)| (key, text));
        let questions = open.chain(&self.parked_questions);
        questions
            .filter(|(key, text)| self.question_originals.get(*key) != Some(text))
            .chain(answer)
    }

    /// These, and what `older` ones of the same chat have beside them. A question opens again
    /// once the newer one is done with; of answers there is one field.
    fn over(mut self, mut older: Self) -> Self {
        let types = |edits: &Self| {
            let answer = edits.answer.as_ref();
            edits.typed().any(|(key, _)| Some(key) == answer)
        };
        if self.answer.is_none() || (types(&older) && !types(&self)) {
            self.answer = older.answer.take();
            self.answer_target = older.answer_target.take();
            self.answer_original = older.answer_original.take();
            self.answer_draft = older.answer_draft.take();
            self.answer_caret = older.answer_caret.take();
            self.answer_saving = older.answer_saving.take();
        }
        let has = |edits: &Self, key: &String| {
            edits.parked_questions.contains_key(key)
                || edits.question.as_ref().is_some_and(|(open, _)| open == key)
        };
        let typed: HashSet<String> = older.typed().map(|(key, _)| key.clone()).collect();
        let open = older.question.take();
        for (key, text) in open.into_iter().chain(older.parked_questions) {
            if has(&self, &key) || (self.question.is_some() && !typed.contains(&key)) {
                continue;
            }
            if let Some(original) = older.question_originals.remove(&key) {
                self.question_originals.insert(key.clone(), original);
            }
            if let Some(caret) = older.question_carets.remove(&key) {
                self.question_carets.insert(key.clone(), caret);
            }
            match &self.question {
                None => self.question = Some((key, text)),
                Some(_) => drop(self.parked_questions.insert(key, text)),
            }
        }
        self
    }
}

/// `newer` take the place of `edits`' of the same chats, with what those have beside them.
fn put_over(edits: &mut HashMap<String, Edits>, newer: HashMap<String, Edits>) {
    for (chat, newer) in newer {
        let both = match edits.remove(&chat) {
            Some(older) => newer.over(older),
            None => newer,
        };
        edits.insert(chat, both);
    }
}

impl ChatStore {
    /// Opens the fields of `edits`.
    pub(super) fn open_edits(&mut self, edits: Edits) {
        self.editing_answer = edits.answer;
        self.answer_target = edits.answer_target;
        self.answer_original = edits.answer_original;
        self.answer_draft = edits.answer_draft;
        self.answer_caret = edits.answer_caret;
        self.question_edit = edits.question;
        self.parked_questions = edits.parked_questions;
        self.question_originals = edits.question_originals;
        self.question_carets = edits.question_carets;
    }

    fn open_now(&self) -> Edits {
        Edits {
            answer: self.editing_answer.clone(),
            answer_target: self.answer_target.clone(),
            answer_original: self.answer_original.clone(),
            answer_draft: self.answer_draft.clone(),
            answer_caret: self.answer_caret.clone(),
            answer_saving: self.saving_answer.clone(),
            question: self.question_edit.clone(),
            parked_questions: self.parked_questions.clone(),
            question_originals: self.question_originals.clone(),
            question_carets: self.question_carets.clone(),
        }
    }

    /// Keeps this chat's open edits for when it is opened again: a chat's
    /// store is made anew each time it is shown.
    pub(super) fn hold_edits(&self, cx: &mut App) {
        let open = self.open_now();
        let held = cx.default_global::<HeldEdits>();
        // Made under an account no longer in charge: nothing of it is kept.
        if !held.takes(self.held_epoch) {
            return;
        }
        if open == Edits::default() {
            held.edits.remove(&self.chat_id);
        } else {
            held.edits.insert(self.chat_id.clone(), open);
        }
    }

    /// It can be known by now who types: what waited for them in this chat is open too, and
    /// what was typed here meanwhile is kept.
    pub fn meet_held_edits(&mut self, cx: &mut Context<Self>) {
        let held = cx.try_global::<HeldEdits>();
        let Some(held) = held.filter(|held| held.takes(self.held_epoch)) else {
            return;
        };
        let kept = held.edits.get(&self.chat_id).cloned().unwrap_or_default();
        let open = self.open_now();
        if kept == open {
            return;
        }
        let both = open.clone().over(kept);
        if both != open {
            self.open_edits(both);
            cx.notify();
        }
        self.hold_edits(cx);
    }
}

/// The save of `text` as the answer edited in `chat` ended, also where no store of that chat
/// is there to hear it: refused, the words count again; `landed`, they are saved.
pub(super) fn answer_saved(chat: &str, text: &str, landed: bool, cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    let all = held.others.values_mut().chain([&mut held.edits]);
    for edits in all.filter_map(|edits| edits.get_mut(chat)) {
        if edits
            .answer_saving
            .take_if(|saving| saving == text)
            .is_some()
            && landed
        {
            edits.answer_original = Some(text.to_string());
        }
    }
}

/// `now` types from now on. Whether that is somebody else: the open edits of who typed before
/// wait for them, and no store made before writes one back until they are.
pub fn held_edits_follow(now: Typist, cx: &mut App) -> bool {
    let typist = cx.default_global::<HeldEdits>().typist.clone();
    let is_gone = typist.is_some_and(|typist| is_gone(&typist, cx));
    let held = cx.default_global::<HeldEdits>();
    let another = held.typist.as_ref().is_some_and(|was| was.is_another(&now));
    if another && let Some(was) = held.typist.take() {
        let edits = std::mem::take(&mut held.edits);
        let mut epochs = std::mem::take(&mut held.earlier);
        epochs.insert(held.epoch);
        if !is_gone {
            put_over(held.others.entry(was.clone()).or_default(), edits);
            held.left.entry(was).or_default().extend(epochs);
        }
        held.start_over();
    }
    if let Some(mut waiting) = held.others.remove(&now) {
        put_over(&mut waiting, std::mem::take(&mut held.edits));
        held.edits = waiting;
    }
    held.earlier
        .extend(held.left.remove(&now).unwrap_or_default());
    if another || held.typist.is_none() || now.person.is_some() {
        held.typist = Some(now);
    }
    another
}

/// Whether an open edit holds words of `scope` that aren't saved, or of anybody's.
pub fn holds_typed_edits(scope: Option<&str>, cx: &App) -> bool {
    !typed_edits(scope, cx).is_empty()
}

/// Those words, each by its chat and message.
pub fn typed_edits(scope: Option<&str>, cx: &App) -> Vec<[String; 3]> {
    let Some(held) = cx.try_global::<HeldEdits>() else {
        return vec![];
    };
    let now = held.typist.as_ref().and_then(|t| t.scope.as_deref());
    let others = held.others.iter();
    let all = others
        .map(|(typist, edits)| (typist.scope.as_deref(), edits))
        .chain([(now, &held.edits)]);
    all.filter(|(of, _)| is_of(*of, scope, cx))
        .flat_map(|(_, edits)| edits)
        .flat_map(|(chat, edits)| {
            let typed = edits.typed();
            typed.map(move |(key, text)| [chat, key, text].map(String::clone))
        })
        .collect()
}

/// `account` was signed out of, or every one (None).
pub fn forget_edits_of(account: Option<&str>, cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    let goes = |typist: &Typist| goes_with(typist.scope.as_deref(), account);
    held.others.retain(|typist, _| !goes(typist));
    held.left.retain(|typist, _| !goes(typist));
    if held.typist.as_ref().is_some_and(goes) {
        forget_held_edits(cx);
    }
}

/// Who typed as `before` is known as `now`: what waits is theirs.
pub fn name_edits_of(before: &Typist, now: &Typist, cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    if let Some(edits) = held.others.remove(before) {
        put_over(held.others.entry(now.clone()).or_default(), edits);
    }
    if let Some(epochs) = held.left.remove(before) {
        held.left.entry(now.clone()).or_default().extend(epochs);
    }
}

/// Nobody gets back what `gone` typed.
pub fn forget_edits_by(gone: &Typist, cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    held.others.remove(gone);
    held.left.remove(gone);
}

/// Chats `gone` were deleted: nobody gets back to what is open in them.
pub fn forget_edits_in(gone: &[String], cx: &mut App) {
    let edits = &mut cx.default_global::<HeldEdits>().edits;
    edits.retain(|chat, _| !gone.contains(chat));
}

/// The data the open edits are of is gone: none carries over, and no
/// store made before writes one back.
pub fn forget_held_edits(cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    held.edits.clear();
    held.start_over();
}

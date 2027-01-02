//! The Open WebUI account's memories and its Memory switch (`memories.*`), kept on
//! its server. A change is shown at once, over what the daemon last said. Refused,
//! it is gone again and said, and the words of a memory are kept for its editor
//! ([`MemoriesStore::take_refused`]), also while Settings is closed.

use std::collections::{HashMap, HashSet, VecDeque};

use conduit_daemon::RpcError;
use conduit_protocol::{
    MemoryDto, MemoryEdit, MemoryList, MemoryRef, MemoryToggle, NoParams, methods,
};
use futures::FutureExt as _;
use futures::future::BoxFuture;
use gpui_kit::{App, AsyncApp, Context, WeakEntity};

use super::Stores;
use super::accounts::InSession;
use super::rpc::{Rpc, was_written};

type Answer = BoxFuture<'static, Result<MemoryList, RpcError>>;

/// Where the list stands.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Reading {
    #[default]
    Said,
    /// Asked for once more after it couldn't be read.
    Again,
    Failed,
}

/// What the server refused last.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    Switch,
    List(Tried),
}

/// What the list was asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tried {
    Add,
    Edit,
    Delete,
    Clear,
}

#[derive(Clone, Debug, PartialEq)]
enum What {
    Switch(bool),
    /// A new memory, shown under an id of its own until it has one.
    Add {
        shown_as: String,
        edit: MemoryEdit,
    },
    Update(MemoryEdit),
    Delete(String),
    Clear,
}

struct Change {
    number: u64,
    what: What,
    /// The ids the daemon had listed as it was asked for.
    known: HashSet<String>,
}

pub struct MemoriesStore {
    rpc: Rpc,
    /// What the daemon last said.
    confirmed: Option<MemoryList>,
    /// The changes not answered yet, in order.
    changes: Vec<Change>,
    /// `confirmed` with `changes` over it: what is shown.
    list: Option<MemoryList>,
    /// The changes still to be sent. One goes out at a time: each answer is the whole
    /// list, and a memory that is still being added has no id to change it by.
    waiting: VecDeque<u64>,
    sending: bool,
    /// The daemon's ids of memories added here, by the ones they were shown under.
    made: HashMap<String, String>,
    /// The words the server refused, the oldest first.
    refused: VecDeque<MemoryEdit>,
    /// The last change was refused: said beside what it was, until the next one or
    /// until the page is left.
    pub failed: Option<Refused>,
    pub reading: Reading,
    fetch_round: u64,
    account_round: u64,
    session: Option<InSession>,
    last: u64,
}

impl MemoriesStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            confirmed: None,
            changes: vec![],
            list: None,
            waiting: VecDeque::new(),
            sending: false,
            made: HashMap::new(),
            refused: VecDeque::new(),
            failed: None,
            reading: Reading::Said,
            fetch_round: 0,
            account_round: 0,
            session: None,
            last: 0,
        }
    }

    /// The memories as shown; none until they were read.
    pub fn list(&self) -> Option<&MemoryList> {
        self.list.as_ref()
    }

    /// Every change is answered.
    #[cfg(all(target_os = "macos", feature = "harness"))]
    pub fn is_settled(&self) -> bool {
        self.changes.is_empty()
    }

    /// The oldest words the server refused, for an editor to show again.
    pub fn take_refused(&mut self) -> Option<MemoryEdit> {
        self.refused.pop_front()
    }

    /// Whose memories these are, for [`Self::keep`].
    pub fn account(&self) -> u64 {
        self.account_round
    }

    /// Refused words whose editor closed with its window, while it is still
    /// `account`'s turn.
    pub fn keep(&mut self, words: MemoryEdit, account: u64) {
        if self.account_round == account {
            self.refused.push_front(words);
        }
    }

    /// The page that says what was refused is left.
    pub fn left(&mut self) {
        self.failed = None;
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        if self.reading == Reading::Failed {
            self.reading = Reading::Again;
        }
        self.fetch_round += 1;
        let (round, account) = (self.fetch_round, self.account_round);
        let call = self.rpc.call::<methods::MemoriesList>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.fetch_round != round || s.account_round != account {
                    return;
                }
                match result {
                    Ok(list) => s.said(list),
                    Err(e) => {
                        log::warn!("memories.list: {e}");
                        if s.confirmed.is_none() {
                            s.reading = Reading::Failed;
                        }
                    }
                }
                s.show(cx);
            });
        })
        .detach();
        cx.notify();
    }

    fn said(&mut self, list: MemoryList) {
        self.confirmed = Some(list);
        self.reading = Reading::Said;
    }

    pub fn set_enabled(&mut self, on: bool, cx: &mut Context<Self>) {
        self.queue(What::Switch(on), cx);
    }

    /// Adds `edit` (no id), or saves it over the memory it names.
    pub fn save(&mut self, edit: MemoryEdit, cx: &mut Context<Self>) {
        let what = if edit.id.is_some() {
            What::Update(edit)
        } else {
            let shown_as = format!("local:{}", self.last + 1);
            What::Add { shown_as, edit }
        };
        self.queue(what, cx);
    }

    pub fn delete(&mut self, id: String, cx: &mut Context<Self>) {
        self.queue(What::Delete(id), cx);
    }

    pub fn clear(&mut self, cx: &mut Context<Self>) {
        self.queue(What::Clear, cx);
    }

    fn queue(&mut self, what: What, cx: &mut Context<Self>) {
        let number = self.ask(what, cx);
        self.waiting.push_back(number);
        self.send_next(cx);
    }

    fn ask(&mut self, what: What, cx: &mut Context<Self>) -> u64 {
        self.last += 1;
        self.failed = None;
        let said = self.confirmed.iter().flat_map(|l| &l.items);
        self.changes.push(Change {
            number: self.last,
            what,
            known: said.map(|m| m.id.clone()).collect(),
        });
        self.show(cx);
        self.last
    }

    fn send_next(&mut self, cx: &mut Context<Self>) {
        while !self.sending {
            let Some(number) = self.waiting.pop_front() else {
                return;
            };
            let Some(change) = self.changes.iter_mut().find(|c| c.number == number) else {
                continue;
            };
            // As it goes out: the one memory more in the answer is the one added.
            if let Some(list) = &self.confirmed {
                change.known = list.items.iter().map(|m| m.id.clone()).collect();
            }
            let what = change.what.clone();
            let id = |shown: &str| -> Option<String> {
                match self.made.get(shown) {
                    Some(id) => Some(id.clone()),
                    None => (!shown.starts_with("local:")).then(|| shown.to_string()),
                }
            };
            let call = match &what {
                What::Switch(on) => self
                    .rpc
                    .call::<methods::MemoriesSetEnabled>(&MemoryToggle { enabled: *on })
                    .boxed(),
                What::Add { edit, .. } => self.rpc.call::<methods::MemoriesAdd>(edit).boxed(),
                What::Clear => self.rpc.call::<methods::MemoriesClear>(&NoParams).boxed(),
                What::Update(edit) => match id(edit.id.as_deref().unwrap_or_default()) {
                    Some(id) => self
                        .rpc
                        .call::<methods::MemoriesUpdate>(&MemoryEdit {
                            id: Some(id),
                            ..edit.clone()
                        })
                        .boxed(),
                    // Never added: its words are.
                    None => {
                        self.refuse(number, cx);
                        continue;
                    }
                },
                What::Delete(shown) => match id(shown) {
                    Some(id) => self
                        .rpc
                        .call::<methods::MemoriesDelete>(&MemoryRef { id })
                        .boxed(),
                    None => {
                        self.changes.retain(|c| c.number != number);
                        self.show(cx);
                        continue;
                    }
                },
            };
            self.sending = true;
            self.send(number, call, cx);
        }
    }

    fn send(&mut self, number: u64, call: Answer, cx: &mut Context<Self>) {
        let account = self.account_round;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.account_round == account {
                    s.answered(number, result, cx);
                }
            });
        })
        .detach();
    }

    fn answered(
        &mut self,
        number: u64,
        result: Result<MemoryList, RpcError>,
        cx: &mut Context<Self>,
    ) {
        self.sending = false;
        match result {
            Ok(list) => {
                self.name(number, &list);
                self.changes.retain(|c| c.number != number);
                self.said(list);
                // A read that started before this answers with the list from before it.
                self.fetch_round += 1;
            }
            // The server has it, and only the list couldn't be read.
            Err(e) if was_written(&e) => {
                if let Some(at) = self.changes.iter().position(|c| c.number == number) {
                    let change = self.changes.remove(at);
                    if let Some(list) = self.confirmed.as_mut() {
                        lay_over(list, &change, &self.made);
                    }
                }
                self.refresh(cx);
            }
            Err(e) => {
                log::warn!("memories: {e}");
                self.refuse(number, cx);
            }
        }
        self.show(cx);
        self.send_next(cx);
    }

    /// The memory that change `number` added is the one more in `list`.
    fn name(&mut self, number: u64, list: &MemoryList) {
        let Some(change) = self.changes.iter().find(|c| c.number == number) else {
            return;
        };
        if let What::Add { shown_as, .. } = &change.what {
            let mut new = list.items.iter().filter(|m| !change.known.contains(&m.id));
            if let (Some(m), None) = (new.next(), new.next()) {
                self.made.insert(shown_as.clone(), m.id.clone());
            }
        }
    }

    fn refuse(&mut self, number: u64, cx: &mut Context<Self>) {
        let Some(at) = self.changes.iter().position(|c| c.number == number) else {
            return;
        };
        let what = self.changes.remove(at).what;
        let tried = match &what {
            What::Switch(_) => None,
            What::Add { .. } => Some(Tried::Add),
            What::Update(_) => Some(Tried::Edit),
            What::Delete(_) => Some(Tried::Delete),
            What::Clear => Some(Tried::Clear),
        };
        if let Some(tried) = tried {
            self.failed = Some(Refused::List(tried));
        } else if !(self.changes.iter()).any(|c| matches!(c.what, What::Switch(_))) {
            // Pressed again since, it ends as that press does.
            self.failed = Some(Refused::Switch);
        }
        match what {
            What::Add { edit, .. } => self.refused.push_back(edit),
            What::Update(mut edit) => {
                // Of a memory that is there no more, they are a new one's.
                let id = edit
                    .id
                    .take()
                    .map(|id| self.made.get(&id).cloned().unwrap_or(id));
                edit.id = id.filter(|id| !id.starts_with("local:"));
                self.refused.push_back(edit);
            }
            _ => {}
        }
        self.show(cx);
    }

    fn show(&mut self, cx: &mut Context<Self>) {
        self.list = self.confirmed.clone().map(|list| {
            self.changes.iter().fold(list, |mut list, change| {
                lay_over(&mut list, change, &self.made);
                list
            })
        });
        cx.notify();
    }

    /// Another account's from now on, or another session of it: nothing of the last
    /// one's stays.
    fn follow(&mut self, session: InSession, cx: &mut Context<Self>) {
        if self.session.as_ref().is_none_or(|before| before.lasts(cx)) {
            self.session = Some(session);
            return;
        }
        *self = Self {
            account_round: self.account_round + 1,
            fetch_round: self.fetch_round,
            last: self.last,
            session: Some(session),
            ..Self::new(self.rpc.clone())
        };
        cx.notify();
    }
}

fn lay_over(list: &mut MemoryList, change: &Change, made: &HashMap<String, String>) {
    let is = |m: &MemoryDto, id: &str| m.id == id || made.get(id) == Some(&m.id);
    // First in the list, where the server puts what changed last.
    let now = chrono::Utc::now().timestamp();
    let latest = |list: &MemoryList| list.items.iter().map(|m| m.updated_at).max();
    let first = latest(list).map_or(now, |last| now.max(last + 1));
    match &change.what {
        What::Switch(on) => list.enabled = *on,
        What::Clear => list.items.clear(),
        What::Delete(id) => list.items.retain(|m| !is(m, id)),
        What::Add { shown_as, edit } => {
            // A list read meanwhile can have it already, under an id that the changes
            // after this one don't know: it keeps its own until this is answered.
            let is_it = |m: &MemoryDto| {
                m.content == edit.content
                    && !change.known.contains(&m.id)
                    && !m.id.starts_with("local:")
                    && !made.values().any(|id| *id == m.id)
            };
            let memory = match list.items.iter().position(is_it) {
                Some(at) => MemoryDto {
                    id: shown_as.clone(),
                    ..list.items.remove(at)
                },
                None => MemoryDto {
                    id: shown_as.clone(),
                    content: edit.content.clone(),
                    r#type: edit.r#type.clone().or_else(|| Some("user".into())),
                    path: edit.path.clone().filter(|p| !p.is_empty()),
                    updated_at: first,
                },
            };
            list.items.insert(0, memory);
        }
        What::Update(edit) => {
            let id = edit.id.as_deref().unwrap_or_default();
            if let Some(at) = list.items.iter().position(|m| is(m, id)) {
                let mut memory = list.items.remove(at);
                memory.content.clone_from(&edit.content);
                if edit.r#type.is_some() {
                    memory.r#type.clone_from(&edit.r#type);
                }
                if let Some(path) = &edit.path {
                    memory.path = Some(path.clone()).filter(|p| !p.is_empty());
                }
                memory.updated_at = first;
                list.items.insert(0, memory);
            }
        }
    }
}

/// Follows the account for `stores.memories`.
pub fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.memories.clone();
    cx.observe(&stores.accounts, move |accounts, cx| {
        let session = InSession::now(&accounts, cx);
        s.update(cx, |s, cx| s.follow(session, cx));
    })
    .detach();
}

#[cfg(test)]
mod tests;

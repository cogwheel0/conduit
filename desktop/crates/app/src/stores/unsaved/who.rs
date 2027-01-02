//! Who types: the account in charge, and the person signed in to it.
//!
//! Right after a sign-in the list can still name the last person. So it is another sign-in
//! (the daemon's word for it) that is looked at, and the account's stored drafts tell whether
//! it is the same person's, as [`crate::stores::whose`] goes by. Until they were read nobody
//! is named. Where they tell of another one, or nothing tells, a name counts once it isn't
//! the last person's.

use std::collections::HashMap;

use conduit_protocol::{AccountSummary, AccountUser};
use gpui_kit::{App, Entity};

use super::{account_id, goes_with_them, is_here, named_now};
use crate::stores::accounts::AccountsStore;
use crate::stores::composer::DraftsRead;

#[derive(Clone, Debug, Default)]
pub struct Typist {
    /// As [`AccountsStore::scope_key`].
    pub scope: Option<String>,
    /// None while it isn't known.
    pub person: Option<String>,
    /// The sign-in somebody came by who isn't known yet.
    pub sitting: Option<String>,
    /// The sign-in it is now, known or not. Somebody known is the same in each.
    pub(super) word: Option<String>,
}

impl Typist {
    fn key(&self) -> [&Option<String>; 3] {
        [&self.scope, &self.person, &self.sitting]
    }
}

impl PartialEq for Typist {
    fn eq(&self, other: &Self) -> bool {
        self.key() == other.key()
    }
}

impl Eq for Typist {}

impl std::hash::Hash for Typist {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.key().hash(state);
    }
}

impl Typist {
    pub fn of(scope: Option<String>, person: Option<String>) -> Self {
        Self {
            scope,
            person,
            ..Self::default()
        }
    }

    pub fn now(accounts: &AccountsStore, cx: &App) -> Self {
        look(accounts, cx).0
    }

    /// Who types in the Open WebUI account in use, which can stand beside a LibreChat one that
    /// has the chats.
    pub fn in_open_web_ui(accounts: &AccountsStore, cx: &App) -> Self {
        let (active, now) = (accounts.active_in_session(), Self::now(accounts, cx));
        if now.scope == active {
            return now;
        }
        // No sign-in to it is told of meanwhile, and a name can be the last person's: who wasn't
        // known isn't now.
        let mut unknown = accounts.who.unknown.iter();
        if let Some(unknown) = unknown.find(|u| u.scope == active && u.sitting.is_some()) {
            return unknown.clone();
        }
        Self::of(active, accounts.active().and_then(person))
    }

    /// Who has the chats, and [`Self::in_open_web_ui`]: with LibreChat in charge they are two.
    pub fn both(accounts: &AccountsStore, cx: &App) -> [Self; 2] {
        [Self::now(accounts, cx), Self::in_open_web_ui(accounts, cx)]
    }

    /// Nothing of one is the other's. A person not known yet is nobody else, but for one
    /// that came by another sign-in, before or after.
    pub fn is_another(&self, now: &Self) -> bool {
        let signed_in = (self.word.as_ref().zip(now.word.as_ref())).is_some_and(|(a, b)| a != b);
        self.scope != now.scope
            || match (&self.person, &now.person) {
                (Some(was), Some(now)) => was != now,
                (Some(_), None) => now.sitting.is_some(),
                (None, Some(_)) => signed_in,
                (None, None) => signed_in || self.sitting != now.sitting,
            }
    }
}

/// Who `account` is, as the list names them. It has no id for the person.
pub fn person(account: &AccountSummary) -> Option<String> {
    named(account.user.as_ref()?)
}

fn named(user: &AccountUser) -> Option<String> {
    let email = user.email.as_ref().map(|email| email.to_lowercase());
    email.or_else(|| user.name.clone())
}

/// The last person who was known to have an account, or to have come.
#[derive(Clone, Debug, PartialEq)]
struct Last {
    /// The daemon's word for the sign-in.
    word: String,
    name: Option<String>,
    /// [`DraftsRead::person_of`] the account.
    turns: u64,
    /// The stored drafts were read in it: they tell of the next one.
    read: bool,
    /// The name is theirs, and not maybe the last person's.
    is_named: bool,
}

/// Who types, as the accounts told it last.
#[derive(Default)]
pub struct Who {
    typist: Option<Typist>,
    of: HashMap<String, Last>,
    /// Those who weren't known, until they are, or another sign-in came to their account.
    unknown: Vec<Typist>,
}

fn look(accounts: &AccountsStore, cx: &App) -> (Typist, Option<Last>) {
    let scope = accounts.scope_in_session();
    let who = &accounts.who;
    let of = |person: Option<String>, sitting: Option<String>| Typist {
        scope: scope.clone(),
        person,
        sitting,
        word: accounts.list.as_ref().map(|list| list.in_charge.clone()),
    };
    let Some(in_charge) = &scope else {
        return (of(None, None), None);
    };
    let Some(list) = &accounts.list else {
        // Read again: whoever was there is, until it says otherwise.
        let before = who.typist.clone().filter(|t| t.scope == scope);
        return (before.unwrap_or_else(|| of(None, None)), None);
    };
    let id = account_id(in_charge);
    let open_web_ui = (accounts.active()).and_then(|a| Some((&a.id, a.user.as_ref()?)));
    let libre_chat = accounts.libre_chat_accounts().iter();
    let name = (libre_chat.filter_map(|a| Some((&a.id, a.user.as_ref()?))))
        .chain(open_web_ui)
        .find(|(of, _)| *of == id)
        .and_then(|(_, user)| named(user));
    // LibreChat's has one person, and no drafts that tell.
    if accounts.is_libre_chat(id) {
        return (of(name, None), None);
    }
    let now = Last {
        word: list.in_charge.clone(),
        name: name.clone(),
        turns: DraftsRead::person_of(Some(id), cx),
        read: DraftsRead::read_in(id, &list.in_charge, cx).is_some(),
        is_named: true,
    };
    let unnamed = || of(None, Some(list.in_charge.clone()));
    let Some(last) = who.of.get(in_charge) else {
        return (of(name, None), Some(now));
    };
    let is_same = if last.word == now.word {
        now.turns == last.turns
    } else if last.read && !now.read {
        return (unnamed(), None);
    } else {
        last.read && now.turns == last.turns
    };
    let another = Last {
        is_named: name.is_some() && name != last.name,
        ..now.clone()
    };
    let now = match is_same {
        // Renamed in the same sign-in: the name before was the last person's, or wasn't known.
        true if last.word == now.word && name != last.name => now,
        true => Last {
            name: last.name.clone(),
            is_named: last.is_named,
            read: last.read || now.read,
            ..now
        },
        false => another,
    };
    match now.is_named {
        true => (of(now.name.clone(), None), Some(now)),
        false => (unnamed(), Some(now)),
    }
}

/// Follows who types, before anything else that goes by the accounts does.
pub fn follow(accounts: &Entity<AccountsStore>, cx: &mut App) {
    cx.observe(accounts, |accounts, cx| looks(&accounts, cx))
        .detach();
    let accounts = accounts.downgrade();
    cx.observe_global::<DraftsRead>(move |cx| {
        if let Some(accounts) = accounts.upgrade() {
            looks(&accounts, cx);
        }
    })
    .detach();
}

fn looks(accounts: &Entity<AccountsStore>, cx: &mut App) {
    let (now, last) = look(accounts.read(cx), cx);
    let (unknown, nothing_tells) = accounts.update(cx, |accounts, cx| {
        let who = &mut accounts.who;
        let mut nothing_tells = None;
        if let Some((scope, last)) = now.scope.clone().zip(last) {
            let before = who.of.insert(scope.clone(), last.clone());
            // Nobody can ever tell whether it is the same one.
            nothing_tells = before
                .filter(|before| before.word != last.word && !before.read && !last.is_named)
                .map(|before| (scope, before.name));
        }
        let (here, elsewhere): (Vec<_>, Vec<_>) = std::mem::take(&mut who.unknown)
            .into_iter()
            .partition(|unknown| now.word.is_some() && unknown.scope == now.scope);
        who.unknown = elsewhere;
        if now.person.is_none() && now.scope.is_some() && !who.unknown.contains(&now) {
            who.unknown.push(now.clone());
        }
        if who.typist.replace(now.clone()).as_ref() != Some(&now) {
            // Also as the stored drafts told it, which no list does.
            cx.notify();
        }
        (here, nothing_tells)
    });
    is_here(&now, cx);
    if let Some((scope, person @ Some(_))) = nothing_tells {
        goes_with_them(&Typist::of(Some(scope), person), cx);
    }
    for unknown in unknown {
        if unknown.is_another(&now) {
            // Nobody can tell any more who that was.
            goes_with_them(&unknown, cx);
        } else if unknown != now {
            named_now(&unknown, &now, cx);
        }
    }
}

/// `account`'s stored drafts are read in the sign-in `word`, and are `kept`.
#[cfg(test)]
pub fn drafts_read(
    (account, word, kept): (&'static str, &'static str, &'static str),
    rpc: crate::stores::rpc::Rpc,
    cx: &mut App,
) {
    cx.spawn(async move |cx| DraftsRead::say(account, word, kept, &rpc, cx).await)
        .detach();
}

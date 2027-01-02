//! Whose the words are that a store keeps until the server has them. They last past a new
//! `conduitd` and a sign-in that ran out, for the person who typed them: not shown while
//! it isn't known who has the account now, and gone once another person or account does.

use std::collections::HashSet;

use gpui_kit::{App, Entity};

use super::accounts::{AccountsStore, InSession};
use super::composer::DraftsRead;

/// The sign-in that words were typed in.
#[derive(Clone)]
pub struct Sitting {
    accounts: Entity<AccountsStore>,
    session: InSession,
    /// The daemon's word for it ([`conduit_protocol::AccountList::in_charge`]).
    word: Option<String>,
}

impl Sitting {
    /// One without a word is over as soon as there is one: nothing says that it is the same.
    pub fn lasts(&self, cx: &App) -> bool {
        let accounts = self.accounts.read(cx);
        let word = accounts.list.as_ref().map(|list| &list.in_charge);
        self.session.lasts(cx) && word.is_none_or(|word| self.word.as_ref() == Some(word))
    }
}

/// What became of the words typed before ([`Whose::look`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Turn {
    /// The same person's, in the sign-in there is now.
    Same,
    /// It isn't known yet whose account it is.
    Unsure,
    /// Another's: what was typed in a [`Sitting`] that is over goes.
    Another,
}

#[derive(Clone)]
struct Person {
    /// The account in charge of the chats, and the Open WebUI account in use.
    accounts: (Option<String>, Option<String>),
    email: Option<String>,
    /// [`DraftsRead::person_of`] the account.
    drafts: u64,
    /// [`DraftsRead::read_in`] the sitting, once they were: what a next sign-in is known by.
    kept_in: Option<String>,
    sitting: Sitting,
}

/// Follows who has the account.
pub struct Whose {
    accounts: Entity<AccountsStore>,
    person: Option<Person>,
    /// The daemon's word for the sign-in the same person had before.
    before: Option<String>,
    /// The words for those since, whose person isn't known.
    between: HashSet<String>,
    /// There was none between that and the one there is now.
    unbroken: bool,
}

impl Whose {
    pub fn new(accounts: Entity<AccountsStore>) -> Self {
        Self {
            accounts,
            person: None,
            before: None,
            between: HashSet::new(),
            unbroken: false,
        }
    }

    pub fn sitting(&self, cx: &App) -> Sitting {
        let list = self.accounts.read(cx).list.as_ref();
        Sitting {
            accounts: self.accounts.clone(),
            session: InSession::now(&self.accounts, cx),
            word: list.map(|list| list.in_charge.clone()),
        }
    }

    /// After [`Turn::Same`], whether what was typed in `sitting` is that person's: one that
    /// was over before anybody knew whose it was can have been another's. So can one that
    /// had no word, unless the same person was there before it and after.
    pub fn typed(&self, sitting: &Sitting, cx: &App) -> bool {
        sitting.lasts(cx)
            || match &sitting.word {
                Some(_) => sitting.word == self.before,
                None => self.unbroken,
            }
    }

    /// Looks who has the account, as [`AccountsStore`] or [`DraftsRead`] changed.
    pub fn look(&mut self, cx: &App) -> Turn {
        let store = self.accounts.read(cx);
        let Some(list) = &store.list else {
            return Turn::Unsure;
        };
        let sitting = self.sitting(cx);
        let active = list.active_account_id.clone();
        let mut now = Person {
            email: (store.active())
                .and_then(|account| account.user.as_ref())
                .and_then(|user| user.email.clone()),
            drafts: DraftsRead::person_of(active.as_deref(), cx),
            kept_in: (active.as_deref().zip(sitting.word.as_deref()))
                .and_then(|(account, word)| DraftsRead::read_in(account, word, cx)),
            accounts: (store.scope_key(), active),
            sitting,
        };
        let Some(before) = &self.person else {
            self.person = Some(now);
            return Turn::Same;
        };
        let word = now.sitting.word.clone();
        // The daemon told of another one, whose list is still to come.
        if now.sitting.session.account(cx) != now.accounts.1 {
            return Turn::Unsure;
        }
        let differ = (before.email.as_ref().zip(now.email.as_ref())).is_some_and(|(a, b)| a != b);
        let signed_in = !before.sitting.lasts(cx);
        if before.accounts != now.accounts || before.drafts != now.drafts || (signed_in && differ) {
            self.person = Some(now);
            self.between.clear();
            return Turn::Another;
        }
        // A new sign-in can be another person's. Only the account's stored drafts tell,
        // and where none were read in the last one, nothing ever will.
        let turn = if now.sitting.word == before.sitting.word {
            now.kept_in = now.kept_in.or_else(|| before.kept_in.clone());
            Turn::Same
        } else {
            match (&before.kept_in, &now.kept_in) {
                (Some(_), None) => {
                    self.between.extend(word);
                    return Turn::Unsure;
                }
                (Some(before), Some(now)) if before == now => Turn::Same,
                _ => Turn::Another,
            }
        };
        self.before = before.sitting.word.clone();
        self.unbroken = (self.between.drain()).all(|between| Some(between) == word);
        self.person = Some(now);
        turn
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::AccountList;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// `id`'s list in the sign-in `word`, `name`'s.
    fn of(id: &str, name: &str, word: &str) -> AccountList {
        AccountList {
            in_charge: word.into(),
            ..list(vec![account(id, name, true, true)])
        }
    }

    /// Words wait while it isn't known who signed in, are there again for the same person,
    /// and go for anyone else.
    #[gpui_kit::test]
    fn words_are_their_persons(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (accounts, mut whose) = cx.update(|cx| {
            let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
            (accounts.clone(), Whose::new(accounts))
        });
        let mut shows = |list: Option<AccountList>, cx: &mut TestAppContext| {
            accounts.update(cx, |a, cx| match list {
                Some(list) => {
                    a.adopt(list, cx);
                }
                // conduitd is another process.
                None => {
                    a.on_daemon(None);
                    a.reset(cx);
                }
            });
            cx.update(|cx| whose.look(cx))
        };
        let read = |word: &str, drafts: &str, cx: &mut TestAppContext| {
            daemon.returns::<conduit_protocol::methods::AccountsList>(of("a", "Avery", word));
            let (rpc, word, drafts) = (daemon.rpc(), word.to_string(), drafts.to_string());
            cx.update(|cx| {
                DraftsRead::signed_in("a", &word, cx);
                cx.spawn(async move |cx| DraftsRead::say("a", &word, &drafts, &rpc, cx).await)
            })
            .detach();
            cx.run_until_parked();
        };
        assert_eq!(shows(Some(of("a", "Avery", "one")), cx), Turn::Same);
        read("one", "averys", cx);
        assert_eq!(shows(Some(of("a", "Avery", "one")), cx), Turn::Same);
        assert_eq!(shows(None, cx), Turn::Unsure);
        assert_eq!(shows(Some(of("a", "Avery", "two")), cx), Turn::Unsure);
        read("two", "averys", cx);
        assert_eq!(shows(Some(of("a", "Avery", "two")), cx), Turn::Same);

        // Signed in under the name there was, and somebody else.
        assert_eq!(shows(Some(of("a", "Avery", "three")), cx), Turn::Unsure);
        read("three", "blakes", cx);
        assert_eq!(shows(Some(of("a", "Avery", "three")), cx), Turn::Another);
        assert_eq!(shows(Some(of("a", "Avery", "three")), cx), Turn::Same);

        assert_eq!(shows(Some(of("a", "Casey", "four")), cx), Turn::Another);
        assert_eq!(shows(Some(of("b", "Casey", "five")), cx), Turn::Another);
        assert_eq!(shows(Some(list(vec![])), cx), Turn::Another, "signed out");

        // Nothing was read that the next sign-in could be known by.
        assert_eq!(shows(Some(of("a", "Avery", "six")), cx), Turn::Another);
        assert_eq!(shows(Some(of("a", "Avery", "seven")), cx), Turn::Another);
        read("seven", "blakes", cx);
        assert_eq!(shows(Some(of("a", "Avery", "seven")), cx), Turn::Same);
        assert_eq!(shows(Some(of("a", "Avery", "eight")), cx), Turn::Unsure);
    }
}

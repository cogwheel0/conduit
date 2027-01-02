//! Who has an account now, over every window: after a sign-in there is another one, whose
//! message box knows nothing of those before. All of it is an account's own: what happens
//! in one says nothing of another.

use std::collections::HashMap;

use gpui_kit::App;

use super::*;
use crate::stores::accounts::in_charge;

#[derive(Default)]
struct Account {
    /// The daemon's word for its last sign-in ([`conduit_protocol::AccountList::in_charge`]).
    signed_in: String,
    /// Its stored drafts, as one was last read (`Draft.kept_in`).
    kept_in: Option<String>,
    /// Nobody had signed in to it as those were read: they are this computer's.
    nobodys: bool,
    /// They were not read in this sign-in yet: they can be another person's.
    unsure: bool,
    /// How often it turned out to have others than before.
    person: u64,
    /// The sign-in, and those that a list is asked about ([`DraftsRead::say`]).
    asking: Option<(String, String)>,
}

/// The stored drafts each account has, and since when.
#[derive(Default)]
pub struct DraftsRead {
    of: HashMap<String, Account>,
}

impl gpui_kit::Global for DraftsRead {}

impl DraftsRead {
    /// [`Self::person_of`] each account that ever had another person.
    pub fn persons(cx: &App) -> HashMap<String, u64> {
        let of = cx.try_global::<Self>().map(|read| read.of.iter());
        let persons = of
            .into_iter()
            .flatten()
            .map(|(id, a)| (id.clone(), a.person));
        persons.filter(|(_, person)| *person > 0).collect()
    }

    /// Changes as another person has `account`; any, where it isn't known which.
    pub fn person_of(account: Option<&str>, cx: &App) -> u64 {
        let Some(read) = cx.try_global::<Self>() else {
            return 0;
        };
        match account {
            Some(account) => read.of.get(account).map_or(0, |a| a.person),
            None => read.of.values().map(|a| a.person).sum(),
        }
    }

    /// `account` is in charge, in the sign-in the daemon calls `word`. Whether somebody
    /// signed in to it since its stored drafts were last read.
    pub fn signed_in(account: &str, word: &str, cx: &mut App) -> bool {
        let known = (cx.try_global::<Self>()).and_then(|read| read.of.get(account));
        if let Some(known) = known
            && known.signed_in == word
        {
            return known.unsure;
        }
        let of = &mut cx.default_global::<Self>().of;
        let now = of.entry(account.into()).or_default();
        now.unsure |= !now.signed_in.is_empty();
        now.signed_in = word.into();
        now.unsure
    }

    /// The stored drafts that whoever signed in to `account` last has, as they were read
    /// in that sign-in, `word`.
    pub fn read_in(account: &str, word: &str, cx: &App) -> Option<String> {
        let known = (cx.try_global::<Self>()).and_then(|read| read.of.get(account));
        (known.filter(|a| a.signed_in == word && !a.unsure)).and_then(|a| a.kept_in.clone())
    }

    /// Another person has `account`.
    pub fn another_person(account: &str, cx: &mut App) {
        let of = &mut cx.default_global::<Self>().of;
        of.entry(account.into()).or_default().person += 1;
    }

    /// A draft was read while `account` was thought to be in charge, in the sign-in `word`,
    /// one of those `now`. It counts once a list asked for after that says so too: the
    /// daemon can have been on the next account, or sign-in, before the app heard. Whether
    /// it counts; None where no list came.
    pub(in crate::stores) async fn say(
        account: &str,
        word: &str,
        now: &str,
        rpc: &Rpc,
        cx: &mut AsyncApp,
    ) -> Option<bool> {
        let list = rpc.call::<methods::AccountsList>(&NoParams).await.ok()?;
        if in_charge(&list) != Some(account) || list.in_charge != word {
            return Some(false);
        }
        let nobodys = (list.accounts.iter())
            .find(|one| one.id == account)
            .is_some_and(|one| one.user.is_none() && !one.has_session);
        Some(cx.update(|cx| {
            let of = &mut cx.default_global::<Self>().of;
            let known = of.entry(account.into()).or_default();
            if known.signed_in != word {
                return false;
            }
            known.unsure = false;
            let before = known.kept_in.replace(now.into());
            let was_nobodys = std::mem::replace(&mut known.nobodys, nobodys);
            if !was_nobodys && before.is_some_and(|before| before != now) {
                Self::another_person(account, cx);
            }
            true
        }))
    }

    /// Somebody signed in to `account`: asks which drafts it has, as there may be no window
    /// that reads one. Not where none was read before: nothing is told by it then.
    pub fn ask(account: String, rpc: Rpc, cx: &App) -> Option<Task<()>> {
        let read = cx.try_global::<Self>()?;
        let known = read.of.get(&account)?;
        known.kept_in.as_ref()?;
        let word = known.signed_in.clone();
        Some(cx.spawn(async move |cx: &mut AsyncApp| {
            for wait in std::iter::once(Duration::ZERO).chain(owed::waits()) {
                cx.background_executor().timer(wait).await;
                let call = rpc.call::<methods::DraftsGet>(&DraftRef {
                    chat_id: None,
                    folder_id: None,
                    ..Default::default()
                });
                if let Ok(Some(now)) = call.await.map(|draft| draft.kept_in)
                    && Self::say(&account, &word, &now, &rpc, cx).await == Some(true)
                {
                    return;
                }
            }
        }))
    }
}

impl ComposerStore {
    pub(super) fn drafts_were_read(&self, now: &str, cx: &mut Context<Self>) {
        let Some(account) = self.accounts.in_charge.clone() else {
            return;
        };
        let known = (cx.try_global::<DraftsRead>()).and_then(|read| read.of.get(&account));
        // Of a LibreChat account none is kept: it is one person's.
        let asks = known.filter(|of| of.unsure || of.kept_in.as_deref() != Some(now));
        let Some(word) = asks.map(|of| of.signed_in.clone()) else {
            return;
        };
        let known = cx.default_global::<DraftsRead>().of.entry(account.clone());
        let asks = Some((word, now.to_string()));
        let asking = &mut known.or_default().asking;
        if *asking == asks {
            return;
        }
        asking.clone_from(&asks);
        let rpc = self.rpc.clone();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            let Some((word, now)) = &asks else { return };
            for wait in std::iter::once(Duration::ZERO).chain(owed::waits()) {
                cx.background_executor().timer(wait).await;
                if (DraftsRead::say(&account, word, now, &rpc, cx).await).is_some() {
                    break;
                }
            }
            cx.update(|cx| {
                let known = cx.default_global::<DraftsRead>().of.entry(account);
                let asking = &mut known.or_default().asking;
                if *asking == asks {
                    *asking = None;
                }
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use gpui_kit::TestAppContext;

    /// The daemon can be on the next account, or in the next sign-in, before the app has
    /// heard of it: what it answers then says nothing of the one that was asked about.
    #[gpui_kit::test]
    async fn an_answer_counts_only_for_the_account_and_sign_in_it_is_of(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let person = |cx: &mut TestAppContext, id: &str| {
            cx.update(|cx| {
                let one = DraftsRead::person_of(Some(id), cx);
                (one, DraftsRead::person_of(None, cx))
            })
        };
        let word = std::cell::Cell::new("one");
        let answered = |now: &'static str, by: (&str, &str), cx: &mut TestAppContext| {
            let mut in_charge = list(vec![
                account("a", "Avery", by.0 == "a", true),
                account("b", "Blake", by.0 == "b", true),
            ]);
            in_charge.in_charge = by.1.into();
            daemon.returns::<methods::AccountsList>(in_charge);
            let rpc = daemon.rpc();
            let word = word.get();
            cx.spawn(async move |mut cx| {
                DraftsRead::say("a", word, now, &rpc, &mut cx).await == Some(true)
            })
        };
        cx.update(|cx| assert!(!DraftsRead::signed_in("a", "one", cx)));
        assert!(answered("first", ("a", "one"), cx).await);
        // B is in charge there already, and then a next sign-in to A.
        assert!(!answered("of b", ("b", "two"), cx).await);
        assert!(!answered("second", ("a", "three"), cx).await);
        assert_eq!(person(cx, "a"), (0, 0));

        word.set("three");
        cx.update(|cx| assert!(DraftsRead::signed_in("a", "three", cx)));
        assert!(answered("first", ("a", "three"), cx).await);
        cx.update(|cx| assert!(!DraftsRead::signed_in("a", "three", cx)));
        assert_eq!(person(cx, "a"), (0, 0));

        word.set("four");
        cx.update(|cx| assert!(DraftsRead::signed_in("a", "four", cx)));
        assert!(answered("second", ("a", "four"), cx).await);
        assert_eq!(person(cx, "a"), (1, 1));
        assert_eq!(person(cx, "b"), (0, 1));

        // The app hears of a next sign-in while that list is on its way.
        let held = daemon.hold::<methods::AccountsList>();
        let late = answered("third", ("a", "four"), cx);
        cx.run_until_parked();
        cx.update(|cx| assert!(DraftsRead::signed_in("a", "five", cx)));
        held.release();
        assert!(!late.await);
        assert_eq!(person(cx, "a"), (1, 1));
    }
}

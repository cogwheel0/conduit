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
    /// They were not read in this sign-in yet: they can be another person's.
    unsure: bool,
    /// How often it turned out to have others than before.
    person: u64,
}

/// The stored drafts each account has, and since when.
#[derive(Default)]
pub struct DraftsRead {
    of: HashMap<String, Account>,
    others: u64,
}

impl gpui_kit::Global for DraftsRead {}

impl DraftsRead {
    /// Changes as another person has any account.
    pub fn others(cx: &App) -> u64 {
        cx.try_global::<Self>().map_or(0, |read| read.others)
    }

    /// Changes as another person has `account`; any, where it isn't known which.
    pub fn person_of(account: Option<&str>, cx: &App) -> u64 {
        let Some(read) = cx.try_global::<Self>() else {
            return 0;
        };
        match account {
            Some(account) => read.of.get(account).map_or(0, |a| a.person),
            None => read.others,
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

    /// Another person has `account`.
    pub fn another_person(account: Option<&str>, cx: &mut App) {
        let read = cx.default_global::<Self>();
        read.others += 1;
        if let Some(account) = account {
            read.of.entry(account.into()).or_default().person += 1;
        }
    }

    /// A draft was read while `account` was thought to be in charge, one of those `now`.
    /// It counts once a list asked for after that says so too: the daemon can have been on
    /// the next account, or sign-in, before the app heard. Whether it counts.
    async fn say(account: &str, now: &str, rpc: &Rpc, cx: &mut AsyncApp) -> bool {
        let word = cx.update(|cx| {
            let of = cx
                .try_global::<Self>()
                .and_then(|read| read.of.get(account));
            of.map_or(String::new(), |of| of.signed_in.clone())
        });
        let Ok(list) = rpc.call::<methods::AccountsList>(&NoParams).await else {
            return false;
        };
        if in_charge(&list) != Some(account) || list.in_charge != word {
            return false;
        }
        cx.update(|cx| {
            let of = &mut cx.default_global::<Self>().of;
            let known = of.entry(account.into()).or_default();
            if known.signed_in != word {
                return false;
            }
            known.unsure = false;
            let before = known.kept_in.replace(now.into());
            if before.is_some_and(|before| before != now) {
                Self::another_person(Some(account), cx);
            }
            true
        })
    }

    /// Somebody signed in to `account`: asks which drafts it has, as there may be no window
    /// that reads one. Not where none was read before: nothing is told by it then.
    pub fn ask(account: String, rpc: Rpc, cx: &App) -> Option<Task<()>> {
        let read = cx.try_global::<Self>()?;
        read.of.get(&account)?.kept_in.as_ref()?;
        Some(cx.spawn(async move |cx: &mut AsyncApp| {
            for wait in std::iter::once(Duration::ZERO).chain(owed::waits()) {
                cx.background_executor().timer(wait).await;
                let call = rpc.call::<methods::DraftsGet>(&DraftRef {
                    chat_id: None,
                    folder_id: None,
                });
                if let Ok(Some(now)) = call.await.map(|draft| draft.kept_in)
                    && Self::say(&account, &now, &rpc, cx).await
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
        if known.is_none_or(|of| !of.unsure && of.kept_in.as_deref() == Some(now)) {
            return;
        }
        let (now, rpc) = (now.to_string(), self.rpc.clone());
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            DraftsRead::say(&account, &now, &rpc, cx).await;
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
            cx.update(|cx| (DraftsRead::person_of(Some(id), cx), DraftsRead::others(cx)))
        };
        let answered = |now: &'static str, by: (&str, &str), cx: &mut TestAppContext| {
            let mut in_charge = list(vec![
                account("a", "Avery", by.0 == "a", true),
                account("b", "Blake", by.0 == "b", true),
            ]);
            in_charge.in_charge = by.1.into();
            daemon.returns::<methods::AccountsList>(in_charge);
            let rpc = daemon.rpc();
            cx.spawn(async move |mut cx| DraftsRead::say("a", now, &rpc, &mut cx).await)
        };
        cx.update(|cx| assert!(!DraftsRead::signed_in("a", "one", cx)));
        assert!(answered("first", ("a", "one"), cx).await);
        // B is in charge there already, and then a next sign-in to A.
        assert!(!answered("of b", ("b", "two"), cx).await);
        assert!(!answered("second", ("a", "three"), cx).await);
        assert_eq!(person(cx, "a"), (0, 0));

        cx.update(|cx| assert!(DraftsRead::signed_in("a", "three", cx)));
        assert!(answered("first", ("a", "three"), cx).await);
        cx.update(|cx| assert!(!DraftsRead::signed_in("a", "three", cx)));
        assert_eq!(person(cx, "a"), (0, 0));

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

//! The account a switch is opening, once that takes long enough to say so.

use std::time::Duration;

use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::{AccountChange, AccountsStore};

/// A switch that is over sooner is not shown.
const SAID_AFTER: Duration = Duration::from_secs(1);

pub(super) struct Opening {
    account: String,
    /// Which one it is, of the changes asked for.
    asked: u64,
    said: bool,
}

impl Opening {
    pub(super) fn is(&self, asked: u64) -> bool {
        self.asked == asked
    }

    pub(super) fn account(&self) -> &str {
        &self.account
    }
}

impl AccountsStore {
    /// The account being opened, for a second and longer, from the pick until the
    /// switch is done, refused or given up: also while the daemon is away.
    pub fn opening(&self) -> Option<&str> {
        let opening = self.opening.as_ref().filter(|opening| opening.said)?;
        Some(&opening.account)
    }

    /// `change` is asked for: which one it is.
    pub(super) fn asks(&mut self, change: &AccountChange, cx: &mut Context<Self>) -> u64 {
        let asked = self.again.ask();
        let AccountChange::Switch { account_id } = change else {
            self.opening = None;
            return asked;
        };
        self.again.is_switch(asked);
        self.opening = Some(Opening {
            account: account_id.clone(),
            asked,
            said: false,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            cx.background_executor().timer(SAID_AFTER).await;
            let _ = this.update(cx, |s, cx| {
                if let Some(opening) = s.opening.as_mut().filter(|o| o.is(asked)) {
                    opening.said = true;
                    cx.notify();
                }
            });
        })
        .detach();
        asked
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::protocol::{codes, error};
    use conduit_protocol::{AccountChangeResult, methods};
    use gpui_kit::{AppContext as _, Entity, TestAppContext};
    use serde_json::json;

    use super::super::tests::{other, two};
    use super::*;
    use crate::stores::rpc::fake::{FakeDaemon, Hold};

    fn answers(outcome: &str) -> AccountChangeResult {
        serde_json::from_value(json!({"outcome": outcome, "accounts": other()})).unwrap()
    }

    /// The switch to the second account, which the daemon holds.
    fn switching(daemon: &FakeDaemon, cx: &mut TestAppContext) -> (Entity<AccountsStore>, Hold) {
        daemon.returns::<methods::AccountsList>(two());
        let held = daemon.hold::<methods::AccountsSwitch>();
        let store = cx.new(|_| AccountsStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let change = AccountChange::Switch {
            account_id: "b".into(),
        };
        (store.update(cx, |s, cx| s.change(change, false, cx))).detach();
        cx.run_until_parked();
        (store, held)
    }

    fn opening(store: &Entity<AccountsStore>, cx: &mut TestAppContext) -> Option<String> {
        store.read_with(cx, |s, _| s.opening().map(Into::into))
    }

    fn passes(time: Duration, cx: &mut TestAppContext) {
        cx.executor().advance_clock(time);
        cx.run_until_parked();
    }

    #[gpui_kit::test]
    fn a_switch_that_is_over_soon_is_never_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsSwitch>(answers("done"));
        let (store, held) = switching(&daemon, cx);
        passes(SAID_AFTER / 2, cx);
        assert_eq!(opening(&store, cx), None);
        held.release();
        passes(SAID_AFTER, cx);
        assert_eq!(opening(&store, cx), None);
    }

    #[gpui_kit::test]
    fn a_slow_switch_shows_until_it_ends_either_way(cx: &mut TestAppContext) {
        for (what, answer) in [
            ("done", Ok(answers("done"))),
            ("signed out", Ok(answers("needsSignIn"))),
            ("asked about", Ok(answers("blockedByActiveReply"))),
            ("refused", Err(error("internal", "no"))),
            ("too late", Err(error(codes::TIMEOUT, "late"))),
        ] {
            let daemon = FakeDaemon::new();
            daemon.once::<methods::AccountsSwitch>(answer);
            let (store, held) = switching(&daemon, cx);
            passes(SAID_AFTER, cx);
            assert_eq!(opening(&store, cx).as_deref(), Some("b"), "{what}");
            held.release();
            cx.run_until_parked();
            assert_eq!(opening(&store, cx), None, "{what}");
        }
    }

    #[gpui_kit::test]
    fn it_shows_while_the_daemon_is_away_until_that_is_given_up(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::AccountsSwitch>(Err(error(codes::DISCONNECTED, "gone")));
        let (store, held) = switching(&daemon, cx);
        held.release();
        passes(SAID_AFTER, cx);
        assert_eq!(opening(&store, cx).as_deref(), Some("b"));
        passes(Duration::from_secs(60), cx);
        assert_eq!(opening(&store, cx), None);
    }

    #[gpui_kit::test]
    fn one_taken_back_is_said_only_once_it_went_through(cx: &mut TestAppContext) {
        for (what, answer, told) in [
            ("done", Ok(answers("done")), true),
            ("asked about", Ok(answers("blockedByActiveReply")), false),
            ("refused", Err(error("internal", "no")), false),
        ] {
            let daemon = FakeDaemon::new();
            daemon.once::<methods::AccountsSwitch>(answer);
            let (store, held) = switching(&daemon, cx);
            passes(SAID_AFTER, cx);
            store.update(cx, |s, cx| s.take_back(cx));
            assert_eq!(opening(&store, cx), None, "{what}");
            held.release();
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert_eq!(s.notice.is_some(), told, "{what}");
                assert!(s.blocked.is_none() && !s.changing(), "{what}");
            });
        }
    }

    /// Only another switch takes the word from one: what a removal does is its own.
    #[gpui_kit::test]
    fn one_that_gave_way_says_nothing(cx: &mut TestAppContext) {
        for taken_back in [false, true] {
            for (what, answer) in [
                ("done", Ok(answers("done"))),
                ("asked about", Ok(answers("blockedByActiveReply"))),
                ("refused", Err(error("internal", "no"))),
            ] {
                for switches in [true, false] {
                    let what = format!("{what}, taken back {taken_back}, switch {switches}");
                    let daemon = FakeDaemon::new();
                    daemon.once::<methods::AccountsSwitch>(answer.clone());
                    let (store, held) = switching(&daemon, cx);
                    let _out = daemon.hold::<methods::AccountsRemove>();
                    let account_id = "c".to_string();
                    let next = if switches {
                        AccountChange::Switch { account_id }
                    } else {
                        AccountChange::Remove { account_id }
                    };
                    store.update(cx, |s, cx| {
                        if taken_back {
                            s.take_back(cx);
                        }
                        s.change(next, false, cx).detach();
                    });
                    cx.run_until_parked();
                    held.release_one();
                    cx.run_until_parked();
                    let done = what.starts_with("done");
                    let told = !switches && (done || !taken_back);
                    store.read_with(cx, |s, _| {
                        let says = s.notice.is_some() || s.blocked.is_some();
                        assert_eq!(says, told, "{what}");
                    });
                }
            }
        }
    }

    #[gpui_kit::test]
    fn another_change_takes_its_place(cx: &mut TestAppContext) {
        for (next, shown) in [
            (
                AccountChange::Switch {
                    account_id: "a".into(),
                },
                Some("a"),
            ),
            (
                AccountChange::Remove {
                    account_id: "b".into(),
                },
                None,
            ),
        ] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsSwitch>(answers("done"));
            let (store, held) = switching(&daemon, cx);
            passes(SAID_AFTER, cx);
            let _out = daemon.hold::<methods::AccountsRemove>();
            (store.update(cx, |s, cx| s.change(next, false, cx))).detach();
            cx.run_until_parked();
            assert_eq!(opening(&store, cx), None, "not the last one's");
            // The first one's end is not the next one's.
            held.release_one();
            passes(SAID_AFTER, cx);
            assert_eq!(opening(&store, cx).as_deref(), shown);
        }
    }
}

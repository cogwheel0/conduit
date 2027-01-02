//! A switch that the background process ended under: its answer never comes, and
//! nobody knows whether it was carried out. Once the process is back it is asked for
//! again, once, unless the user asked for another change since.

use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_daemon::protocol::{RpcErrorExt as _, codes};
use conduit_protocol::{AccountChangeOutcome, AccountChangeResult};
use futures::channel::oneshot;
use futures::future::{join_all, select};
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::opening::Opening;
use super::{AccountChange, AccountsStore, BeforeChange, STORED_FIRST, SessionOf};
use crate::stores::rpc::Rpc;

/// How long the process may take to come back. An account that opens later than
/// that is a surprise.
const BACK_WITHIN: Duration = Duration::from_secs(30);

#[derive(Default)]
pub(super) struct Again {
    /// How many changes were asked for.
    pub(super) asked: u64,
    /// Which of them the last switch was.
    switch: u64,
    /// How often the daemon was connected to anew.
    pub(super) connected: u64,
    /// The last switch was taken back.
    taken_back: bool,
    /// Who waits for the list after the next one, and when it began to.
    waits: Option<(u64, oneshot::Sender<()>)>,
}

impl Again {
    /// Another change is asked for.
    pub(super) fn ask(&mut self) -> u64 {
        self.waits = None;
        self.asked += 1;
        self.asked
    }

    /// It is a switch.
    pub(super) fn is_switch(&mut self, asked: u64) {
        self.switch = asked;
        self.taken_back = false;
    }

    /// A list was read.
    pub(super) fn listed(&mut self) {
        let connected = self.connected;
        if let Some((_, back)) = self.waits.take_if(|(since, _)| *since != connected) {
            let _ = back.send(());
        }
    }
}

impl AccountsStore {
    /// [`Self::scope_key`], and while the list is read again the one of the account
    /// session, which goes on until a list tells of another.
    pub fn scope_in_session(&self) -> Option<String> {
        self.known_scope()
            .unwrap_or_else(|| self.session_of.2.clone())
    }

    /// The active account, and while the list is read again the one of the account
    /// session: with another in charge by then, conduitd refuses what names it.
    pub fn active_in_session(&self) -> Option<String> {
        match self.known_scope() {
            Some(_) => self.active().map(|a| a.id.clone()),
            None => self.session_of.0.clone(),
        }
    }

    /// Every account there is, as [`Self::scope_key`] names it.
    pub fn scopes(&self) -> Vec<String> {
        let libre_chat = self.libre_chat_accounts().iter();
        let libre_chat = libre_chat.map(|a| format!("librechat:{}", a.id));
        let open_web_ui = self.accounts().iter().map(|a| a.id.clone());
        open_web_ui.chain(libre_chat).collect()
    }

    /// Every saved account, LibreChat's and those that can't be read too.
    pub fn count(&self) -> usize {
        self.list.as_ref().map_or(0, |list| {
            list.accounts.len()
                + list.libre_chat_accounts.len()
                + list.unread_libre_chat_accounts.len()
        })
    }

    /// Who the account session is of. Unlike [`InSession`](super::InSession), the
    /// same again after conduitd started anew.
    pub fn session_of(&self) -> SessionOf {
        self.session_of.clone()
    }
}

/// A change on its way to the daemon.
pub(super) struct Sent {
    pub(super) rpc: Rpc,
    pub(super) first: Vec<BeforeChange>,
    pub(super) change: AccountChange,
    pub(super) force: bool,
    pub(super) asked_over: Option<String>,
    /// [`AccountsStore::scope_key`] as it was asked for.
    pub(super) from: Option<String>,
    pub(super) generation: u64,
    /// Which one it is, of those asked for.
    pub(super) asked: u64,
}

impl Sent {
    /// The daemon's answer. None once the user asked for another change instead, or
    /// took this one back and it was not carried out.
    pub(super) async fn answer(
        &mut self,
        accounts: &WeakEntity<AccountsStore>,
        cx: &mut AsyncApp,
    ) -> Option<Result<AccountChangeResult, RpcError>> {
        self.store_first(cx).await;
        // Another switch may have had less to store, and be out already.
        if self.is_unwanted(accounts, cx) {
            return None;
        }
        let connected = accounts.read_with(cx, |s, _| s.again.connected);
        let result = self.call().await;
        let lost = matches!(&result, Err(e) if e.is(codes::DISCONNECTED));
        let (true, AccountChange::Switch { .. }, Ok(connected)) = (lost, &self.change, connected)
        else {
            return self.unless_unwanted(result, accounts, cx);
        };
        // The newest change alone waits: only it can be asked for again.
        if !matches!(
            accounts.read_with(cx, |s, _| s.again.asked == self.asked),
            Ok(true)
        ) {
            return None;
        }
        log::info!("accounts.switch: the daemon went away; waiting for it");
        let back = accounts.update(cx, |s, _| s.back_since(connected));
        if let Ok(Some(back)) = back {
            let limit = cx.background_executor().timer(BACK_WITHIN);
            select(back, Box::pin(limit)).await;
        }
        let asks = accounts.update(cx, |s, cx| {
            let asks = self.asks_again(s)? && s.again.connected != connected;
            if asks {
                s.busy = Some(self.change.clone());
                s.generation += 1;
                self.generation = s.generation;
                cx.notify();
            }
            Some(asks)
        });
        match asks {
            Ok(None) => return None,
            Ok(Some(true)) => {}
            Ok(Some(false)) | Err(_) => return Some(result),
        }
        // A yes was to stop what ran then. What began since is asked about anew.
        self.force = false;
        self.asked_over = None;
        self.store_first(cx).await;
        match accounts.read_with(cx, |s, _| self.asks_again(s)) {
            Ok(None) => return None,
            Ok(Some(true)) => {}
            Ok(Some(false)) | Err(_) => return Some(result),
        }
        let mut result = self.call().await;
        if let Ok(answer) = &mut result
            && answer.outcome == AccountChangeOutcome::AlreadyActive
        {
            // It had been carried out. The daemon doesn't look at LibreChat's session then.
            let id = self.change.account_id();
            let signed_out = (answer.accounts.libre_chat_accounts.iter())
                .any(|a| Some(a.id.as_str()) == id && !a.has_session);
            answer.outcome = if signed_out {
                AccountChangeOutcome::NeedsSignIn
            } else {
                AccountChangeOutcome::Done
            };
        }
        self.unless_unwanted(result, accounts, cx)
    }

    /// Whether it can be asked for again. None: it isn't wanted any more.
    fn asks_again(&self, accounts: &AccountsStore) -> Option<bool> {
        let wanted = accounts.again.asked == self.asked && !self.is_taken_back(accounts);
        wanted.then(|| accounts.can_ask_again(&self.change, &self.from))
    }

    /// Another switch was asked for since. No other change takes its place.
    fn has_given_way(&self, accounts: &AccountsStore) -> bool {
        matches!(self.change, AccountChange::Switch { .. }) && accounts.again.switch != self.asked
    }

    /// Taken back, and the account it was to open isn't in charge all the same.
    fn is_taken_back(&self, accounts: &AccountsStore) -> bool {
        accounts.again.switch == self.asked
            && accounts.again.taken_back
            && accounts.in_charge_id().as_deref() != self.change.account_id()
    }

    fn is_unwanted(&self, accounts: &WeakEntity<AccountsStore>, cx: &mut AsyncApp) -> bool {
        let unwanted = |s: &AccountsStore| self.has_given_way(s) || self.is_taken_back(s);
        accounts.read_with(cx, |s, _| unwanted(s)).unwrap_or(false)
    }

    /// `result`, unless nobody waits for it any more. One taken back that went through
    /// all the same is told.
    fn unless_unwanted(
        &self,
        result: Result<AccountChangeResult, RpcError>,
        accounts: &WeakEntity<AccountsStore>,
        cx: &mut AsyncApp,
    ) -> Option<Result<AccountChangeResult, RpcError>> {
        let given_way = (accounts.read_with(cx, |s, _| self.has_given_way(s))).unwrap_or(false);
        let switched = matches!(
            &result,
            Ok(answer) if answer.outcome != AccountChangeOutcome::BlockedByActiveReply
        );
        (switched && !given_way || !self.is_unwanted(accounts, cx)).then_some(result)
    }

    fn call(&self) -> super::ChangeFuture {
        AccountsStore::call(&self.rpc, &self.change, self.force, self.asked_over.clone())
    }

    async fn store_first(&self, cx: &mut AsyncApp) {
        let saves = cx.update(|cx| {
            (self.first.iter())
                .flat_map(|stores| stores(cx))
                .collect::<Vec<_>>()
        });
        if !saves.is_empty() {
            let limit = cx.background_executor().timer(STORED_FIRST);
            select(join_all(saves), Box::pin(limit)).await;
        }
    }
}

impl AccountsStore {
    /// The account in charge is picked while a switch away from it runs: that isn't
    /// asked for again, and nothing is said. Once carried out it stands.
    pub fn take_back(&mut self, cx: &mut Context<Self>) {
        let in_charge = self.in_charge_id();
        let runs = |o: &mut Opening| in_charge.as_deref() != Some(o.account());
        if self.opening.take_if(runs).is_some() {
            self.again.taken_back = true;
            cx.notify();
        }
    }

    /// Nothing comes of `sent` any more.
    pub(super) fn dropped(&mut self, sent: &Sent, cx: &mut Context<Self>) {
        if self.again.asked == sent.asked {
            self.not_busy(&sent.change);
            self.refresh(cx);
            cx.notify();
        }
    }

    /// Ends once a list is read of a daemon connected to after `connected`. None:
    /// it is here.
    fn back_since(&mut self, connected: u64) -> Option<oneshot::Receiver<()>> {
        if self.again.connected != connected && self.list.is_some() {
            return None;
        }
        let (sender, back) = oneshot::channel();
        self.again.waits = Some((connected, sender));
        Some(back)
    }

    /// Whether the account that `change` is about is still there, and the one in
    /// charge is still the one it was asked for `from`, or that account by now.
    fn can_ask_again(&self, change: &AccountChange, from: &Option<String>) -> bool {
        let Some(id) = change.account_id() else {
            return false;
        };
        self.named(id).is_some()
            && (self.scope_key() == *from || self.in_charge_id().as_deref() == Some(id))
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    use conduit_daemon::protocol::error;
    use conduit_protocol::{AccountList, methods};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::super::tests::{account, list, other, two};
    use super::*;
    use crate::l10n::ActiveL10n as _;
    use crate::stores::Stores;
    use crate::stores::connection::ConnectionEvent;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::session::tests::{handshake, request};

    struct Bench {
        daemon: FakeDaemon,
        stores: Stores,
        /// Whether the daemon has the second account in charge.
        switched: Arc<AtomicBool>,
        _scratch: tempfile::TempDir,
    }

    /// The first account is in charge, and the daemon ends under the next switch.
    fn bench(cx: &mut TestAppContext) -> Bench {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            cx.set_global(crate::l10n::L10n::new("en"));
            let stores = Stores::for_test(daemon.rpc(), scratch.path(), cx);
            stores.toast_account_notices(
                |notice, cx| crate::views::words::account_notice(notice, cx.l10n()),
                cx,
            );
            stores
        });
        let switched = Arc::new(AtomicBool::new(false));
        let now = |switched: &AtomicBool| -> AccountList {
            if switched.load(Ordering::Relaxed) {
                other()
            } else {
                two()
            }
        };
        let listed = switched.clone();
        daemon.on::<methods::AccountsList>(move |_| Ok(json!(now(&listed))));
        let picked = switched.clone();
        daemon.on::<methods::AccountsSwitch>(move |_| {
            let was = picked.swap(true, Ordering::Relaxed);
            let outcome = if was { "alreadyActive" } else { "done" };
            Ok(json!({"outcome": outcome, "accounts": other()}))
        });
        daemon.once::<methods::AccountsSwitch>(Err(error(codes::DISCONNECTED, "gone")));
        let bench = Bench {
            daemon,
            stores,
            switched,
            _scratch: scratch,
        };
        bench.connects(cx);
        bench
    }

    impl Bench {
        fn connects(&self, cx: &mut TestAppContext) {
            let event = ConnectionEvent::Connected {
                handshake: Box::new(handshake(Some(false))),
                request: request(),
            };
            cx.update(|cx| self.stores.on_connection(&event, cx));
            cx.run_until_parked();
        }

        fn picks(&self, id: &str, cx: &mut TestAppContext) {
            let change = AccountChange::Switch {
                account_id: id.into(),
            };
            (self.stores.accounts)
                .update(cx, |a, cx| a.change(change, false, cx))
                .detach();
            cx.run_until_parked();
        }

        fn asked_for(&self) -> Vec<String> {
            (self.daemon.calls::<methods::AccountsSwitch>().iter())
                .map(|call| call["accountId"].as_str().unwrap().to_string())
                .collect()
        }

        fn told(&self, cx: &mut TestAppContext) -> Vec<String> {
            self.stores.toasts.read_with(cx, |t, _| {
                t.toasts.iter().map(|t| t.message.clone()).collect()
            })
        }

        fn in_charge(&self, cx: &mut TestAppContext) -> Option<String> {
            (self.stores.accounts).read_with(cx, |a, _| a.in_charge_id())
        }
    }

    fn three(in_charge: &str) -> AccountList {
        let one = |id, name| account(id, name, id == in_charge, true);
        list(vec![
            one("a", "Avery"),
            one("b", "Blake"),
            one("c", "Casey"),
        ])
    }

    const SWITCHED: &str = "Switched to Blake.";
    const FAILED: &str = "The account couldn't be changed. Try again.";

    #[gpui_kit::test]
    fn a_switch_the_daemon_ended_under_goes_through_once_it_is_back(cx: &mut TestAppContext) {
        // Carried out before the end, or not.
        for done in [false, true] {
            let bench = bench(cx);
            bench.picks("b", cx);
            assert_eq!(bench.told(cx), Vec::<String>::new(), "it is not over");
            assert!((bench.stores.accounts).read_with(cx, |a, _| a.busy.is_some()));
            bench.switched.store(done, Ordering::Relaxed);
            bench.connects(cx);
            assert_eq!(bench.in_charge(cx).as_deref(), Some("b"));
            assert_eq!(bench.asked_for(), ["b", "b"]);
            assert_eq!(bench.told(cx), [SWITCHED]);
            bench.connects(cx);
            assert_eq!(bench.asked_for(), ["b", "b"], "once");
            assert!((bench.stores.accounts).read_with(cx, |a, _| a.busy.is_none()));
        }
    }

    #[gpui_kit::test]
    fn one_carried_out_says_whether_it_needs_a_sign_in(cx: &mut TestAppContext) {
        for has_session in [true, false] {
            let bench = bench(cx);
            let mut accounts = two();
            accounts.libre_chat_accounts = vec![
                serde_json::from_value(json!({
                    "id": "lc-harbour",
                    "title": "Harbour",
                    "baseUrl": "https://harbour.example.org",
                    "isActive": true,
                    "hasSession": has_session,
                }))
                .unwrap(),
            ];
            (bench.daemon).returns::<methods::AccountsList>(accounts.clone());
            bench.connects(cx);
            let already = json!({"outcome": "alreadyActive", "accounts": accounts});
            (bench.daemon).on::<methods::AccountsSwitch>(move |_| Ok(already.clone()));
            bench.picks("lc-harbour", cx);
            bench.connects(cx);
            assert_eq!(bench.asked_for().len(), 2);
            let notice = (bench.stores.accounts).read_with(cx, |a, _| a.notice.clone());
            assert_eq!(
                matches!(
                    notice,
                    Some(super::super::AccountNotice::SwitchedNeedsSignIn { .. })
                ),
                !has_session,
                "{notice:?}"
            );
        }
    }

    #[gpui_kit::test]
    fn another_pick_since_stands(cx: &mut TestAppContext) {
        let bench = bench(cx);
        bench.picks("b", cx);
        let already = json!({"outcome": "alreadyActive", "accounts": two()});
        (bench.daemon).on::<methods::AccountsSwitch>(move |_| Ok(already.clone()));
        bench.picks("a", cx);
        bench.connects(cx);
        assert_eq!(bench.asked_for(), ["b", "a"]);
        assert_eq!(bench.in_charge(cx).as_deref(), Some("a"));
        assert!(!bench.told(cx).contains(&FAILED.to_string()));
    }

    #[gpui_kit::test]
    fn of_two_switches_the_daemon_ended_under_the_newer_goes_through(cx: &mut TestAppContext) {
        for newer_ends_first in [false, true] {
            let bench = bench(cx);
            let gone = || Err(error(codes::DISCONNECTED, "gone"));
            bench.daemon.once::<methods::AccountsSwitch>(gone());
            let held = bench.daemon.hold::<methods::AccountsSwitch>();
            bench.daemon.returns::<methods::AccountsList>(three("a"));
            bench.connects(cx);
            bench.picks("b", cx);
            bench.picks("c", cx);
            for _ in 0..2 {
                if newer_ends_first {
                    held.release_newest();
                } else {
                    held.release_one();
                }
                cx.run_until_parked();
            }
            held.release();
            assert_eq!(bench.told(cx), Vec::<String>::new(), "{newer_ends_first}");
            let done = json!({"outcome": "done", "accounts": three("c")});
            (bench.daemon).on::<methods::AccountsSwitch>(move |_| Ok(done.clone()));
            bench.connects(cx);
            assert_eq!(bench.asked_for(), ["b", "c", "c"], "{newer_ends_first}");
            assert_eq!(bench.told(cx), ["Switched to Casey."], "{newer_ends_first}");
        }
    }

    /// The third account is picked while the switch before it stores what was typed,
    /// before it goes out or before it goes out again.
    #[gpui_kit::test]
    fn a_switch_still_storing_gives_way_to_the_next(cx: &mut TestAppContext) {
        for (again, asked_for) in [(false, ["c", "c"]), (true, ["b", "c"])] {
            let bench = bench(cx);
            bench.daemon.returns::<methods::AccountsList>(three("a"));
            let done = json!({"outcome": "done", "accounts": three("c")});
            (bench.daemon).on::<methods::AccountsSwitch>(move |_| Ok(done.clone()));
            bench.connects(cx);
            let (stored, stores) = oneshot::channel::<()>();
            let stores = std::cell::RefCell::new(Some(stores));
            let waits = std::rc::Rc::new(std::cell::Cell::new(!again));
            let now = waits.clone();
            (bench.stores.accounts).update(cx, |a, _| {
                a.before_change(move |_| {
                    let saves = now.get().then(|| stores.take()).flatten();
                    let save = |saves: oneshot::Receiver<()>| {
                        let save = async move {
                            let _ = saves.await;
                            Ok(())
                        };
                        Box::pin(save) as futures::future::BoxFuture<'static, _>
                    };
                    saves.map(save).into_iter().collect()
                });
            });
            bench.picks("b", cx);
            if again {
                waits.set(true);
                bench.connects(cx);
            }
            bench.picks("c", cx);
            if !again {
                bench.connects(cx);
            }
            let _ = stored.send(());
            cx.run_until_parked();
            assert_eq!(bench.asked_for(), asked_for, "{again}");
            assert_eq!(bench.told(cx), ["Switched to Casey."], "{again}");
        }
    }

    #[gpui_kit::test]
    fn a_switch_taken_back_is_not_asked_for_again(cx: &mut TestAppContext) {
        // Carried out before the end, or not; or the daemon stays away.
        for (done, back) in [(false, true), (true, true), (false, false)] {
            let bench = bench(cx);
            bench.picks("b", cx);
            (bench.stores.accounts).update(cx, |a, cx| a.take_back(cx));
            bench.switched.store(done, Ordering::Relaxed);
            if back {
                bench.connects(cx);
            } else {
                cx.executor().advance_clock(BACK_WITHIN);
                cx.run_until_parked();
            }
            let (id, told): (_, &[&str]) = if done { ("b", &[SWITCHED]) } else { ("a", &[]) };
            assert_eq!(bench.in_charge(cx).as_deref(), Some(id), "{done} {back}");
            assert_eq!(bench.told(cx), told, "{done} {back}");
            assert_eq!(bench.asked_for().len(), 1 + usize::from(done));
            assert!((bench.stores.accounts).read_with(cx, |a, _| !a.changing()));
        }
    }

    #[gpui_kit::test]
    fn a_switch_that_cannot_be_asked_again_says_so(cx: &mut TestAppContext) {
        let without = list(vec![account("a", "Avery", true, true)]);
        let another = list(vec![
            account("a", "Avery", false, true),
            account("b", "Blake", false, true),
            account("c", "Casey", true, true),
        ]);
        for (what, back) in [
            ("the account is gone", Some(without)),
            ("another one is in charge", Some(another)),
            ("the daemon doesn't come back", None),
        ] {
            let bench = bench(cx);
            bench.picks("b", cx);
            match back {
                Some(accounts) => {
                    bench.daemon.returns::<methods::AccountsList>(accounts);
                    bench.connects(cx);
                }
                None => {
                    cx.executor().advance_clock(BACK_WITHIN);
                    cx.run_until_parked();
                }
            }
            assert_eq!(bench.told(cx), [FAILED], "{what}");
            bench.connects(cx);
            assert_eq!(bench.asked_for(), ["b"], "{what}");
        }
    }
}

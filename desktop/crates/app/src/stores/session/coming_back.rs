//! The daemon's process ended under a window that shows the main frame, or the connection
//! to it was lost, and a new session begins. What the session knew is asked for again. The
//! window shows the same as before meanwhile: it is the same account's.

use super::*;
use crate::stores::Stores;

impl SessionStore {
    /// Where the window goes: it stays where it is while the daemon comes back. Who asks
    /// the daemon for something goes by [`Self::route`].
    pub fn shown_route(&self, cx: &gpui_kit::App) -> Route {
        match self.route(cx) {
            Route::Unknown if self.coming_back => Route::Main,
            route => route,
        }
    }

    /// A new session begins. What the account can use is kept with the window, until the
    /// new answer.
    pub(super) fn starts_anew(&mut self, cx: &gpui_kit::App) {
        self.coming_back = self.shown_route(cx) == Route::Main;
        self.auth = None;
        if !self.coming_back {
            self.system_capabilities = None;
        }
    }

    /// The window shows an account's page, and nobody knows yet whether that one is still
    /// in charge: what is sent now could go out as another's.
    pub fn is_coming_back(&self, cx: &gpui_kit::App) -> bool {
        self.route(cx) == Route::Unknown && self.shown_route(cx) == Route::Main
    }

    /// The account list is there. Another account than before shows its page no more, nor
    /// does one that was signed out of meanwhile.
    pub(super) fn account_in_charge_is_known(&mut self, cx: &gpui_kit::App) {
        let in_charge = self.accounts.read(cx).scope_key();
        self.forget_other_account(in_charge);
        let accounts = self.accounts.read(cx);
        let signed_in = accounts
            .list
            .as_ref()
            .is_none_or(|list| match list.primary {
                PrimaryAccount::LibreChat => {
                    list.libre_chat_session != LibreChatSessionPhase::NeedsSignIn
                }
                _ => accounts.active().is_none_or(|a| a.has_session),
            });
        self.coming_back &= signed_in;
    }

    #[cfg(test)]
    pub fn comes_back_for_test(&mut self, coming_back: bool, cx: &mut Context<Self>) {
        self.coming_back = coming_back;
        cx.notify();
    }

    pub(super) fn route_is_known(&mut self) {
        self.coming_back = false;
        self.resolve_attempts = 0;
        self._resolve = None;
    }
}

/// Follows the session for a store whose lists the main frame shows. They stay while the
/// daemon comes back, and are asked for again once the route is known.
#[derive(Default)]
pub struct Following {
    /// The Open WebUI account last in use, `None` before the first list of them.
    account: Option<Option<String>>,
    came_back: bool,
}

/// What is to be done as things are now.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Now {
    pub account: Option<String>,
    /// Another one than before.
    pub changed: bool,
    /// The main frame shows, after a time in which nobody could ask.
    pub again: bool,
}

impl Following {
    /// `None` while the daemon comes back: nobody knows then who is in charge.
    pub fn now(&mut self, stores: &Stores, cx: &gpui_kit::App) -> Option<Now> {
        let session = stores.session.read(cx);
        if session.is_coming_back(cx) {
            self.came_back = true;
            return None;
        }
        let main = session.route(cx) == Route::Main;
        // Over, wherever it led.
        let came_back = std::mem::take(&mut self.came_back);
        let list = stores.accounts.read(cx).list.as_ref();
        let account = list.and_then(|l| l.active_account_id.clone());
        let last = self.account.replace(account.clone());
        Some(Now {
            changed: last.is_some_and(|last| last != account),
            again: main && came_back,
            account,
        })
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AuthPhase, methods};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::super::tests::{auth, handshake, request, session};
    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// The lists beside the chat stay, too, and are read again once the route is known;
    /// another account's go.
    #[gpui_kit::test]
    fn the_lists_stay_while_the_daemon_comes_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, true)]));
        daemon.returns::<methods::AuthStatus>(auth(AuthPhase::Authenticated, true));
        daemon.returns::<methods::SystemCapabilities>(Capabilities {
            notes: true,
            ..Default::default()
        });
        daemon.on::<methods::NotesList>(|_| Ok(json!({"notes": []})));
        let stores = cx.update(|cx| {
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::stores::areas::wire(&stores, cx);
            stores
        });
        let connects = |cx: &mut TestAppContext| {
            (stores.session).update(cx, |s, cx| {
                s.on_connected(&handshake(Some(false)), request(), cx)
            });
            cx.run_until_parked();
        };
        let notes = |cx: &mut TestAppContext| {
            let held = stores.areas.read_with(cx, |a, _| a.notes.is_some());
            (held, daemon.calls::<methods::NotesList>().len())
        };
        connects(cx);
        assert_eq!(notes(cx), (true, 1));

        let held = daemon.hold::<methods::AuthStatus>();
        let accounts = daemon.hold::<methods::AccountsList>();
        connects(cx);
        assert_eq!(notes(cx), (true, 1), "nobody is known");
        accounts.release();
        cx.run_until_parked();
        assert_eq!(notes(cx), (true, 1), "the same one");
        held.release();
        cx.run_until_parked();
        assert_eq!(notes(cx), (true, 2), "read again");

        daemon.returns::<methods::AccountsList>(list(vec![account("b", "Blake", true, true)]));
        let held = daemon.hold::<methods::AuthStatus>();
        let accounts = daemon.hold::<methods::AccountsList>();
        let mut following = Following::default();
        let mut now = |cx: &mut TestAppContext| cx.update(|cx| following.now(&stores, cx));
        connects(cx);
        assert_eq!(now(cx), None);
        accounts.release();
        cx.run_until_parked();
        assert_eq!(notes(cx), (false, 2), "another's");
        assert_eq!(now(cx).map(|n| n.again), Some(false));
        held.release();
        cx.run_until_parked();
        assert_eq!(now(cx).map(|n| n.again), Some(false), "over before Main");
    }

    /// The window stays as the daemon comes back, also where it does so twice, and goes
    /// where the answer says then. A first start, one after a sign-in page and one that
    /// got no answer show what they always did.
    #[gpui_kit::test]
    fn the_window_stays_while_the_daemon_comes_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<OnboardingProbe>(|_| Ok(json!({"needsOnboarding": false})));
        let store = session(cx, &daemon);
        let routes = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            store.read_with(cx, |s, cx| (s.route(cx), s.shown_route(cx)))
        };
        let connects = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.on_connected(&handshake(Some(false)), request(), cx)
            });
        };
        let signed_in = |is: bool| {
            daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, is)]));
            daemon.returns::<methods::AuthStatus>(match is {
                true => auth(AuthPhase::Authenticated, true),
                false => auth(AuthPhase::Unauthenticated, false),
            });
        };
        signed_in(true);
        let first = daemon.hold::<methods::AuthStatus>();
        connects(cx);
        assert_eq!(
            routes(cx),
            (Route::Unknown, Route::Unknown),
            "a first start"
        );
        first.release();
        assert_eq!(routes(cx), (Route::Main, Route::Main));

        let held = daemon.hold::<methods::AccountsList>();
        for _ in 0..2 {
            connects(cx);
            assert_eq!(routes(cx), (Route::Unknown, Route::Main), "coming back");
        }
        held.release();
        assert_eq!(routes(cx), (Route::Main, Route::Main));

        // That is over then: a change of account shows what it always did.
        let held = daemon.hold::<methods::AuthStatus>();
        store
            .read_with(cx, |s, _| s.accounts().clone())
            .update(cx, |a, cx| {
                a.adopt(list(vec![account("b", "Blake", true, true)]), cx);
            });
        assert_eq!(routes(cx), (Route::Unknown, Route::Unknown), "a change");
        held.release();
        assert_eq!(routes(cx), (Route::Main, Route::Main));

        // Another one is in charge as it comes back, or this one was signed out of: the
        // list of them says so before anybody's page can show.
        for (list, why) in [
            (list(vec![account("c", "Cory", true, true)]), "another"),
            (list(vec![account("c", "Cory", true, false)]), "signed out"),
        ] {
            daemon.returns::<methods::AccountsList>(list);
            let accounts = daemon.hold::<methods::AccountsList>();
            let held = daemon.hold::<methods::AuthStatus>();
            connects(cx);
            assert_eq!(
                routes(cx),
                (Route::Unknown, Route::Main),
                "{why}: not known"
            );
            accounts.release();
            assert_eq!(routes(cx), (Route::Unknown, Route::Unknown), "{why}: known");
            held.release();
            assert_eq!(routes(cx), (Route::Main, Route::Main), "{why}: answered");
        }

        // The list of accounts beside the session's own can say it first.
        let accounts = daemon.hold::<methods::AccountsList>();
        connects(cx);
        assert_eq!(routes(cx), (Route::Unknown, Route::Main));
        store
            .read_with(cx, |s, _| s.accounts().clone())
            .update(cx, |a, cx| {
                a.adopt(list(vec![account("c", "Cory", true, false)]), cx);
            });
        assert_eq!(routes(cx), (Route::Unknown, Route::Unknown), "told beside");
        accounts.release();
        cx.run_until_parked();

        // It was signed out of as it comes back.
        signed_in(false);
        connects(cx);
        assert_eq!(routes(cx), (Route::SignIn, Route::SignIn));
        let held = daemon.hold::<methods::AccountsList>();
        connects(cx);
        assert_eq!(
            routes(cx),
            (Route::Unknown, Route::Unknown),
            "after signing out"
        );
        held.release();

        signed_in(true);
        connects(cx);
        assert_eq!(routes(cx), (Route::Main, Route::Main));
        daemon.on::<methods::AccountsList>(|_| {
            let code = "rpc.daemonUnavailable";
            Err(conduit_daemon::protocol::error(code, "starting"))
        });
        connects(cx);
        assert_eq!(routes(cx), (Route::Unknown, Route::Main));
        for _ in 0..=RESOLVE_ATTEMPTS {
            cx.executor().advance_clock(Duration::from_secs(60));
            cx.run_until_parked();
        }
        assert!(store.read_with(cx, |s, _| s.error.is_some()));
        assert_eq!(routes(cx), (Route::Unknown, Route::Unknown), "it gave up");
    }
}

//! The daemon's process ended under a window that shows the main frame, or the connection
//! to it was lost, and a new session begins. What the session knew is asked for again. The
//! window shows the same as before meanwhile: it is the same account's.

use super::*;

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

    pub(super) fn route_is_known(&mut self) {
        self.coming_back = false;
        self.resolve_attempts = 0;
        self._resolve = None;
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

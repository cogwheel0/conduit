//! The session's `servers.status` answers: reachability checks, and the
//! sign-in page's word on a server that takes no pasted token.

use conduit_protocol::{NoParams, ServerReachability, ServerStatus, methods};
use gpui_kit::Context;

use super::{SessionEvent, SessionStore};

impl SessionStore {
    /// Takes a `servers.status` answer. Out of reach: asked again after
    /// [`super::SERVER_RECHECK`]. Back from that: [`SessionEvent::ServerBack`].
    ///
    /// `auth.status` is read before `servers.status`, and words the pasted-
    /// token notice only with a version the server already gave. An answer
    /// that first says this server takes no pasted token (an upgrade, or the
    /// first word since start) is a new version heard: signed out, the
    /// session reads `auth.status` once more, so the sign-in page says why
    /// Token is gone.
    pub(super) fn adopt_server(&mut self, status: ServerStatus, cx: &mut Context<Self>) {
        let was_unreachable = self.server_unreachable_now();
        let unreachable = status.reachability == ServerReachability::Unreachable;
        let back = was_unreachable && status.reachability == ServerReachability::Reachable;
        let token_retired = !status.takes_pasted_token
            && self.server.as_ref().is_none_or(|was| {
                was.takes_pasted_token || was.active_server_id != status.active_server_id
            });
        self.server = Some(status);
        if unreachable {
            self.recheck_server(cx);
        } else {
            self._recheck = None;
        }
        if back {
            log::info!("session: the server answers again");
            cx.emit(SessionEvent::ServerBack);
        }
        let signed_in = self.auth.as_ref().is_some_and(|a| a.is_authenticated);
        if token_retired && !signed_in {
            let call = self.rpc.call::<methods::AuthStatus>(&NoParams);
            self._auth = Some(self.read(
                call,
                |s, auth, cx| {
                    if let Ok(auth) = auth {
                        s.auth = Some(auth);
                        cx.notify();
                    }
                },
                cx,
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AuthPhase, AuthSnapshot, ServerReachability, ServerStatus, methods};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::super::tests::{auth, handshake, request, server, session};
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn retired(notice: Option<&str>) -> AuthSnapshot {
        AuthSnapshot {
            notice: notice.map(str::to_string),
            ..auth(AuthPhase::Unauthenticated, false)
        }
    }

    fn taking_token(takes: bool) -> ServerStatus {
        ServerStatus {
            takes_pasted_token: takes,
            ..server(ServerReachability::Reachable)
        }
    }

    /// The Mac's own order: `auth.status`, then `servers.status`. A server
    /// first heard as taking no pasted token has `auth.status` read again,
    /// once, and the notice it now gives is shown.
    #[gpui_kit::test]
    fn a_server_first_heard_taking_no_token_reads_the_sign_in_notice_again(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, false)]));
        daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
            Ok(json!({"needsOnboarding": false}))
        });
        // Asked before the server is: no version heard yet, no notice.
        daemon.once::<methods::AuthStatus>(Ok(retired(None)));
        daemon.returns::<methods::AuthStatus>(retired(Some("pastedTokenRetired")));
        daemon.returns::<methods::ServersStatus>(taking_token(false));
        let store = session(cx, &daemon);
        store.update(cx, |s, cx| {
            s.on_connected(&handshake(Some(false)), request(), cx)
        });
        cx.run_until_parked();

        assert_eq!(daemon.calls::<methods::AuthStatus>().len(), 2);
        let notice = store.read_with(cx, |s, _| s.auth.as_ref().and_then(|a| a.notice.clone()));
        assert_eq!(notice.as_deref(), Some("pastedTokenRetired"));

        // Asked again, the same answer: nothing more to read.
        store.update(cx, |s, cx| s.refresh_server(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::AuthStatus>().len(), 2);
    }

    #[gpui_kit::test]
    fn a_server_that_takes_tokens_or_a_signed_in_account_reads_nothing_more(
        cx: &mut TestAppContext,
    ) {
        for (takes, signed_in) in [(true, false), (false, true)] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsList>(list(vec![account(
                "a", "Avery", true, signed_in,
            )]));
            daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
                Ok(json!({"needsOnboarding": false}))
            });
            daemon.returns::<methods::AuthStatus>(if signed_in {
                auth(AuthPhase::Authenticated, true)
            } else {
                retired(None)
            });
            daemon.returns::<methods::ServersStatus>(taking_token(takes));
            let store = session(cx, &daemon);
            store.update(cx, |s, cx| {
                s.on_connected(&handshake(Some(false)), request(), cx)
            });
            cx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::AuthStatus>().len(),
                1,
                "{takes} {signed_in}"
            );
        }
    }
}

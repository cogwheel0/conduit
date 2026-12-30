//! The session's `servers.status` answers: reachability checks, and the
//! sign-in page's word on a server that takes no pasted token.

use std::time::Duration;

use conduit_protocol::{
    AuthSnapshot, NoParams, ServerReachability, ServerStatus, ServerVersionRef, WorkspaceRef,
    methods,
};
use gpui_kit::{App, AppContext as _, Context};

use super::{Backend, SessionEvent, SessionStore};

/// The wait before an owed notice's failed read is tried again.
const NOTICE_RETRY: Duration = Duration::from_secs(2);

/// How many times a failed notice read is tried again.
const NOTICE_RETRIES: u32 = 3;

impl SessionStore {
    /// Takes a `servers.status` answer. Out of reach: asked again after
    /// [`super::SERVER_RECHECK`]. Back from that, or there when it was looked
    /// for ([`Self::look_for_server`]): [`SessionEvent::ServerBack`].
    ///
    /// `auth.status` is read before `servers.status`, and words the pasted-
    /// token notice only with a version the server already gave. An answer
    /// that first says this server takes no pasted token (an upgrade, or the
    /// first word since start) is a new version heard: the notice is owed,
    /// and, signed out, `auth.status` is read again until a read applies. That
    /// read has its own slot: the start-up's own read and its follow-ups are
    /// never replaced. A server that takes pasted tokens again drops it.
    pub(super) fn adopt_server(&mut self, status: ServerStatus, cx: &mut Context<Self>) {
        let was_unreachable = self.server_unreachable_now();
        let unreachable = status.reachability == ServerReachability::Unreachable;
        let owed = std::mem::take(&mut self.owes_server_back);
        let reachable = status.reachability == ServerReachability::Reachable;
        let back = reachable && (was_unreachable || owed);
        if back && was_unreachable {
            self.looked_for.clear();
        }
        if status.takes_pasted_token {
            self.notice_owed = false;
            self._notice = None;
        } else if self.server.as_ref().is_none_or(|was| {
            was.takes_pasted_token || was.active_server_id != status.active_server_id
        }) {
            self.notice_owed = true;
        }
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
        if self._notice.is_none() {
            self.read_owed_notice(0, cx);
        }
    }

    /// Another account is in charge: nothing is known of its server, or owed.
    pub(super) fn forget_server(&mut self) {
        self.server = None;
        self._status = None;
        self._recheck = None;
        self.owes_server_back = false;
        self.looked_for.clear();
    }

    /// The last `servers.status` answer said out of reach.
    pub(super) fn server_unreachable_now(&self) -> bool {
        self.server
            .as_ref()
            .is_some_and(|s| s.reachability == ServerReachability::Unreachable)
    }

    /// Asks after a server that a read of `item` did not reach. If it answers
    /// by then, that is told once for each item until it is read or the server
    /// was away: a server that answers here and not there would else be asked
    /// in a circle.
    pub fn look_for_server(&mut self, item: WorkspaceRef, cx: &mut Context<Self>) {
        if !self.looked_for.contains(&item) {
            self.looked_for.push(item);
            self.owes_server_back = true;
        }
        self.refresh_server(cx);
    }

    /// `item` was read: the next read of it that fails is told again.
    pub fn item_read(&mut self, item: &WorkspaceRef) {
        self.looked_for.retain(|i| i != item);
    }

    /// The active server's version and the newest one supported, while the
    /// core owes the notice that the server is newer.
    pub fn version_notice(&self, cx: &App) -> Option<(&str, &str)> {
        let server = self.server.as_ref().filter(|s| s.version_notice)?;
        let version = server.version.as_deref()?;
        (self.backend(cx) == Some(Backend::OpenWebUi))
            .then_some((version, server.max_supported_version.as_str()))
    }

    /// Puts [`Self::version_notice`] away. The core remembers it for this
    /// server and version.
    pub fn dismiss_version_notice(&mut self, cx: &mut Context<Self>) {
        let Some(server) = self.server.as_mut().filter(|s| s.version_notice) else {
            return;
        };
        server.version_notice = false;
        let Some(server_id) = server.active_server_id.clone() else {
            return;
        };
        let seen = ServerVersionRef {
            server_id,
            version: server.version.clone(),
        };
        let call = self.rpc.call::<methods::ServersDismissVersionNotice>(&seen);
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::warn!("servers.dismissVersionNotice: {e}");
            }
        })
        .detach();
        cx.notify();
    }

    /// Takes the start-up's `auth.status`. It may land after the notice's
    /// own read and carry no notice: one that a server taking no pasted
    /// token calls for is then owed again, and read at once (the
    /// `servers.status` read after it may fail).
    pub(super) fn adopt_start_up_auth(&mut self, auth: AuthSnapshot, cx: &mut Context<Self>) {
        let takes = self.server.as_ref().map(|s| s.takes_pasted_token);
        if auth.notice.is_none() && takes == Some(false) {
            self.notice_owed = true;
        }
        self.auth = Some(auth);
        if self._notice.is_none() {
            self.read_owed_notice(0, cx);
        }
    }

    /// Reads `auth.status` for an owed notice, signed out. A failed read is
    /// tried again after [`NOTICE_RETRY`], [`NOTICE_RETRIES`] times; after
    /// that the notice stays owed for the next `servers.status` answer.
    fn read_owed_notice(&mut self, failed: u32, cx: &mut Context<Self>) {
        let signed_in = self.auth.as_ref().is_some_and(|a| a.is_authenticated);
        if !self.notice_owed || signed_in {
            return;
        }
        let call = self.rpc.call::<methods::AuthStatus>(&NoParams);
        self._notice = Some(self.read(
            call,
            move |s, auth, cx| {
                s._notice = None;
                match auth {
                    Ok(auth) => {
                        s.notice_owed = false;
                        s.auth = Some(auth);
                        cx.notify();
                    }
                    Err(e) if failed < NOTICE_RETRIES => {
                        log::warn!("session: the sign-in notice: {e}");
                        let timer = cx.background_executor().timer(NOTICE_RETRY);
                        s._notice = Some(s.read(
                            timer,
                            move |s, _, cx| {
                                s._notice = None;
                                s.read_owed_notice(failed + 1, cx);
                            },
                            cx,
                        ));
                    }
                    Err(e) => log::warn!("session: the sign-in notice: {e}"),
                }
            },
            cx,
        ));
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

    /// An account whose server is newer than this app knows: said until it is
    /// put away, which the core is told once, with the version that was shown.
    #[gpui_kit::test]
    fn a_newer_server_is_said_until_it_is_put_away(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, true)]));
        daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
            Ok(json!({"needsOnboarding": false}))
        });
        daemon.returns::<methods::AuthStatus>(auth(AuthPhase::Authenticated, true));
        let newer = ServerStatus {
            version: Some("99.0.0".into()),
            is_version_supported: false,
            version_notice: true,
            ..server(ServerReachability::Reachable)
        };
        daemon.returns::<methods::ServersStatus>(newer);
        daemon.on::<methods::ServersDismissVersionNotice>(|_| Ok(json!({"ok": true})));
        let store = session(cx, &daemon);
        store.update(cx, |s, cx| {
            s.on_connected(&handshake(Some(false)), request(), cx)
        });
        cx.run_until_parked();
        store.read_with(cx, |s, cx| {
            assert_eq!(s.version_notice(cx), Some(("99.0.0", "0.13.2")));
        });

        store.update(cx, |s, cx| {
            s.dismiss_version_notice(cx);
            s.dismiss_version_notice(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, cx| assert_eq!(s.version_notice(cx), None));
        assert_eq!(
            daemon.calls::<methods::ServersDismissVersionNotice>(),
            vec![json!({"serverId": "a", "version": "99.0.0"})]
        );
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

    /// The notice's read never takes the place of the start-up's own: an
    /// answer saying no pasted token while the start-up's `auth.status` is
    /// still out leaves that read to apply (and the route to resolve), and a
    /// notice read that fails is tried again until one applies.
    #[gpui_kit::test]
    fn the_notice_read_leaves_the_start_up_read_alone_and_stays_owed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, false)]));
        daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
            Ok(json!({"needsOnboarding": false}))
        });
        // The start-up's read (held), then a notice read that fails, then
        // the daemon's word with the notice.
        daemon.once::<methods::AuthStatus>(Ok(retired(None)));
        daemon.once::<methods::AuthStatus>(Err(lost()));
        daemon.returns::<methods::AuthStatus>(retired(Some("pastedTokenRetired")));
        daemon.returns::<methods::ServersStatus>(taking_token(false));
        let held = daemon.hold_one::<methods::AuthStatus>(0);
        let store = session(cx, &daemon);
        store.update(cx, |s, cx| {
            s.on_connected(&handshake(Some(false)), request(), cx)
        });
        cx.run_until_parked();
        // `servers.status` answers while the start-up's read is still out.
        store.update(cx, |s, cx| s.refresh_server(cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        cx.executor().advance_clock(super::NOTICE_RETRY);
        cx.run_until_parked();

        assert_ne!(
            store.read_with(cx, |s, cx| s.route(cx)),
            crate::stores::session::Route::Unknown,
            "the start-up's read applied"
        );
        let notice = store.read_with(cx, |s, _| s.auth.as_ref().and_then(|a| a.notice.clone()));
        assert_eq!(
            notice.as_deref(),
            Some("pastedTokenRetired"),
            "the owed read came"
        );
    }

    fn lost() -> conduit_daemon::protocol::RpcError {
        conduit_daemon::protocol::error(conduit_daemon::protocol::codes::DISCONNECTED, "lost")
    }

    fn notice(
        store: &gpui_kit::Entity<super::SessionStore>,
        cx: &TestAppContext,
    ) -> Option<String> {
        store.read_with(cx, |s, _| s.auth.as_ref().and_then(|a| a.notice.clone()))
    }

    /// With the connection intact and no later `servers.status` answer, a
    /// failed notice read is tried again on its own, a bounded number of
    /// times.
    #[gpui_kit::test]
    fn a_failed_notice_read_is_tried_again_a_few_times(cx: &mut TestAppContext) {
        for comes_after in [Some(2), None] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, false)]));
            daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
                Ok(json!({"needsOnboarding": false}))
            });
            daemon.once::<methods::AuthStatus>(Ok(retired(None)));
            for _ in 0..comes_after.unwrap_or(super::NOTICE_RETRIES + 1) {
                daemon.once::<methods::AuthStatus>(Err(lost()));
            }
            daemon.returns::<methods::AuthStatus>(retired(Some("pastedTokenRetired")));
            daemon.returns::<methods::ServersStatus>(taking_token(false));
            let store = session(cx, &daemon);
            store.update(cx, |s, cx| {
                s.on_connected(&handshake(Some(false)), request(), cx)
            });
            cx.run_until_parked();
            for _ in 0..super::NOTICE_RETRIES + 2 {
                cx.executor().advance_clock(super::NOTICE_RETRY);
                cx.run_until_parked();
            }

            let reads = daemon.calls::<methods::AuthStatus>().len() as u32;
            match comes_after {
                Some(failed) => {
                    assert_eq!(notice(&store, cx).as_deref(), Some("pastedTokenRetired"));
                    assert_eq!(reads, 2 + failed);
                }
                None => {
                    assert_eq!(notice(&store, cx), None);
                    assert_eq!(reads, 2 + super::NOTICE_RETRIES, "bounded");
                }
            }
        }
    }

    /// `servers.status` answers before the start-up's `auth.status` lands,
    /// and the notice read lands first: the older start-up snapshot does
    /// not leave the form without the notice, whether or not the
    /// `servers.status` read after it answers.
    #[gpui_kit::test]
    fn a_start_up_read_landing_after_the_notice_does_not_drop_it(cx: &mut TestAppContext) {
        for status_after in ["answers", "fails"] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, false)]));
            daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
                Ok(json!({"needsOnboarding": false}))
            });
            daemon.once::<methods::AuthStatus>(Ok(retired(None)));
            daemon.returns::<methods::AuthStatus>(retired(Some("pastedTokenRetired")));
            daemon.once::<methods::ServersStatus>(Ok(taking_token(false)));
            if status_after == "answers" {
                daemon.returns::<methods::ServersStatus>(taking_token(false));
            } else {
                daemon.on::<methods::ServersStatus>(|_| Err(lost()));
            }
            let held = daemon.hold_one::<methods::AuthStatus>(0);
            let store = session(cx, &daemon);
            store.update(cx, |s, cx| {
                s.on_connected(&handshake(Some(false)), request(), cx)
            });
            cx.run_until_parked();
            store.update(cx, |s, cx| s.refresh_server(cx));
            cx.run_until_parked();
            assert_eq!(notice(&store, cx).as_deref(), Some("pastedTokenRetired"));

            held.release();
            cx.run_until_parked();
            assert_eq!(
                notice(&store, cx).as_deref(),
                Some("pastedTokenRetired"),
                "servers.status {status_after}"
            );
        }
    }

    /// A notice read still out when the server says it takes pasted tokens
    /// again sets nothing when it lands.
    #[gpui_kit::test]
    fn a_server_taking_tokens_again_drops_the_notice_read_in_flight(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, false)]));
        daemon.on::<crate::stores::session::OnboardingProbe>(|_| {
            Ok(json!({"needsOnboarding": false}))
        });
        daemon.once::<methods::AuthStatus>(Ok(retired(None)));
        daemon.returns::<methods::AuthStatus>(retired(Some("pastedTokenRetired")));
        daemon.once::<methods::ServersStatus>(Ok(taking_token(false)));
        daemon.returns::<methods::ServersStatus>(taking_token(true));
        // The start-up's read answers; the notice read is held.
        let held = daemon.hold_one::<methods::AuthStatus>(1);
        let store = session(cx, &daemon);
        store.update(cx, |s, cx| {
            s.on_connected(&handshake(Some(false)), request(), cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::AuthStatus>().len(), 2);
        store.update(cx, |s, cx| s.refresh_server(cx));
        cx.run_until_parked();

        held.release();
        cx.run_until_parked();
        assert_eq!(notice(&store, cx), None);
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

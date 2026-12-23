//! The phone's Connection Issue (`connection_issue_page.dart`), in the
//! setup window: the active account kept its session, but its server turns
//! it away. Most often a sign-in proxy in front of the server whose session
//! expired, which Sign In to Proxy Again renews in place (the proxy's page
//! in a browser window, `shell/sso.rs`, then `auth.renewProxy` into the same
//! account). Try Again checks the kept session again (`auth.retry`); Sign
//! Out leaves the account, as everywhere else.
//!
//! Nothing here signs out by itself: the account, its chats and its sign-in
//! stay until the user chooses.

use std::collections::BTreeMap;
use std::rc::Rc;

use conduit_components::views::kit::Button;
use conduit_components::views::onboarding::title_block;
use conduit_daemon::RpcError;
use conduit_protocol::{AuthSnapshot, ExternalAuthCompletion, NoParams, methods};
use gpui_kit::prelude::*;
use gpui_kit::{App, AsyncWindowContext, ClickEvent, Context, Role, WeakEntity, Window, div, px};

use crate::l10n::ActiveL10n as _;
use crate::shell::sso::{SsoOutcome, run_proxy_sso};
use crate::stores::Stores;
use crate::views::forms::{form_buttons, form_error, form_note};
use crate::views::sign_in::server_chip;
use crate::views::words;

/// A session's error as a window compares it: its code and arguments.
type SessionState = (Option<String>, BTreeMap<String, String>);

/// What the page is doing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Busy {
    Idle,
    /// Try Again: the kept session is checked again.
    Retrying,
    /// Sign In to Proxy Again: the proxy's page, then the renewal.
    Renewing,
}

pub struct ConnectionIssueView {
    stores: Stores,
    pub busy: Busy,
    /// The try running now, and the account it is for: another account in
    /// charge ends it here at once, and an answer to an older try changes
    /// nothing.
    try_id: u64,
    try_scope: Option<(Option<String>, bool)>,
    /// Why the last try didn't work, when it says more than the page. A
    /// refusal the session keeps is drawn from the session instead
    /// ([`Self::shown_error`]), so another window's later try clears it here.
    pub error: Option<String>,
    /// The session's state that [`Self::error`] came after when it failed
    /// here and not in the session (Sign In to Proxy Again): it is shown over
    /// the session's refusal until the session's state changes, and that
    /// change drops it for good, the same refusal coming back included.
    over: Option<SessionState>,
    /// A refusal for a server set to Always that Sign In to Proxy Again met
    /// here before the session said it: worded only when shown, and gone
    /// with [`Self::over`].
    refused_here: Option<RpcError>,
    /// Tries that came back (Try Again, Sign In to Proxy Again). The status
    /// line is drawn under this number, so each outcome is a new live
    /// region and VoiceOver hears it, even the same words as the last one
    /// when no "Connecting…" frame was drawn between them (a refusal that
    /// comes back within a frame).
    pub tries: usize,
}

impl ConnectionIssueView {
    pub fn new(stores: Stores, _: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&stores.session, |s: &mut Self, _, cx| {
            if s.over
                .as_ref()
                .is_some_and(|over| *over != s.session_state(cx))
            {
                s.over = None;
                s.refused_here = None;
            }
            cx.notify()
        })
        .detach();
        cx.observe(&stores.accounts, |s: &mut Self, _, cx| s.follow_account(cx))
            .detach();
        Self {
            stores,
            busy: Busy::Idle,
            try_id: 0,
            try_scope: None,
            error: None,
            over: None,
            refused_here: None,
            tries: 0,
        }
    }

    /// Starts a try for the account in charge; its answers carry the id.
    fn begin(&mut self, busy: Busy, cx: &mut Context<Self>) -> u64 {
        self.try_id += 1;
        self.try_scope = Some(self.scope(cx));
        self.busy = busy;
        self.error = None;
        self.over = None;
        self.refused_here = None;
        cx.notify();
        self.try_id
    }

    /// Another account took over while a try ran: that try is not this
    /// account's, so the page is free for this one's at once.
    fn follow_account(&mut self, cx: &mut Context<Self>) {
        if self.busy == Busy::Idle || self.try_scope == Some(self.scope(cx)) {
            return;
        }
        self.try_id += 1;
        self.try_scope = None;
        self.busy = Busy::Idle;
        self.error = None;
        self.over = None;
        self.refused_here = None;
        cx.notify();
    }

    /// An answer for try [id]: true when it is still the one running.
    fn answers(&self, id: u64) -> bool {
        self.try_id == id
    }

    /// What the page says went wrong: the refusal the session keeps for a
    /// server set to Always, as every window sees it, else this window's
    /// last try; a failure here after that refusal is shown over it.
    pub fn shown_error(&self, cx: &App) -> Option<String> {
        let here = self
            .refused_here
            .as_ref()
            .and_then(|e| words::tailscale_always_refusal(e, cx.l10n()))
            .or_else(|| self.error.clone());
        match (self.session_refusal(cx), here) {
            (Some(_), Some(here)) if self.over.as_ref() == Some(&self.session_state(cx)) => {
                Some(here)
            }
            (Some(refused), _) => Some(refused),
            (None, here) => here,
        }
    }

    /// The session's state as this window compares it: its error's code and
    /// arguments, never their words, so another language changes nothing.
    fn session_state(&self, cx: &App) -> SessionState {
        self.stores
            .session
            .read(cx)
            .auth
            .as_ref()
            .map(|a| (a.error_code.clone(), a.error_args.clone()))
            .unwrap_or_default()
    }

    /// Why the session is kept and not used, in words.
    fn session_refusal(&self, cx: &App) -> Option<String> {
        self.stores
            .session
            .read(cx)
            .auth
            .as_ref()
            .and_then(|a| words::session_refused(a.error_code.as_deref(), &a.error_args, cx.l10n()))
    }

    /// Sign In to Proxy Again failed here: said over the session's state as
    /// it is now. A failure that is the session's refusal itself keeps
    /// nothing here, so nothing is left once that refusal goes.
    fn failed_here(&mut self, refusal: bool, cx: &mut Context<Self>) {
        self.refused_here = None;
        if refusal {
            self.error = None;
            self.over = None;
        } else {
            self.error = Some(cx.l10n().desktop_proxy_sign_in_failed());
            self.over = Some(self.session_state(cx));
        }
    }

    /// The account's server is reached through a sign-in proxy whose
    /// session the account keeps.
    pub fn can_renew_proxy(&self, cx: &App) -> bool {
        self.stores
            .session
            .read(cx)
            .auth
            .as_ref()
            .is_some_and(|a| a.can_renew_proxy)
    }

    /// While a try runs, the page stays (the session reads as loading
    /// meanwhile, which alone would show "Opening your data").
    pub fn holds(&self) -> bool {
        self.busy != Busy::Idle
    }

    /// The account a try is for ([`Self::begin`]).
    fn scope(&self, cx: &App) -> (Option<String>, bool) {
        crate::views::sign_in::sign_in_scope(self.stores.accounts.read(cx))
    }

    fn server(&self, cx: &App) -> Option<(String, String)> {
        let accounts = self.stores.accounts.read(cx);
        let a = accounts.active()?;
        Some((a.connection.name.clone(), a.connection.url.clone()))
    }

    /// Try Again.
    pub fn retry(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy != Busy::Idle {
            return;
        }
        let id = self.begin(Busy::Retrying, cx);
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::AuthRetry>(&NoParams);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.answers(id) {
                        s.settle(result, cx)
                    }
                });
            },
        )
        .detach();
    }

    /// Sign In to Proxy Again: the proxy's sign-in in a browser window, then
    /// its new session saved into this account.
    pub fn renew_proxy(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy != Busy::Idle {
            return;
        }
        let Some((name, url)) = self.server(cx) else {
            return;
        };
        let l10n = cx.l10n().clone();
        let id = self.begin(Busy::Renewing, cx);
        // The account this window is for: the daemon refuses the capture
        // for any other.
        let account = self.scope(cx).0;
        let rpc = self.stores.connection.read(cx).rpc();
        let outcome = run_proxy_sso(&url, None, l10n.desktop_sso_window_title(&name), cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let completion = match outcome.await {
                    SsoOutcome::Captured {
                        origin,
                        cookies,
                        token,
                    } => ExternalAuthCompletion {
                        origin,
                        cookies,
                        token,
                        account,
                    },
                    SsoOutcome::Cancelled => {
                        let _ = this.update(cx, |s, cx| {
                            if s.answers(id) {
                                s.busy = Busy::Idle;
                                cx.notify();
                            }
                        });
                        return;
                    }
                    _ => {
                        let _ = this.update(cx, |s, cx| {
                            if s.answers(id) {
                                s.busy = Busy::Idle;
                                s.tries += 1;
                                s.failed_here(false, cx);
                                cx.notify();
                            }
                        });
                        return;
                    }
                };
                // The browser flow can take minutes: what it captured is
                // never sent once the page has moved on to another account.
                if !this.update(cx, |s, _| s.answers(id)).unwrap_or(false) {
                    return;
                }
                let result = rpc.call::<methods::AuthRenewProxy>(&completion).await;
                let _ = this.update(cx, |s, cx| {
                    if s.answers(id) {
                        s.settle(result, cx)
                    }
                });
            },
        )
        .detach();
    }

    fn settle(&mut self, result: Result<AuthSnapshot, RpcError>, cx: &mut Context<Self>) {
        let renewing = self.busy == Busy::Renewing;
        self.busy = Busy::Idle;
        self.tries += 1;
        self.over = None;
        self.refused_here = None;
        match result {
            Ok(snapshot) => {
                let failed = !snapshot.is_authenticated && !snapshot.is_loading;
                let refusal = words::session_refused(
                    snapshot.error_code.as_deref(),
                    &snapshot.error_args,
                    cx.l10n(),
                )
                .is_some();
                if failed && renewing {
                    self.failed_here(refusal, cx);
                } else if failed {
                    self.error = Some(cx.l10n().could_not_connect_generic());
                }
                self.stores
                    .session
                    .update(cx, |s, cx| s.adopt_auth(snapshot, cx));
            }
            Err(e) => {
                log::warn!("connection issue: {e}");
                // A refusal for a server set to Always is the session's to
                // say, as `auth.changed` brings it: no copy of its words is
                // kept here.
                let refusal = words::tailscale_always_refusal(&e, cx.l10n()).is_some();
                if renewing && refusal && self.session_refusal(cx).is_none() {
                    // Refused before the session said so (Tailscale went
                    // while the proxy's page was open): said here until
                    // the session's state changes.
                    self.error = None;
                    self.refused_here = Some(e);
                    self.over = Some(self.session_state(cx));
                } else if renewing {
                    self.failed_here(refusal, cx);
                } else {
                    self.error = Some(cx.l10n().could_not_connect_generic());
                }
            }
        }
        cx.notify();
    }

    pub fn sign_out(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy != Busy::Idle {
            return;
        }
        crate::views::accounts::sign_out_active(&self.stores, window, cx);
    }

    /// A new issue starts without the last one's words.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        if self.busy == Busy::Idle {
            self.error = None;
            self.over = None;
            self.refused_here = None;
            cx.notify();
        }
    }
}

impl Render for ConnectionIssueView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let this = cx.entity().downgrade();
        let handler = |f: fn(&mut ConnectionIssueView, &mut Window, &mut Context<Self>)| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = this.update(cx, |s, cx| f(s, window, cx));
            })
        };
        let proxy = self.can_renew_proxy(cx);
        let idle = self.busy == Busy::Idle;
        // What went wrong: the proxy's session, or the server turning the
        // account away; a failed try says why instead.
        let status = match (self.shown_error(cx), self.busy) {
            (_, Busy::Retrying) | (_, Busy::Renewing) => {
                form_note(l10n.desktop_connecting(), false, cx).into_any_element()
            }
            (Some(e), _) => form_error("connection-issue-error", e, cx).into_any_element(),
            (None, _) => form_error(
                "connection-issue-status",
                if proxy {
                    l10n.desktop_proxy_session_ended()
                } else {
                    l10n.could_not_connect_generic()
                },
                cx,
            )
            .into_any_element(),
        };
        let mut buttons = vec![
            Button::new("connection-issue-sign-out", l10n.desktop_sign_out())
                .disabled(!idle)
                .on_click(handler(|s, window, cx| s.sign_out(window, cx)))
                .into_any_element(),
        ];
        let retry = Button::new(
            "connection-issue-retry",
            if self.busy == Busy::Retrying {
                l10n.desktop_connecting()
            } else {
                l10n.desktop_try_again()
            },
        )
        .disabled(!idle)
        .on_click(handler(|s, window, cx| s.retry(window, cx)));
        if proxy {
            buttons.push(retry.into_any_element());
            buttons.push(
                Button::new(
                    "connection-issue-renew",
                    if self.busy == Busy::Renewing {
                        l10n.desktop_signing_in()
                    } else {
                        l10n.proxy_auth_sign_in_again()
                    },
                )
                .primary()
                .disabled(!idle)
                .on_click(handler(|s, window, cx| s.renew_proxy(window, cx)))
                .into_any_element(),
            );
        } else {
            buttons.push(retry.primary().into_any_element());
        }
        div()
            .id("connection-issue")
            .role(Role::Form)
            .aria_label(l10n.connection_issue_title())
            .flex()
            .flex_col()
            .gap(px(18.))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap(px(14.))
                    .child(server_chip(&self.stores, cx))
                    .child(title_block(
                        &l10n.connection_issue_title(),
                        &l10n.connection_issue_subtitle(),
                        false,
                        cx,
                    )),
            )
            // Each try's outcome under its own id: a new live region, spoken
            // when it draws (see `tries`).
            .child(
                div()
                    .id(("connection-issue-outcome", self.tries))
                    .flex()
                    .flex_col()
                    .child(status),
            )
            .child(form_buttons(buttons))
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{Entity, TestAppContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn another_account_gets_its_own_try_while_the_last_ones_is_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let issue: AuthSnapshot = serde_json::from_value(serde_json::json!({
            "phase": "error", "isAuthenticated": false, "hasToken": true, "isLoading": false
        }))
        .unwrap();
        let signed_in: AuthSnapshot = serde_json::from_value(serde_json::json!({
            "phase": "authenticated", "isAuthenticated": true, "hasToken": true,
            "isLoading": false
        }))
        .unwrap();
        // A's server takes A's session; B's still turns B's away.
        daemon
            .once::<methods::AuthRetry>(Ok(signed_in))
            .returns::<methods::AuthRetry>(issue);
        let held = daemon.hold_one::<methods::AuthRetry>(0);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let two = |active_a: bool| {
            list(vec![
                account("a", "Avery", active_a, true),
                account("b", "Blake", !active_a, true),
            ])
        };
        stores.accounts.update(cx, |a, cx| a.adopt(two(true), cx));
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| ConnectionIssueView::new(s, window, cx));
        view.update_in(vcx, |v, window, cx| v.retry(window, cx));
        assert_eq!(view.read_with(vcx, |v, _| v.busy), Busy::Retrying);
        // B takes over (another window switched) while A's try is out.
        stores.accounts.update(vcx, |a, cx| a.adopt(two(false), cx));
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, _| v.busy),
            Busy::Idle,
            "A's try still held B's page"
        );
        view.update_in(vcx, |v, window, cx| v.retry(window, cx));
        assert_eq!(view.read_with(vcx, |v, _| v.busy), Busy::Retrying);
        // A's answer lands: B's try is still the one running.
        held.release();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::AuthRetry>().len(), 2);
        assert!(
            stores.session.read_with(vcx, |s, _| s
                .auth
                .as_ref()
                .is_some_and(|a| !a.is_authenticated)),
            "A's answer was adopted for B"
        );
    }

    fn issue(code: &str, args: serde_json::Value) -> AuthSnapshot {
        serde_json::from_value(serde_json::json!({
            "phase": "error", "isAuthenticated": false, "hasToken": true,
            "isLoading": false, "errorCode": code, "errorArgs": args,
        }))
        .unwrap()
    }

    fn refusal(reason: &str) -> RpcError {
        RpcError {
            code: conduit_protocol::ErrorCode::TailscaleNotConnected,
            args: [("reason", reason), ("routing", "always")]
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .into(),
            debug_message: None,
            retryable: true,
        }
    }

    /// The page for one signed-in account, over [daemon]; the directory
    /// lives as long as the first value.
    fn open<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (
        tempfile::TempDir,
        Stores,
        Entity<ConnectionIssueView>,
        &'a mut gpui_kit::VisualTestContext,
    ) {
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| ConnectionIssueView::new(s, window, cx));
        (temp, stores, view, vcx)
    }

    /// An account held back by another one's unfinished sign-out says that.
    #[gpui_kit::test]
    fn an_account_held_by_an_unfinished_sign_out_says_why(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        let words = vcx.update(|_, cx| cx.l10n().earlier_sign_in_not_cleared());
        let held = issue(
            "auth.signInFailed",
            serde_json::json!({"reason": "signOutUnfinished"}),
        );
        stores.session.update(vcx, |s, cx| s.adopt_auth(held, cx));
        assert_eq!(view.read_with(vcx, |v, cx| v.shown_error(cx)), Some(words));
    }

    /// A Retry refused because the server is set to Always use Tailscale
    /// says so, from the snapshot's code and arguments.
    #[gpui_kit::test]
    fn a_retry_refused_for_a_server_set_to_always_says_why(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::AuthRetry>(Ok(issue(
            "net.tailscaleNotConnected",
            serde_json::json!({"routing": "always", "reason": "notInBuild"}),
        )));
        let (_temp, _, view, vcx) = open(&daemon, cx);
        let not_in_build = vcx.update(|_, cx| cx.l10n().tailscale_always_not_in_build());
        view.update_in(vcx, |v, window, cx| v.retry(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, cx| v.shown_error(cx)),
            Some(not_in_build)
        );
    }

    /// Another window's later try, answered otherwise, clears the refusal
    /// the session kept: this window stops saying it too, whether its own
    /// Retry came back as the snapshot or as the error.
    #[gpui_kit::test]
    fn a_refusal_another_window_cleared_is_no_longer_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let refused_issue = || {
            issue(
                "net.tailscaleNotConnected",
                serde_json::json!({"routing": "always", "reason": "off"}),
            )
        };
        daemon
            .once::<methods::AuthRetry>(Ok(refused_issue()))
            .once::<methods::AuthRetry>(Err(refusal("off")));
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        let (refused, generic) = vcx.update(|_, cx| {
            let l = cx.l10n();
            (
                l.tailscale_always_not_connected(),
                l.could_not_connect_generic(),
            )
        });
        for answer in ["snapshot", "error"] {
            view.update_in(vcx, |v, window, cx| v.retry(window, cx));
            vcx.run_until_parked();
            // The session as `auth.status` answers it after the try
            // (`auth.changed`): the core keeps the refusal.
            stores
                .session
                .update(vcx, |s, cx| s.adopt_auth(refused_issue(), cx));
            vcx.run_until_parked();
            assert_eq!(
                view.read_with(vcx, |v, cx| v.shown_error(cx)),
                Some(refused.clone()),
                "{answer}"
            );
            // Then another window's try is answered otherwise.
            stores.session.update(vcx, |s, cx| {
                s.adopt_auth(issue("net.connectionFailed", serde_json::json!({})), cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                view.read_with(vcx, |v, cx| v.shown_error(cx)),
                Some(generic.clone()),
                "{answer}"
            );
        }
    }

    fn refused_off() -> AuthSnapshot {
        issue(
            "net.tailscaleNotConnected",
            serde_json::json!({"routing": "always", "reason": "off"}),
        )
    }

    fn connection_failed() -> RpcError {
        RpcError {
            code: conduit_protocol::ErrorCode::ConnectionFailed,
            args: Default::default(),
            debug_message: None,
            retryable: true,
        }
    }

    /// A failure in this window after the session's refusal (Sign In to
    /// Proxy Again failing) is shown over that refusal, and only over it:
    /// once the session says anything else, that is what counts, the same
    /// refusal coming back included.
    #[gpui_kit::test]
    fn a_later_failure_here_shows_over_an_older_refusal(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        let (proxy_failed, not_connected) = vcx.update(|_, cx| {
            let l = cx.l10n();
            (
                l.desktop_proxy_sign_in_failed(),
                l.tailscale_always_not_connected(),
            )
        });
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.run_until_parked();
            view.read_with(vcx, |v, cx| v.shown_error(cx))
        };
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(refused_off(), cx));
        view.update(vcx, |v, cx| {
            v.busy = Busy::Renewing;
            v.settle(Err(connection_failed()), cx);
        });
        assert_eq!(shown(vcx), Some(proxy_failed.clone()));
        // Another window's Retry is answered otherwise: this window's own
        // failure is all there is to say.
        stores.session.update(vcx, |s, cx| {
            s.adopt_auth(issue("net.connectionFailed", serde_json::json!({})), cx)
        });
        assert_eq!(shown(vcx), Some(proxy_failed));
        // Then the same refusal again: it is newer than the failure here.
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(refused_off(), cx));
        assert_eq!(shown(vcx), Some(not_connected));
    }

    /// What the failure here was shown over is the session's state, not
    /// its words: another language changes nothing.
    #[gpui_kit::test]
    fn a_failure_here_stays_shown_in_another_language(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        let proxy_failed = vcx.update(|_, cx| cx.l10n().desktop_proxy_sign_in_failed());
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(refused_off(), cx));
        view.update(vcx, |v, cx| {
            v.busy = Busy::Renewing;
            v.settle(Err(connection_failed()), cx);
        });
        vcx.update(|_, cx| cx.set_global(crate::l10n::L10n::new("de")));
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, cx| v.shown_error(cx)),
            Some(proxy_failed)
        );
    }

    /// Sign In to Proxy Again refused for Tailscale before the session says
    /// so: this window says why, until the session's state changes.
    #[gpui_kit::test]
    fn a_renewal_refused_before_the_session_knows_says_why(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        let not_connected = vcx.update(|_, cx| cx.l10n().tailscale_always_not_connected());
        view.update(vcx, |v, cx| {
            v.busy = Busy::Renewing;
            v.settle(Err(refusal("off")), cx);
        });
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, cx| v.shown_error(cx)),
            Some(not_connected)
        );
        stores.session.update(vcx, |s, cx| {
            s.adopt_auth(issue("net.connectionFailed", serde_json::json!({})), cx)
        });
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, cx| v.shown_error(cx)), None);
    }

    /// Sign In to Proxy Again refused for Tailscale keeps nothing of its
    /// own: once the session's refusal goes, nothing stale is left.
    #[gpui_kit::test]
    fn a_renewal_refused_for_tailscale_leaves_no_failure_of_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_temp, stores, view, vcx) = open(&daemon, cx);
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(refused_off(), cx));
        view.update(vcx, |v, cx| {
            v.busy = Busy::Renewing;
            v.settle(Err(refusal("off")), cx);
        });
        stores.session.update(vcx, |s, cx| {
            s.adopt_auth(issue("net.connectionFailed", serde_json::json!({})), cx)
        });
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, cx| v.shown_error(cx)), None);
    }
}

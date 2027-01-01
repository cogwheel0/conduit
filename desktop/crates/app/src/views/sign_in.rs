//! Sign-in for the active Open WebUI account: email and password, LDAP, a
//! session token (`auth.*`; the phone's Token, never an API key), or single
//! sign-on in a browser window: through the server's own page on Open WebUI
//! 0.14.2 and later (`auth.beginWebSignIn`), else by reading the session the
//! window signed in (`auth.completeExternal`). A password or LDAP
//! sign-in the server answers with a second step continues in
//! [`TwoStepView`], in place of the form.
//!
//! The account comes from the session: its server shows in a chip at the
//! top. An addition (from Accounts) can be cancelled back to the account it
//! started from (`accounts.cancelAdd`); a first account can go back to a
//! different server (the unfinished account is removed).

mod https;

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::theme::with_alpha;
use conduit_components::views::kit::{Button, Segment, Segmented, icon_tile};
use conduit_components::views::onboarding::{back_link, link, title_block};
use conduit_daemon::RpcError;
use conduit_protocol::{
    ApiKeyLogin, AuthPhase, AuthSnapshot, ErrorCode, ExternalAuthCompletion, PasswordLogin,
    WebSignInCancel, WebSignInStart, WebSignInStarted, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, ClickEvent, Context, Entity, Role, SharedString,
    Subscription, WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sso::attempt::Attempt;
use crate::shell::sso::proxy_sign_in;
use crate::shell::sso::web_sign_in::{SsoPath, WebSignInOutcome, run_web_sign_in, sso_path};
use crate::shell::sso::{SsoOutcome, run_sso};
use crate::stores::Stores;
use crate::stores::accounts::AccountChange;
use crate::views::forms::{
    self, field, field_hinted, form_buttons, form_error, form_group, form_note, form_note_answered,
    group_footer, host_of,
};
use crate::views::two_step::TwoStepView;
use crate::views::{privacy, words};

/// How the user signs in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Password,
    Ldap,
    /// A session token (JWT) copied from Open WebUI on the web, as the
    /// phone's Token: Open WebUI's API keys (`sk-…`) cannot sign in.
    Token,
}

impl Method {
    pub const ALL: [Self; 3] = [Self::Password, Self::Ldap, Self::Token];

    /// The methods a server offers: no Token where the server takes no
    /// pasted token (`ServerStatus.takesPastedToken`, Open WebUI 0.14.2 and
    /// later).
    pub fn offered(takes_pasted_token: bool) -> &'static [Self] {
        if takes_pasted_token {
            &Self::ALL
        } else {
            &Self::ALL[..2]
        }
    }

    /// `self`, when the server offers it, else the first method it does.
    pub fn or_offered(self, takes_pasted_token: bool) -> Self {
        let offered = Self::offered(takes_pasted_token);
        if offered.contains(&self) {
            self
        } else {
            offered[0]
        }
    }
}

pub struct SignInView {
    stores: Stores,
    pub method: Method,
    pub email: Entity<InputState>,
    pub password: Entity<InputState>,
    pub token: Entity<InputState>,
    /// The second step, when the server asks for one.
    pub two_step: Entity<TwoStepView>,
    pub busy: bool,
    /// Single sign-on is running in its window.
    pub sso: bool,
    pub error: Option<String>,
    /// A neutral line (a proxy let the user through, SSO cancelled).
    pub note: Option<String>,
    /// Something was typed or tried here for this account.
    touched: bool,
    /// The account the fields are for ([`sign_in_scope`]).
    scope: (Option<String>, bool),
    /// Whether a LibreChat account is in charge of the chats instead.
    libre_chat: bool,
    /// This account's sign-in, left behind by a switch.
    attempt: Attempt,
    /// Where a password has to go, by the way of signing in.
    https: https::HttpsNeeded,
    _subscriptions: Vec<Subscription>,
}

/// The account a sign-in form is for: the active one, and whether it is
/// being added.
pub(crate) fn sign_in_scope(
    accounts: &crate::stores::accounts::AccountsStore,
) -> (Option<String>, bool) {
    (accounts.active().map(|a| a.id.clone()), accounts.adding())
}

impl SignInView {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        // An example, or "Required", as System Settings › Internet
        // Accounts' forms say what goes in each field.
        let l10n = cx.l10n().clone();
        let email = forms::input(l10n.desktop_email_placeholder(), false, window, cx);
        let password = forms::input(l10n.desktop_required_placeholder(), true, window, cx);
        let token = forms::input(l10n.desktop_required_placeholder(), true, window, cx);
        let two_step = cx.new(|cx| TwoStepView::new(stores.clone(), window, cx));
        let on_input = |this: &mut Self,
                        _: &Entity<InputState>,
                        e: &InputEvent,
                        window: &mut Window,
                        cx: &mut Context<Self>| match e {
            // Return is the default button's: nothing while it is off.
            InputEvent::PressEnter { .. } if this.ready(cx) => this.submit(window, cx),
            // Typing clears the last error and may turn Sign In on.
            InputEvent::Change => {
                this.error = None;
                this.touched = true;
                cx.notify();
            }
            _ => {}
        };
        let subscriptions = vec![
            cx.subscribe_in(&email, window, on_input),
            cx.subscribe_in(&password, window, on_input),
            cx.subscribe_in(&token, window, on_input),
            cx.observe(&two_step, |_, _, cx| cx.notify()),
            cx.subscribe(&stores.connection, |this: &mut Self, _, event, cx| {
                if crate::views::https_address::may_answer_now(event) {
                    this.https_again(cx);
                }
            }),
            // Its window can close before it hears of the change of account.
            cx.on_release(|this: &mut Self, cx| this.attempt.form_gone(cx)),
            // Another account to sign in to (a switch, Back, an addition)
            // starts with empty fields: one account's password or key is
            // never sent to another's server.
            cx.observe_in(
                &stores.accounts,
                window,
                |this: &mut Self, accounts, window, cx| {
                    let scope = sign_in_scope(accounts.read(cx));
                    let libre_chat = accounts.read(cx).libre_chat_in_charge();
                    // A switch to LibreChat leaves the Open WebUI account be.
                    let was = std::mem::replace(&mut this.libre_chat, libre_chat);
                    if scope != this.scope || libre_chat && !was {
                        this.scope = scope;
                        this.leave_attempt(cx);
                        this.clear(window, cx);
                    }
                },
            ),
        ];
        let scope = sign_in_scope(stores.accounts.read(cx));
        let libre_chat = stores.accounts.read(cx).libre_chat_in_charge();
        Self {
            scope,
            libre_chat,
            stores,
            method: Method::Password,
            email,
            password,
            token,
            two_step,
            busy: false,
            sso: false,
            error: None,
            note: None,
            touched: false,
            attempt: Attempt::default(),
            https: Default::default(),
            _subscriptions: subscriptions,
        }
    }

    /// Empties the fields (after a sign-in, or for the next account).
    pub fn reset(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.clear(window, cx);
        self.busy = false;
        self.sso = false;
        self.error = None;
        self.note = None;
        cx.notify();
    }

    /// Empties the fields and what they last said.
    fn clear(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        for input in [&self.email, &self.password, &self.token] {
            input.update(cx, |i, cx| i.set_value("", window, cx));
        }
        self.error = None;
        self.note = None;
        self.touched = false;
        cx.notify();
    }

    pub fn set_method(&mut self, method: Method, cx: &mut Context<Self>) {
        self.method = method;
        self.error = None;
        cx.notify();
    }

    /// Whether Sign In can go: not busy, and the method's fields filled.
    pub fn ready(&self, cx: &App) -> bool {
        !self.busy
            && match self.method {
                Method::Password | Method::Ldap => {
                    self.https_needed(cx).is_none()
                        && forms::filled(&[&self.email, &self.password], cx)
                }
                Method::Token => forms::filled(&[&self.token], cx),
            }
    }

    /// Whether the active account's server signs in with a pasted token, as
    /// `servers.status` last said for it; true until it has said.
    fn takes_pasted_token(&self, cx: &App) -> bool {
        let active = self.stores.accounts.read(cx).active().map(|a| a.id.clone());
        match &self.stores.session.read(cx).server {
            Some(s) if active.is_some() && s.active_server_id == active => s.takes_pasted_token,
            _ => true,
        }
    }

    /// Why the saved sign-in was refused, until something is typed or tried
    /// here. A notice says it better, and an account being added has none.
    fn why_opened(&self, cx: &App) -> Option<String> {
        if self.touched || self.stores.accounts.read(cx).adding() {
            return None;
        }
        let auth = self.stores.session.read(cx).auth.as_ref()?;
        if auth.is_authenticated || session_notice(&self.stores, cx).is_some() {
            return None;
        }
        Some(refusal(auth.error_code.as_deref()?, auth, cx.l10n()))
    }

    /// The active account's server: its display name and address.
    fn server(&self, cx: &App) -> Option<(String, String)> {
        let accounts = self.stores.accounts.read(cx);
        let a = accounts.active()?;
        Some((a.connection.name.clone(), a.connection.url.clone()))
    }

    pub fn submit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        crate::views::sheet::asked(cx);
        if self.busy {
            return;
        }
        let l10n = cx.l10n().clone();
        self.error = None;
        self.note = None;
        let rpc = self.stores.connection.read(cx).rpc();
        let call = match self.method {
            Method::Password | Method::Ldap => {
                let username = forms::text(&self.email, cx);
                let password = forms::raw(&self.password, cx);
                if username.is_empty() || password.is_empty() {
                    self.error = Some(l10n.desktop_sign_in_fields_required());
                    let empty = if username.is_empty() {
                        &self.email
                    } else {
                        &self.password
                    };
                    forms::focus_invalid(&empty.clone(), window, cx);
                    cx.notify();
                    return;
                }
                let login = PasswordLogin { username, password };
                if self.method == Method::Ldap {
                    futures::FutureExt::boxed(rpc.call::<methods::AuthLoginWithLdap>(&login))
                } else {
                    futures::FutureExt::boxed(rpc.call::<methods::AuthLoginWithPassword>(&login))
                }
            }
            Method::Token => {
                let token = forms::text(&self.token, cx);
                if token.is_empty() {
                    self.error = Some(l10n.desktop_sign_in_token_required());
                    forms::focus_invalid(&self.token.clone(), window, cx);
                    cx.notify();
                    return;
                }
                // The daemon refuses an API key, or a token too short to be
                // one, before it asks the server (the phone's form checks).
                futures::FutureExt::boxed(
                    rpc.call::<methods::AuthLoginWithApiKey>(&ApiKeyLogin { api_key: token }),
                )
            }
        };
        self.busy = true;
        self.touched = true;
        let attempt = self.attempt.clone();
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if attempt.ended() {
                        return;
                    }
                    s.finish(result, window, cx)
                });
            },
        )
        .detach();
    }

    /// The setup window closes by hand. The app keeps its views, so the form
    /// is not gone, but nobody sees it any more.
    pub fn window_closes(&mut self, cx: &mut Context<Self>) {
        self.attempt.form_gone(cx);
    }

    /// Ends the sign-in under way as the form moves on to another account.
    fn leave_attempt(&mut self, cx: &mut Context<Self>) {
        std::mem::take(&mut self.attempt).end(cx);
        self.busy = false;
        self.sso = false;
    }

    fn finish(
        &mut self,
        result: Result<AuthSnapshot, RpcError>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l10n = cx.l10n().clone();
        self.busy = false;
        self.sso = false;
        match result {
            Ok(snapshot) if snapshot.is_authenticated => {
                self.stores
                    .session
                    .update(cx, |s, cx| s.adopt_auth(snapshot, cx));
                self.reset(window, cx);
            }
            // The password was right; the server asks for a second step,
            // which the page shows in place of the form.
            Ok(snapshot) if snapshot.two_step.is_some() => {
                self.stores
                    .session
                    .update(cx, |s, cx| s.adopt_auth(snapshot, cx));
            }
            Ok(snapshot) => {
                let code = snapshot.error_code.clone().unwrap_or_else(|| {
                    if snapshot.phase == AuthPhase::CredentialError {
                        "auth.invalidCredentials".into()
                    } else {
                        String::new()
                    }
                });
                self.error = Some(refusal(&code, &snapshot, &l10n));
                self.stores
                    .session
                    .update(cx, |s, cx| s.adopt_auth(snapshot, cx));
                self.learn_https(true, cx);
                self.focus_secret(window, cx);
            }
            Err(e) => {
                self.error = Some(words::sign_in_rpc_error(&e, &l10n));
                self.learn_https(true, cx);
                self.focus_secret(window, cx);
            }
        }
        cx.notify();
    }

    /// After a refused sign-in: the password (or key) to retype, selected,
    /// as Mail's account sheet does; never Back.
    fn focus_secret(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let field = match self.method {
            Method::Password | Method::Ldap => self.password.clone(),
            Method::Token => self.token.clone(),
        };
        forms::focus_invalid(&field, window, cx);
    }

    /// Single sign-on in a browser window. The daemon is asked for a sign-in
    /// through the server's own page first ([`sso_path`]); a server without
    /// one gets the window that reads its session.
    pub fn start_sso(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        crate::views::sheet::asked(cx);
        if self.busy {
            return;
        }
        let Some((name, url)) = self.server(cx) else {
            return;
        };
        let l10n = cx.l10n().clone();
        self.error = None;
        self.note = None;
        self.busy = true;
        self.touched = true;
        self.sso = true;
        cx.notify();
        let rpc = self.stores.connection.read(cx).rpc();
        // Its own: what the last one came to says nothing of it.
        self.attempt = Attempt::default();
        let attempt = self.attempt.clone();
        // For the account this form is for: refused once another is in use.
        let begin = rpc.call::<methods::AuthBeginWebSignIn>(&WebSignInStart {
            account: self.scope.0.clone(),
            ..Default::default()
        });
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let path = sso_path(begin.await);
                if attempt.ended() || this.upgrade().is_none() {
                    // Nobody will show its page: the request ends now.
                    if let SsoPath::ServerPage(started) = path {
                        let _ = rpc
                            .call::<methods::AuthCancelWebSignIn>(&WebSignInCancel {
                                callback_prefix: started.callback_prefix,
                            })
                            .await;
                    }
                    return;
                }
                let _ = this.update_in(cx, |s, window, cx| match path {
                    SsoPath::ServerPage(started) => {
                        s.show_server_page(started, name, url, window, cx)
                    }
                    SsoPath::ReadsSession => s.read_session_window(name, url, window, cx),
                    SsoPath::AtProxy(refusal) => {
                        let account = proxy_sign_in::Account {
                            id: s.scope.0.clone(),
                            refusal,
                        };
                        let title = l10n.desktop_sso_window_title(&name);
                        let outcome = proxy_sign_in::run(account, title, rpc, attempt, cx);
                        s.follow_web_sign_in(outcome, Some((name, url)), window, cx);
                    }
                    SsoPath::Refused(e) => {
                        s.busy = false;
                        s.sso = false;
                        s.error = Some(web_sign_in_error(&e, &l10n));
                        cx.notify();
                    }
                });
            },
        )
        .detach();
    }

    /// The server's approval page in a window, then the daemon's answer to
    /// its callback.
    fn show_server_page(
        &mut self,
        started: WebSignInStarted,
        name: String,
        url: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let title = cx.l10n().desktop_sso_window_title(&name);
        let rpc = self.stores.connection.read(cx).rpc();
        let outcome = run_web_sign_in(started, url, title, rpc, self.attempt.clone(), cx);
        self.follow_web_sign_in(outcome, None, window, cx);
    }

    /// Says on the form how a sign-in through the server's page ended. Behind
    /// a proxy, the `server` can turn out to have no such page: its own
    /// window opens then.
    fn follow_web_sign_in(
        &mut self,
        outcome: gpui_kit::Task<WebSignInOutcome>,
        server: Option<(String, String)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l10n = cx.l10n().clone();
        let attempt = self.attempt.clone();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let outcome = outcome.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if attempt.ended() {
                        return;
                    }
                    match outcome {
                        WebSignInOutcome::Completed(answer) => match *answer {
                            Ok(snapshot) => s.finish(Ok(snapshot), window, cx),
                            Err(e) => {
                                if let (SsoPath::ReadsSession, Some((name, url))) =
                                    (sso_path(Err(e.clone())), server)
                                {
                                    return s.read_session_window(name, url, window, cx);
                                }
                                s.busy = false;
                                s.sso = false;
                                s.error = Some(web_sign_in_error(&e, &l10n));
                                cx.notify();
                            }
                        },
                        WebSignInOutcome::Cancelled => {
                            s.busy = false;
                            s.sso = false;
                            s.note = Some(l10n.desktop_sso_cancelled());
                            cx.notify();
                        }
                        failed => {
                            s.busy = false;
                            s.sso = false;
                            s.error = Some(match failed {
                                WebSignInOutcome::ServersUnread => {
                                    l10n.desktop_embed_servers_unread()
                                }
                                WebSignInOutcome::NotLoaded => {
                                    l10n.desktop_sign_in_page_not_loaded()
                                }
                                WebSignInOutcome::Blocked(host) => {
                                    l10n.desktop_sign_in_page_blocked(&host)
                                }
                                _ => l10n.desktop_web_sign_in_not_finished(),
                            });
                            cx.notify();
                        }
                    }
                });
            },
        )
        .detach();
    }

    /// The window that reads the session it signed in (Open WebUI before
    /// 0.14.2, or a proxy letting the user through), then
    /// `auth.completeExternal`.
    fn read_session_window(
        &mut self,
        name: String,
        url: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l10n = cx.l10n().clone();
        let rpc = self.stores.connection.read(cx).rpc();
        let attempt = self.attempt.clone();
        let account = self.scope.0.clone();
        let title = l10n.desktop_sso_window_title(&name);
        let outcome = run_sso(&url, title, attempt.clone(), cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let outcome = outcome.await;
                let completion = match outcome {
                    SsoOutcome::Captured {
                        origin,
                        cookies,
                        token,
                    } => ExternalAuthCompletion {
                        origin,
                        cookies,
                        token,
                        // The account this form is for: the daemon refuses
                        // the capture once another one is in charge.
                        account,
                    },
                    other => {
                        let _ = this.update(cx, |s, cx| {
                            if attempt.ended() {
                                return;
                            }
                            s.busy = false;
                            s.sso = false;
                            match other {
                                SsoOutcome::Cancelled => {
                                    s.note = Some(l10n.desktop_sso_cancelled())
                                }
                                SsoOutcome::TimedOut => {
                                    s.error = Some(l10n.desktop_sso_timed_out())
                                }
                                e => s.error = Some(e.why(l10n.desktop_sso_failed(), &l10n)),
                            }
                            cx.notify();
                        });
                        return;
                    }
                };
                // The browser flow can take minutes: what it captured is never
                // sent once the form has moved on to another account.
                if attempt.ended() || this.upgrade().is_none() {
                    return;
                }
                let result = rpc.call::<methods::AuthCompleteExternal>(&completion).await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if attempt.ended() {
                        return;
                    }
                    if let Ok(snapshot) = &result
                        && !snapshot.is_authenticated
                        && snapshot.error_code.is_none()
                    {
                        // A proxy let the user through; Open WebUI still wants
                        // its own sign-in.
                        s.busy = false;
                        s.sso = false;
                        s.note = Some(l10n.desktop_sso_needs_password());
                        cx.notify();
                        return;
                    }
                    s.finish(result, window, cx);
                });
            },
        )
        .detach();
    }

    /// Cancel an addition, or (first account) go back to a different server.
    pub fn back(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        let accounts = self.stores.accounts.clone();
        let (adding, never_signed_in) = {
            let a = accounts.read(cx);
            (
                a.adding(),
                a.active()
                    .map(|a| (a.id.clone(), a.user.is_none() && !a.has_session)),
            )
        };
        let change = if adding {
            AccountChange::CancelAdd
        } else if let Some((id, true)) = never_signed_in {
            AccountChange::Remove { account_id: id }
        } else {
            return;
        };
        accounts
            .update(cx, |a, cx| a.change(change, true, cx))
            .detach();
        self.error = None;
        cx.notify();
    }
}

impl Render for SignInView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // A second step in progress replaces the form.
        if self.two_step.read(cx).challenge(cx).is_some() {
            return div()
                .id("sign-in")
                .child(self.two_step.clone())
                .into_any_element();
        }
        self.form(window, cx).into_any_element()
    }
}

impl SignInView {
    fn form(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let this = cx.entity().downgrade();
        let (adding, can_go_back, expired) = {
            let a = self.stores.accounts.read(cx);
            let active = a.active();
            (
                a.adding(),
                active.is_some_and(|a| a.user.is_none() && !a.has_session),
                active.is_some_and(|a| a.user.is_some()),
            )
        };
        let others = expired && self.others_saved(cx);
        let back_label: Option<SharedString> = if adding {
            Some(l10n.cancel().into())
        } else if can_go_back {
            Some(l10n.desktop_use_different_server().into())
        } else {
            None
        };
        let handler = |f: fn(&mut SignInView, &mut Window, &mut Context<SignInView>)| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = this.update(cx, |s, cx| f(s, window, cx));
            })
        };
        // A server that takes no pasted token offers no Token; the form
        // left on it moves to the first method there is.
        let takes_token = self.takes_pasted_token(cx);
        self.method = self.method.or_offered(takes_token);
        let offered = Method::offered(takes_token);
        let methods = Segmented::new(
            "sign-in-method",
            l10n.desktop_sign_in_method(),
            offered
                .iter()
                .map(|m| match m {
                    Method::Password => Segment::new(l10n.password()),
                    Method::Ldap => Segment::new(l10n.ldap()),
                    Method::Token => Segment::new(l10n.jwt()),
                })
                .collect(),
            offered.iter().position(|m| *m == self.method).unwrap_or(0),
        )
        .on_select({
            let this = this.clone();
            Rc::new(move |i, _, cx| {
                if let Some(&method) = offered.get(i) {
                    let _ = this.update(cx, |s, cx| s.set_method(method, cx));
                }
            })
        });
        let ldap = self.method == Method::Ldap;
        self.learn_https(false, cx);
        let https = self.https_needed(cx);
        let fields = form_group(
            match self.method {
                Method::Password | Method::Ldap => vec![
                    // An address as the example; an LDAP name has none.
                    field_hinted(
                        if ldap {
                            l10n.ldap_username()
                        } else {
                            l10n.desktop_email_or_username()
                        },
                        &self.email,
                        Some(
                            if ldap {
                                l10n.desktop_required_placeholder()
                            } else {
                                l10n.desktop_email_placeholder()
                            }
                            .into(),
                        ),
                        None,
                        None,
                        window,
                        cx,
                    )
                    .into_any_element(),
                    field(l10n.password(), &self.password, None, None, window, cx)
                        .into_any_element(),
                ],
                Method::Token => vec![
                    field(
                        l10n.auth_token_field_label(),
                        &self.token,
                        None,
                        None,
                        window,
                        cx,
                    )
                    .into_any_element(),
                ],
            },
            cx,
        );
        let chip = server_chip(&self.stores, cx);
        let subtitle = if expired {
            l10n.desktop_sign_in_again_body()
        } else {
            // The server's chip is above the title: no "below".
            l10n.desktop_sign_in_subtitle()
        };
        // The notice in place of the fields explains the redirect.
        let error = self
            .error
            .clone()
            .or_else(|| self.why_opened(cx))
            .filter(|e| https.is_none() || *e != l10n.server_redirecting_https());
        let primary = if https.is_some() {
            Button::new("use-https", l10n.server_https_offer_accept())
                .primary()
                .disabled(self.busy)
                .on_click(handler(|s, window, cx| s.use_https(window, cx)))
        } else {
            Button::new(
                "sign-in",
                if self.busy && !self.sso {
                    l10n.desktop_signing_in()
                } else if ldap {
                    l10n.desktop_sign_in_with_ldap()
                } else {
                    l10n.desktop_sign_in()
                },
            )
            .primary()
            .disabled(!self.ready(cx))
            .on_click(handler(|s, window, cx| s.submit(window, cx)))
        };
        div()
            .id("sign-in")
            .role(Role::Form)
            .aria_label(l10n.desktop_sign_in())
            .flex()
            .flex_col()
            .gap(px(18.))
            .when_some(back_label, |d, label| {
                d.child(back_link(label, Some(handler(|s, _, cx| s.back(cx))), cx))
            })
            .child(
                div()
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap(px(14.))
                    .child(chip)
                    .child(title_block(&l10n.desktop_sign_in(), &subtitle, false, cx)),
            )
            .child(div().flex().justify_center().child(methods))
            .child(match https {
                Some(address) => form_note(
                    l10n.sign_in_https_needed(&privacy::host(&address, cx)),
                    false,
                    cx,
                )
                .into_any_element(),
                None => fields.into_any_element(),
            })
            // Where a token comes from, and that an API key won't do.
            .when(self.method == Method::Token, |d| {
                d.child(group_footer(l10n.token_hint(), cx))
            })
            // The page's own words for an ended session are not said twice.
            .when_some(error.filter(|e| *e != subtitle), |d, e| {
                d.child(form_error("sign-in-error", e, cx))
            })
            .when_some(self.note.clone(), |d, n| {
                d.child(form_note_answered(n, false, 0, cx))
            })
            // Why the last session ended, until the next sign-in begins.
            .when_some(session_notice(&self.stores, cx), |d, n| {
                d.child(form_note(n, false, cx))
            })
            // A Mac dialog's buttons: at the trailing edge, the default one
            // (Return) last and off until its fields are filled, the other
            // way in beside it (Mail's account sheet).
            .child(form_buttons(vec![
                Button::new(
                    "sso",
                    if self.sso {
                        l10n.desktop_signing_in()
                    } else {
                        l10n.desktop_sign_in_with_sso()
                    },
                )
                .disabled(self.busy)
                .on_click(handler(|s, window, cx| s.start_sso(window, cx)))
                .into_any_element(),
                primary.into_any_element(),
            ]))
            .when(others, |d| d.child(manage_accounts(cx)))
    }

    /// Whether Accounts has another account to switch to. While one is being
    /// added, Cancel leads to where that began.
    fn others_saved(&self, cx: &App) -> bool {
        let a = self.stores.accounts.read(cx);
        !a.adding() && (a.accounts().len() > 1 || !a.libre_chat_accounts().is_empty())
    }
}

/// Under the form of an account whose session ended: opens the saved accounts.
/// Another may still be signed in, and switching to it needs no sign-in here.
pub fn manage_accounts(cx: &App) -> AnyElement {
    let open = |_: &ClickEvent, _: &mut Window, cx: &mut App| {
        crate::open_settings(Some(crate::views::settings::Tab::Accounts), cx)
    };
    let label = SharedString::from(cx.l10n().accounts_manage());
    let link = link("sign-in-accounts", label, Some(Rc::new(open)), cx);
    div().flex().justify_center().child(link).into_any_element()
}

/// The active account's server, as a chip above the page's title: its name
/// and host (masked in `--shots`).
pub fn server_chip(stores: &Stores, cx: &App) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let l10n = cx.l10n().clone();
    let (server_name, server_host) = {
        let accounts = stores.accounts.read(cx);
        accounts
            .active()
            .map(|a| {
                (
                    privacy::host(&a.connection.name, cx),
                    privacy::host(&host_of(&a.connection.url), cx),
                )
            })
            .unwrap_or_default()
    };
    div()
        .id("server-chip")
        .role(Role::Group)
        .aria_label(l10n.desktop_server_chip_label(&server_name, &server_host))
        .h(px(30.))
        .pl(px(6.))
        .pr(px(12.))
        .flex()
        .items_center()
        .gap(px(7.))
        .rounded_full()
        .border_1()
        .border_color(r.border)
        .bg(t.surfaces.panel)
        .child(icon_tile(
            IconName::Server,
            20.,
            with_alpha(r.text, if t.dark { 0.14 } else { 0.07 }),
            r.text_subtle,
            10.,
        ))
        .child(
            div()
                .text_size(px(m.small))
                .text_color(r.text)
                .child(server_name.clone()),
        )
        .child(
            div()
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(server_host.clone()),
        )
        .into_any_element()
}

/// Why a sign-in through the server's own page did not finish, from the
/// daemon's refusal.
fn web_sign_in_error(error: &RpcError, l10n: &crate::l10n::L10n) -> String {
    match error.code {
        ErrorCode::SignInFailed
            if error
                .args
                .get("reason")
                .is_none_or(|it| it != "signOutUnfinished") =>
        {
            l10n.desktop_web_sign_in_not_finished()
        }
        _ => words::sign_in_rpc_error(error, l10n),
    }
}

/// What the page says for `snapshot`'s refusal, `code`.
fn refusal(code: &str, snapshot: &AuthSnapshot, l10n: &L10n) -> String {
    words::tailscale_always_coded(Some(code), &snapshot.error_args, l10n)
        .unwrap_or_else(|| words::sign_in_error(code, l10n))
}

/// The daemon's word for why the last session ended (`AuthSnapshot.notice`),
/// as the sign-in page says it; a code this build doesn't know shows nothing.
fn session_notice(stores: &Stores, cx: &App) -> Option<String> {
    let notice = stores.session.read(cx).auth.as_ref()?.notice.clone()?;
    match notice.as_str() {
        "twoStepCodesNotShown" => Some(cx.l10n().desktop_two_step_codes_not_shown()),
        // The account last signed in with a pasted token, which its server
        // takes no more: why the form offers none.
        "pastedTokenRetired" => Some(cx.l10n().desktop_pasted_token_retired()),
        _ => None,
    }
}

#[cfg(test)]
mod method_tests {
    use super::Method;

    #[test]
    fn a_server_that_takes_no_pasted_token_offers_no_token() {
        assert_eq!(Method::offered(true), &Method::ALL);
        assert_eq!(Method::offered(false), &[Method::Password, Method::Ldap]);
        // A form left on Token moves to the first method offered; any
        // other stays.
        assert_eq!(Method::Token.or_offered(false), Method::Password);
        assert_eq!(Method::Ldap.or_offered(false), Method::Ldap);
        assert_eq!(Method::Token.or_offered(true), Method::Token);
    }
}

#[cfg(test)]
mod scope_tests {
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn another_account_never_gets_the_last_ones_password(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", true, false),
                    account("b", "Blake", false, false),
                ]),
                cx,
            )
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        view.update_in(vcx, |v, window, cx| {
            v.email
                .update(cx, |i, cx| i.set_value("avery@example.org", window, cx));
            v.password
                .update(cx, |i, cx| i.set_value("synthetic-secret", window, cx));
            v.token
                .update(cx, |i, cx| i.set_value("synthetic-token", window, cx));
        });
        // Switched to B (through Settings, say).
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, false),
                    account("b", "Blake", true, false),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            for input in [&v.email, &v.password, &v.token] {
                assert_eq!(input.read(cx).value().as_ref(), "");
            }
        });
    }

    #[gpui_kit::test]
    fn a_sign_in_answered_after_another_account_is_dropped(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut signed_in: AuthSnapshot = serde_json::from_value(serde_json::json!({
            "phase": "authenticated", "isAuthenticated": true, "hasToken": true
        }))
        .unwrap();
        signed_in.is_loading = false;
        daemon.returns::<methods::AuthLoginWithPassword>(signed_in);
        let held = daemon.hold::<methods::AuthLoginWithPassword>();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let two = |active_a: bool| {
            list(vec![
                account("a", "Avery", active_a, false),
                account("b", "Blake", !active_a, false),
            ])
        };
        stores.accounts.update(cx, |a, cx| a.adopt(two(true), cx));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        view.update_in(vcx, |v, window, cx| {
            v.email
                .update(cx, |i, cx| i.set_value("avery@example.org", window, cx));
            v.password
                .update(cx, |i, cx| i.set_value("synthetic-secret", window, cx));
            v.submit(window, cx);
        });
        stores.accounts.update(vcx, |a, cx| a.adopt(two(false), cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| assert!(!v.busy && v.error.is_none()));
        assert!(
            stores.session.read_with(vcx, |s, _| s.auth.is_none()),
            "A's answer was adopted for B"
        );
    }

    /// A switch ends the sign-in it leaves, whichever answer that one still
    /// waits for: the next account signs in meanwhile, no window opens over
    /// its form, the request ends, and nothing late counts, not even back at
    /// the account it was for.
    #[gpui_kit::test]
    fn a_switch_ends_the_sign_in_it_leaves(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::AuthBeginWebSignIn>(|_| {
            Ok(serde_json::json!({
                "approvalUrl": "https://a.example/oauth/authorize",
                "callbackPrefix": "http://127.0.0.1:4100",
            }))
        });
        daemon.on::<methods::AuthLoginWithApiKey>(|_| {
            Err(RpcError::new(ErrorCode::from("auth.invalidCredentials")))
        });
        daemon.returns::<methods::AuthCancelWebSignIn>(conduit_protocol::CancelledResult {
            cancelled: true,
        });
        // No rule: the lookup succeeds, and a window left meanwhile is one
        // that would open.
        daemon.on::<methods::TailscaleWebviewProxy>(|_| {
            Ok(serde_json::json!({
                "enabled": false, "host": "", "port": 0, "username": "", "password": "",
            }))
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            // With the app's state, a window waits for its Tailscale rule.
            crate::install_state_for_test(stores.clone(), cx);
            stores
        });
        let two = |active_a: bool| {
            list(vec![
                account("a", "Avery", active_a, false),
                account("b", "Blake", !active_a, false),
            ])
        };
        stores.accounts.update(cx, |a, cx| a.adopt(two(true), cx));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        let to = |active_a: bool, vcx: &mut gpui_kit::VisualTestContext| {
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(two(active_a), cx));
            vcx.run_until_parked();
        };
        let windows = vcx.update(|_, cx| cx.windows().len());
        // Only a Mac has the window, and looks its rule up.
        let cases = [false, true]
            .into_iter()
            .take(1 + usize::from(cfg!(target_os = "macos")));
        for (n, waits_for_rule) in cases.enumerate() {
            let held = if waits_for_rule {
                daemon.hold_one::<methods::TailscaleWebviewProxy>(0)
            } else {
                daemon.hold_one::<methods::AuthBeginWebSignIn>(0)
            };
            view.update_in(vcx, |v, window, cx| v.start_sso(window, cx));
            vcx.run_until_parked();
            view.read_with(vcx, |v, _| assert!(v.busy && v.sso));
            to(false, vcx);
            view.read_with(vcx, |v, _| assert!(!v.busy && !v.sso));

            let own = daemon.hold_one::<methods::AuthLoginWithApiKey>(0);
            view.update_in(vcx, |v, window, cx| {
                v.set_method(Method::Token, cx);
                v.token
                    .update(cx, |i, cx| i.set_value("synthetic-token", window, cx));
                v.submit(window, cx);
            });
            held.release();
            vcx.run_until_parked();
            assert_eq!(vcx.update(|_, cx| cx.windows().len()), windows);
            assert_eq!(daemon.calls::<methods::AuthCancelWebSignIn>().len(), n + 1);
            view.read_with(vcx, |v, _| assert!(v.busy && v.error.is_none()));

            to(true, vcx);
            own.release();
            vcx.run_until_parked();
            view.read_with(vcx, |v, _| {
                assert!(!v.busy && v.error.is_none() && v.note.is_none())
            });
        }

        // Behind a sign-in proxy, the window of its page is the sign-in's too.
        if cfg!(target_os = "macos") {
            let mut at_proxy = RpcError::new(ErrorCode::SignInFailed);
            at_proxy.args.extend(
                [
                    ("reason", "proxySignInRequired"),
                    ("refusal", "first"),
                    ("address", "https://a.example"),
                ]
                .map(|(key, value)| (key.to_string(), value.to_string())),
            );
            daemon.once::<methods::AuthBeginWebSignIn>(Err(at_proxy));
            let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
            view.update_in(vcx, |v, window, cx| v.start_sso(window, cx));
            vcx.run_until_parked();
            view.read_with(vcx, |v, _| assert!(v.busy && v.sso));
            to(false, vcx);
            held.release();
            vcx.run_until_parked();
            assert_eq!(vcx.windows().len(), windows);
            view.read_with(vcx, |v, _| assert!(!v.busy && v.error.is_none()));
            to(true, vcx);
        }

        // LibreChat takes over, with the same Open WebUI account behind it.
        let held = daemon.hold_one::<methods::AuthBeginWebSignIn>(0);
        view.update_in(vcx, |v, window, cx| v.start_sso(window, cx));
        vcx.run_until_parked();
        let mut libre_chat = two(true);
        libre_chat.primary = conduit_protocol::PrimaryAccount::LibreChat;
        stores.accounts.update(vcx, |a, cx| a.adopt(libre_chat, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| assert!(!v.busy && !v.sso));
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| assert!(v.error.is_none() && v.note.is_none()));
        to(true, vcx);

        // The form goes with its window, and hears of no switch. The try
        // before was answered and refused, which says nothing of this one.
        if cfg!(target_os = "macos") {
            view.update(vcx, |v, _| v.attempt.answered());
            let cancelled = daemon.calls::<methods::AuthCancelWebSignIn>().len();
            let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
            view.update_in(vcx, |v, window, cx| v.start_sso(window, cx));
            vcx.run_until_parked();
            // The window then holds the only handle, as in the app.
            drop(view);
            vcx.update(|window, _| window.remove_window());
            vcx.run_until_parked();
            held.release();
            vcx.run_until_parked();
            assert_eq!(vcx.windows().len(), windows - 1);
            let now = daemon.calls::<methods::AuthCancelWebSignIn>().len();
            assert_eq!(now, cancelled + 1);
        }
    }

    /// A sign-in refused because its server is set to Always use Tailscale
    /// says which refusal, from the snapshot's arguments: a build without
    /// the Tailscale library says so, not "isn't connected".
    #[gpui_kit::test]
    fn a_refused_sign_in_says_why_from_its_arguments(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AuthLoginWithPassword>(
            serde_json::from_value::<AuthSnapshot>(serde_json::json!({
                "phase": "error", "isAuthenticated": false, "isLoading": false,
                "errorCode": "net.tailscaleNotConnected",
                "errorArgs": {"routing": "always", "reason": "notInBuild"},
            }))
            .unwrap(),
        );
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, false)]), cx)
        });
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(stores, window, cx));
        view.update_in(vcx, |v, window, cx| {
            v.email
                .update(cx, |i, cx| i.set_value("avery@example.org", window, cx));
            v.password
                .update(cx, |i, cx| i.set_value("synthetic-secret", window, cx));
            v.submit(window, cx);
        });
        vcx.run_until_parked();
        let words = vcx.update(|_, cx| cx.l10n().tailscale_always_not_in_build());
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error.as_deref(), Some(words.as_str()))
        });
    }
    /// The window is closed by then: the form says so and takes another try.
    #[gpui_kit::test]
    fn a_sign_in_whose_page_did_not_come_ends_with_a_sentence(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), temp.path(), cx)
        });
        let (view, cx) =
            cx.add_window_view(|window, cx| SignInView::new(stores.clone(), window, cx));
        use crate::shell::sso::NoPage;
        let l10n = cx.update(|_, cx| cx.l10n().clone());
        for (why, said) in [
            (NoPage::NotLoaded, l10n.desktop_sign_in_page_not_loaded()),
            (
                NoPage::Blocked("127.0.0.1:9091".into()),
                l10n.desktop_sign_in_page_blocked("127.0.0.1:9091"),
            ),
        ] {
            view.update_in(cx, |s, window, cx| {
                (s.busy, s.sso) = (true, true);
                let ended = WebSignInOutcome::from(why);
                s.follow_web_sign_in(gpui_kit::Task::ready(ended), None, window, cx)
            });
            cx.run_until_parked();
            view.read_with(cx, |s, _| {
                assert_eq!(s.error, Some(said));
                assert!(!s.busy && !s.sso);
            });
        }
    }

    /// The way to the other saved accounts, not while one is being added.
    #[gpui_kit::test]
    fn the_page_offers_the_other_saved_accounts(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        let ended = || account("a", "Avery", true, false);
        let libre_chat: conduit_protocol::LibreChatAccountSummary = serde_json::from_value(
            serde_json::json!({"id": "l", "baseUrl": "http://localhost:9", "title": "Library"}),
        )
        .unwrap();
        for (other, libre, adding, offered) in [
            (false, false, false, false),
            (true, false, false, true),
            (false, true, false, true),
            (true, true, true, false),
        ] {
            let mut saved = list(vec![ended()]);
            if other {
                saved.accounts.push(account("b", "Blake", false, true));
            }
            if libre {
                saved.libre_chat_accounts.push(libre_chat.clone());
            }
            saved.adding_account = adding;
            stores.accounts.update(vcx, |a, cx| a.adopt(saved, cx));
            let offers = view.read_with(vcx, |v, cx| v.others_saved(cx));
            assert_eq!(offers, offered, "{other} {libre} {adding}");
        }
    }

    /// #1916: the page says why the saved sign-in was refused as the app
    /// started, until something is typed; nothing for an account being
    /// added, over a notice, or for a page opened with no refusal.
    #[gpui_kit::test]
    fn the_page_says_why_it_opened_until_something_is_typed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let accounts = |adding: bool| {
            let mut accounts = list(vec![account("a", "Avery", true, false)]);
            accounts.adding_account = adding;
            accounts
        };
        stores
            .accounts
            .update(cx, |a, cx| a.adopt(accounts(false), cx));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        let refused =
            |vcx: &mut gpui_kit::VisualTestContext, code: Option<&str>, notice: Option<&str>| {
                let auth = serde_json::from_value::<AuthSnapshot>(serde_json::json!({
                    "phase": "credentialError", "isAuthenticated": false, "isLoading": false,
                    "errorCode": code, "notice": notice,
                }))
                .unwrap();
                stores.session.update(vcx, |s, cx| {
                    s.auth = Some(auth);
                    cx.notify();
                });
                view.read_with(vcx, |v, cx| v.why_opened(cx))
            };
        let archived = vcx.update(|_, cx| cx.l10n().desktop_sign_in_account_archived());
        assert_eq!(refused(vcx, None, None), None);
        let code = Some("auth.accountArchived");
        assert_eq!(refused(vcx, code, None), Some(archived.clone()));
        assert_eq!(refused(vcx, code, Some("pastedTokenRetired")), None);
        assert_eq!(refused(vcx, code, None), Some(archived));
        view.update_in(vcx, |v, window, cx| {
            v.email.update(cx, |i, cx| {
                i.set_value("avery", window, cx);
                cx.emit(InputEvent::Change);
            });
        });
        vcx.run_until_parked();
        assert_eq!(refused(vcx, code, None), None, "told over what is typed");
        view.update_in(vcx, |v, window, cx| {
            v.email.update(cx, |i, cx| i.set_value("", window, cx));
        });
        assert_eq!(refused(vcx, code, None), None, "back once it was erased");
        view.update_in(vcx, |v, window, cx| v.reset(window, cx));
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(accounts(true), cx));
        assert_eq!(refused(vcx, code, None), None, "told for a new account");
    }
}

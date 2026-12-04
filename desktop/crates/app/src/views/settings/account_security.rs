//! Settings › Profile's API key and two-step verification, for an Open
//! WebUI account, as Open WebUI's Settings › Account offers them
//! (`profile.security`, `profile.apiKey.*`, `profile.twoStep.*`):
//!
//! * **API Key**, where the server lets this account make one: Create API
//!   Key, or the key hidden until Show Key, with Copy API Key (shown or
//!   not), Create New Key and Delete… (asked first).
//! * **Two-Step Verification**, while the server requires it: whether an
//!   authenticator is set up and how many recovery codes are left; Manage
//!   asks for a current code (or a recovery code), then Replace
//!   Authenticator (the sign-in's setup card, then a code from the new app)
//!   or Generate Recovery Codes. Either signs the account out everywhere:
//!   the sign-in shows the new recovery codes once, as after enrolling.
//!
//! Secrets live in this pane only while it shows them: the key's value is
//! read when shown or copied, dropped when hidden, when the window stops
//! being the active one, on leaving the tab (the pane goes) or on another
//! account. A replacement not confirmed is cancelled when the pane goes.

use std::rc::Rc;
use std::sync::Arc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::mono_font;
use conduit_components::views::kit::{Button, ClickHandler, grouped_tones, setting_row};
use conduit_components::views::onboarding::link;
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{
    AccountChangeRef, AccountSecurityDto, AccountTwoStepCode, NoParams, NoticeLevel, TwoStepSetup,
    methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, ClickEvent, ClipboardItem, Context, Entity, Image, Role,
    SharedString, Subscription, WeakEntity, Window, div, px, relative,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::views::forms::{self, field, form_group};
use crate::views::two_step::{SetupState, qr_image, setup_card};
use crate::views::words;

use super::controls;

/// Makes a click handler that runs a pane method.
type OnClick<'a> = dyn Fn(fn(&mut AccountSecurityPane, &mut Window, &mut Context<AccountSecurityPane>)) -> ClickHandler
    + 'a;

/// Where two-step management is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Manage {
    /// The status row only.
    Closed,
    /// A current code, for Replace Authenticator or Generate Recovery
    /// Codes.
    Open,
    /// Adding the new authenticator: its setup card, then a code from it.
    Replacing,
}

pub struct AccountSecurityPane {
    stores: Stores,
    /// The account this pane was opened for: an answer that comes back
    /// after another one took charge is dropped unseen.
    account: Option<String>,
    /// The API key section's work: moves on when the pane forgets (another
    /// account, a sign-out). An older answer is dropped.
    key_round: u64,
    /// A key being read to show or copy it: moves on when the window leaves
    /// the front or the screen, so a late answer shows and copies nothing.
    reveal_round: u64,
    /// Two-step work: moves on when the pane forgets, and with Cancel.
    round: u64,
    pub security: Option<AccountSecurityDto>,
    /// The session was signed in when last seen.
    signed_in: bool,
    /// The last read of the sections failed: they are not shown as current.
    pub load_failed: bool,
    /// The API key's value, only while it is shown.
    pub key: Option<String>,
    /// An API key action is out, or its change is being read back.
    pub key_busy: bool,
    /// A change whose outcome is not known; the sections are read again.
    pub unknown: bool,
    pub manage: Manage,
    /// The current code, recovery code, or the new authenticator's code.
    pub code: Entity<InputState>,
    pub recovery: bool,
    pub busy: bool,
    pub error: Option<String>,
    /// The server wants a recent sign-in: Sign In Again is offered.
    pub reauthenticate: bool,
    pub setup: Option<TwoStepSetup>,
    pub setup_state: SetupState,
    qr: Option<Arc<Image>>,
    /// Replace Authenticator's start is out: leaving cancels it as well.
    replace_out: bool,
    /// An API key change is out: only its own read-back frees the buttons.
    key_change_out: bool,
    _subscriptions: Vec<Subscription>,
}

/// The section an answer was asked in, the account it was for, and that
/// section's generation then.
type Asked = (Option<String>, u64);

impl AccountSecurityPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let code = forms::input("", false, window, cx);
        let subscriptions = vec![
            cx.subscribe_in(
                &code,
                window,
                |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } => {
                        if this.manage == Manage::Replacing {
                            this.confirm(window, cx);
                        }
                    }
                    InputEvent::Change => {
                        if !this.busy {
                            this.error = None;
                        }
                        cx.notify();
                    }
                    _ => {}
                },
            ),
            // Another account, or this one signed out: what was shown or
            // typed for it goes.
            cx.observe_in(
                &stores.accounts,
                window,
                |this: &mut Self, accounts, window, cx| {
                    let now = accounts.read(cx).scope_key();
                    if now.is_some() && now != this.account {
                        this.forget(window, cx);
                        this.account = now;
                        // The last account's state is not this one's: none
                        // shown, and no control acts, until this one's read.
                        this.security = None;
                        this.load_failed = false;
                        this.key_busy = true;
                        this.refresh(cx);
                    }
                },
            ),
            cx.observe_in(
                &stores.session,
                window,
                |this: &mut Self, session, window, cx| {
                    let signed_in = session
                        .read(cx)
                        .auth
                        .as_ref()
                        .is_some_and(|a| a.is_authenticated);
                    if signed_in == this.signed_in {
                        return;
                    }
                    this.signed_in = signed_in;
                    if signed_in {
                        // Back in (a two-step change ends the session):
                        // what the server holds now.
                        this.refresh(cx);
                    } else {
                        this.forget(window, cx);
                        this.security = None;
                        this.load_failed = false;
                        cx.notify();
                    }
                },
            ),
            // The key is shown only while the window is in front.
            cx.observe_window_activation(window, |this: &mut Self, window, cx| {
                if !window.is_window_active() {
                    this.hide_key(cx);
                }
            }),
            // Minimised, hidden with the app or on another Space, the window
            // shows nothing (`NSWindow.occlusionState`): the key goes too.
            cx.observe_window_visibility(window, |this: &mut Self, visibility, _, cx| {
                if !visibility.is_visible() {
                    this.hide_key(cx);
                }
            }),
        ];
        // A replacement not confirmed ends with the pane (the tab left,
        // Settings closed), started or still starting.
        cx.on_release(|this: &mut Self, cx: &mut App| {
            if this.manage == Manage::Replacing || this.replace_out {
                this.send_cancel(cx);
            }
        })
        .detach();
        let account = stores.accounts.read(cx).scope_key();
        let signed_in = stores
            .session
            .read(cx)
            .auth
            .as_ref()
            .is_some_and(|a| a.is_authenticated);
        let mut this = Self {
            stores,
            account,
            key_round: 0,
            reveal_round: 0,
            round: 0,
            security: None,
            signed_in,
            load_failed: false,
            key: None,
            key_busy: false,
            unknown: false,
            manage: Manage::Closed,
            code,
            recovery: false,
            busy: false,
            error: None,
            reauthenticate: false,
            setup: None,
            setup_state: SetupState::Idle,
            qr: None,
            replace_out: false,
            key_change_out: false,
            _subscriptions: subscriptions,
        };
        this.refresh(cx);
        this
    }

    fn rpc(&self, cx: &App) -> crate::stores::rpc::Rpc {
        self.stores.connection.read(cx).rpc()
    }

    /// The Open WebUI account in charge now, which a change names.
    fn account_id(&self, cx: &App) -> Option<String> {
        self.stores.accounts.read(cx).in_charge_id()
    }

    fn key_asked(&self, cx: &App) -> Asked {
        (self.stores.accounts.read(cx).scope_key(), self.key_round)
    }

    fn key_current(&self, asked: &Asked, cx: &App) -> bool {
        *asked == self.key_asked(cx)
    }

    fn asked(&self, cx: &App) -> Asked {
        (self.stores.accounts.read(cx).scope_key(), self.round)
    }

    fn current(&self, asked: &Asked, cx: &App) -> bool {
        *asked == self.asked(cx)
    }

    /// Abandons a replacement at the daemon, for the account it began for.
    fn send_cancel(&self, cx: &mut App) {
        let Some(account_id) = self.account.clone() else {
            return;
        };
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepCancel>(&AccountChangeRef { account_id });
        cx.background_spawn(async move {
            let _ = call.await;
        })
        .detach();
    }

    /// The window left the front or the screen: a shown key goes, and a key
    /// still being read for Show or Copy is never shown or copied.
    fn hide_key(&mut self, cx: &mut Context<Self>) {
        self.reveal_round += 1;
        if self.key.take().is_some() {
            cx.notify();
        }
    }

    /// Drops every secret and step: the key, the code typed, a setup key.
    /// A replacement under way, or starting, is cancelled at the daemon.
    pub fn forget(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.manage == Manage::Replacing || self.replace_out {
            self.send_cancel(cx);
        }
        self.key_round += 1;
        self.reveal_round += 1;
        self.round += 1;
        self.key = None;
        self.key_busy = false;
        self.key_change_out = false;
        self.unknown = false;
        self.replace_out = false;
        self.close_manage(window, cx);
    }

    fn close_manage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.manage = Manage::Closed;
        self.recovery = false;
        self.busy = false;
        self.error = None;
        self.reauthenticate = false;
        self.setup = None;
        self.qr = None;
        self.setup_state = SetupState::Idle;
        self.code.update(cx, |i, cx| i.set_value("", window, cx));
        cx.notify();
    }

    /// Reads what the server holds now (`profile.security`). An API key
    /// change keeps its controls locked until this read settles.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc(cx).call::<methods::ProfileSecurity>(&NoParams);
        let asked = self.key_asked(cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    if !s.key_change_out {
                        s.key_busy = false;
                    }
                    match result {
                        Ok(security) => s.adopt(security, cx),
                        Err(e) => {
                            log::warn!("profile.security: {}", e.code.as_str());
                            s.load_failed = true;
                            s.key = None;
                            cx.notify();
                        }
                    }
                });
            },
        )
        .detach();
    }

    /// Try Again after a failed read.
    pub fn retry(&mut self, cx: &mut Context<Self>) {
        // The failure stays shown until this read lands: nothing earlier
        // comes back meanwhile.
        self.key_busy = true;
        cx.notify();
        self.refresh(cx);
    }

    fn adopt(&mut self, security: AccountSecurityDto, cx: &mut Context<Self>) {
        if !security.has_api_key {
            self.key = None;
        }
        self.load_failed = false;
        self.security = Some(security);
        cx.notify();
    }

    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    /// Whether `e` leaves it unknown if the change was made: the daemon
    /// lost the server's answer, or this window lost the daemon's (core's
    /// one rule, `openWebUiChangeOutcome`, as Run's).
    fn outcome_unknown(e: &RpcError) -> bool {
        e.args.get("reason").map(String::as_str) == Some("outcomeUnknown")
            || matches!(
                e.code.as_str(),
                "rpc.timeout" | "rpc.shuttingDown" | "transport.disconnected" | "transport.closed"
            )
    }

    /// A change whose outcome is not known: said so, and the sections read
    /// again (their controls locked until that read settles); a read that
    /// fails then says the state could not be checked.
    fn changed_unknown(&mut self, cx: &mut Context<Self>) {
        self.unknown = true;
        self.key = None;
        self.key_busy = true;
        self.refresh(cx);
        cx.notify();
    }

    // The API key.

    /// Show Key, or Hide Key.
    pub fn toggle_key(&mut self, cx: &mut Context<Self>) {
        if self.key.take().is_some() {
            cx.notify();
            return;
        }
        self.read_key(false, cx);
    }

    /// Copy API Key: the value goes to the clipboard only, shown or not.
    pub fn copy_key(&mut self, cx: &mut Context<Self>) {
        if let Some(key) = self.key.clone() {
            self.write_key(key, cx);
            return;
        }
        self.read_key(true, cx);
    }

    fn write_key(&self, key: String, cx: &mut App) {
        cx.write_to_clipboard(ClipboardItem::new_string(key));
        let copied = cx.l10n().desktop_copied();
        self.toast(NoticeLevel::Success, copied, cx);
    }

    /// The key from the server, to show it or (`copy`) to copy it: only if
    /// the window stayed in front and on screen while it was read.
    fn read_key(&mut self, copy: bool, cx: &mut Context<Self>) {
        if self.key_busy {
            return;
        }
        self.key_busy = true;
        cx.notify();
        let call = self.rpc(cx).call::<methods::ProfileApiKeyGet>(&NoParams);
        let asked = self.key_asked(cx);
        let reveal = self.reveal_round;
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    s.key_busy = false;
                    let in_front = s.reveal_round == reveal;
                    match result {
                        Ok(value) if !in_front => drop(value),
                        Ok(value) if copy => s.write_key(value.key, cx),
                        Ok(value) => s.key = Some(value.key),
                        Err(e) => {
                            log::warn!("profile.apiKey.get: {}", e.code.as_str());
                            let text = cx.l10n().desktop_action_failed();
                            s.toast(NoticeLevel::Error, text, cx);
                            s.key_busy = true;
                            s.refresh(cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Create API Key, or Create New Key in place of the current one (as
    /// the web makes one, unasked). The controls stay locked until the key
    /// is read back.
    pub fn create_key(&mut self, cx: &mut Context<Self>) {
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if self.key_busy {
            return;
        }
        let call = self
            .rpc(cx)
            .call::<methods::ProfileApiKeyCreate>(&AccountChangeRef { account_id });
        self.key_change(call, true, cx);
    }

    /// Sends an API key change, then reads the state back, the controls
    /// locked until that read settles.
    fn key_change(
        &mut self,
        call: impl std::future::Future<Output = Result<conduit_protocol::OkResult, RpcError>>
        + Send
        + 'static,
        created: bool,
        cx: &mut Context<Self>,
    ) {
        self.key_busy = true;
        self.key_change_out = true;
        self.unknown = false;
        self.key = None;
        cx.notify();
        let asked = self.key_asked(cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    s.key_change_out = false;
                    match result {
                        Ok(_) => {
                            let text = if created {
                                cx.l10n().desktop_account_api_key_created()
                            } else {
                                cx.l10n().desktop_account_api_key_deleted()
                            };
                            s.toast(NoticeLevel::Success, text, cx);
                            s.refresh(cx);
                        }
                        Err(e) if Self::outcome_unknown(&e) => s.changed_unknown(cx),
                        Err(e) => {
                            log::warn!("profile.apiKey: {}", e.code.as_str());
                            let text = cx.l10n().desktop_action_failed();
                            s.toast(NoticeLevel::Error, text, cx);
                            s.refresh(cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Delete…: asked first, for the account in charge, then deleted for
    /// that account only and read back.
    pub fn delete_key(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.key_busy {
            return;
        }
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        let l = cx.l10n().clone();
        let spec = crate::shell::sheet::SheetSpec::new(
            l.desktop_account_api_key_delete_title(),
            l.desktop_account_api_key_delete_message(),
            l.delete(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let asked = self.key_asked(cx);
        let rpc = self.rpc(cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                if !ask.await {
                    return;
                }
                let _ = this.update(cx, |s, cx| {
                    // Checked again as it is sent: the pane may have moved on.
                    if !s.key_current(&asked, cx) || s.key_busy {
                        return;
                    }
                    let call =
                        rpc.call::<methods::ProfileApiKeyDelete>(&AccountChangeRef { account_id });
                    s.key_change(call, false, cx);
                });
            },
        )
        .detach();
    }

    // Two-step verification.

    pub fn open_manage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.close_manage(window, cx);
        self.manage = Manage::Open;
        self.code.update(cx, |i, cx| i.focus(window, cx));
        cx.notify();
    }

    /// Cancel: the panel closes; a replacement under way, or starting, is
    /// abandoned. The API key's work is not this panel's.
    pub fn cancel_manage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.manage == Manage::Replacing || self.replace_out {
            self.send_cancel(cx);
        }
        self.round += 1;
        self.replace_out = false;
        self.close_manage(window, cx);
    }

    pub fn toggle_recovery(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        self.recovery = !self.recovery;
        self.error = None;
        self.code.update(cx, |i, cx| {
            i.set_value("", window, cx);
            i.focus(window, cx);
        });
        cx.notify();
    }

    fn ready(&self, cx: &App) -> bool {
        !self.busy
            && forms::filled(&[&self.code], cx)
            && (self.manage != Manage::Replacing || self.setup.is_some())
    }

    fn typed_code(&self, account_id: String, cx: &App) -> AccountTwoStepCode {
        AccountTwoStepCode {
            account_id,
            code: forms::text(&self.code, cx),
            recovery: self.recovery && self.manage == Manage::Open,
        }
    }

    /// Replace Authenticator: the current code checked, then the new
    /// authenticator's setup.
    pub fn replace(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if self.manage != Manage::Open || !self.ready(cx) {
            return;
        }
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepReplace>(&self.typed_code(account_id, cx));
        self.replace_out = true;
        self.run(
            window,
            cx,
            async move { call.await.map(|_| ()) },
            |s, window, cx| {
                s.replace_out = false;
                s.manage = Manage::Replacing;
                s.recovery = false;
                s.code.update(cx, |i, cx| i.set_value("", window, cx));
                s.load_setup(cx);
            },
        );
    }

    /// Generate Recovery Codes: the session ends, and the sign-in shows the
    /// new codes.
    pub fn regenerate(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if self.manage != Manage::Open || !self.ready(cx) {
            return;
        }
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepRegenerate>(&self.typed_code(account_id, cx));
        self.run(
            window,
            cx,
            async move { call.await.map(|_| ()) },
            |s, window, cx| s.close_manage(window, cx),
        );
    }

    /// Continue, with a code from the new authenticator: it replaces the
    /// old one; the session ends and the sign-in shows the codes.
    pub fn confirm(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if self.manage != Manage::Replacing || !self.ready(cx) {
            return;
        }
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepConfirm>(&self.typed_code(account_id, cx));
        self.run(
            window,
            cx,
            async move { call.await.map(|_| ()) },
            |s, window, cx| {
                // Spent at the daemon: nothing to cancel.
                s.manage = Manage::Closed;
                s.close_manage(window, cx)
            },
        );
    }

    /// Sends a two-step change; `done` runs on success, for this round and
    /// account only.
    fn run(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
        call: impl std::future::Future<Output = Result<(), RpcError>> + Send + 'static,
        done: impl FnOnce(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) {
        self.busy = true;
        self.error = None;
        self.reauthenticate = false;
        self.unknown = false;
        cx.notify();
        let asked = self.asked(cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if !s.current(&asked, cx) {
                        return;
                    }
                    s.busy = false;
                    match result {
                        Ok(()) => done(s, window, cx),
                        Err(e) if Self::outcome_unknown(&e) => {
                            s.replace_out = false;
                            s.close_manage(window, cx);
                            s.changed_unknown(cx);
                        }
                        Err(e) => {
                            log::warn!("profile.twoStep: {}", e.code.as_str());
                            s.replace_out = false;
                            s.show_two_step_error(&e, cx);
                            forms::focus_invalid(&s.code.clone(), window, cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// A refused two-step step, under the code field. An expired step
    /// starts again from a current code.
    fn show_two_step_error(&mut self, e: &RpcError, cx: &mut Context<Self>) {
        self.reauthenticate = e.code.as_str() == "auth.twoStepReauthenticate";
        self.error = Some(Self::error_text(e, cx.l10n()));
        if e.code.as_str() == "auth.twoStepExpired" && self.manage == Manage::Replacing {
            self.manage = Manage::Open;
            self.setup = None;
            self.qr = None;
            self.setup_state = SetupState::Idle;
        }
    }

    /// The line under the code field: the last refusal, or, while the
    /// server still wants a recent sign-in (the code edited since), what to
    /// do about it, beside Sign In Again.
    fn two_step_note(&self, l10n: &L10n) -> Option<String> {
        self.error.clone().or_else(|| {
            self.reauthenticate
                .then(|| l10n.desktop_two_step_sign_in_first())
        })
    }

    fn error_text(e: &RpcError, l10n: &L10n) -> String {
        match e.code.as_str() {
            "auth.twoStepReauthenticate" => l10n.desktop_two_step_sign_in_first(),
            code if code.starts_with("auth.twoStep") => words::sign_in_error(code, l10n),
            _ => l10n.desktop_action_failed(),
        }
    }

    /// The new authenticator's setup key and QR code. An expired step goes
    /// back to a current code, as a refused step does.
    pub fn load_setup(&mut self, cx: &mut Context<Self>) {
        if self.setup_state == SetupState::Loading {
            return;
        }
        self.setup_state = SetupState::Loading;
        cx.notify();
        let call = self.rpc(cx).call::<methods::ProfileTwoStepSetup>(&NoParams);
        let asked = self.asked(cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.current(&asked, cx) || s.manage != Manage::Replacing {
                        return;
                    }
                    match result {
                        Ok(setup) => {
                            s.qr = setup.qr_svg.as_deref().map(qr_image);
                            s.setup = Some(setup);
                            s.setup_state = SetupState::Idle;
                        }
                        Err(e) if e.code.as_str() == "auth.twoStepExpired" => {
                            s.show_two_step_error(&e, cx);
                        }
                        Err(e) => {
                            log::warn!("profile.twoStep.setup: {}", e.code.as_str());
                            s.setup_state = SetupState::Failed;
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    pub fn copy_setup_key(&mut self, cx: &mut Context<Self>) {
        if let Some(setup) = &self.setup {
            cx.write_to_clipboard(ClipboardItem::new_string(setup.manual_key.clone()));
            let copied = cx.l10n().desktop_copied();
            self.toast(NoticeLevel::Success, copied, cx);
        }
    }

    /// Add to Authenticator App, as the sign-in's: only for the step it
    /// was asked for.
    pub fn open_authenticator(&mut self, cx: &mut Context<Self>) {
        let Some(uri) = self.setup.as_ref().map(|s| s.authenticator_uri.clone()) else {
            return;
        };
        let asked = self.asked(cx);
        let lookup = crate::shell::open_url::ask_handler(uri.clone(), cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let answer = lookup.await;
                let _ = this.update(cx, |s, cx| {
                    // Only for the setup that asked: one that expired and was
                    // started again meanwhile has another key.
                    let same_setup = s
                        .setup
                        .as_ref()
                        .is_some_and(|setup| setup.authenticator_uri == uri);
                    if !s.current(&asked, cx) || s.manage != Manage::Replacing || !same_setup {
                        return;
                    }
                    if crate::shell::open_url::opens(answer) {
                        cx.open_url(&uri);
                    } else {
                        let text = cx.l10n().two_step_no_authenticator_app();
                        s.toast(NoticeLevel::Warning, text, cx);
                    }
                });
            },
        )
        .detach();
    }

    /// Sign In Again: the session ends, to sign in again (nothing stored
    /// for the account is removed). If it cannot, the panel says so and
    /// keeps the button.
    pub fn sign_in_again(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        let call = self
            .rpc(cx)
            .call::<methods::ProfileSignInAgain>(&AccountChangeRef { account_id });
        self.busy = true;
        self.error = None;
        cx.notify();
        let asked = self.asked(cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, _, cx| {
                    if !s.current(&asked, cx) {
                        return;
                    }
                    s.busy = false;
                    // Success is the session store's to show (the panel
                    // goes with the sign-out).
                    if let Err(e) = result {
                        log::warn!("profile.signInAgain: {}", e.code.as_str());
                        s.error = Some(cx.l10n().desktop_action_failed());
                        s.reauthenticate = true;
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    // Drawing.

    fn api_key_section(&self, l10n: &L10n, cx: &mut Context<Self>) -> Option<AnyElement> {
        let security = self.security.as_ref()?;
        if !security.api_key_offered {
            return None;
        }
        let view = cx.entity().downgrade();
        let on = |f: fn(&mut Self, &mut Window, &mut Context<Self>)| -> ClickHandler {
            let view = view.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| f(v, window, cx));
            })
        };
        let t = cx.conduit().clone();
        let busy = self.key_busy;
        let control = if security.has_api_key {
            let shown = self.key.clone();
            let value = div()
                .id("account-api-key-value")
                .min_w_0()
                .font_family(mono_font())
                .text_size(px(t.metrics.control))
                .line_height(relative(1.4))
                .text_color(if shown.is_some() {
                    t.roles.text
                } else {
                    t.roles.text_subtle
                })
                // Hidden to VoiceOver too: only the word for it is read.
                .role(Role::Label)
                .aria_label(match &shown {
                    Some(key) => SharedString::from(key.clone()),
                    None => l10n.desktop_account_api_key_hidden().into(),
                })
                .child(match &shown {
                    Some(key) => SharedString::from(key.clone()),
                    None => SharedString::from("••••••••••••••••"),
                });
            div()
                .flex()
                .flex_col()
                .items_end()
                .gap(px(8.))
                .child(value)
                .child(
                    div()
                        .flex()
                        .flex_wrap()
                        .justify_end()
                        .gap(px(8.))
                        .child(
                            Button::new(
                                "account-api-key-show",
                                if shown.is_some() {
                                    l10n.desktop_account_api_key_hide()
                                } else {
                                    l10n.desktop_account_api_key_show()
                                },
                            )
                            .disabled(busy)
                            .on_click(on(|s, _, cx| s.toggle_key(cx))),
                        )
                        .child(
                            Button::new(
                                "account-api-key-copy",
                                l10n.desktop_account_api_key_copy(),
                            )
                            .icon(conduit_components::assets::IconName::Copy)
                            .disabled(busy)
                            .on_click(on(|s, _, cx| s.copy_key(cx))),
                        )
                        .child(
                            Button::new(
                                "account-api-key-new",
                                l10n.desktop_account_api_key_create_new(),
                            )
                            .disabled(busy)
                            .on_click(on(|s, _, cx| s.create_key(cx))),
                        )
                        .child(
                            Button::new("account-api-key-delete", l10n.desktop_delete_ellipsis())
                                .disabled(busy)
                                .on_click(on(|s, window, cx| s.delete_key(window, cx))),
                        ),
                )
                .into_any_element()
        } else {
            Button::new(
                "account-api-key-create",
                l10n.desktop_account_api_key_create(),
            )
            .disabled(busy)
            .on_click(on(|s, _, cx| s.create_key(cx)))
            .into_any_element()
        };
        Some(
            settings_section(
                l10n.api_key(),
                None,
                vec![
                    setting_row(
                        l10n.api_key(),
                        Some(l10n.desktop_account_api_key_description().into()),
                        control,
                        cx,
                    )
                    .into_any_element(),
                ],
                cx,
            )
            .into_any_element(),
        )
    }

    fn two_step_section(
        &self,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let status = self.security.as_ref()?.two_step.clone()?;
        // As the web: shown while the server requires it.
        if !status.required {
            return None;
        }
        let view = cx.entity().downgrade();
        let on = |f: fn(&mut Self, &mut Window, &mut Context<Self>)| -> ClickHandler {
            let view = view.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| f(v, window, cx));
            })
        };
        let subtitle: SharedString = if status.enabled {
            l10n.desktop_two_step_codes_remaining(status.recovery_codes_remaining)
                .into()
        } else {
            l10n.desktop_two_step_managed_by_admin().into()
        };
        let manage = (status.enabled && self.manage == Manage::Closed).then(|| {
            Button::new("account-two-step-manage", l10n.manage())
                .on_click(on(|s, window, cx| s.open_manage(window, cx)))
                .into_any_element()
        });
        let state_row = setting_row(
            if status.enabled {
                l10n.desktop_two_step_configured()
            } else {
                l10n.desktop_two_step_not_configured()
            },
            Some(subtitle),
            div().children(manage),
            cx,
        )
        .into_any_element();
        let mut parts: Vec<AnyElement> = vec![
            settings_section(l10n.desktop_two_step_title(), None, vec![state_row], cx)
                .into_any_element(),
        ];
        if status.enabled && self.manage != Manage::Closed {
            parts.push(self.manage_panel(l10n, &on, window, cx));
        }
        Some(
            div()
                .flex()
                .flex_col()
                .gap(px(8.))
                .children(parts)
                .into_any_element(),
        )
    }

    fn manage_panel(
        &self,
        l10n: &L10n,
        on: &OnClick<'_>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let (_, card) = grouped_tones(&t);
        let replacing = self.manage == Manage::Replacing;
        let label = if self.recovery && !replacing {
            l10n.two_step_recovery_code_label()
        } else {
            l10n.two_step_code_label()
        };
        let note = div()
            .px(px(12.))
            .text_size(px(t.metrics.small))
            .text_color(t.roles.text_subtle)
            .child(if replacing {
                l10n.two_step_enroll_description()
            } else {
                l10n.desktop_two_step_manage_note()
            });
        let setup = replacing.then(|| {
            let body = match (&self.setup, self.setup_state) {
                (Some(setup), _) => setup_card(
                    setup,
                    self.qr.clone(),
                    on(|s, _, cx| s.copy_setup_key(cx)),
                    on(|s, _, cx| s.open_authenticator(cx)),
                    cx,
                ),
                (None, SetupState::Failed) => div()
                    .w_full()
                    .p(px(16.))
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(t.metrics.small))
                            .text_color(t.roles.text_subtle)
                            .child(l10n.two_step_setup_failed()),
                    )
                    .child(
                        Button::new("account-two-step-retry-setup", l10n.desktop_try_again())
                            .on_click(on(|s, _, cx| s.load_setup(cx))),
                    )
                    .into_any_element(),
                (None, _) => div()
                    .id("account-two-step-setup-loading")
                    .role(Role::Status)
                    .w_full()
                    .p(px(16.))
                    .text_size(px(t.metrics.small))
                    .text_color(t.roles.text_subtle)
                    .child(l10n.two_step_setup_loading())
                    .into_any_element(),
            };
            div().w_full().rounded(px(10.)).bg(card).child(body)
        });
        let toggle = (!replacing).then(|| {
            link(
                "account-two-step-toggle-recovery",
                if self.recovery {
                    l10n.two_step_use_authenticator_code()
                } else {
                    l10n.two_step_use_recovery_code()
                }
                .into(),
                (!self.busy).then(|| on(|s, window, cx| s.toggle_recovery(window, cx))),
                cx,
            )
        });
        let ready = self.ready(cx);
        let mut buttons = vec![
            Button::new("account-two-step-cancel", l10n.cancel())
                .disabled(self.busy)
                .on_click(on(|s, window, cx| s.cancel_manage(window, cx)))
                .into_any_element(),
        ];
        if replacing {
            buttons.push(
                Button::new("account-two-step-continue", l10n.continue_action())
                    .primary()
                    .disabled(!ready)
                    .on_click(on(|s, window, cx| s.confirm(window, cx)))
                    .into_any_element(),
            );
        } else {
            buttons.push(
                Button::new(
                    "account-two-step-regenerate",
                    l10n.desktop_two_step_regenerate(),
                )
                .disabled(!ready)
                .on_click(on(|s, window, cx| s.regenerate(window, cx)))
                .into_any_element(),
            );
            buttons.push(
                Button::new("account-two-step-replace", l10n.desktop_two_step_replace())
                    .primary()
                    .disabled(!ready)
                    .on_click(on(|s, window, cx| s.replace(window, cx)))
                    .into_any_element(),
            );
        }
        let error = self.two_step_note(l10n).map(|e| {
            div()
                .flex()
                .items_center()
                .gap(px(12.))
                .child(div().flex_1().child(forms::form_note(e, false, cx)))
                .children(self.reauthenticate.then(|| {
                    Button::new(
                        "account-two-step-sign-in",
                        l10n.desktop_two_step_sign_in_again(),
                    )
                    .on_click(on(|s, window, cx| s.sign_in_again(window, cx)))
                }))
        });
        div()
            .id("account-two-step-manage")
            .role(Role::Form)
            .aria_label(SharedString::from(l10n.desktop_two_step_title()))
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(note)
            .children(setup)
            .child(form_group(
                vec![field(label, &self.code, None, None, window, cx).into_any_element()],
                cx,
            ))
            .children(error)
            .child(
                div()
                    .w_full()
                    .flex()
                    .items_center()
                    .child(div().flex_1().children(toggle))
                    .child(controls::buttons(buttons)),
            )
            .into_any_element()
    }
}

impl Render for AccountSecurityPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        // A read that failed shows nothing as current: what was shown before
        // may no longer be what the server holds.
        if self.load_failed {
            let text = if self.unknown {
                l10n.desktop_account_change_unverified()
            } else {
                l10n.desktop_action_failed()
            };
            let view = cx.entity().downgrade();
            return div().id("account-security").child(
                div()
                    .id("account-security-failed")
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .child(div().flex_1().child(forms::form_note(text, false, cx)))
                    .child(
                        Button::new("account-security-retry", l10n.desktop_try_again())
                            .disabled(self.key_busy)
                            .on_click(Rc::new(
                                move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                                    let _ = view.update(cx, |v, cx| v.retry(cx));
                                },
                            )),
                    ),
            );
        }
        // A change whose outcome is not known: nothing is shown as current
        // until the read after it lands.
        if self.unknown && self.key_busy {
            return div().id("account-security");
        }
        let api_key = self.api_key_section(&l10n, cx);
        let two_step = self.two_step_section(&l10n, window, cx);
        let unknown = self
            .unknown
            .then(|| forms::form_note(l10n.desktop_account_change_outcome_unknown(), false, cx));
        div()
            .id("account-security")
            .flex()
            .flex_col()
            .gap(px(22.))
            .children(unknown)
            .children(api_key)
            .children(two_step)
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn security(has_api_key: bool) -> AccountSecurityDto {
        serde_json::from_value(serde_json::json!({
            "apiKeyOffered": true, "hasApiKey": has_api_key,
            "twoStep": {"enabled": true, "required": true, "recoveryCodesRemaining": 8}
        }))
        .unwrap()
    }

    fn pane<'a>(
        daemon: &FakeDaemon,
        name: &str,
        cx: &'a mut TestAppContext,
    ) -> (
        Stores,
        Entity<AccountSecurityPane>,
        &'a mut VisualTestContext,
    ) {
        let scratch = std::env::temp_dir().join(format!("conduit-{name}-{}", std::process::id()));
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
        let (view, vcx) =
            cx.add_window_view(move |window, cx| AccountSecurityPane::new(s, window, cx));
        vcx.run_until_parked();
        (stores, view, vcx)
    }

    fn blake_takes_charge(stores: &Stores, vcx: &mut VisualTestContext) {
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
    }

    fn shown_key(
        view: &Entity<AccountSecurityPane>,
        vcx: &mut VisualTestContext,
    ) -> Option<String> {
        view.read_with(vcx, |v, _| v.key.clone())
    }

    #[gpui_kit::test]
    fn a_key_read_for_one_account_is_never_shown_under_the_next(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let held = daemon.hold::<methods::ProfileApiKeyGet>();
        let (stores, view, vcx) = pane(&daemon, "key-account", cx);
        view.update(vcx, |v, cx| v.toggle_key(cx));
        vcx.run_until_parked();
        blake_takes_charge(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown_key(&view, vcx), None, "A's key shown under B");
    }

    #[gpui_kit::test]
    fn a_shown_key_is_hidden_once_the_window_is_not_in_front(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let (_stores, view, vcx) = pane(&daemon, "key-window", cx);
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        view.update(vcx, |v, cx| v.toggle_key(cx));
        vcx.run_until_parked();
        assert!(shown_key(&view, vcx).is_some());
        vcx.deactivate_window();
        vcx.run_until_parked();
        assert_eq!(shown_key(&view, vcx), None, "the key stayed in memory");
    }

    /// Minimised, hidden with the app or on another Space, the window shows
    /// nothing; the platform says so without the window losing focus first.
    #[gpui_kit::test]
    fn a_shown_key_is_hidden_once_the_window_leaves_the_screen(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let (_stores, view, vcx) = pane(&daemon, "key-hidden-window", cx);
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        view.update(vcx, |v, cx| v.toggle_key(cx));
        vcx.run_until_parked();
        assert!(shown_key(&view, vcx).is_some());
        vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
        vcx.run_until_parked();
        assert_eq!(shown_key(&view, vcx), None, "the key stayed in memory");
    }

    /// A Show Key still being read when the window goes to the back shows
    /// nothing when its answer comes, then or later, and frees the buttons.
    #[gpui_kit::test]
    fn a_reveal_asked_before_the_window_went_to_the_back_shows_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let (_stores, view, vcx) = pane(&daemon, "key-pending-reveal", cx);
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        let held = daemon.hold::<methods::ProfileApiKeyGet>();
        view.update(vcx, |v, cx| v.toggle_key(cx));
        vcx.run_until_parked();
        vcx.deactivate_window();
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown_key(&view, vcx), None, "a late answer showed the key");
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        assert_eq!(shown_key(&view, vcx), None, "the key came back on return");
        assert!(
            !view.read_with(vcx, |v, _| v.key_busy),
            "the buttons stayed off"
        );
    }

    /// Cancel closes two-step management only: an API key action still out
    /// finishes, and its buttons come back.
    #[gpui_kit::test]
    fn cancelling_two_step_management_leaves_the_key_buttons_working(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let (_stores, view, vcx) = pane(&daemon, "cancel-key-busy", cx);
        let held = daemon.hold::<methods::ProfileApiKeyGet>();
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.copy_key(cx);
        });
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.cancel_manage(window, cx));
        held.release();
        vcx.run_until_parked();
        assert!(
            !view.read_with(vcx, |v, _| v.key_busy),
            "the key buttons stayed off"
        );
    }

    /// Create's buttons stay off until the new key has been read back, so a
    /// second Create cannot replace the key just made.
    #[gpui_kit::test]
    fn a_made_key_is_read_back_before_its_buttons_come_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileApiKeyCreate>(conduit_protocol::OkResult { ok: true });
        let (_stores, view, vcx) = pane(&daemon, "create-read-back", cx);
        let held = daemon.hold::<methods::ProfileSecurity>();
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.key_busy),
            "Create came back before the read"
        );
        held.release();
        vcx.run_until_parked();
        assert!(!view.read_with(vcx, |v, _| v.key_busy));
        assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
    }

    /// A change whose reply this window lost (the daemon dropped) is not
    /// known, not failed; and when the read after it fails too, nothing is
    /// shown as current.
    #[gpui_kit::test]
    fn a_change_lost_with_the_daemon_is_not_known_and_unverified_if_unread(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        daemon.once::<methods::ProfileApiKeyCreate>(Err(conduit_daemon::protocol::error(
            "transport.disconnected",
            "dropped",
        )));
        let (_stores, view, vcx) = pane(&daemon, "lost-with-daemon", cx);
        daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
            "transport.disconnected",
            "dropped",
        )));
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.unknown, "told as failed");
            assert!(v.load_failed, "the old state shown as current");
        });
        assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
    }

    /// A failed read leaves the sections out with Try Again, which reads
    /// them again; they never just vanish.
    #[gpui_kit::test]
    fn a_failed_read_offers_try_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
            "net.serverError",
            "down",
        )));
        daemon.returns::<methods::ProfileSecurity>(security(true));
        let (_stores, view, vcx) = pane(&daemon, "read-failed", cx);
        assert!(
            view.read_with(vcx, |v, _| v.load_failed),
            "the failure was not shown"
        );
        view.update(vcx, |v, cx| v.retry(cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(!v.load_failed);
            assert!(v.security.is_some(), "Try Again read nothing");
        });
    }

    /// The new authenticator's setup step expired before its key came:
    /// the panel goes back to a current code (a new start), not Try Again
    /// on a step that will not come back.
    #[gpui_kit::test]
    fn an_expired_setup_step_starts_again_from_a_current_code(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
        daemon.once::<methods::ProfileTwoStepSetup>(Err(conduit_daemon::protocol::error(
            "auth.twoStepExpired",
            "expired",
        )));
        let (_stores, view, vcx) = pane(&daemon, "setup-expired", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.code.update(cx, |i, cx| i.set_value("123456", window, cx));
            v.replace(window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.manage, Manage::Open, "left on a step that is gone");
            assert!(v.error.is_some());
            assert_eq!(v.setup_state, SetupState::Idle);
        });
    }

    /// Sign In Again that the daemon never takes leaves the session as it
    /// was: the panel says so and keeps the button.
    #[gpui_kit::test]
    fn a_sign_in_again_that_fails_says_so_and_keeps_the_button(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.once::<methods::ProfileSignInAgain>(Err(conduit_daemon::protocol::error(
            "net.serverError",
            "down",
        )));
        let (_stores, view, vcx) = pane(&daemon, "sign-in-again-failed", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.reauthenticate = true;
            v.sign_in_again(window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.manage, Manage::Open, "the panel closed");
            assert!(v.reauthenticate, "Sign In Again went");
            assert!(v.error.is_some() && !v.busy);
        });
    }

    /// Each change names the account it was asked for.
    #[gpui_kit::test]
    fn a_change_names_the_account_it_was_asked_for(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileApiKeyCreate>(conduit_protocol::OkResult { ok: true });
        let (_stores, view, vcx) = pane(&daemon, "names-account", cx);
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileApiKeyCreate>(),
            vec![serde_json::json!({"accountId": "a"})]
        );
    }

    /// Leaving while Replace Authenticator's start is still out cancels it
    /// at the daemon too.
    #[gpui_kit::test]
    fn a_replacement_still_starting_is_cancelled_when_the_pane_moves_on(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
        daemon.returns::<methods::ProfileTwoStepCancel>(conduit_protocol::OkResult { ok: true });
        let _held = daemon.hold::<methods::ProfileTwoStepReplace>();
        let (stores, view, vcx) = pane(&daemon, "two-step-starting", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.code.update(cx, |i, cx| i.set_value("123456", window, cx));
            v.replace(window, cx);
        });
        vcx.run_until_parked();
        blake_takes_charge(&stores, vcx);
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepCancel>(),
            vec![serde_json::json!({"accountId": "a"})]
        );
    }

    #[gpui_kit::test]
    fn a_key_made_whose_answer_was_lost_is_read_again_and_not_made_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        let mut lost = RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
        lost.args.insert("reason".into(), "outcomeUnknown".into());
        daemon.once::<methods::ProfileApiKeyCreate>(Err(lost));
        let (_stores, view, vcx) = pane(&daemon, "key-unknown", cx);
        let reads = daemon.calls::<methods::ProfileSecurity>().len();
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.unknown));
        assert_eq!(daemon.calls::<methods::ProfileSecurity>().len(), reads + 1);
        assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
    }

    #[gpui_kit::test]
    fn new_recovery_codes_asked_for_one_account_change_nothing_under_the_next(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon
            .returns::<methods::ProfileTwoStepRegenerate>(conduit_protocol::OkResult { ok: true });
        let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
        let (stores, view, vcx) = pane(&daemon, "two-step-account", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.code.update(cx, |i, cx| i.set_value("123456", window, cx));
            v.regenerate(window, cx);
        });
        vcx.run_until_parked();
        blake_takes_charge(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.manage, Manage::Closed);
            assert!(!v.busy && v.error.is_none());
            assert_eq!(forms::raw(&v.code, cx), "", "the code typed for A stayed");
        });
    }

    fn signed_in(yes: bool) -> conduit_protocol::AuthSnapshot {
        serde_json::from_value(serde_json::json!({
            "phase": if yes { "authenticated" } else { "unauthenticated" },
            "isAuthenticated": yes, "hasToken": yes, "isLoading": false
        }))
        .unwrap()
    }

    /// Two-step changes sign the account out; signing back in to the same
    /// account shows its sections again, read anew.
    #[gpui_kit::test]
    fn signing_back_in_reads_the_sections_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        let (stores, view, vcx) = pane(&daemon, "sign-back-in", cx);
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(signed_in(true), cx));
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.security.is_some()));
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(signed_in(false), cx));
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.security.is_none()));
        stores
            .session
            .update(vcx, |s, cx| s.adopt_auth(signed_in(true), cx));
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.security.is_some()),
            "the sections stay empty after signing back in"
        );
    }

    #[gpui_kit::test]
    fn a_replacement_under_way_is_cancelled_when_the_pane_goes(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
        daemon.returns::<methods::ProfileTwoStepCancel>(conduit_protocol::OkResult { ok: true });
        let _setup = daemon.hold::<methods::ProfileTwoStepSetup>();
        let (stores, view, vcx) = pane(&daemon, "two-step-release", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.code.update(cx, |i, cx| i.set_value("123456", window, cx));
            v.replace(window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.manage), Manage::Replacing);
        // The pane goes (its window closes), nothing else changing: the
        // daemon is told by the pane's release alone.
        drop(view);
        let _ = &stores;
        vcx.update(|window, _| window.remove_window());
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepCancel>(),
            vec![serde_json::json!({"accountId": "a"})]
        );
    }

    /// Another account in charge: the last one's state is not shown, and no
    /// control acts, until this one's read lands.
    #[gpui_kit::test]
    fn another_account_shows_nothing_until_its_own_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        let (stores, view, vcx) = pane(&daemon, "account-boundary", cx);
        assert!(view.read_with(vcx, |v, _| v.security.is_some()));
        let held = daemon.hold::<methods::ProfileSecurity>();
        blake_takes_charge(&stores, vcx);
        view.read_with(vcx, |v, _| {
            assert!(v.security.is_none(), "A's state shown under B");
            assert!(v.key_busy, "controls acting before B's read");
        });
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| assert!(v.security.is_some() && !v.key_busy));
    }

    /// A status read that lands while a key change is still out never frees
    /// its buttons: only the change's own read-back does.
    #[gpui_kit::test]
    fn a_status_read_never_frees_a_key_change_still_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.returns::<methods::ProfileApiKeyCreate>(conduit_protocol::OkResult { ok: true });
        let (_stores, view, vcx) = pane(&daemon, "status-under-change", cx);
        let held = daemon.hold::<methods::ProfileApiKeyCreate>();
        view.update(vcx, |v, cx| {
            v.create_key(cx);
            v.refresh(cx);
        });
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.key_busy),
            "freed while Create was out"
        );
        held.release();
        vcx.run_until_parked();
        assert!(!view.read_with(vcx, |v, _| v.key_busy));
    }

    /// Sign In Again stays offered after the code is edited: the server
    /// still wants a recent sign-in.
    #[gpui_kit::test]
    fn sign_in_again_stays_offered_after_the_code_is_edited(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(false));
        daemon.once::<methods::ProfileTwoStepRegenerate>(Err(conduit_daemon::protocol::error(
            "auth.twoStepReauthenticate",
            "old sign-in",
        )));
        let (_stores, view, vcx) = pane(&daemon, "reauth-edit", cx);
        view.update_in(vcx, |v, window, cx| {
            v.open_manage(window, cx);
            v.code.update(cx, |i, cx| i.set_value("123456", window, cx));
            v.regenerate(window, cx);
        });
        vcx.run_until_parked();
        // Editing the code clears the refusal, as typing in the field does.
        view.update_in(vcx, |v, window, cx| {
            v.code.update(cx, |i, cx| i.set_value("654321", window, cx));
            v.error = None;
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert!(
                v.reauthenticate && v.two_step_note(cx.l10n()).is_some(),
                "Sign In Again went"
            )
        });
    }

    /// While a change's outcome is not known and its read is out, and after
    /// that read failed until Try Again's lands, nothing is shown as current.
    #[gpui_kit::test]
    fn an_unknown_change_shows_no_state_until_a_read_succeeds(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        let (_stores, view, vcx) = pane(&daemon, "unknown-hidden", cx);
        let mut lost = RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
        lost.args.insert("reason".into(), "outcomeUnknown".into());
        daemon.once::<methods::ProfileApiKeyCreate>(Err(lost));
        daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
            "net.serverError",
            "down",
        )));
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.load_failed));
        let held = daemon.hold::<methods::ProfileSecurity>();
        view.update(vcx, |v, cx| v.retry(cx));
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.load_failed),
            "the old state came back before Try Again's read"
        );
        held.release();
        vcx.run_until_parked();
        assert!(!view.read_with(vcx, |v, _| v.load_failed));
    }
}

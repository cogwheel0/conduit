//! Settings › Profile's two-step verification and API key, for an Open
//! WebUI account, as Open WebUI's Settings › Account offers them
//! (`profile.security`, `profile.apiKey.*`, `profile.twoStep.regenerate`,
//! `profile.signInAgain`). Two-step verification is shown while the server
//! requires it or when its status could not be read (`Mfa.svelte`), with
//! Manage once an authenticator is set up: a fresh code, then Generate
//! Recovery Codes, which signs the account out; the sign-in shows the new
//! codes. Where the server lets this account make an API key: Create API
//! Key, or the key hidden until Show Key, with Copy API Key (shown or not),
//! Create New Key and Delete… (asked first). A key just made is shown right
//! then, from the answer that made it.
//!
//! A server that shows a key once (Open WebUI from 0.14.0, `Account.svelte`),
//! or that may be one, answers a read with a hint of the key: Show Key Hint
//! in place of Show Key, no Copy API Key, and a line saying why. The key it
//! makes is shown with Copy API Key and Done, and a line saying it will not
//! be shown again.
//!
//! The key's value (or its hint) lives in this pane only while it is shown:
//! it is read when shown or copied, and dropped when hidden, when the window
//! leaves the front or the screen, on leaving the tab (the pane goes) or on
//! another account. A code typed under Manage lives in its field until it is
//! sent, Manage is closed, the pane goes or the account changes or signs out;
//! it stays while the window is in the background, as the user reads it from
//! their authenticator app. The new recovery codes never come here.
//!
//! What each busy state blocks, and what alone frees it:
//!
//! | State | Set by | Freed by | Blocks |
//! |---|---|---|---|
//! | `key_busy` | a key read, a key change, the pane's own read | that call's own end (a change: its read-back) | the key's buttons |
//! | `two_step_busy` | the row's Try Again | its own answer or failure | that Try Again |
//! | `regen_busy` | Generate Recovery Codes | its own answer or failure | Generate, Manage/Cancel, the recovery toggle, Sign In Again |
//! | `sign_in_busy` | Sign In Again | its own answer or failure | Sign In Again, Generate |
//!
//! Each is also freed by [`AccountSecurityPane::forget`] (another account,
//! a sign-out), which drops every answer still out; no other read frees one.
//! `regen_note` goes when the code is edited, the toggle is used, Manage is
//! closed or Generate is asked again; `sign_in_first` stays through edits,
//! until Sign In Again, Cancel, or the pane forgets; `key_sign_in_first`
//! until a key change's next answer, a read that finds a key where there was
//! none, Sign In Again, or the pane forgets, and
//! `key_sign_in_failed` with it or when Sign In Again is asked again.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;
use std::sync::Arc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::mono_font;
use conduit_components::views::kit::{Button, ClickHandler};
use conduit_components::views::onboarding::link;
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{
    AccountChangeRef, AccountSecurityDto, AccountTwoStepCode, ApiKeyCreated, NoParams, NoticeLevel,
    TwoStepSetup, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClickEvent, ClipboardItem, Context, Entity, Image, Role, SharedString,
    Subscription, WeakEntity, Window, div, px, relative,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::views::forms;
use crate::views::two_step::{SetupState, qr_image, setup_card};

pub struct AccountSecurityPane {
    stores: Stores,
    /// The account this pane was opened for: an answer that comes back
    /// after another one took charge is dropped unseen.
    account: Option<String>,
    /// The pane's work: moves on when the pane forgets (another account, a
    /// sign-out). An older answer is dropped.
    key_round: u64,
    /// A key being read to show or copy it: moves on when the window leaves
    /// the front or the screen, so a late answer shows and copies nothing.
    reveal_round: u64,
    pub security: Option<AccountSecurityDto>,
    /// The session was signed in when last seen.
    signed_in: bool,
    /// The last read failed: nothing is shown as current.
    pub load_failed: bool,
    /// The API key's value, or its hint, only while it is shown.
    pub key: Option<String>,
    /// What `key` holds.
    pub key_is: Shown,
    /// An API key action is out, or its change is being read back.
    pub key_busy: bool,
    /// An API key change is out: only its own read-back frees the buttons.
    key_change_out: bool,
    /// A change whose outcome is not known; the key is read again.
    pub unknown: bool,
    /// The two-step row's own Try Again is being read.
    two_step_busy: bool,
    /// Manage is open: the code field and Generate Recovery Codes.
    pub manage_open: bool,
    /// The code for a two-step change (see the module's note on when it
    /// goes).
    pub code: Entity<InputState>,
    /// The code from the new authenticator app, while replacing: its own
    /// field, used only for Continue, so a new app's code can never reach
    /// Generate as a current one.
    pub new_code: Entity<InputState>,
    /// The code is one of the account's recovery codes.
    pub recovery: bool,
    /// Generate Recovery Codes is out.
    pub regen_busy: bool,
    /// Sign In Again is out.
    pub sign_in_busy: bool,
    /// Why the last Generate was not made, under the field.
    pub regen_note: Option<RegenNote>,
    /// The server wants a recent sign-in first: the line with Sign In Again.
    pub sign_in_first: bool,
    /// Create API Key was refused for a sign-in too old
    /// (`auth.signInTooOld`): the key's line with Sign In Again, in this
    /// window (Settings draws no toasts).
    pub key_sign_in_first: bool,
    /// The last Sign In Again failed: told beside the key's line.
    key_sign_in_failed: bool,
    /// A Generate the server made (or may have made) whose codes went to no
    /// sign-in, as another account or a newer sign-in took over meanwhile:
    /// the codes may have been replaced. Set only by this pane, when the
    /// answer lands while it still exists and belongs to that account again;
    /// a pane made afterwards (Settings reopened, say) starts without it.
    pub codes_lost: bool,
    /// Replace Authenticator is under way: the new authenticator's step is
    /// shown, and leaving cancels it at the daemon.
    pub replacing: bool,
    /// Replace Authenticator's start is out.
    replace_out: bool,
    /// The daemon may hold a replacement for this pane's account: a start was
    /// sent and is not known to have kept nothing (its answer may have been
    /// lost), or one is under way. Leaving cancels it; cleared once the
    /// daemon holds none (refused, spent, expired) or the Cancel has gone.
    daemon_may_hold: bool,
    /// Moves on with each start and each end of a step: a start's answer
    /// for one cancelled since changes nothing.
    start_round: u64,
    /// The new authenticator's key, once the daemon answered.
    pub setup: Option<TwoStepSetup>,
    pub setup_state: SetupState,
    /// The server's QR code, ready to draw.
    qr: Option<Arc<Image>>,
    /// Moves on with each replacement's step and its end: a key read, or an
    /// app lookup, for an older step is never shown or opened.
    setup_round: u64,
    _subscriptions: Vec<Subscription>,
}

/// A pane method a button runs.
type PaneAction = fn(&mut AccountSecurityPane, &mut Window, &mut Context<AccountSecurityPane>);

/// Why Generate Recovery Codes was not made, as shown under the code.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum RegenNote {
    InvalidCode,
    TooManyAttempts,
    /// The answer proves nothing was made.
    Failed,
    /// It isn't known whether it was made, and the row, read again, shows
    /// what the server has now: never "try again".
    NotKnown,
    /// It isn't known whether it was made, and the row could not be read
    /// again: the row is "not read", with its own Try Again.
    NotKnownUnread,
    /// The replacement's step expired: back to a current code.
    Expired,
}

/// What the value shown for the API key is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Shown {
    /// The key: hidden, shown again and copied at will.
    Key,
    /// A hint of the key (`sk-…abcd`), or what may be one: never copied.
    Hint,
    /// A key just made on a server that shows a key once: copied now or
    /// never, as nothing reads it again.
    NewOnce,
}

/// The account an answer was asked for, and the pane's generation then.
type Asked = (Option<String>, u64);

/// What a `profile.security` answer is taken for. A key action's read-back
/// and the two-step row's Try Again each take only their own section, so
/// neither undoes what the other read meanwhile.
#[derive(Clone, Copy, PartialEq)]
enum Part {
    All,
    Key,
    TwoStep,
    /// The two-step fields, read again after a Generate whose outcome is not
    /// known; Generate stays busy until it lands.
    AfterGenerate,
}

impl AccountSecurityPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l10n = cx.l10n().clone();
        let code = forms::input(l10n.desktop_required_placeholder(), false, window, cx);
        let new_code = forms::input(l10n.desktop_required_placeholder(), false, window, cx);
        let subscriptions = vec![
            cx.subscribe_in(
                &new_code,
                window,
                |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } => this.confirm(window, cx),
                    InputEvent::Change if !this.regen_busy => {
                        this.regen_note = None;
                        cx.notify();
                    }
                    _ => {}
                },
            ),
            cx.subscribe_in(
                &code,
                window,
                |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } => this.regenerate(window, cx),
                    // An edit clears the refusal, not the need to sign in
                    // again first.
                    InputEvent::Change if !this.regen_busy => {
                        this.regen_note = None;
                        cx.notify();
                    }
                    _ => {}
                },
            ),
            // Another account, or this one signed out: what was shown for it
            // goes.
            cx.observe_in(
                &stores.accounts,
                window,
                |this: &mut Self, accounts, window, cx| {
                    let now = accounts.read(cx).scope_key();
                    if now.is_some() && now != this.account {
                        this.forget(cx);
                        this.clear_code(window, cx);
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
                        // Back in: what the server holds now.
                        this.refresh(cx);
                    } else {
                        this.forget(cx);
                        this.clear_code(window, cx);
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
            // shows nothing (`NSWindow.occlusionState`): the key goes too, and
            // so does a replacement's new key, its QR code and any reply or
            // app lookup still out for it (focus loss alone keeps them: the
            // user is in the authenticator app).
            cx.observe_window_visibility(window, |this: &mut Self, visibility, window, cx| {
                if !visibility.is_visible() {
                    this.hide_key(cx);
                    this.cancel_replace(cx);
                    this.new_code
                        .update(cx, |i, cx| i.set_value("", window, cx));
                }
            }),
        ];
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
            security: None,
            signed_in,
            load_failed: false,
            key: None,
            key_is: Shown::Key,
            key_busy: false,
            key_change_out: false,
            unknown: false,
            two_step_busy: false,
            manage_open: false,
            code,
            new_code,
            recovery: false,
            regen_busy: false,
            sign_in_busy: false,
            regen_note: None,
            sign_in_first: false,
            key_sign_in_first: false,
            key_sign_in_failed: false,
            codes_lost: false,
            replacing: false,
            replace_out: false,
            daemon_may_hold: false,
            start_round: 0,
            setup: None,
            setup_state: SetupState::Idle,
            qr: None,
            setup_round: 0,
            _subscriptions: subscriptions,
        };
        // Settings closed, or the pane gone, with a replacement under way or
        // its start still out: the daemon drops it.
        cx.on_release(|this: &mut Self, cx: &mut App| this.cancel_at_daemon(cx))
            .detach();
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

    /// The window left the front or the screen: a shown key goes, and a key
    /// still being read for Show or Copy is never shown or copied.
    fn hide_key(&mut self, cx: &mut Context<Self>) {
        self.reveal_round += 1;
        if self.key.take().is_some() {
            cx.notify();
        }
    }

    /// Drops the key and every answer still out.
    pub fn forget(&mut self, cx: &mut Context<Self>) {
        // For the account this pane was showing, before it changes.
        self.cancel_replace(cx);
        self.key_round += 1;
        self.reveal_round += 1;
        self.key = None;
        self.key_busy = false;
        self.key_change_out = false;
        self.unknown = false;
        self.two_step_busy = false;
        self.manage_open = false;
        self.recovery = false;
        self.regen_busy = false;
        self.sign_in_busy = false;
        self.regen_note = None;
        self.sign_in_first = false;
        self.key_sign_in_first = false;
        self.key_sign_in_failed = false;
        self.codes_lost = false;
        cx.notify();
    }

    fn clear_code(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.code.update(cx, |i, cx| i.set_value("", window, cx));
    }

    // Two-step verification.

    /// Manage, or Cancel: closing it drops the code and what it was told,
    /// and a replacement under way.
    pub fn toggle_manage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.regen_busy {
            return;
        }
        self.manage_open = !self.manage_open;
        if !self.manage_open {
            self.cancel_replace(cx);
            self.recovery = false;
            self.regen_note = None;
            self.sign_in_first = false;
            self.clear_code(window, cx);
        }
        cx.notify();
    }

    /// Use a Recovery Code, or back to an authenticator code.
    pub fn toggle_recovery(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.regen_busy {
            return;
        }
        self.recovery = !self.recovery;
        self.regen_note = None;
        self.code.update(cx, |i, cx| {
            i.set_value("", window, cx);
            i.focus(window, cx);
        });
        cx.notify();
    }

    /// Generate Recovery Codes, for the account in charge, with the code
    /// typed (none typed: nothing is sent). Made, the account is signed out
    /// and the sign-in shows the codes; not known, it is signed out all the
    /// same and the sign-in says so. Never sent again by itself.
    pub fn regenerate(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.regen_busy || self.sign_in_busy || self.replacing {
            return;
        }
        let code = forms::text(&self.code, cx);
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if code.is_empty() {
            return;
        }
        let account = account_id.clone();
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepRegenerate>(&AccountTwoStepCode {
                account_id,
                code,
                recovery: self.recovery,
            });
        let asked = self.key_asked(cx);
        self.regen_busy = true;
        self.regen_note = None;
        self.clear_code(window, cx);
        cx.notify();
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    let codes_lost = matches!(&result, Err(e)
                        if e.code.as_str() == "auth.sessionExpired"
                            && e.args.get("reason").map(String::as_str) == Some("codesNotShown"));
                    if !s.key_current(&asked, cx) {
                        // This pane moved on meanwhile (another account, or
                        // that one again): told only if it belongs to that
                        // account now. Nothing keeps it for a later pane.
                        if codes_lost && s.account_id(cx).as_deref() == Some(account.as_str()) {
                            s.codes_lost = true;
                            cx.notify();
                        }
                        return;
                    }
                    s.regen_busy = false;
                    if codes_lost {
                        s.codes_lost = true;
                    } else if let Err(e) = result {
                        s.change_refused(&e, "profile.twoStep.regenerate", cx);
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// What a two-step change that was not made says. One whose answer was
    /// lost after the request may have reached the server (a timeout, a
    /// lost connection) isn't known to be made: said so, never "try again";
    /// the row is read again, so it shows what the server has now, and the
    /// note is shown once that read lands.
    fn change_refused(&mut self, e: &RpcError, method: &str, cx: &mut Context<Self>) {
        match e.code.as_str() {
            "auth.twoStepInvalidCode" => self.regen_note = Some(RegenNote::InvalidCode),
            "auth.twoStepTooManyAttempts" => self.regen_note = Some(RegenNote::TooManyAttempts),
            "auth.twoStepSignInFirst" => self.sign_in_first = true,
            // The replacement's step expired: back to a current code.
            "auth.twoStepExpired" => {
                self.end_replace();
                self.regen_note = Some(RegenNote::Expired);
            }
            // Refused before anything was sent: the session ended, and the
            // sign-in takes over.
            "auth.sessionExpired" => {}
            _ if Self::outcome_unknown(e) => {
                self.end_replace();
                self.regen_busy = true;
                self.read(Part::AfterGenerate, cx);
            }
            // An answer that proves nothing was made.
            _ => {
                log::warn!("{method}: {}", e.code.as_str());
                self.regen_note = Some(RegenNote::Failed);
            }
        }
    }

    /// Replace Authenticator, for the account in charge, with the code typed
    /// (none typed: nothing is sent). Nothing changes on the server yet: the
    /// new authenticator's step comes next.
    pub fn replace(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.regen_busy || self.sign_in_busy || self.replacing {
            return;
        }
        let code = forms::text(&self.code, cx);
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        if code.is_empty() {
            return;
        }
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepReplace>(&AccountTwoStepCode {
                account_id,
                code,
                recovery: self.recovery,
            });
        let asked = self.key_asked(cx);
        self.start_round += 1;
        let round = self.start_round;
        self.regen_busy = true;
        self.replace_out = true;
        self.daemon_may_hold = true;
        self.regen_note = None;
        self.clear_code(window, cx);
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    // Only this start's own answer: one cancelled since, and
                    // perhaps begun again, is left alone.
                    if !s.key_current(&asked, cx) || round != s.start_round {
                        return;
                    }
                    s.regen_busy = false;
                    s.replace_out = false;
                    match result {
                        Ok(_) => {
                            s.replacing = true;
                            s.recovery = false;
                            s.setup_round += 1;
                            s.new_code.update(cx, |i, cx| i.set_value("", window, cx));
                            s.load_setup(cx);
                        }
                        Err(e) => {
                            s.daemon_may_hold = Self::daemon_may_still_hold(&e, false);
                            s.change_refused(&e, "profile.twoStep.replace", cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// The new authenticator's key and QR code, for the step under way.
    pub fn load_setup(&mut self, cx: &mut Context<Self>) {
        if !self.replacing || self.setup_state == SetupState::Loading {
            return;
        }
        let Some(account_id) = self.account.clone() else {
            return;
        };
        self.setup_state = SetupState::Loading;
        cx.notify();
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepSetup>(&AccountChangeRef { account_id });
        let asked = self.key_asked(cx);
        let round = self.setup_round;
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) || !s.replacing || round != s.setup_round {
                        return;
                    }
                    match result {
                        Ok(setup) => {
                            s.qr = setup.qr_svg.as_deref().map(qr_image);
                            s.setup = Some(setup);
                            s.setup_state = SetupState::Idle;
                        }
                        Err(e) if e.code.as_str() == "auth.twoStepExpired" => {
                            // Dropped at the daemon.
                            s.daemon_may_hold = false;
                            s.change_refused(&e, "profile.twoStep.setup", cx);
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

    /// Add to Authenticator App, as the sign-in's: the link opens only for
    /// the step that asked for it, never one begun again meanwhile.
    pub fn open_authenticator(&mut self, cx: &mut Context<Self>) {
        let Some(uri) = self.setup.as_ref().map(|s| s.authenticator_uri.clone()) else {
            return;
        };
        let asked = (self.key_asked(cx), self.setup_round);
        let lookup = crate::shell::open_url::ask_handler(uri.clone(), cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let answer = lookup.await;
                let _ = this.update(cx, |s, cx| {
                    s.authenticator_answered(&asked, &uri, answer, cx)
                });
            },
        )
        .detach();
    }

    /// The app lookup's answer for `uri`: the link opens, or the window says
    /// no app adds codes, only for the step it was asked for. A step begun
    /// again meanwhile has its own key, even when its link reads the same.
    fn authenticator_answered(
        &mut self,
        asked: &(Asked, u64),
        uri: &str,
        answer: Option<bool>,
        cx: &mut Context<Self>,
    ) {
        if !self.key_current(&asked.0, cx) || !self.replacing || asked.1 != self.setup_round {
            return;
        }
        if crate::shell::open_url::opens(answer) {
            cx.open_url(uri);
        } else {
            let text = cx.l10n().two_step_no_authenticator_app();
            self.toast(NoticeLevel::Warning, text, cx);
        }
    }

    /// Continue, with a code from the new authenticator: it replaces the old
    /// one. Made, the account is signed out and the sign-in shows the new
    /// codes; not known, it is signed out all the same and the sign-in says
    /// so, as after Generate Recovery Codes.
    pub fn confirm(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.can_confirm(cx) {
            return;
        }
        let code = forms::text(&self.new_code, cx);
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        let account = account_id.clone();
        let round = self.setup_round;
        let call = self
            .rpc(cx)
            .call::<methods::ProfileTwoStepConfirm>(&AccountTwoStepCode {
                account_id,
                code,
                recovery: false,
            });
        let asked = self.key_asked(cx);
        self.regen_busy = true;
        self.regen_note = None;
        self.new_code
            .update(cx, |i, cx| i.set_value("", window, cx));
        cx.notify();
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    let codes_lost = matches!(&result, Err(e)
                        if e.code.as_str() == "auth.sessionExpired"
                            && e.args.get("reason").map(String::as_str) == Some("codesNotShown"));
                    if !s.key_current(&asked, cx) {
                        if codes_lost && s.account_id(cx).as_deref() == Some(account.as_str()) {
                            s.codes_lost = true;
                            cx.notify();
                        }
                        return;
                    }
                    s.regen_busy = false;
                    // The step it was sent for ended meanwhile (cancelled, the
                    // window hidden): only lost codes are told.
                    if round != s.setup_round {
                        s.codes_lost |= codes_lost;
                        cx.notify();
                        return;
                    }
                    match result {
                        // Spent at the daemon: nothing to cancel.
                        Ok(_) => {
                            s.daemon_may_hold = false;
                            s.end_replace();
                        }
                        Err(_) if codes_lost => {
                            s.daemon_may_hold = false;
                            s.end_replace();
                            s.codes_lost = true;
                        }
                        Err(e) => {
                            s.daemon_may_hold = Self::daemon_may_still_hold(&e, true);
                            // A wrong code, or too many, keeps the step for
                            // another try; the daemon dropped it on any other
                            // answer, and the key goes with it.
                            let retry = matches!(
                                e.code.as_str(),
                                "auth.twoStepInvalidCode" | "auth.twoStepTooManyAttempts"
                            );
                            if !retry {
                                s.end_replace();
                            }
                            s.change_refused(&e, "profile.twoStep.confirm", cx);
                            if !retry && e.code.as_str() == "auth.sessionExpired" {
                                s.regen_note = Some(RegenNote::Failed);
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Whether Continue would send: the new key is shown, a code is typed,
    /// and no change is out. Asked by the button and by Enter alike.
    pub fn can_confirm(&self, cx: &App) -> bool {
        self.replacing
            && self.setup.is_some()
            && !self.regen_busy
            && !self.sign_in_busy
            && !forms::text(&self.new_code, cx).is_empty()
    }

    /// Whether the daemon may still hold the replacement after a start's
    /// (`confirming` false) or a confirm's refusal: when the answer was lost
    /// on the way (it isn't known whether the request reached it), and, for
    /// a confirm, after a wrong code or too many, which keep the step. Any
    /// other refusal means it holds none.
    fn daemon_may_still_hold(e: &RpcError, confirming: bool) -> bool {
        Self::outcome_unknown(e)
            || (confirming
                && matches!(
                    e.code.as_str(),
                    "auth.twoStepInvalidCode" | "auth.twoStepTooManyAttempts"
                ))
    }

    /// The Cancel button, while replacing: as [`Self::cancel_replace`], and
    /// the field is back at a current code, empty, with no refusal under it
    /// (a code from the new app is never sent to Generate by Enter).
    pub fn cancel_replace_clicked(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.cancel_replace(cx);
        self.regen_note = None;
        self.clear_code(window, cx);
        self.new_code
            .update(cx, |i, cx| i.set_value("", window, cx));
        cx.notify();
    }

    /// Back at a current code; the daemon drops what it may hold.
    pub fn cancel_replace(&mut self, cx: &mut Context<Self>) {
        self.cancel_at_daemon(cx);
        if self.replacing || self.replace_out {
            if self.replace_out {
                self.regen_busy = false;
            }
            self.end_replace();
            cx.notify();
        }
    }

    /// Tells the daemon to drop the replacement this pane's account may
    /// hold: under way, still starting, or started with an answer that was
    /// lost. Nothing is sent to the server.
    fn cancel_at_daemon(&mut self, cx: &mut App) {
        if !self.daemon_may_hold {
            return;
        }
        self.daemon_may_hold = false;
        let Some(account_id) = self.account.clone() else {
            return;
        };
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::ProfileTwoStepCancel>(&AccountChangeRef { account_id });
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::warn!("profile.twoStep.cancel: {}", e.code.as_str());
            }
        })
        .detach();
    }

    /// The replacement's step is over: its key, QR code and any answer
    /// still out for it go.
    fn end_replace(&mut self) {
        self.start_round += 1;
        self.replacing = false;
        self.replace_out = false;
        self.setup = None;
        self.qr = None;
        self.setup_state = SetupState::Idle;
        self.setup_round += 1;
    }

    /// Sign In Again: ends this account's session, keeping its data, so it
    /// can sign in afresh.
    pub fn sign_in_again(&mut self, cx: &mut Context<Self>) {
        if self.sign_in_busy || self.regen_busy {
            return;
        }
        let Some(account_id) = self.account_id(cx) else {
            return;
        };
        let call = self
            .rpc(cx)
            .call::<methods::ProfileSignInAgain>(&AccountChangeRef { account_id });
        let asked = self.key_asked(cx);
        self.sign_in_busy = true;
        self.key_sign_in_failed = false;
        cx.notify();
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    s.sign_in_busy = false;
                    match result {
                        Ok(_) => {
                            s.sign_in_first = false;
                            s.key_sign_in_first = false;
                        }
                        Err(e) if e.code.as_str() == "auth.sessionExpired" => {}
                        Err(e) => {
                            log::warn!("profile.signInAgain: {}", e.code.as_str());
                            // Told beside each line that offers it.
                            s.key_sign_in_failed = s.key_sign_in_first;
                            if s.sign_in_first {
                                s.regen_note = Some(RegenNote::Failed);
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Reads what the server holds now (`profile.security`). An API key
    /// change keeps its controls locked until this read settles.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.read(Part::All, cx);
    }

    fn read(&mut self, part: Part, cx: &mut Context<Self>) {
        let call = self.rpc(cx).call::<methods::ProfileSecurity>(&NoParams);
        let asked = self.key_asked(cx);
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    if part == Part::TwoStep {
                        s.two_step_busy = false;
                        match result {
                            Ok(security) => s.adopt_two_step(security),
                            // The row stays as it was, with Try Again.
                            Err(e) => log::warn!("profile.security: {}", e.code.as_str()),
                        }
                        cx.notify();
                        return;
                    }
                    if part == Part::AfterGenerate {
                        s.regen_busy = false;
                        match result {
                            Ok(security) => {
                                // An answer that could not get the two-step
                                // status is no read of it: said beside the
                                // row, as a read that failed is.
                                let unread = security.two_step_unread;
                                s.adopt_two_step(security);
                                s.regen_note = Some(if unread {
                                    RegenNote::NotKnownUnread
                                } else {
                                    RegenNote::NotKnown
                                });
                            }
                            Err(e) => {
                                log::warn!("profile.security: {}", e.code.as_str());
                                if let Some(shown) = &mut s.security {
                                    shown.two_step_unread = true;
                                }
                                s.regen_note = Some(RegenNote::NotKnownUnread);
                            }
                        }
                        cx.notify();
                        return;
                    }
                    if !s.key_change_out {
                        s.key_busy = false;
                    }
                    match result {
                        Ok(security) => s.adopt(security, part, cx),
                        Err(e) => {
                            log::warn!("profile.security: {}", e.code.as_str());
                            // A key just made on a server that shows it once
                            // is read nowhere again: it stays to be copied,
                            // in the section as the answer that made it left
                            // it.
                            if part == Part::Key
                                && s.key.is_some()
                                && s.key_is == Shown::NewOnce
                                && let Some(shown) = &mut s.security
                            {
                                shown.has_api_key = true;
                            } else {
                                s.load_failed = true;
                                s.key = None;
                            }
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

    /// The two-step row's Try Again: the key section stays as it is. Only
    /// its own answer, or [`Self::forget`], frees it again.
    pub fn retry_two_step(&mut self, cx: &mut Context<Self>) {
        if self.two_step_busy {
            return;
        }
        self.two_step_busy = true;
        cx.notify();
        self.read(Part::TwoStep, cx);
    }

    fn adopt(&mut self, mut security: AccountSecurityDto, part: Part, cx: &mut Context<Self>) {
        if !security.has_api_key {
            self.key = None;
        } else if self.security.as_ref().is_some_and(|s| !s.has_api_key) {
            // Made elsewhere since Create was refused: nothing left to make.
            self.key_sign_in_first = false;
            self.key_sign_in_failed = false;
        }
        // A key read-back keeps the two-step row as last read, unless what
        // is shown is not current (no state, or a failed read).
        if part == Part::Key
            && !self.load_failed
            && let Some(shown) = &self.security
        {
            security.two_step = shown.two_step.clone();
            security.two_step_unread = shown.two_step_unread;
        }
        self.load_failed = false;
        self.security = Some(security);
        cx.notify();
    }

    /// The two-step row's own read: its fields only, and only over a state
    /// that is current.
    fn adopt_two_step(&mut self, fresh: AccountSecurityDto) {
        if self.load_failed {
            return;
        }
        if let Some(shown) = &mut self.security {
            shown.two_step = fresh.two_step;
            shown.two_step_unread = fresh.two_step_unread;
        }
    }

    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    /// Whether `e` leaves it unknown if the change was made: the daemon
    /// lost the server's answer, or this window lost the daemon's (core's
    /// one rule, `openWebUiChangeOutcome`, as Run's).
    pub(super) fn outcome_unknown(e: &RpcError) -> bool {
        e.args.get("reason").map(String::as_str) == Some("outcomeUnknown")
            || matches!(
                e.code.as_str(),
                "rpc.timeout" | "rpc.shuttingDown" | "transport.disconnected" | "transport.closed"
            )
    }

    /// A change whose outcome is not known: said so, and the key read again
    /// (its controls locked until that read settles); a read that fails then
    /// says the state could not be checked.
    fn changed_unknown(&mut self, cx: &mut Context<Self>) {
        self.unknown = true;
        self.key = None;
        self.key_busy = true;
        self.read(Part::Key, cx);
        cx.notify();
    }

    // The API key.

    /// Show Key, or Hide Key; for a hint, Show Key Hint or Hide Key Hint;
    /// and Done, which drops a key that will not be shown again.
    pub fn toggle_key(&mut self, cx: &mut Context<Self>) {
        if self.key.take().is_some() {
            cx.notify();
            return;
        }
        self.read_key(false, cx);
    }

    /// Whether Copy API Key is offered: for a key shown, or one a read would
    /// answer; never for a hint. Asked by the button and by the copy alike.
    pub fn can_copy(&self) -> bool {
        match &self.key {
            Some(_) => self.key_is != Shown::Hint,
            None => !self.hint_only(),
        }
    }

    /// The server answers a key read with a hint, or may.
    fn hint_only(&self) -> bool {
        self.security.as_ref().is_some_and(|s| s.api_key_shown_once)
    }

    /// Copy API Key: the value goes to the clipboard only, shown or not.
    pub fn copy_key(&mut self, cx: &mut Context<Self>) {
        if !self.can_copy() {
            return;
        }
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
                        // A hint where a key was asked for (the server
                        // changed meanwhile) is never copied: the section is
                        // read again, and says so.
                        Ok(value) if copy && value.hint => {
                            s.key_busy = true;
                            s.read(Part::Key, cx);
                        }
                        Ok(value) if copy => s.write_key(value.key, cx),
                        Ok(value) => {
                            s.key_is = if value.hint { Shown::Hint } else { Shown::Key };
                            s.key = Some(value.key);
                        }
                        Err(e) => {
                            log::warn!("profile.apiKey.get: {}", e.code.as_str());
                            let text = cx.l10n().desktop_action_failed();
                            s.toast(NoticeLevel::Error, text, cx);
                            s.key_busy = true;
                            s.read(Part::Key, cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Create API Key, or Create New Key in place of the current one (as
    /// the web makes one, unasked). The new key is shown from the answer;
    /// the controls stay locked until the state is read back.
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
        self.key_change(async move { call.await.map(Some) }, cx);
    }

    /// Sends an API key change (answered with what a Create made, or `None`
    /// for a Delete), then reads the state back, the controls locked until
    /// that read settles. A key made is shown only if the window stayed in
    /// front and on screen meanwhile, as one read is; an answer without a
    /// key leaves it to Show Key.
    fn key_change(
        &mut self,
        call: impl std::future::Future<Output = Result<Option<ApiKeyCreated>, RpcError>>
        + Send
        + 'static,
        cx: &mut Context<Self>,
    ) {
        self.key_busy = true;
        self.key_change_out = true;
        self.unknown = false;
        self.key = None;
        cx.notify();
        let asked = self.key_asked(cx);
        let reveal = self.reveal_round;
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.key_current(&asked, cx) {
                        return;
                    }
                    s.key_change_out = false;
                    s.key_sign_in_first = false;
                    s.key_sign_in_failed = false;
                    match result {
                        Ok(made) => {
                            let text = if made.is_some() {
                                cx.l10n().desktop_account_api_key_created()
                            } else {
                                cx.l10n().desktop_account_api_key_deleted()
                            };
                            s.toast(NoticeLevel::Success, text, cx);
                            if let Some(ApiKeyCreated {
                                key: Some(key),
                                shown_once,
                            }) = made
                                && s.reveal_round == reveal
                            {
                                s.key_is = if shown_once {
                                    Shown::NewOnce
                                } else {
                                    Shown::Key
                                };
                                s.key = Some(key);
                            }
                            s.read(Part::Key, cx);
                        }
                        Err(e) if Self::outcome_unknown(&e) => s.changed_unknown(cx),
                        Err(e) if e.code.as_str() == "auth.signInTooOld" => {
                            s.key_sign_in_first = true;
                            s.read(Part::Key, cx);
                        }
                        Err(e) => {
                            log::warn!("profile.apiKey: {}", e.code.as_str());
                            let text = cx.l10n().desktop_action_failed();
                            s.toast(NoticeLevel::Error, text, cx);
                            s.read(Part::Key, cx);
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
                    s.key_change(async move { call.await.map(|_| None) }, cx);
                });
            },
        )
        .detach();
    }

    // Drawing.

    /// Two-step verification, read-only: shown while the server requires
    /// it, or when its status could not be read (`Mfa.svelte`).
    fn two_step_section(
        &self,
        l10n: &L10n,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let security = self.security.as_ref()?;
        let view = cx.entity().downgrade();
        let on = |f: PaneAction| -> ClickHandler {
            let view = view.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| f(v, window, cx));
            })
        };
        let mut manage = None;
        let row = if security.two_step_unread {
            let view = cx.entity().downgrade();
            let retry = Button::new("account-two-step-retry", l10n.desktop_try_again())
                .disabled(self.two_step_busy)
                .on_click(Rc::new(
                    move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                        let _ = view.update(cx, |v, cx| v.retry_two_step(cx));
                    },
                ));
            settings_row(
                None,
                l10n.desktop_action_failed(),
                None,
                retry.into_any_element(),
                cx,
            )
        } else {
            let status = security.two_step.as_ref().filter(|s| s.required)?;
            let (title, detail) = if status.enabled {
                (
                    l10n.desktop_two_step_configured(),
                    l10n.desktop_two_step_codes_remaining(status.recovery_codes_remaining),
                )
            } else {
                (
                    l10n.desktop_two_step_not_configured(),
                    l10n.desktop_two_step_managed_by_admin(),
                )
            };
            // Manage once an authenticator is set up (`Mfa.svelte:66`).
            let control = if status.enabled {
                manage = self
                    .manage_open
                    .then(|| self.manage_panel(l10n, &on, window, cx));
                Button::new(
                    "account-two-step-manage",
                    if self.manage_open {
                        l10n.cancel()
                    } else {
                        l10n.manage()
                    },
                )
                .disabled(self.regen_busy)
                .on_click(on(|s, window, cx| s.toggle_manage(window, cx)))
                .into_any_element()
            } else {
                div().into_any_element()
            };
            settings_row(
                Some(IconName::Lock),
                title,
                Some(detail.into()),
                control,
                cx,
            )
        };
        // As the web, the line stays whether Manage is open or not
        // (`Mfa.svelte:122-125`).
        let sign_in_first = self.sign_in_first.then(|| {
            settings_row(
                None,
                l10n.desktop_two_step_sign_in_first(),
                None,
                Button::new(
                    "account-two-step-sign-in-again",
                    l10n.desktop_two_step_sign_in_again(),
                )
                .disabled(self.sign_in_busy || self.regen_busy)
                .on_click(on(|s, _, cx| s.sign_in_again(cx)))
                .into_any_element(),
                cx,
            )
            .into_any_element()
        });
        // Shown beside the row, as the row's "not read" state hides Manage.
        let unverified = (self.regen_note == Some(RegenNote::NotKnownUnread)).then(|| {
            div()
                .px(px(12.))
                .py(px(10.))
                .child(forms::form_note(
                    l10n.desktop_account_change_unverified(),
                    false,
                    cx,
                ))
                .into_any_element()
        });
        let codes_lost = self.codes_lost.then(|| {
            div()
                .px(px(12.))
                .py(px(10.))
                .child(forms::form_note(
                    l10n.desktop_two_step_codes_not_shown(),
                    false,
                    cx,
                ))
                .into_any_element()
        });
        let rows = std::iter::once(row.into_any_element())
            .chain(codes_lost)
            .chain(unverified)
            .chain(manage)
            .chain(sign_in_first)
            .collect();
        Some(
            settings_section(l10n.desktop_two_step_title(), None, rows, cx)
                .debug_selector(|| "account-two-step".into())
                .into_any_element(),
        )
    }

    /// Manage's panel (`Mfa.svelte:82-121`): the note, the code, Use a
    /// Recovery Code, Generate Recovery Codes and Replace Authenticator; or,
    /// while replacing, the new authenticator's key and a code from it.
    fn manage_panel(
        &self,
        l10n: &L10n,
        on: &dyn Fn(PaneAction) -> ClickHandler,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let label = if self.recovery && !self.replacing {
            l10n.two_step_recovery_code_label()
        } else {
            l10n.two_step_code_label()
        };
        let error = self.regen_note.map(|note| {
            SharedString::from(match note {
                RegenNote::InvalidCode => l10n.two_step_invalid_code(),
                RegenNote::TooManyAttempts => l10n.two_step_too_many_attempts(),
                RegenNote::Failed => l10n.desktop_action_failed(),
                RegenNote::NotKnown => l10n.desktop_account_change_outcome_unknown(),
                RegenNote::NotKnownUnread => l10n.desktop_account_change_unverified(),
                // The sign-in's "expired" text sends the user back to sign
                // in; here the step starts again from a current code.
                RegenNote::Expired => l10n.desktop_action_failed(),
            })
        });
        let typed = !forms::text(&self.code, cx).is_empty();
        // Enabled exactly when its request would be made.
        let can_send = typed && !self.regen_busy && !self.sign_in_busy;
        if self.replacing {
            return self.replace_panel(l10n, on, label, error, window, cx);
        }
        div()
            .id("account-two-step-manage-panel")
            .w_full()
            .flex()
            .flex_col()
            .gap(px(10.))
            .px(px(12.))
            .py(px(10.))
            .child(forms::form_note(
                l10n.desktop_two_step_manage_note(),
                false,
                cx,
            ))
            .child(forms::field(label, &self.code, None, error, window, cx))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .flex_wrap()
                    .gap(px(12.))
                    .child(link(
                        "account-two-step-toggle-recovery",
                        if self.recovery {
                            l10n.two_step_use_authenticator_code()
                        } else {
                            l10n.two_step_use_recovery_code()
                        }
                        .into(),
                        (!self.regen_busy)
                            .then(|| on(|s, window, cx| s.toggle_recovery(window, cx))),
                        cx,
                    ))
                    .child(
                        div()
                            .flex()
                            .flex_wrap()
                            .gap(px(8.))
                            .child(
                                Button::new(
                                    "account-two-step-regenerate",
                                    l10n.desktop_two_step_regenerate(),
                                )
                                .disabled(!can_send)
                                .on_click(on(|s, window, cx| s.regenerate(window, cx))),
                            )
                            .child(
                                Button::new(
                                    "account-two-step-replace",
                                    l10n.desktop_two_step_replace(),
                                )
                                .disabled(!can_send)
                                .on_click(on(|s, window, cx| s.replace(window, cx))),
                            ),
                    ),
            )
            .into_any_element()
    }

    /// The new authenticator's step: its key (with the sign-in's own card),
    /// a code from it, Cancel and Continue.
    #[allow(clippy::too_many_arguments)]
    fn replace_panel(
        &self,
        l10n: &L10n,
        on: &dyn Fn(PaneAction) -> ClickHandler,
        label: String,
        error: Option<SharedString>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let setup: AnyElement = match (&self.setup, self.setup_state) {
            (Some(setup), _) => setup_card(
                setup,
                self.qr.clone(),
                on(|s, _, cx| s.copy_setup_key(cx)),
                on(|s, _, cx| s.open_authenticator(cx)),
                cx,
            ),
            (None, SetupState::Failed) => div()
                .w_full()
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
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(l10n.two_step_setup_loading())
                .into_any_element(),
        };
        div()
            .id("account-two-step-manage-panel")
            .w_full()
            .flex()
            .flex_col()
            .gap(px(10.))
            .px(px(12.))
            .py(px(10.))
            .child(forms::form_note(
                l10n.two_step_enroll_description(),
                false,
                cx,
            ))
            .child(setup)
            .child(forms::field(label, &self.new_code, None, error, window, cx))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .justify_end()
                    .gap(px(8.))
                    .child(
                        Button::new("account-two-step-cancel-replace", l10n.cancel())
                            .disabled(self.regen_busy)
                            .on_click(on(|s, window, cx| s.cancel_replace_clicked(window, cx))),
                    )
                    .child(
                        Button::new("account-two-step-confirm", l10n.continue_action())
                            .disabled(!self.can_confirm(cx))
                            .on_click(on(|s, window, cx| s.confirm(window, cx))),
                    ),
            )
            .into_any_element()
    }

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
        let mut note = None;
        let control = if security.has_api_key {
            let shown = self.key.clone();
            let kind = shown.as_ref().map(|_| self.key_is);
            // What is shown, or what a read would show, is a hint.
            let hint = match kind {
                Some(kind) => kind == Shown::Hint,
                None => security.api_key_shown_once,
            };
            note = match kind {
                Some(Shown::NewOnce) => Some(l10n.desktop_account_api_key_shown_once()),
                _ if hint => Some(l10n.desktop_account_api_key_hint_note()),
                _ => None,
            };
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
            let reveal = Button::new(
                "account-api-key-show",
                match kind {
                    // Nothing shows it again: it goes for good.
                    Some(Shown::NewOnce) => l10n.desktop_done(),
                    Some(Shown::Hint) => l10n.desktop_account_api_key_hide_hint(),
                    Some(Shown::Key) => l10n.desktop_account_api_key_hide(),
                    None if hint => l10n.desktop_account_api_key_show_hint(),
                    None => l10n.desktop_account_api_key_show(),
                },
            )
            .disabled(busy)
            .on_click(on(|s, _, cx| s.toggle_key(cx)));
            let copy = self.can_copy().then(|| {
                Button::new("account-api-key-copy", l10n.desktop_account_api_key_copy())
                    .icon(conduit_components::assets::IconName::Copy)
                    .disabled(busy)
                    .on_click(on(|s, _, cx| s.copy_key(cx)))
            });
            let buttons = div().flex().flex_wrap().justify_end().gap(px(8.));
            // Copy comes first for a key that can only be copied now.
            let buttons = if kind == Some(Shown::NewOnce) {
                buttons.children(copy).child(reveal)
            } else {
                buttons.child(reveal).children(copy)
            };
            div()
                .debug_selector(|| "api-key-held".into())
                .flex()
                .flex_col()
                .items_end()
                .gap(px(8.))
                .child(value)
                .child(
                    buttons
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
        let note = note.map(|text| {
            div()
                .px(px(12.))
                .py(px(10.))
                .child(forms::form_note(text, false, cx))
                .into_any_element()
        });
        let row = settings_row(
            Some(IconName::KeyRound),
            l10n.api_key(),
            Some(l10n.desktop_account_api_key_description().into()),
            control,
            cx,
        )
        .debug_selector(|| "api-key-row".into())
        .into_any_element();
        Some(
            settings_section(
                l10n.api_key(),
                None,
                std::iter::once(row)
                    .chain(note)
                    .chain(self.key_sign_in_rows(l10n, cx))
                    .collect(),
                cx,
            )
            .into_any_element(),
        )
    }

    /// Create API Key was refused for a sign-in too old: the line with Sign
    /// In Again, and that one failing. Shown whether or not the status could
    /// be read.
    fn key_sign_in_rows(&self, l10n: &L10n, cx: &mut Context<Self>) -> Vec<AnyElement> {
        if !self.key_sign_in_first {
            return vec![];
        }
        let view = cx.entity().downgrade();
        let again = Button::new(
            "account-api-key-sign-in-again",
            l10n.desktop_two_step_sign_in_again(),
        )
        .disabled(self.sign_in_busy || self.regen_busy)
        .on_click(Rc::new(
            move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| v.sign_in_again(cx));
            },
        ));
        let text = l10n.desktop_account_api_key_sign_in_again();
        // Shown to everyone: the refusal doesn't say how they signed in.
        let sso = l10n.desktop_account_api_key_sign_in_again_sso();
        let row = settings_row(None, text, Some(sso.into()), again, cx)
            .debug_selector(|| "key-sign-in-first".into())
            .into_any_element();
        let failed = self.key_sign_in_failed.then(|| {
            div()
                .debug_selector(|| "key-sign-in-failed".into())
                .px(px(12.))
                .py(px(10.))
                .child(forms::form_note(l10n.desktop_action_failed(), false, cx))
                .into_any_element()
        });
        std::iter::once(row).chain(failed).collect()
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
            let sign_in = self.key_sign_in_rows(&l10n, cx);
            let sign_in =
                (!sign_in.is_empty()).then(|| settings_section(l10n.api_key(), None, sign_in, cx));
            let view = cx.entity().downgrade();
            let failed = div()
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
                );
            return div()
                .id("account-security")
                .flex()
                .flex_col()
                .gap(px(22.))
                .child(failed)
                .children(sign_in);
        }
        // A change whose outcome is not known: nothing is shown as current
        // until the read after it lands.
        if self.unknown && self.key_busy {
            return div().id("account-security");
        }
        let two_step = self.two_step_section(&l10n, window, cx);
        let api_key = self.api_key_section(&l10n, cx);
        let unknown = self
            .unknown
            .then(|| forms::form_note(l10n.desktop_account_change_outcome_unknown(), false, cx));
        div()
            .id("account-security")
            .flex()
            .flex_col()
            .gap(px(22.))
            .children(unknown)
            .children(two_step)
            .children(api_key)
    }
}

#[cfg(test)]
mod tests;

//! Settings › Profile's two-step verification and API key, for an Open
//! WebUI account, as Open WebUI's Settings › Account offers them
//! (`profile.security`, `profile.apiKey.*`, `profile.twoStep.regenerate`,
//! `profile.signInAgain`). Two-step verification is shown while the server
//! requires it or when its status could not be read (`Mfa.svelte`), with
//! Manage once an authenticator is set up: a fresh code, then Generate
//! Recovery Codes, which signs the account out; the sign-in shows the new
//! codes. Where the server lets this account make an API key: Create API
//! Key, or the key hidden until Show Key, with Copy API Key (shown or not),
//! Create New Key and Delete… (asked first).
//!
//! The key's value lives in this pane only while it is shown: it is read
//! when shown or copied, and dropped when hidden, when the window leaves the
//! front or the screen, on leaving the tab (the pane goes) or on another
//! account. A code typed under Manage lives in its field until it is sent,
//! Manage is closed, the pane goes or the account changes or signs out; it
//! stays while the window is in the background, as the user reads it from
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
//! until Sign In Again, Cancel, or the pane forgets.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::mono_font;
use conduit_components::views::kit::{Button, ClickHandler, setting_row};
use conduit_components::views::onboarding::link;
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{
    AccountChangeRef, AccountSecurityDto, AccountTwoStepCode, NoParams, NoticeLevel, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClickEvent, ClipboardItem, Context, Entity, Role, SharedString, Subscription,
    WeakEntity, Window, div, px, relative,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::views::forms;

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
    /// The API key's value, only while it is shown.
    pub key: Option<String>,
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
    /// A Generate the server made (or may have made) whose codes went to no
    /// sign-in, as another account or a newer sign-in took over meanwhile:
    /// the codes may have been replaced. Set only by this pane, when the
    /// answer lands while it still exists and belongs to that account again;
    /// a pane made afterwards (Settings reopened, say) starts without it.
    pub codes_lost: bool,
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
        let subscriptions = vec![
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
            // shows nothing (`NSWindow.occlusionState`): the key goes too.
            cx.observe_window_visibility(window, |this: &mut Self, visibility, _, cx| {
                if !visibility.is_visible() {
                    this.hide_key(cx);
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
            key_busy: false,
            key_change_out: false,
            unknown: false,
            two_step_busy: false,
            manage_open: false,
            code,
            recovery: false,
            regen_busy: false,
            sign_in_busy: false,
            regen_note: None,
            sign_in_first: false,
            codes_lost: false,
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
        self.codes_lost = false;
        cx.notify();
    }

    fn clear_code(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.code.update(cx, |i, cx| i.set_value("", window, cx));
    }

    // Two-step verification.

    /// Manage, or Cancel: closing it drops the code and what it was told.
    pub fn toggle_manage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.regen_busy {
            return;
        }
        self.manage_open = !self.manage_open;
        if !self.manage_open {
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
        if self.regen_busy || self.sign_in_busy {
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
                        match e.code.as_str() {
                            "auth.twoStepInvalidCode" => {
                                s.regen_note = Some(RegenNote::InvalidCode);
                            }
                            "auth.twoStepTooManyAttempts" => {
                                s.regen_note = Some(RegenNote::TooManyAttempts);
                            }
                            "auth.twoStepSignInFirst" => s.sign_in_first = true,
                            // Refused before anything was sent: the session
                            // ended, and the sign-in takes over.
                            "auth.sessionExpired" => {}
                            // The request may have reached the server (a
                            // timeout, a lost connection): it isn't known
                            // whether new codes were made. Said so, never
                            // "try again"; the row is read again, so it
                            // shows what the server has now.
                            // What the note says is shown once the read lands.
                            _ if Self::outcome_unknown(&e) => {
                                s.regen_busy = true;
                                s.read(Part::AfterGenerate, cx);
                            }
                            // An answer that proves nothing was made.
                            _ => {
                                log::warn!("profile.twoStep.regenerate: {}", e.code.as_str());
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
                        Ok(_) => s.sign_in_first = false,
                        Err(e) if e.code.as_str() == "auth.sessionExpired" => {}
                        Err(e) => {
                            log::warn!("profile.signInAgain: {}", e.code.as_str());
                            s.regen_note = Some(RegenNote::Failed);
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
                            s.read(Part::Key, cx);
                        }
                        Err(e) if Self::outcome_unknown(&e) => s.changed_unknown(cx),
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
                    s.key_change(call, false, cx);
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
            setting_row(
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
            setting_row(title, Some(detail.into()), control, cx)
        };
        // As the web, the line stays whether Manage is open or not
        // (`Mfa.svelte:122-125`).
        let sign_in_first = self.sign_in_first.then(|| {
            setting_row(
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
    /// Recovery Code, and Generate Recovery Codes. Replace Authenticator is
    /// not offered here yet.
    fn manage_panel(
        &self,
        l10n: &L10n,
        on: &dyn Fn(PaneAction) -> ClickHandler,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let label = if self.recovery {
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
            })
        });
        let typed = !forms::text(&self.code, cx).is_empty();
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
                        Button::new(
                            "account-two-step-regenerate",
                            l10n.desktop_two_step_regenerate(),
                        )
                        .disabled(self.regen_busy || self.sign_in_busy || !typed)
                        .on_click(on(|s, window, cx| s.regenerate(window, cx))),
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
mod tests {
    use gpui_kit::{Entity, TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn security(has_api_key: bool) -> AccountSecurityDto {
        with_two_step(has_api_key, serde_json::json!({}))
    }

    /// `two_step` merged into the answer: `twoStep`, `twoStepUnread`.
    fn with_two_step(has_api_key: bool, two_step: serde_json::Value) -> AccountSecurityDto {
        let mut answer = serde_json::json!({
            "apiKeyOffered": true, "hasApiKey": has_api_key
        });
        answer
            .as_object_mut()
            .unwrap()
            .extend(two_step.as_object().unwrap().clone());
        serde_json::from_value(answer).unwrap()
    }

    fn required(enabled: bool) -> serde_json::Value {
        serde_json::json!({"twoStep": {
            "enabled": enabled, "required": true, "recoveryCodesRemaining": 7
        }})
    }

    fn two_step_shown(vcx: &mut VisualTestContext) -> bool {
        vcx.debug_bounds("account-two-step").is_some()
    }

    /// As the web's Settings: the row while the server requires two-step
    /// verification, set up or not, or when its status could not be read;
    /// none when it is not required or the session cannot manage it.
    #[gpui_kit::test]
    fn two_step_shows_only_while_required_or_unread(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(security(true));
        let (_stores, view, vcx) = pane(&daemon, "two-step-shown", cx);
        for (answer, shown) in [
            (required(true), true),
            (required(false), true),
            (serde_json::json!({"twoStepUnread": true}), true),
            (
                serde_json::json!({"twoStep": {"enabled": true, "required": false}}),
                false,
            ),
            (serde_json::json!({}), false),
        ] {
            daemon.returns::<methods::ProfileSecurity>(with_two_step(true, answer.clone()));
            view.update(vcx, |v, cx| v.refresh(cx));
            vcx.run_until_parked();
            assert_eq!(two_step_shown(vcx), shown, "{answer}");
        }
    }

    /// A status that could not be read is told on its own row, with its own
    /// Try Again; the key section stays shown and usable meanwhile. Each
    /// section takes only its own reads: a key made while the row's Try
    /// Again is out stays made when that answer lands, a key's read-back
    /// keeps the row as last read, and a Try Again that fails as a whole
    /// hides nothing.
    #[gpui_kit::test]
    fn a_failed_two_step_read_retries_its_row_alone(cx: &mut TestAppContext) {
        let unread = || serde_json::json!({"twoStepUnread": true});
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, unread()));
        daemon.returns::<methods::ProfileApiKeyCreate>(conduit_protocol::OkResult { ok: true });
        let (_stores, view, vcx) = pane(&daemon, "two-step-unread", cx);
        let state = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
            view.read_with(vcx, |v, _| {
                let s = v.security.clone().expect("a state shown");
                assert!(!v.load_failed, "the key section was hidden");
                (
                    s.has_api_key,
                    s.two_step_unread,
                    s.two_step.is_some(),
                    v.key_busy,
                )
            })
        };
        assert!(two_step_shown(vcx));
        assert_eq!(state(&view, vcx), (false, true, false, false));

        // Try Again held, its answer read before the key is made.
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        let held = daemon.hold_one::<methods::ProfileSecurity>(0);
        view.update(vcx, |v, cx| v.retry_two_step(cx));
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.two_step_busy));
        assert!(
            !view.read_with(vcx, |v, _| v.key_busy),
            "the row's Try Again locked the key"
        );
        daemon.returns::<methods::ProfileSecurity>(with_two_step(true, unread()));
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert_eq!(state(&view, vcx), (true, true, false, false));
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            state(&view, vcx),
            (true, false, true, false),
            "the late Try Again undid the key, or its status was not shown"
        );
        assert!(!view.read_with(vcx, |v, _| v.two_step_busy));
        assert!(two_step_shown(vcx));

        // A key's read-back keeps the status the row just read.
        view.update(vcx, |v, cx| v.create_key(cx));
        vcx.run_until_parked();
        assert_eq!(
            state(&view, vcx),
            (true, false, true, false),
            "the read-back wiped the row"
        );

        // A Try Again that fails as a whole leaves both sections as they are.
        daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
            "transport.disconnected",
            "dropped",
        )));
        view.update(vcx, |v, cx| v.retry_two_step(cx));
        vcx.run_until_parked();
        assert_eq!(state(&view, vcx), (true, false, true, false));
        assert!(!view.read_with(vcx, |v, _| v.two_step_busy));

        // A key read for Show Key keeps its buttons off until it lands, even
        // when the row's Try Again lands first.
        vcx.update(|window, _| window.activate_window());
        daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
            key: "demo-key-avery".into(),
        });
        let retry = daemon.hold_one::<methods::ProfileSecurity>(0);
        let reading = daemon.hold::<methods::ProfileApiKeyGet>();
        view.update(vcx, |v, cx| {
            v.retry_two_step(cx);
            v.toggle_key(cx);
        });
        vcx.run_until_parked();
        retry.release();
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.key_busy),
            "the row freed a key read still out"
        );
        reading.release();
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| !v.key_busy && v.key.is_some()));

        // The pane's own read landing while the row's Try Again is out takes
        // what it read, but neither frees the row nor lets a second one go.
        daemon.returns::<methods::ProfileSecurity>(with_two_step(true, unread()));
        let retry = daemon.hold_one::<methods::ProfileSecurity>(0);
        view.update(vcx, |v, cx| v.retry_two_step(cx));
        vcx.run_until_parked();
        view.update(vcx, |v, cx| v.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(state(&view, vcx), (true, true, false, false));
        let asked = daemon.calls::<methods::ProfileSecurity>().len();
        view.update(vcx, |v, cx| v.retry_two_step(cx));
        vcx.run_until_parked();
        assert!(
            view.read_with(vcx, |v, _| v.two_step_busy),
            "the pane's read freed the row"
        );
        assert_eq!(
            daemon.calls::<methods::ProfileSecurity>().len(),
            asked,
            "a second Try Again went out"
        );
        retry.release();
        vcx.run_until_parked();
        assert!(!view.read_with(vcx, |v, _| v.two_step_busy));
    }

    fn type_code(view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext, code: &str) {
        view.update_in(vcx, |v, window, cx| {
            v.code.update(cx, |i, cx| i.set_value(code, window, cx));
        });
    }

    /// Generate Recovery Codes sends the code typed, once, for the account
    /// in charge, and drops it from the field; nothing is sent without one.
    /// Each refusal is told under the field; "sign in again first" stays
    /// through an edit, until Sign In Again ends the session.
    #[gpui_kit::test]
    fn generate_sends_its_code_for_its_account_and_tells_each_refusal(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
        let (_stores, view, vcx) = pane(&daemon, "two-step-generate", cx);
        view.update_in(vcx, |v, window, cx| {
            v.toggle_manage(window, cx);
            v.regenerate(window, cx);
        });
        vcx.run_until_parked();
        assert!(
            daemon
                .calls::<methods::ProfileTwoStepRegenerate>()
                .is_empty(),
            "sent blank"
        );

        let state = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
            view.read_with(vcx, |v, cx| {
                assert!(!v.regen_busy);
                assert!(forms::text(&v.code, cx).is_empty(), "the code stayed typed");
                (v.regen_note, v.sign_in_first)
            })
        };
        for (code, told) in [
            (
                "auth.twoStepInvalidCode",
                (Some(RegenNote::InvalidCode), false),
            ),
            (
                "auth.twoStepTooManyAttempts",
                (Some(RegenNote::TooManyAttempts), false),
            ),
            ("net.serverError", (Some(RegenNote::Failed), false)),
            ("rpc.timeout", (Some(RegenNote::NotKnown), false)),
            ("transport.disconnected", (Some(RegenNote::NotKnown), false)),
            ("auth.twoStepSignInFirst", (None, true)),
        ] {
            daemon.once::<methods::ProfileTwoStepRegenerate>(Err(conduit_daemon::protocol::error(
                code, "refused",
            )));
            type_code(&view, vcx, "424242");
            view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
            vcx.run_until_parked();
            assert_eq!(state(&view, vcx), told, "{code}");
        }
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepRegenerate>(),
            vec![serde_json::json!({"accountId": "a", "code": "424242", "recovery": false}); 6]
        );

        // Not known: nothing says what the server has until the row has been
        // read again; a read that fails leaves the row "not read".
        let timeout = || Err(conduit_daemon::protocol::error("rpc.timeout", "timed out"));
        daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
        let reading = daemon.hold_one::<methods::ProfileSecurity>(0);
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(
                v.regen_note, None,
                "told what the server has before reading it"
            );
            assert!(v.regen_busy, "Generate free while its outcome is read");
        });
        reading.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.regen_note, Some(RegenNote::NotKnown));
            assert!(!v.regen_busy);
        });
        // The read answers, but could not get the two-step status: that is
        // no read of it either, and the row says so where it can be seen.
        daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
        daemon.once::<methods::ProfileSecurity>(Ok(with_two_step(
            false,
            serde_json::json!({"twoStepUnread": true}),
        )));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(
                v.regen_note,
                Some(RegenNote::NotKnownUnread),
                "an unread status told as what the server has"
            );
            assert!(v.security.as_ref().is_some_and(|s| s.two_step_unread));
            assert!(!v.regen_busy);
        });
        daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
        daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
            "net.serverError",
            "down",
        )));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.regen_note, Some(RegenNote::NotKnownUnread));
            assert!(
                v.security.as_ref().is_some_and(|s| s.two_step_unread),
                "row not 'not read'"
            );
            assert!(!v.regen_busy);
        });
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepRegenerate>().len(),
            9,
            "resent"
        );

        view.update_in(vcx, |v, window, cx| v.toggle_recovery(window, cx));
        assert!(
            view.read_with(vcx, |v, _| v.sign_in_first),
            "an edit dropped Sign In Again"
        );
        view.update(vcx, |v, cx| v.sign_in_again(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileSignInAgain>(),
            vec![serde_json::json!({"accountId": "a"})]
        );
        assert!(!view.read_with(vcx, |v, _| v.sign_in_first));

        daemon
            .once::<methods::ProfileTwoStepRegenerate>(Ok(conduit_protocol::OkResult { ok: true }));
        type_code(&view, vcx, "demo-recovery-1");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepRegenerate>().last(),
            Some(&serde_json::json!({
                "accountId": "a", "code": "demo-recovery-1", "recovery": true
            }))
        );
    }

    /// Only Generate's own answer frees it: the pane's read landing meanwhile
    /// neither frees it nor lets a second one go, nor closes Manage. An answer
    /// that lands after another account took charge shows nothing.
    #[gpui_kit::test]
    fn generate_owns_its_busy_state_and_a_late_answer_shows_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(true, required(true)));
        let (stores, view, vcx) = pane(&daemon, "two-step-generate-busy", cx);
        daemon.once::<methods::ProfileTwoStepRegenerate>(Err(conduit_daemon::protocol::error(
            "auth.twoStepInvalidCode",
            "refused",
        )));
        let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
        view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        view.update(vcx, |v, cx| v.refresh(cx));
        vcx.run_until_parked();
        type_code(&view, vcx, "535353");
        view.update_in(vcx, |v, window, cx| {
            v.regenerate(window, cx);
            v.toggle_manage(window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.regen_busy, "the pane's read freed Generate");
            assert!(v.manage_open, "Manage closed while Generate was out");
        });
        assert_eq!(daemon.calls::<methods::ProfileTwoStepRegenerate>().len(), 1);

        blake_takes_charge(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.regen_note, None, "A's answer shown under B");
            assert!(!v.regen_busy && !v.manage_open);
            assert!(forms::text(&v.code, cx).is_empty(), "A's code kept under B");
        });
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

    /// Codes the server made (or may have made) that went to no sign-in, as
    /// the session was no longer the one Generate was asked from: told on
    /// that account's pane, whether it never left or came back to it, and
    /// never on another account's.
    #[gpui_kit::test]
    fn lost_codes_are_told_only_on_their_accounts_pane(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        let (stores, view, vcx) = pane(&daemon, "two-step-codes-lost", cx);
        let lost = || {
            let mut e = conduit_daemon::protocol::error("auth.sessionExpired", "taken over");
            e.args.insert("reason".into(), "codesNotShown".into());
            Err(e)
        };
        let generate = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
            view.update_in(vcx, |v, window, cx| {
                if !v.manage_open {
                    v.toggle_manage(window, cx);
                }
            });
            type_code(view, vcx, "424242");
            view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        };
        let told = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
            view.read_with(vcx, |v, _| v.codes_lost)
        };

        daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
        generate(&view, vcx);
        vcx.run_until_parked();
        assert!(told(&view, vcx), "not told on its own pane");

        // A → B: B's pane is told nothing.
        daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
        let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
        generate(&view, vcx);
        vcx.run_until_parked();
        blake_takes_charge(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert!(!told(&view, vcx), "A's codes told on B's pane");

        // B → A → B → A, with Generate asked on A and answered back on A.
        avery_takes_charge(&stores, vcx);
        daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
        let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
        generate(&view, vcx);
        vcx.run_until_parked();
        blake_takes_charge(&stores, vcx);
        avery_takes_charge(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert!(told(&view, vcx), "not told on A's pane after A came back");
    }

    fn avery_takes_charge(stores: &Stores, vcx: &mut VisualTestContext) {
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", true, false),
                    account("b", "Blake", false, false),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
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

    /// A failed read leaves the section out with Try Again, which reads it
    /// again; it never just vanishes.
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

    /// A key made whose answer was lost is read back, and never made again.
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

    fn signed_in(yes: bool) -> conduit_protocol::AuthSnapshot {
        serde_json::from_value(serde_json::json!({
            "phase": if yes { "authenticated" } else { "unauthenticated" },
            "isAuthenticated": yes, "hasToken": yes, "isLoading": false
        }))
        .unwrap()
    }

    /// Signing back in to the same account reads the key section again.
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

    /// Another account in charge: the last one's state is not shown, and no
    /// control acts, until this one's read lands.
    #[gpui_kit::test]
    fn another_account_shows_nothing_until_its_own_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(true, required(true)));
        let (stores, view, vcx) = pane(&daemon, "account-boundary", cx);
        assert!(view.read_with(vcx, |v, _| v.security.is_some()));
        assert!(two_step_shown(vcx));
        let held = daemon.hold::<methods::ProfileSecurity>();
        blake_takes_charge(&stores, vcx);
        view.read_with(vcx, |v, _| {
            assert!(v.security.is_none(), "A's state shown under B");
            assert!(v.key_busy, "controls acting before B's read");
        });
        assert!(!two_step_shown(vcx), "A's two-step status shown under B");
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

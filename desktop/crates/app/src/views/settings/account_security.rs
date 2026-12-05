//! Settings › Profile's two-step verification and API key, for an Open
//! WebUI account, as Open WebUI's Settings › Account offers them
//! (`profile.security`, `profile.apiKey.*`). Two-step verification is
//! shown, read-only, while the server requires it or when its status could
//! not be read (`Mfa.svelte`). Where the server lets this account make an
//! API key: Create API Key, or the key hidden until Show Key, with Copy API
//! Key (shown or not), Create New Key and Delete… (asked first).
//!
//! The key's value lives in this pane only while it is shown: it is read
//! when shown or copied, and dropped when hidden, when the window leaves the
//! front or the screen, on leaving the tab (the pane goes) or on another
//! account.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::mono_font;
use conduit_components::views::kit::{Button, ClickHandler, setting_row};
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{AccountChangeRef, AccountSecurityDto, NoParams, NoticeLevel, methods};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClickEvent, ClipboardItem, Context, Role, SharedString, Subscription,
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
    _subscriptions: Vec<Subscription>,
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
}

impl AccountSecurityPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let subscriptions = vec![
            // Another account, or this one signed out: what was shown for it
            // goes.
            cx.observe_in(
                &stores.accounts,
                window,
                |this: &mut Self, accounts, _, cx| {
                    let now = accounts.read(cx).scope_key();
                    if now.is_some() && now != this.account {
                        this.forget(cx);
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
                |this: &mut Self, session, _, cx| {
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
        cx.notify();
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
    fn two_step_section(&self, l10n: &L10n, cx: &mut Context<Self>) -> Option<AnyElement> {
        let security = self.security.as_ref()?;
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
            setting_row(title, Some(detail.into()), div().into_any_element(), cx)
        };
        Some(
            settings_section(
                l10n.desktop_two_step_title(),
                None,
                vec![row.into_any_element()],
                cx,
            )
            .debug_selector(|| "account-two-step".into())
            .into_any_element(),
        )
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
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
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
        let two_step = self.two_step_section(&l10n, cx);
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

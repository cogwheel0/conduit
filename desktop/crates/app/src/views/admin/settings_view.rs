//! Settings › Authentication in the Admin window: who may sign up, what a
//! new account gets, and what an account waiting for approval sees. The
//! rows draw [`SettingsState`]; Save sends the draft (asking first for the
//! changes [`SettingsState::asks`] names), Revert drops it.
//!
//! [`SettingsState`]: super::settings::SettingsState
//! [`SettingsState::asks`]: super::settings::SettingsState::asks

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{
    Button, Switch, bare_input, field_frame, grouped_section, setting_row_notes,
};
use conduit_protocol::{
    AdminReadFailure, AdminSettingValue, AdminSettings, AdminSettingsResult, methods,
};
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, Entity, Role, SharedString, Window, div, px};

use super::settings::{Ask, ReadSaid, SettingsNotice};
use super::{AdminWindow, Section, message_pane, session_ended};
use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::views::settings::controls::{Choice, popup};

pub(super) const SIGN_UPS: &str = "ENABLE_SIGNUP";
pub(super) const DEFAULT_ROLE: &str = "DEFAULT_USER_ROLE";
pub(super) const DEFAULT_GROUP: &str = "DEFAULT_GROUP_ID";
pub(super) const PENDING_TITLE: &str = "PENDING_USER_OVERLAY_TITLE";
pub(super) const PENDING_MESSAGE: &str = "PENDING_USER_OVERLAY_CONTENT";
pub(super) const SHOW_CONTACT: &str = "SHOW_ADMIN_DETAILS";
pub(super) const CONTACT_EMAIL: &str = "ADMIN_EMAIL";

const ROLE_MENU: &str = "admin-settings-role";
const GROUP_MENU: &str = "admin-settings-group";

/// A row's label, as the page draws it and a notice names it.
fn label(key: &str, l: &L10n) -> String {
    match key {
        SIGN_UPS => l.desktop_admin_allow_sign_ups(),
        DEFAULT_ROLE => l.desktop_admin_default_role(),
        DEFAULT_GROUP => l.desktop_admin_default_group(),
        PENDING_TITLE => l.desktop_admin_pending_title(),
        PENDING_MESSAGE => l.desktop_admin_pending_message(),
        SHOW_CONTACT => l.desktop_admin_show_contact(),
        CONTACT_EMAIL => l.desktop_admin_contact_email(),
        other => other.to_string(),
    }
}

fn labels(keys: &[String], l: &L10n) -> String {
    keys.iter()
        .map(|k| label(k, l))
        .collect::<Vec<_>>()
        .join(", ")
}

fn text(t: &str) -> AdminSettingValue {
    AdminSettingValue {
        flag: None,
        text: Some(t.to_string()),
    }
}

fn flag(on: bool) -> AdminSettingValue {
    AdminSettingValue {
        flag: Some(on),
        text: None,
    }
}

impl AdminWindow {
    /// Reads the settings (on first showing the page, after a change
    /// elsewhere, Try Again). An answer to an older read is dropped.
    pub(super) fn read_settings(&mut self, cx: &mut Context<Self>) {
        let generation = self.groups.next_read();
        let request = self.settings.request(generation);
        self.send_settings_read(request, cx);
    }

    /// Check Again after a save left settings not known: a read that keeps
    /// the draft and settles each of them.
    fn check_settings(&mut self, cx: &mut Context<Self>) {
        let Some(edit) = self.settings.check_again() else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminSettingsCheck>(&edit));
        self._settings = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(result) => {
                        this.settings.adopt_check(result);
                    }
                    Err(e) => {
                        log::warn!("admin.settings.check: {}", e.code.as_str());
                        this.settings.check_failed();
                    }
                }
                cx.notify();
            });
        }));
        cx.notify();
    }

    fn send_settings_read(
        &mut self,
        request: Option<(u64, conduit_protocol::AdminSettingsQuery)>,
        cx: &mut Context<Self>,
    ) {
        let Some((generation, query)) = request else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminSettingsGet>(&query));
        self._settings = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let reply = match result {
                    Ok(reply) => reply,
                    Err(e) => {
                        log::warn!("admin.settings.get: {}", e.code.as_str());
                        if session_ended(&e) {
                            this.settings.read_ended(generation);
                            return;
                        }
                        AdminSettings {
                            account_id: query.account_id.clone(),
                            settings: vec![],
                            groups: vec![],
                            groups_unread: false,
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.settings.adopt(generation, reply) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// A text field typed into: its setting in the draft.
    pub(super) fn settings_typed(
        &mut self,
        key: &'static str,
        typed: String,
        cx: &mut Context<Self>,
    ) {
        if self.settings.set(key, text(&typed)) {
            cx.notify();
        }
    }

    /// A pop-up's pick on the page; false when it isn't one of the page's.
    pub(super) fn choose_setting(
        &mut self,
        choice: &SettingsChoice,
        cx: &mut Context<Self>,
    ) -> bool {
        let key = match choice.menu.as_str() {
            ROLE_MENU => DEFAULT_ROLE,
            GROUP_MENU => DEFAULT_GROUP,
            _ => return false,
        };
        if self.settings.pick(key, text(&choice.value)) {
            cx.notify();
        }
        true
    }

    fn toggle_setting(&mut self, key: &str, cx: &mut Context<Self>) {
        let on = self
            .settings
            .value(key)
            .and_then(|v| v.flag)
            .unwrap_or(false);
        if self.settings.set(key, flag(!on)) {
            cx.notify();
        }
    }

    /// Save pressed (or Return in a field): sent at once, or asked first
    /// when the draft turns on what [`super::settings::SettingsState::asks`]
    /// names; the Yes is good only for the draft it asked about.
    pub(super) fn save_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.settings.save_offered() {
            return;
        }
        let Some(asked) = self.settings.ask() else {
            if let Some(edit) = self.settings.start_save(None) {
                self.finish_settings_save(edit, window, cx);
            }
            return;
        };
        let l = cx.l10n().clone();
        let server = self.server(cx);
        let title = match asked.asks[0] {
            Ask::SignUps => l.desktop_admin_settings_ask_sign_ups_title(&server),
            Ask::AdminRole => l.desktop_admin_settings_ask_admin_title(),
            Ask::Contact => l.desktop_admin_settings_ask_contact_title(),
        };
        let message = asked
            .asks
            .iter()
            .map(|a| match a {
                Ask::SignUps => l.desktop_admin_settings_ask_sign_ups(&server),
                Ask::AdminRole => l.desktop_admin_settings_ask_admin(),
                Ask::Contact => l.desktop_admin_settings_ask_contact(),
            })
            .collect::<Vec<_>>()
            .join("\n\n");
        let spec = SheetSpec::new(title, message, l.save(), l.cancel()).cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if let Some(edit) = this.settings.start_save(Some(&asked)) {
                    this.finish_settings_save(edit, window, cx);
                }
            });
        })
        .detach();
    }

    /// The save's one completion path: its answer or its error ends the
    /// hold. Never retried.
    fn finish_settings_save(
        &mut self,
        edit: conduit_protocol::AdminSettingsEdit,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminSettingsSave>(&edit));
        // One change at a time in the window, from this moment.
        self.users.busy_elsewhere = true;
        self.groups.busy_elsewhere = true;
        self._change = Some(cx.spawn_in(window, async move |this, cx| {
            let result: Result<AdminSettingsResult, conduit_daemon::RpcError> = call.await;
            let _ = this.update_in(cx, |this, _, cx| {
                if this.ended_in(Section::Authentication) {
                    let shown = this.section;
                    this.refresh_section(shown, cx);
                }
                match result {
                    Ok(result) => {
                        this.settings.adopt_save(result);
                    }
                    Err(e) => {
                        log::warn!("admin.settings.save: {}", e.code.as_str());
                        this.settings.save_failed();
                    }
                }
                cx.notify();
            });
        }));
        cx.notify();
    }

    /// The page's text fields show the draft: after a read, a save, Revert
    /// or Discard. Typing reaches the draft as typed, so a field being
    /// typed into already matches and is left alone.
    fn sync_settings_fields(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        for (input, key) in [
            (self.pending_title.clone(), PENDING_TITLE),
            (self.pending_message.clone(), PENDING_MESSAGE),
            (self.contact_email.clone(), CONTACT_EMAIL),
        ] {
            let want = self
                .settings
                .value(key)
                .and_then(|v| v.text)
                .unwrap_or_default();
            if input.read(cx).value() != want.as_str() {
                input.update(cx, |s, cx| s.set_value(want, window, cx));
            }
        }
    }

    pub(super) fn settings_pane(
        &mut self,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let view = cx.entity().downgrade();
        if self.settings.read.is_none() {
            return match self.settings.said {
                Some(_) => {
                    let again = view.clone();
                    message_pane(
                        l.desktop_admin_unreachable(server),
                        Some((
                            l.desktop_try_again(),
                            Rc::new(move |_, _, cx| {
                                let _ = again.update(cx, |v, cx| v.read_settings(cx));
                            }),
                        )),
                        &t,
                    )
                    .into_any_element()
                }
                None => div().flex_1().into_any_element(),
            };
        }
        self.sync_settings_fields(window, cx);
        let s = &self.settings;
        let locked = !s.editable();
        let value = |key: &str| s.value(key).unwrap_or_default();
        let on = |key: &str| value(key).flag.unwrap_or(false);
        let shown_text = |key: &str| value(key).text.unwrap_or_default();
        // A row's help, then the server's value when it is shown under the
        // change (it changed elsewhere, or the save read it back otherwise).
        let notes = |_key: &str, help: Option<String>| -> Vec<SharedString> {
            help.into_iter().map(SharedString::from).collect()
        };
        // The server's value under a change (it changed elsewhere, or a save
        // read it back otherwise): its own status node, so VoiceOver reads it
        // before an informed Save.
        let server_line = |key: &'static str, row: gpui_kit::Div| -> AnyElement {
            let Some(now) = s.on_server(key) else {
                return row.into_any_element();
            };
            let line = l.desktop_admin_settings_now_on_server(&server_value(key, &now, s, &l));
            div()
                .flex()
                .flex_col()
                .child(row)
                .child(
                    div()
                        .id(SharedString::from(format!(
                            "admin-settings-on-server-{key}"
                        )))
                        .role(Role::Status)
                        .aria_label(SharedString::from(line.clone()))
                        .px(px(12.))
                        .pb(px(8.))
                        .text_size(px(t.metrics.small))
                        .text_color(t.roles.text_subtle)
                        .child(line),
                )
                .into_any_element()
        };

        // Sign-Ups.
        let mut sign_ups = vec![];
        if s.shows(SIGN_UPS) {
            let toggle = view.clone();
            sign_ups.push(server_line(
                SIGN_UPS,
                setting_row_notes(
                    l.desktop_admin_allow_sign_ups(),
                    notes(SIGN_UPS, None),
                    Switch::new(
                        "admin-settings-sign-ups",
                        l.desktop_admin_allow_sign_ups(),
                        on(SIGN_UPS),
                    )
                    .disabled(locked)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = toggle.update(cx, |v, cx| v.toggle_setting(SIGN_UPS, cx));
                    })),
                    cx,
                ),
            ));
        }
        if s.shows(DEFAULT_ROLE) {
            let role = shown_text(DEFAULT_ROLE);
            let choices = vec![
                Choice::new("pending", l.desktop_admin_role_pending()),
                Choice::new("user", l.desktop_admin_role_user()),
                Choice::new("admin", l.desktop_admin_role_admin()),
            ];
            sign_ups.push(server_line(
                DEFAULT_ROLE,
                setting_row_notes(
                    l.desktop_admin_default_role(),
                    notes(DEFAULT_ROLE, Some(l.desktop_admin_default_role_help())),
                    popup(
                        ROLE_MENU,
                        &l.desktop_admin_default_role(),
                        choices,
                        &role,
                        !s.menu_enabled(DEFAULT_ROLE),
                        window,
                        cx,
                    ),
                    cx,
                ),
            ));
        }
        if s.shows(DEFAULT_GROUP) {
            let group = shown_text(DEFAULT_GROUP);
            let groups = s.group_names().to_vec();
            let mut choices = vec![Choice::new("", l.desktop_admin_default_group_none())];
            // A stored group not among the names: with the groups read now,
            // one the server no longer has (it stays as stored until another
            // is picked); with them unread, shown by its id, and not picked.
            if !group.is_empty() && !groups.iter().any(|g| g.id == group) {
                let shown = if s.groups_current() {
                    l.desktop_admin_group_unknown()
                } else {
                    group.clone()
                };
                choices.push(Choice::new(group.clone(), shown));
            }
            for (i, g) in groups.iter().enumerate() {
                let choice = Choice::new(g.id.clone(), g.name.clone());
                choices.push(if i == 0 { choice.separated() } else { choice });
            }
            sign_ups.push(server_line(
                DEFAULT_GROUP,
                setting_row_notes(
                    l.desktop_admin_default_group(),
                    notes(DEFAULT_GROUP, Some(l.desktop_admin_default_group_help())),
                    popup(
                        GROUP_MENU,
                        &l.desktop_admin_default_group(),
                        choices,
                        &group,
                        !s.menu_enabled(DEFAULT_GROUP),
                        window,
                        cx,
                    ),
                    cx,
                ),
            ));
        }

        // Waiting for Approval.
        let mut waiting = vec![];
        for (key, input) in [
            (PENDING_TITLE, &self.pending_title),
            (PENDING_MESSAGE, &self.pending_message),
        ] {
            if s.shows(key) {
                waiting.push(server_line(
                    key,
                    setting_row_notes(
                        label(key, &l),
                        notes(key, None),
                        text_field(input, &label(key, &l), locked, window, cx),
                        cx,
                    ),
                ));
            }
        }
        if s.shows(SHOW_CONTACT) {
            let toggle = view.clone();
            waiting.push(server_line(
                SHOW_CONTACT,
                setting_row_notes(
                    l.desktop_admin_show_contact(),
                    notes(SHOW_CONTACT, None),
                    Switch::new(
                        "admin-settings-show-contact",
                        l.desktop_admin_show_contact(),
                        on(SHOW_CONTACT),
                    )
                    .disabled(locked)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = toggle.update(cx, |v, cx| v.toggle_setting(SHOW_CONTACT, cx));
                    })),
                    cx,
                ),
            ));
        }
        if s.shows(CONTACT_EMAIL) {
            waiting.push(server_line(
                CONTACT_EMAIL,
                setting_row_notes(
                    l.desktop_admin_contact_email(),
                    notes(CONTACT_EMAIL, None),
                    text_field(
                        &self.contact_email,
                        &l.desktop_admin_contact_email(),
                        locked,
                        window,
                        cx,
                    ),
                    cx,
                ),
            ));
        }

        // What the page says about its latest read, with Try Again.
        let said = match s.said {
            Some(ReadSaid::Failed(_)) => Some(l.desktop_admin_settings_read_again_failed()),
            Some(ReadSaid::GroupsUnread) => Some(l.desktop_admin_settings_groups_unread()),
            None => None,
        };
        let again = view.clone();
        let saving = s.saving;
        let said = said.map(|said| {
            div()
                .flex()
                .items_center()
                .gap(px(10.))
                .child(
                    div()
                        .id("admin-settings-said")
                        .role(Role::Status)
                        .aria_label(SharedString::from(said.clone()))
                        .flex_1()
                        .min_w_0()
                        .text_size(px(t.metrics.small))
                        .text_color(t.roles.text_subtle)
                        .child(said),
                )
                .child(
                    Button::new("admin-settings-try-again", l.desktop_try_again())
                        .disabled(saving)
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = again.update(cx, |v, cx| v.read_settings(cx));
                        })),
                )
        });
        let notice = s.notice.as_ref().map(|n| match n {
            SettingsNotice::Saved => l.desktop_saved(),
            SettingsNotice::ChangedElsewhere(keys) => {
                l.desktop_admin_settings_changed_elsewhere(&labels(keys, &l))
            }
            SettingsNotice::ChangedElsewhereUnread(keys) => {
                l.desktop_admin_settings_changed_elsewhere_unread(&labels(keys, &l))
            }
            SettingsNotice::NotSent => l.desktop_admin_settings_not_sent(),
            SettingsNotice::Refused => l.desktop_admin_change_refused(),
            SettingsNotice::InvalidEmail => l.desktop_admin_invalid_email(),
            SettingsNotice::NotStored(keys) => {
                l.desktop_admin_settings_not_stored(&labels(keys, &l))
            }
            SettingsNotice::NotKnown(keys) => l.desktop_admin_settings_not_known(&labels(keys, &l)),
        });
        let check = view.clone();
        let check_offered = s.check_offered();
        let (revert, save) = (view.clone(), view);
        let buttons = div()
            .flex()
            .justify_end()
            .gap(px(8.))
            .child(
                Button::new("admin-settings-revert", l.desktop_workspace_revert())
                    .disabled(!s.revert_offered())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = revert.update(cx, |v, cx| {
                            if v.settings.revert() {
                                v.sync_settings_fields(window, cx);
                                cx.notify();
                            }
                        });
                    })),
            )
            .child(
                Button::new("admin-settings-save", l.save())
                    .primary()
                    .disabled(!s.save_offered())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = save.update(cx, |v, cx| v.save_settings(window, cx));
                    })),
            );
        div()
            .id("admin-settings")
            .flex_1()
            .min_w_0()
            .min_h_0()
            .overflow_y_scroll()
            .track_scroll(&self.settings_scroll)
            .p(px(20.))
            .flex()
            .flex_col()
            .gap(px(20.))
            .when_some(said, |d, said| d.child(said))
            .when(!sign_ups.is_empty(), |d| {
                d.child(grouped_section(
                    Some(l.desktop_admin_sign_ups().into()),
                    sign_ups,
                    None,
                    cx,
                ))
            })
            .when(!waiting.is_empty(), |d| {
                d.child(grouped_section(
                    Some(l.desktop_admin_waiting_for_approval().into()),
                    waiting,
                    Some(l.desktop_admin_waiting_help().into()),
                    cx,
                ))
            })
            .when_some(notice, |d, notice| {
                d.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(10.))
                        .child(
                            div()
                                .id("admin-settings-notice")
                                .role(Role::Status)
                                .aria_label(SharedString::from(notice.clone()))
                                .flex_1()
                                .min_w_0()
                                .text_size(px(t.metrics.small))
                                .text_color(t.roles.text_subtle)
                                .child(notice),
                        )
                        .when(check_offered, |d| {
                            d.child(
                                Button::new(
                                    "admin-settings-check-again",
                                    l.desktop_apple_check_again(),
                                )
                                .on_click(Rc::new(
                                    move |_, _, cx| {
                                        let _ = check.update(cx, |v, cx| v.check_settings(cx));
                                    },
                                )),
                            )
                        }),
                )
            })
            .child(buttons)
            .into_any_element()
    }
}

/// A text field in a row's trailing place: its label read by VoiceOver.
fn text_field(
    state: &Entity<InputState>,
    label: &str,
    locked: bool,
    window: &Window,
    cx: &gpui_kit::App,
) -> impl IntoElement {
    let t = cx.conduit();
    let focused = gpui_kit::Focusable::focus_handle(state.read(cx), cx).is_focused(window);
    div().w(px(260.)).child(
        field_frame(focused, t.metrics.control_height, cx)
            .child(bare_input(state, label.to_string(), t.metrics.control).disabled(locked)),
    )
}

/// A setting's value as its row draws it, for the line that shows the
/// server's value under a change.
fn server_value(
    key: &str,
    v: &AdminSettingValue,
    s: &super::settings::SettingsState,
    l: &L10n,
) -> String {
    if let Some(on) = v.flag {
        return if on {
            l.switch_on_label()
        } else {
            l.switch_off_label()
        };
    }
    let text = v.text.clone().unwrap_or_default();
    match key {
        DEFAULT_ROLE => super::role_label(&text, l),
        _ if text.is_empty() => l.desktop_admin_default_group_none(),
        DEFAULT_GROUP => s
            .group_name(&text)
            .unwrap_or_else(|| l.desktop_admin_group_unknown()),
        _ => text,
    }
}

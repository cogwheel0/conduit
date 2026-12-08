//! The settings pages in the Admin window. General: the server's feature
//! switches (a switch under another shown while that one is on, as on the
//! web), its character limits and its address. Authentication: who may
//! sign up, what a new account gets, and what an account waiting for
//! approval sees. The rows draw [`SettingsState`]; a page's Save sends its
//! changes (asking first for the ones [`SettingsState::asks`] names), its
//! Revert drops them.
//!
//! [`SettingsState`]: super::settings::SettingsState
//! [`SettingsState::asks`]: super::settings::SettingsState::asks

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{
    Button, Switch, bare_input, field_frame, grouped_section, setting_row_notes,
};
use conduit_protocol::{
    AdminReadFailure, AdminSettingValue, AdminSettings, AdminSettingsObject, AdminSettingsResult,
    methods,
};
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Entity, Role, SharedString, Task, Window, div, px};

use super::model_list_view;
use super::settings::{Ask, Page, ReadSaid, SettingsNotice, page_of};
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

const FOLDERS: &str = "ENABLE_FOLDERS";
const FOLDER_FILES: &str = "FOLDER_MAX_FILE_COUNT";
const MEMORIES: &str = "ENABLE_MEMORIES";
const CHANNELS: &str = "ENABLE_CHANNELS";
const RESPONSE_MODE: &str = "CHANNEL_MODEL_RESPONSE_MODE";
const AUTOMATIONS: &str = "ENABLE_AUTOMATIONS";
const SKILL_READ: &str = "SKILL_CONTENT_MAX_CHARS";
const SKILL_PREVIEW: &str = "SKILL_PREVIEW_MAX_CHARS";
const CHAT_READ: &str = "VIEW_CHAT_MAX_CHARS";
const TOOL_OUTPUT: &str = "TOOL_OUTPUT_MAX_CHARS";
const WATERMARK: &str = "RESPONSE_WATERMARK";
const WEBUI_URL: &str = "WEBUI_URL";

const ROLE_MENU: &str = "admin-settings-role";
const GROUP_MENU: &str = "admin-settings-group";
const MODE_MENU: &str = "admin-settings-response-mode";
/// The Add Model… menus' prefix; the setting's key follows.
const ADD_MODEL_MENU: &str = "admin-settings-add-model-";
const DEFAULT_MODELS: &str = "DEFAULT_MODELS";
const PINNED_MODELS: &str = "DEFAULT_PINNED_MODELS";

/// The settings typed into, each with a field of its own.
pub(super) const TEXT_FIELDS: [&str; 10] = [
    PENDING_TITLE,
    PENDING_MESSAGE,
    CONTACT_EMAIL,
    FOLDER_FILES,
    SKILL_READ,
    SKILL_PREVIEW,
    CHAT_READ,
    TOOL_OUTPUT,
    WATERMARK,
    WEBUI_URL,
];

/// How a General row is edited.
#[derive(Clone, Copy)]
enum Control {
    Switch,
    /// A whole number above 0, or empty for none.
    Limit,
    /// Thread or Channel.
    Mode,
}

/// General's Features rows in the web's order: each with the switch it
/// sits under, drawn while that one is on (or while the row holds a change
/// not saved, so nothing hidden is saved unseen).
const FEATURES: [(&str, Control, Option<&str>); 19] = [
    ("ENABLE_COMMUNITY_SHARING", Control::Switch, None),
    ("ENABLE_MESSAGE_RATING", Control::Switch, None),
    (FOLDERS, Control::Switch, None),
    (FOLDER_FILES, Control::Limit, Some(FOLDERS)),
    (MEMORIES, Control::Switch, None),
    (
        "ENABLE_MEMORY_SYSTEM_CONTEXT",
        Control::Switch,
        Some(MEMORIES),
    ),
    ("ENABLE_SKILL_LAZY_LOADING", Control::Switch, None),
    ("ENABLE_NOTES", Control::Switch, None),
    ("ENABLE_COMMENTS", Control::Switch, None),
    ("ENABLE_NOTIFICATIONS", Control::Switch, None),
    (CHANNELS, Control::Switch, None),
    ("ENABLE_ENCRYPTED_CHANNELS", Control::Switch, Some(CHANNELS)),
    (RESPONSE_MODE, Control::Mode, Some(CHANNELS)),
    ("ENABLE_APPS", Control::Switch, None),
    ("ENABLE_CALENDAR", Control::Switch, None),
    (AUTOMATIONS, Control::Switch, None),
    (
        "ENABLE_AUTOMATION_WEBHOOKS",
        Control::Switch,
        Some(AUTOMATIONS),
    ),
    ("ENABLE_USER_WEBHOOKS", Control::Switch, None),
    ("ENABLE_USER_STATUS", Control::Switch, None),
];
const LIMITS: [&str; 4] = [SKILL_READ, SKILL_PREVIEW, CHAT_READ, TOOL_OUTPUT];

/// A row's label, as the page draws it and a notice names it.
fn label(key: &str, l: &L10n) -> String {
    match key {
        DEFAULT_MODELS => l.server_default_models_label(),
        PINNED_MODELS => l.desktop_pinned_models(),
        SIGN_UPS => l.desktop_admin_allow_sign_ups(),
        DEFAULT_ROLE => l.desktop_admin_default_role(),
        DEFAULT_GROUP => l.desktop_admin_default_group(),
        PENDING_TITLE => l.desktop_admin_pending_title(),
        PENDING_MESSAGE => l.desktop_admin_pending_message(),
        SHOW_CONTACT => l.desktop_admin_show_contact(),
        CONTACT_EMAIL => l.desktop_admin_contact_email(),
        "ENABLE_COMMUNITY_SHARING" => l.desktop_admin_community_sharing(),
        "ENABLE_MESSAGE_RATING" => l.desktop_admin_message_rating(),
        FOLDERS => l.desktop_admin_folders(),
        FOLDER_FILES => l.desktop_admin_folder_file_limit(),
        MEMORIES => l.desktop_admin_memories(),
        "ENABLE_MEMORY_SYSTEM_CONTEXT" => l.desktop_admin_memory_context(),
        "ENABLE_SKILL_LAZY_LOADING" => l.desktop_admin_skills_on_demand(),
        SKILL_READ => l.desktop_admin_skill_read_limit(),
        SKILL_PREVIEW => l.desktop_admin_skill_preview_length(),
        CHAT_READ => l.desktop_admin_chat_read_limit(),
        TOOL_OUTPUT => l.desktop_admin_tool_output_limit(),
        "ENABLE_NOTES" => l.desktop_admin_notes(),
        "ENABLE_COMMENTS" => l.desktop_admin_comments(),
        "ENABLE_NOTIFICATIONS" => l.desktop_admin_notifications(),
        CHANNELS => l.desktop_admin_channels(),
        "ENABLE_ENCRYPTED_CHANNELS" => l.desktop_admin_encrypted_channels(),
        RESPONSE_MODE => l.desktop_admin_response_mode(),
        "ENABLE_APPS" => l.desktop_admin_apps(),
        "ENABLE_CALENDAR" => l.desktop_admin_calendar(),
        AUTOMATIONS => l.desktop_admin_automations(),
        "ENABLE_AUTOMATION_WEBHOOKS" => l.desktop_admin_automation_webhooks(),
        "ENABLE_USER_WEBHOOKS" => l.desktop_admin_user_webhooks(),
        "ENABLE_USER_STATUS" => l.desktop_admin_user_status(),
        WATERMARK => l.desktop_admin_response_watermark(),
        WEBUI_URL => l.desktop_admin_web_ui_url(),
        other => other.to_string(),
    }
}

/// A General row's help: what the setting does, then, for a switch whose
/// being off stops more than the feature, what stops or is lost meanwhile.
fn help(key: &str, l: &L10n) -> Vec<String> {
    let does = match key {
        "ENABLE_COMMUNITY_SHARING" => l.desktop_admin_community_sharing_help(),
        "ENABLE_MESSAGE_RATING" => l.desktop_admin_message_rating_help(),
        FOLDERS => l.desktop_admin_folders_help(),
        FOLDER_FILES => l.desktop_admin_folder_file_limit_help(),
        MEMORIES => l.desktop_admin_memories_help(),
        "ENABLE_MEMORY_SYSTEM_CONTEXT" => l.desktop_admin_memory_context_help(),
        "ENABLE_SKILL_LAZY_LOADING" => l.desktop_admin_skills_on_demand_help(),
        SKILL_READ => l.desktop_admin_skill_read_limit_help(),
        SKILL_PREVIEW => l.desktop_admin_skill_preview_length_help(),
        CHAT_READ => l.desktop_admin_chat_read_limit_help(),
        TOOL_OUTPUT => l.desktop_admin_tool_output_limit_help(),
        "ENABLE_NOTES" => l.desktop_admin_notes_help(),
        "ENABLE_COMMENTS" => l.desktop_admin_comments_help(),
        "ENABLE_NOTIFICATIONS" => l.desktop_admin_notifications_help(),
        CHANNELS => l.desktop_admin_channels_help(),
        "ENABLE_ENCRYPTED_CHANNELS" => l.desktop_admin_encrypted_channels_help(),
        RESPONSE_MODE => l.desktop_admin_response_mode_help(),
        "ENABLE_APPS" => l.desktop_admin_apps_help(),
        "ENABLE_CALENDAR" => l.desktop_admin_calendar_help(),
        AUTOMATIONS => l.desktop_admin_automations_help(),
        "ENABLE_AUTOMATION_WEBHOOKS" => l.desktop_admin_automation_webhooks_help(),
        "ENABLE_USER_WEBHOOKS" => l.desktop_admin_user_webhooks_help(),
        "ENABLE_USER_STATUS" => l.desktop_admin_user_status_help(),
        WATERMARK => l.desktop_admin_response_watermark_help(),
        WEBUI_URL => l.desktop_admin_web_ui_url_help(),
        _ => return vec![],
    };
    // What the server stops while these are off (Open WebUI 0.13.5).
    let off = match key {
        CHANNELS => Some(l.desktop_admin_channels_off()),
        "ENABLE_ENCRYPTED_CHANNELS" => Some(l.desktop_admin_encrypted_channels_off()),
        "ENABLE_CALENDAR" => Some(l.desktop_admin_calendar_off()),
        AUTOMATIONS => Some(l.desktop_admin_automations_off()),
        "ENABLE_AUTOMATION_WEBHOOKS" => Some(l.desktop_admin_automation_webhooks_off()),
        "ENABLE_USER_WEBHOOKS" => Some(l.desktop_admin_user_webhooks_off()),
        _ => None,
    };
    std::iter::once(does).chain(off).collect()
}

/// What an empty field shows.
pub(super) fn placeholder(key: &str, l: &L10n) -> String {
    match key {
        SKILL_READ | SKILL_PREVIEW => l.desktop_admin_server_default(),
        FOLDER_FILES | CHAT_READ | TOOL_OUTPUT => l.desktop_admin_no_limit(),
        _ => String::new(),
    }
}

fn mode_label(mode: &str, l: &L10n) -> String {
    match mode {
        "thread" => l.desktop_admin_response_thread(),
        "channel" => l.desktop_admin_response_channel(),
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
        ids: None,
    }
}

fn flag(on: bool) -> AdminSettingValue {
    AdminSettingValue {
        flag: Some(on),
        text: None,
        ids: None,
    }
}

/// The Add Model… menu of a model list setting, by the setting.
fn add_menu(key: &str) -> String {
    format!("{ADD_MODEL_MENU}{key}")
}

impl AdminWindow {
    /// Reads `object`'s settings (on first showing its page, after a change
    /// elsewhere, Try Again). An answer to an older read is dropped.
    pub(super) fn read_settings(&mut self, object: AdminSettingsObject, cx: &mut Context<Self>) {
        let generation = self.groups.next_read();
        let request = self.settings.request(object, generation);
        self.send_settings_read(request, cx);
    }

    /// A settings call's task slot: one per object, so a read of one never
    /// ends the other's.
    fn settings_task(&mut self, object: AdminSettingsObject) -> &mut Option<Task<()>> {
        match object {
            AdminSettingsObject::Models => &mut self._models_settings,
            _ => &mut self._settings,
        }
    }

    /// Check Again after a save left settings not known: a read that keeps
    /// the draft and settles each of them.
    fn check_settings(&mut self, page: Page, cx: &mut Context<Self>) {
        let Some(edit) = self.settings.check_again(page) else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminSettingsCheck>(&edit));
        *self.settings_task(page.object()) = Some(cx.spawn(async move |this, cx| {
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
        *self.settings_task(query.object) = Some(cx.spawn(async move |this, cx| {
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
                            object: query.object,
                            settings: vec![],
                            groups: vec![],
                            groups_unread: false,
                            server_models: vec![],
                            server_models_unread: false,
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
        if let Some(key) = choice.menu.strip_prefix(ADD_MODEL_MENU) {
            if self.settings.add_id(key, &choice.value) {
                cx.notify();
            }
            return true;
        }
        let key = match choice.menu.as_str() {
            ROLE_MENU => DEFAULT_ROLE,
            GROUP_MENU => DEFAULT_GROUP,
            MODE_MENU => RESPONSE_MODE,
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
    pub(super) fn save_settings(
        &mut self,
        page: Page,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.settings.save_offered(page) {
            return;
        }
        let Some(asked) = self.settings.ask(page) else {
            if let Some(edit) = self.settings.start_save(page, None) {
                self.finish_settings_save(page, edit, window, cx);
            }
            return;
        };
        let l = cx.l10n().clone();
        let server = self.server(cx);
        let title = match asked.asks[0] {
            Ask::SignUps => l.desktop_admin_settings_ask_sign_ups_title(&server),
            Ask::AdminRole => l.desktop_admin_settings_ask_admin_title(),
            Ask::Contact => l.desktop_admin_settings_ask_contact_title(),
            Ask::EncryptedChats => l.desktop_admin_settings_ask_encrypted_title(),
        };
        let message = asked
            .asks
            .iter()
            .map(|a| match a {
                Ask::SignUps => l.desktop_admin_settings_ask_sign_ups(&server),
                Ask::AdminRole => l.desktop_admin_settings_ask_admin(),
                Ask::Contact => l.desktop_admin_settings_ask_contact(),
                Ask::EncryptedChats => l.desktop_admin_settings_ask_encrypted(),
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
                if let Some(edit) = this.settings.start_save(page, Some(&asked)) {
                    this.finish_settings_save(page, edit, window, cx);
                }
            });
        })
        .detach();
    }

    /// The save's one completion path: its answer or its error ends the
    /// hold. Never retried.
    fn finish_settings_save(
        &mut self,
        page: Page,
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
                let made_in = match page {
                    Page::General => Section::General,
                    Page::Authentication => Section::Authentication,
                    Page::Models => Section::Models,
                };
                let refresh = this.ended_in(made_in);
                match result {
                    Ok(result) => {
                        this.settings.adopt_save(result);
                    }
                    Err(e) => {
                        log::warn!("admin.settings.save: {}", e.code.as_str());
                        this.settings.save_failed();
                    }
                }
                // Only now, the save settled: no settings read starts while
                // one is out, and a page of the other object entered
                // meanwhile has nothing else to read it (the save's answer
                // brings only its own object).
                if refresh {
                    let shown = this.section;
                    this.refresh_section(shown, cx);
                }
                // The server's models, held back while the save was out,
                // for a model list on screen.
                if this.model_list_shown() {
                    this.ask_catalog(cx);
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
        for (key, input) in self.settings_fields.clone() {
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
        page: Page,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let view = cx.entity().downgrade();
        let object = page.object();
        if self.settings.read_of(object).is_none() {
            return match self.settings.said_of(object) {
                Some(_) => {
                    let again = view.clone();
                    message_pane(
                        l.desktop_admin_unreachable(server),
                        Some((
                            l.desktop_try_again(),
                            Rc::new(move |_, _, cx| {
                                let _ = again.update(cx, |v, cx| v.read_settings(object, cx));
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
        let sections = match page {
            Page::General => self.general_sections(window, cx),
            Page::Authentication => self.authentication_sections(window, cx),
            Page::Models => self.models_sections(cx),
        };
        let s = &self.settings;

        // What the page says about its latest read, with Try Again.
        let said = match s.said_of(object) {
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
                            let _ = again.update(cx, |v, cx| v.read_settings(object, cx));
                        })),
                )
        });
        let notice = s.notice_on(page).map(|n| match n {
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
        let check_offered = s.check_offered(page);
        let (revert, save) = (view.clone(), view);
        let buttons = div()
            .flex()
            .justify_end()
            .gap(px(8.))
            .child(
                Button::new("admin-settings-revert", l.desktop_workspace_revert())
                    .disabled(!s.revert_offered(page))
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = revert.update(cx, |v, cx| {
                            if v.settings.revert(page) {
                                v.sync_settings_fields(window, cx);
                                cx.notify();
                            }
                        });
                    })),
            )
            .child(
                Button::new("admin-settings-save", l.save())
                    .primary()
                    .disabled(!s.save_offered(page))
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = save.update(cx, |v, cx| v.save_settings(page, window, cx));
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
            .children(sections)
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
                                        let _ =
                                            check.update(cx, |v, cx| v.check_settings(page, cx));
                                    },
                                )),
                            )
                        }),
                )
            })
            .child(buttons)
            .into_any_element()
    }

    /// The field typed into for `key`.
    fn settings_field(&self, key: &str) -> &Entity<InputState> {
        &self
            .settings_fields
            .iter()
            .find(|(k, _)| *k == key)
            .expect("every text setting has a field")
            .1
    }

    /// A switch row for `key`.
    fn setting_switch(
        &self,
        key: &'static str,
        notes: Vec<SharedString>,
        cx: &mut Context<Self>,
    ) -> gpui_kit::Div {
        let l = cx.l10n().clone();
        let s = &self.settings;
        let toggle = cx.entity().downgrade();
        let on = s.value(key).and_then(|v| v.flag).unwrap_or(false);
        setting_row_notes(
            label(key, &l),
            notes,
            Switch::new(
                SharedString::from(format!("admin-settings-{key}")),
                label(key, &l),
                on,
            )
            .disabled(!s.editable(page_of(key)))
            .on_click(Rc::new(move |_, _, cx| {
                let _ = toggle.update(cx, |v, cx| v.toggle_setting(key, cx));
            })),
            cx,
        )
    }

    /// A text row for `key`, `width` wide.
    fn setting_text(
        &self,
        key: &'static str,
        notes: Vec<SharedString>,
        width: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui_kit::Div {
        let name = label(key, cx.l10n());
        let field = text_field(
            self.settings_field(key),
            &name,
            !self.settings.editable(page_of(key)),
            width,
            window,
            cx,
        );
        setting_row_notes(name.clone(), notes, field, cx)
    }

    /// Settings › Models: the default models and the pinned models, each an
    /// ordered list edited in place.
    fn models_sections(&mut self, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l = cx.l10n().clone();
        let locked = !self.settings.editable(Page::Models);
        let models = self.settings.catalog();
        let mut sections = vec![];
        // Under a read of the page that failed, the page's own Try Again.
        if self.settings.said_of(AdminSettingsObject::Models).is_none() {
            let again = cx.entity().downgrade();
            sections.extend(model_list_view::unread_line(
                "admin-settings-models",
                models,
                self.settings.saving,
                Rc::new(move |cx| {
                    let _ =
                        again.update(cx, |v, cx| v.read_settings(AdminSettingsObject::Models, cx));
                }),
                cx,
            ));
        }
        for (key, help) in [
            (DEFAULT_MODELS, l.desktop_admin_default_models_help()),
            (PINNED_MODELS, l.desktop_admin_pinned_models_help()),
        ] {
            if !self.settings.shows(key) {
                continue;
            }
            let ids = self.settings.ids(key);
            let (moves, removes) = (cx.entity().downgrade(), cx.entity().downgrade());
            let actions = model_list_view::RowActions {
                on_move: Rc::new(move |id, by, cx| {
                    let _ = moves.update(cx, |v, cx| {
                        if v.settings.move_id(key, id, by) {
                            cx.notify();
                        }
                    });
                }),
                on_remove: Rc::new(move |id, cx| {
                    let _ = removes.update(cx, |v, cx| {
                        if v.settings.remove_id(key, id) {
                            cx.notify();
                        }
                    });
                }),
            };
            let mut rows = model_list_view::rows(
                &format!("admin-settings-{key}"),
                &ids,
                models,
                locked,
                &actions,
                &l,
                cx,
            );
            if ids.is_empty() {
                rows.push(
                    setting_row_notes(l.desktop_admin_models_none(), vec![], div(), cx)
                        .into_any_element(),
                );
            }
            let add =
                div()
                    .w_full()
                    .px(px(12.))
                    .py(px(8.))
                    .flex()
                    .child(model_list_view::add_button(
                        &add_menu(key),
                        &ids,
                        models,
                        locked,
                        &l,
                    ));
            rows.push(self.server_line(key, add, cx));
            // The list as one group named for it: the section title isn't in
            // the accessibility tree, and both lists hold an Add Model….
            sections.push(
                div()
                    .id(SharedString::from(format!("admin-settings-{key}-list")))
                    .role(Role::Group)
                    .aria_label(SharedString::from(label(key, &l)))
                    .child(grouped_section(
                        Some(label(key, &l).into()),
                        rows,
                        Some(help.into()),
                        cx,
                    ))
                    .into_any_element(),
            );
        }
        sections
    }

    /// Settings › General: Features, Limits, Server.
    fn general_sections(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l = cx.l10n().clone();
        // A row's help; for a limit, a line when what is typed can't be sent.
        let notes = |s: &super::settings::SettingsState, key: &str| -> Vec<SharedString> {
            let mut lines = help(key, &l);
            if s.invalid(key) {
                lines.push(l.desktop_admin_limit_invalid());
            }
            lines.into_iter().map(SharedString::from).collect()
        };
        let mut features = vec![];
        for (key, control, under) in FEATURES {
            let s = &self.settings;
            if !s.shows(key) {
                continue;
            }
            let parent_off = under.is_some_and(|p| s.value(p).and_then(|v| v.flag) == Some(false));
            if parent_off && !s.changed().iter().any(|k| k == key) {
                continue;
            }
            let row = match control {
                Control::Switch => self.setting_switch(key, notes(s, key), cx),
                Control::Limit => self.setting_text(key, notes(s, key), 120., window, cx),
                Control::Mode => {
                    let mode = s.value(key).and_then(|v| v.text).unwrap_or_default();
                    let mut choices = vec![
                        Choice::new("thread", l.desktop_admin_response_thread()),
                        Choice::new("channel", l.desktop_admin_response_channel()),
                    ];
                    // A mode this build doesn't know, as the server holds it.
                    if !mode.is_empty() && mode != "thread" && mode != "channel" {
                        choices.push(Choice::new(mode.clone(), mode.clone()));
                    }
                    let menu = popup(
                        MODE_MENU,
                        &label(key, &l),
                        choices,
                        &mode,
                        !s.menu_enabled(key),
                        window,
                        cx,
                    );
                    setting_row_notes(label(key, &l), notes(&self.settings, key), menu, cx)
                }
            };
            features.push(self.server_line(key, row, cx));
        }
        let mut limits = vec![];
        for key in LIMITS {
            if self.settings.shows(key) {
                let row = self.setting_text(key, notes(&self.settings, key), 120., window, cx);
                limits.push(self.server_line(key, row, cx));
            }
        }
        let mut address = vec![];
        for key in [WEBUI_URL, WATERMARK] {
            if self.settings.shows(key) {
                let row = self.setting_text(key, notes(&self.settings, key), 260., window, cx);
                address.push(self.server_line(key, row, cx));
            }
        }
        let mut sections = vec![];
        for (title, rows, footer) in [
            (
                l.desktop_admin_features(),
                features,
                Some(l.desktop_admin_features_help()),
            ),
            (l.desktop_admin_limits(), limits, None),
            (l.desktop_admin_server_section(), address, None),
        ] {
            if !rows.is_empty() {
                sections.push(
                    grouped_section(Some(title.into()), rows, footer.map(Into::into), cx)
                        .into_any_element(),
                );
            }
        }
        sections
    }

    /// The server's value under a change (it changed elsewhere, or a save
    /// read it back otherwise): its own status node, so VoiceOver reads it
    /// before an informed Save.
    fn server_line(&self, key: &str, row: gpui_kit::Div, cx: &App) -> AnyElement {
        let s = &self.settings;
        let Some(now) = s.on_server(key) else {
            return row.into_any_element();
        };
        let l = cx.l10n();
        let t = cx.conduit();
        let line =
            l.desktop_admin_settings_now_on_server(&server_value(key, &now, s, s.catalog(), l));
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
    }

    /// Settings › Authentication: Sign-Ups, Waiting for Approval.
    fn authentication_sections(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let l = cx.l10n().clone();
        let notes = |help: Option<String>| -> Vec<SharedString> {
            help.into_iter().map(SharedString::from).collect()
        };

        // Sign-Ups.
        let mut sign_ups = vec![];
        if self.settings.shows(SIGN_UPS) {
            let row = self.setting_switch(SIGN_UPS, notes(None), cx);
            sign_ups.push(self.server_line(SIGN_UPS, row, cx));
        }
        let s = &self.settings;
        if s.shows(DEFAULT_ROLE) {
            let role = s
                .value(DEFAULT_ROLE)
                .and_then(|v| v.text)
                .unwrap_or_default();
            let choices = vec![
                Choice::new("pending", l.desktop_admin_role_pending()),
                Choice::new("user", l.desktop_admin_role_user()),
                Choice::new("admin", l.desktop_admin_role_admin()),
            ];
            let row = setting_row_notes(
                l.desktop_admin_default_role(),
                notes(Some(l.desktop_admin_default_role_help())),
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
            );
            sign_ups.push(self.server_line(DEFAULT_ROLE, row, cx));
        }
        let s = &self.settings;
        if s.shows(DEFAULT_GROUP) {
            let group = s
                .value(DEFAULT_GROUP)
                .and_then(|v| v.text)
                .unwrap_or_default();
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
            let row = setting_row_notes(
                l.desktop_admin_default_group(),
                notes(Some(l.desktop_admin_default_group_help())),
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
            );
            sign_ups.push(self.server_line(DEFAULT_GROUP, row, cx));
        }

        // Waiting for Approval.
        let mut waiting = vec![];
        for key in [PENDING_TITLE, PENDING_MESSAGE] {
            if self.settings.shows(key) {
                let row = self.setting_text(key, notes(None), 260., window, cx);
                waiting.push(self.server_line(key, row, cx));
            }
        }
        if self.settings.shows(SHOW_CONTACT) {
            let row = self.setting_switch(SHOW_CONTACT, notes(None), cx);
            waiting.push(self.server_line(SHOW_CONTACT, row, cx));
        }
        if self.settings.shows(CONTACT_EMAIL) {
            let row = self.setting_text(CONTACT_EMAIL, notes(None), 260., window, cx);
            waiting.push(self.server_line(CONTACT_EMAIL, row, cx));
        }

        let mut sections = vec![];
        if !sign_ups.is_empty() {
            sections.push(
                grouped_section(Some(l.desktop_admin_sign_ups().into()), sign_ups, None, cx)
                    .into_any_element(),
            );
        }
        if !waiting.is_empty() {
            sections.push(
                grouped_section(
                    Some(l.desktop_admin_waiting_for_approval().into()),
                    waiting,
                    Some(l.desktop_admin_waiting_help().into()),
                    cx,
                )
                .into_any_element(),
            );
        }
        sections
    }
}

/// A text field in a row's trailing place: its label read by VoiceOver.
fn text_field(
    state: &Entity<InputState>,
    label: &str,
    locked: bool,
    width: f32,
    window: &Window,
    cx: &gpui_kit::App,
) -> impl IntoElement {
    let t = cx.conduit();
    let focused = gpui_kit::Focusable::focus_handle(state.read(cx), cx).is_focused(window);
    div().w(px(width)).child(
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
    models: super::settings::Catalog<'_>,
    l: &L10n,
) -> String {
    if let Some(ids) = &v.ids {
        if ids.is_empty() {
            return l.desktop_admin_models_none();
        }
        return ids
            .iter()
            .map(|id| model_list_view::model_label(id, models, l))
            .collect::<Vec<_>>()
            .join(", ");
    }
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
        RESPONSE_MODE => mode_label(&text, l),
        FOLDER_FILES | CHAT_READ | TOOL_OUTPUT if text.is_empty() => l.desktop_admin_no_limit(),
        SKILL_READ | SKILL_PREVIEW if text.is_empty() => l.desktop_admin_server_default(),
        _ if text.is_empty() => l.desktop_admin_default_group_none(),
        DEFAULT_GROUP => s
            .group_name(&text)
            .unwrap_or_else(|| l.desktop_admin_group_unknown()),
        _ => text,
    }
}

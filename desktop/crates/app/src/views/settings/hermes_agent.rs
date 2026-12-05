//! Settings › Hermes Agent's gateway settings: **Chat** (personality, time
//! zone, reasoning, attached pictures), **Safety** (approval mode and
//! timeout, always-allowed commands, hidden secrets, checkpoints) and
//! **Archiving**, as the connection in use's Desktop Gateway holds them.
//!
//! Each setting is saved when it is changed (a number on Return or when
//! its field loses focus); its control waits while its change is out.
//! Turning approvals off, and showing secrets, are asked first. What each
//! setting shows and when it can change is
//! [`crate::stores::hermes_agent_settings`]'s.

use std::collections::HashSet;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{
    Button, IconButton, Switch, bare_input, field_frame, setting_row,
};
use conduit_components::views::settings::settings_section;
use conduit_protocol::HermesSettingValueDto;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, Context, Entity, SharedString, Window, div, px};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_agent_settings::{
    self as agent, AgentSettings, Field, Notice, Section, keys,
};

use super::controls::{Choice, buttons, popup, value};

/// The `SettingsChoice` menus of the settings' pop-ups: `hermes-setting:<key>`.
pub const MENU_PREFIX: &str = "hermes-setting:";

/// What is shown for a setting the gateway holds a value of another kind
/// for.
const UNREADABLE: &str = "—";

/// The text fields: the two numbers and the command being added. A number
/// typed in and not saved yet keeps its text when the settings are read
/// again.
pub struct AgentFields {
    stores: Stores,
    pub timeout: Entity<InputState>,
    pub days: Entity<InputState>,
    pub command: Entity<InputState>,
    /// Each number as last filled in from the settings.
    shown: [Option<HermesSettingValueDto>; 2],
    /// The numbers typed in since, not saved yet.
    edited: HashSet<&'static str>,
}

const NUMBERS: [&str; 2] = [keys::APPROVAL_TIMEOUT, keys::AUTO_ARCHIVE_DAYS];

impl AgentFields {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l = cx.l10n().clone();
        let timeout = crate::views::forms::input("", false, window, cx);
        let days = crate::views::forms::input("", false, window, cx);
        let command = crate::views::forms::input(l.desktop_hermes_add_command(), false, window, cx);
        for (key, input) in NUMBERS.into_iter().zip([&timeout, &days]) {
            cx.subscribe_in(
                input,
                window,
                move |this: &mut Self, input, e: &InputEvent, _, cx| match e {
                    InputEvent::Change => {
                        this.edited.insert(key);
                    }
                    InputEvent::PressEnter { .. } | InputEvent::Blur if this.edited.remove(key) => {
                        let typed = input.read(cx).value().to_string();
                        commit_number(&this.stores, key, &typed, cx);
                    }
                    _ => {}
                },
            )
            .detach();
        }
        cx.subscribe_in(
            &command,
            window,
            |this: &mut Self, input, e: &InputEvent, window, cx| {
                if let InputEvent::PressEnter { .. } = e {
                    this.add_command(input.clone(), window, cx);
                }
            },
        )
        .detach();
        Self {
            stores,
            timeout,
            days,
            command,
            shown: [None, None],
            edited: HashSet::new(),
        }
    }

    /// Fills each number from the settings when what they hold changed,
    /// unless it was typed in and not saved yet.
    pub fn sync(&mut self, settings: &AgentSettings, window: &mut Window, cx: &mut App) {
        for (i, (key, input)) in NUMBERS
            .into_iter()
            .zip([self.timeout.clone(), self.days.clone()])
            .enumerate()
        {
            let Some(field) = settings.field(key) else {
                continue;
            };
            if self.shown[i].as_ref() == Some(&field.value) {
                continue;
            }
            self.shown[i] = Some(field.value.clone());
            if self.edited.contains(key) {
                continue;
            }
            let text = match field.value.number {
                Some(n) => n.to_string(),
                None => String::new(),
            };
            input.update(cx, |f, cx| f.set_value(text, window, cx));
        }
    }

    fn add_command(
        &mut self,
        input: Entity<InputState>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let typed = input.read(cx).value().to_string();
        if add_command(&self.stores, &typed, cx) {
            input.update(cx, |f, cx| f.set_value("", window, cx));
        }
    }
}

/// The three sections, for a usable Desktop Gateway connection; nothing
/// for an API server.
pub fn sections(
    stores: &Stores,
    fields: &Entity<AgentFields>,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> Vec<AnyElement> {
    let settings = stores.hermes_admin.read(cx).agent.clone();
    if settings.section.is_none() {
        let store = stores.hermes_admin.clone();
        cx.defer(move |cx| {
            store.update(cx, |a, cx| {
                if a.agent.section.is_none() {
                    a.refresh_agent_settings(cx);
                }
            })
        });
    }
    match settings.section {
        None | Some(Section::Loading) => vec![
            settings_section(
                l.desktop_hermes_settings_chat(),
                None,
                vec![note(l.loading_short(), cx)],
                cx,
            )
            .into_any_element(),
        ],
        Some(Section::Unavailable) => vec![],
        Some(Section::Failed) => {
            let store = stores.hermes_admin.clone();
            let again = Button::new("hermes-settings-again", l.desktop_try_again()).on_click(
                Rc::new(move |_, _, cx| store.update(cx, |a, cx| a.refresh_agent_settings(cx))),
            );
            vec![
                settings_section(
                    l.desktop_hermes_settings_chat(),
                    None,
                    vec![
                        setting_row(l.desktop_hermes_settings_read_failed(), None, again, cx)
                            .into_any_element(),
                    ],
                    cx,
                )
                .into_any_element(),
            ]
        }
        Some(Section::Ready) => {
            fields.update(cx, |f, cx| f.sync(&settings, window, cx));
            ready(stores, fields, &settings, l, window, cx)
        }
    }
}

fn ready(
    stores: &Stores,
    fields: &Entity<AgentFields>,
    s: &AgentSettings,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> Vec<AnyElement> {
    let applies = Some(SharedString::from(
        l.desktop_hermes_settings_applies_to_new_chats(),
    ));
    let mut chat = vec![];
    if let Some(f) = s.field(keys::PERSONALITY) {
        let choices = f
            .choices
            .iter()
            .map(|c| Choice::new(c.clone(), personality_label(c, l)))
            .collect();
        chat.push(choice_row(
            s,
            f,
            l.desktop_hermes_personality(),
            Some(l.desktop_hermes_personality_help()),
            choices,
            l,
            window,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::TIMEZONE) {
        let choices = f
            .choices
            .iter()
            .map(|c| {
                let label = if c.is_empty() {
                    l.desktop_hermes_time_zone_host_default()
                } else {
                    c.clone()
                };
                Choice::new(c.clone(), label)
            })
            .collect();
        chat.push(choice_row(
            s,
            f,
            l.desktop_hermes_time_zone(),
            None,
            choices,
            l,
            window,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::SHOW_REASONING) {
        chat.push(toggle_row(
            stores,
            s,
            f,
            l.desktop_hermes_show_reasoning(),
            Some(l.desktop_hermes_show_reasoning_help()),
            l,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::IMAGE_INPUT) {
        let choices = f
            .choices
            .iter()
            .map(|c| {
                let label = match c.as_str() {
                    "auto" => l.desktop_hermes_image_input_auto(),
                    "native" => l.desktop_hermes_image_input_native(),
                    "text" => l.desktop_hermes_image_input_text(),
                    other => other.to_string(),
                };
                Choice::new(c.clone(), label)
            })
            .collect();
        chat.push(choice_row(
            s,
            f,
            l.desktop_hermes_image_input(),
            None,
            choices,
            l,
            window,
            cx,
        ));
    }

    let mut safety = vec![];
    if let Some(f) = s.field(keys::APPROVAL_MODE) {
        let choices = f
            .choices
            .iter()
            .map(|c| Choice::new(c.clone(), approval_label(c, l)))
            .collect();
        safety.push(choice_row(
            s,
            f,
            l.desktop_hermes_approval_mode(),
            None,
            choices,
            l,
            window,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::APPROVAL_TIMEOUT) {
        let input = fields.read(cx).timeout.clone();
        let unit = unit_of(
            &l.desktop_hermes_seconds_value(f.value.number.unwrap_or(0)),
            f.value.number.unwrap_or(0),
        );
        safety.push(number_row(
            s,
            f,
            l.desktop_hermes_approval_timeout(),
            Some(l.desktop_hermes_approval_timeout_help()),
            &input,
            unit,
            l,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::ALLOWED_COMMANDS) {
        let input = fields.read(cx).command.clone();
        safety.extend(command_rows(stores, fields, s, f, &input, l, cx));
    }
    if let Some(f) = s.field(keys::REDACT_SECRETS) {
        safety.push(toggle_row(
            stores,
            s,
            f,
            l.desktop_hermes_redact_secrets(),
            Some(l.desktop_hermes_redact_secrets_help()),
            l,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::CHECKPOINTS) {
        safety.push(toggle_row(
            stores,
            s,
            f,
            l.desktop_hermes_checkpoints_setting(),
            Some(l.desktop_hermes_checkpoints_setting_help()),
            l,
            cx,
        ));
    }

    let mut archiving = vec![];
    if let Some(f) = s.field(keys::AUTO_ARCHIVE) {
        archiving.push(toggle_row(
            stores,
            s,
            f,
            l.desktop_hermes_auto_archive(),
            None,
            l,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::AUTO_ARCHIVE_DAYS) {
        let input = fields.read(cx).days.clone();
        let n = f.value.number.unwrap_or(0);
        let unit = unit_of(&l.desktop_hermes_days_value(n), n);
        archiving.push(number_row(
            s,
            f,
            l.desktop_hermes_auto_archive_after(),
            None,
            &input,
            unit,
            l,
            cx,
        ));
    }

    vec![
        settings_section(l.desktop_hermes_settings_chat(), applies.clone(), chat, cx)
            .into_any_element(),
        settings_section(l.desktop_hermes_settings_safety(), applies, safety, cx)
            .into_any_element(),
        settings_section(l.desktop_hermes_settings_archiving(), None, archiving, cx)
            .into_any_element(),
    ]
}

/// The subtitle under a setting: how its last change ended, else its help.
fn subtitle(
    s: &AgentSettings,
    key: &str,
    title: &str,
    help: Option<String>,
    l: &L10n,
) -> Option<SharedString> {
    let said = match s.notice(key) {
        None => return help.map(SharedString::from),
        Some(Notice::SaveFailed) => l.desktop_hermes_setting_save_failed(title),
        Some(Notice::OutcomeUnknown) => l.desktop_hermes_setting_outcome_unknown(),
        Some(Notice::OutcomeUnverified) => l.desktop_hermes_setting_outcome_unverified(),
        Some(Notice::ChangedElsewhere) => l.desktop_hermes_setting_changed_elsewhere(title),
        Some(Notice::NotStored) => l.desktop_hermes_settings_not_stored(),
        Some(Notice::TimeZoneUnknown(zone)) => l.desktop_hermes_time_zone_unknown(zone),
        Some(Notice::OutOfRange { min, max }) => {
            l.desktop_hermes_number_out_of_range(&min.to_string(), &max.to_string())
        }
        Some(Notice::CommandInvalid) => l.desktop_hermes_command_invalid(),
    };
    Some(said.into())
}

fn note(text: String, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .px(px(12.))
        .py(px(10.))
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .child(text)
        .into_any_element()
}

#[allow(clippy::too_many_arguments)]
fn choice_row(
    s: &AgentSettings,
    f: &Field,
    title: String,
    help: Option<String>,
    choices: Vec<Choice>,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let selected = match (&f.value.unreadable, &f.value.text) {
        (false, Some(text)) => text.clone(),
        _ => UNREADABLE.to_string(),
    };
    let control = popup(
        &format!("{MENU_PREFIX}{}", f.key),
        &title,
        choices,
        &selected,
        !s.can_change(&f.key),
        window,
        cx,
    );
    setting_row(
        title.clone(),
        subtitle(s, &f.key, &title, help, l),
        control,
        cx,
    )
    .into_any_element()
}

fn toggle_row(
    stores: &Stores,
    s: &AgentSettings,
    f: &Field,
    title: String,
    help: Option<String>,
    l: &L10n,
    cx: &mut App,
) -> AnyElement {
    let on = f.value.flag.unwrap_or(false);
    let (stores_, key, seen) = (stores.clone(), f.key.clone(), f.value.clone());
    let switch = Switch::new(
        SharedString::from(format!("hermes-setting-{}", f.key)),
        title.clone(),
        on,
    )
    .disabled(!s.can_change(&f.key))
    .on_click(Rc::new(move |_, window, cx| {
        let next = agent::flag(!on);
        if key == keys::REDACT_SECRETS && on {
            let l = cx.l10n().clone();
            let spec = SheetSpec::new(
                l.desktop_hermes_redact_off_title(),
                l.desktop_hermes_redact_off_message(),
                l.desktop_hermes_turn_off(),
                l.cancel(),
            )
            .destructive();
            confirm_then_change(&stores_, &key, next, seen.clone(), spec, window, cx);
        } else {
            change(&stores_, &key, next, seen.clone(), cx);
        }
    }));
    let control = if f.value.unreadable {
        div()
            .flex()
            .items_center()
            .gap(px(8.))
            .child(value(UNREADABLE, cx))
            .child(switch)
            .into_any_element()
    } else {
        switch.into_any_element()
    };
    setting_row(
        title.clone(),
        subtitle(s, &f.key, &title, help, l),
        control,
        cx,
    )
    .into_any_element()
}

#[allow(clippy::too_many_arguments)]
fn number_row(
    s: &AgentSettings,
    f: &Field,
    title: String,
    help: Option<String>,
    input: &Entity<InputState>,
    unit: String,
    l: &L10n,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let editable = s.can_change(&f.key);
    let shown_unreadable = f.value.unreadable.then(|| value(UNREADABLE, cx));
    let field = div()
        .id(SharedString::from(format!("hermes-setting-{}", f.key)))
        .w(px(130.))
        .flex()
        .items_center()
        .gap(px(6.))
        .children(shown_unreadable)
        .child(
            field_frame(false, t.metrics.control_height, cx)
                .when(!editable, |d| d.opacity(0.45))
                .child(bare_input(input, title.clone(), t.metrics.control)),
        )
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(unit)),
        );
    setting_row(
        title.clone(),
        subtitle(s, &f.key, &title, help, l),
        field,
        cx,
    )
    .into_any_element()
}

fn command_rows(
    stores: &Stores,
    fields: &Entity<AgentFields>,
    s: &AgentSettings,
    f: &Field,
    input: &Entity<InputState>,
    l: &L10n,
    cx: &mut App,
) -> Vec<AnyElement> {
    let t = cx.conduit().clone();
    let title = l.desktop_hermes_allowed_commands();
    let editable = s.can_change(&f.key);
    let list = f.value.items.clone().unwrap_or_default();
    let mut rows = vec![
        setting_row(
            title.clone(),
            subtitle(
                s,
                &f.key,
                &title,
                Some(l.desktop_hermes_allowed_commands_help()),
                l,
            ),
            if f.value.unreadable {
                value(UNREADABLE, cx).into_any_element()
            } else {
                div().into_any_element()
            },
            cx,
        )
        .into_any_element(),
    ];
    if list.is_empty() && !f.value.unreadable {
        rows.push(note(l.desktop_hermes_allowed_commands_empty(), cx));
    }
    for (i, command) in list.iter().enumerate() {
        let (stores, seen, list, command_) = (
            stores.clone(),
            f.value.clone(),
            list.clone(),
            command.clone(),
        );
        let remove = IconButton::new(
            SharedString::from(format!("hermes-command-remove-{i}")),
            IconName::Minus,
            l.desktop_hermes_remove_command(),
        )
        .disabled(!editable)
        .on_click(Rc::new(move |_, _, cx| {
            let next: Vec<String> = list.iter().filter(|c| **c != command_).cloned().collect();
            change(
                &stores,
                keys::ALLOWED_COMMANDS,
                agent::items(next),
                seen.clone(),
                cx,
            );
        }));
        rows.push(
            div()
                .px(px(12.))
                .py(px(6.))
                .flex()
                .items_center()
                .gap(px(8.))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .font_family(conduit_components::theme::mono_font())
                        .text_size(px(t.metrics.control))
                        .text_color(t.roles.text)
                        .child(SharedString::from(command.clone())),
                )
                .child(remove)
                .into_any_element(),
        );
    }
    let add = {
        let (fields, input) = (fields.clone(), input.clone());
        Button::new("hermes-command-add", l.desktop_hermes_add_command())
            .disabled(!editable)
            .on_click(Rc::new(move |_, window, cx| {
                fields.update(cx, |f, cx| f.add_command(input.clone(), window, cx));
            }))
    };
    rows.push(
        div()
            .px(px(12.))
            .py(px(8.))
            .flex()
            .items_center()
            .gap(px(8.))
            .child(
                field_frame(false, t.metrics.control_height, cx)
                    .flex_1()
                    .when(!editable, |d| d.opacity(0.45))
                    .child(bare_input(
                        input,
                        l.desktop_hermes_add_command(),
                        t.metrics.control,
                    )),
            )
            .child(buttons(vec![add.into_any_element()]))
            .into_any_element(),
    );
    rows
}

/// A pop-up's pick ([`MENU_PREFIX`]`<key>`).
pub fn choose(stores: &Stores, key: &str, chosen: &str, window: &mut Window, cx: &mut App) {
    let Some(f) = stores.hermes_admin.read(cx).agent.field(key).cloned() else {
        return;
    };
    if f.value.text.as_deref() == Some(chosen) && !f.value.unreadable {
        return;
    }
    let next = agent::text(chosen);
    if key == keys::APPROVAL_MODE && chosen == "off" {
        let l = cx.l10n().clone();
        confirm_then_change(
            stores,
            key,
            next,
            f.value,
            approvals_off_sheet(&l),
            window,
            cx,
        );
    } else {
        change(stores, key, next, f.value, cx);
    }
}

/// The question before approvals are turned off, here and in a Hermes
/// chat's composer.
pub fn approvals_off_sheet(l: &L10n) -> SheetSpec {
    SheetSpec::new(
        l.desktop_hermes_approvals_off_title(),
        l.desktop_hermes_approvals_off_message(),
        l.desktop_hermes_turn_off(),
        l.cancel(),
    )
    .destructive()
}

/// Changes `key` from `seen` to `value` for the connection in use now.
fn change(
    stores: &Stores,
    key: &str,
    value: HermesSettingValueDto,
    seen: HermesSettingValueDto,
    cx: &mut App,
) {
    let opened = stores.hermes_admin.read(cx).opened();
    stores.hermes_admin.update(cx, |a, cx| {
        a.change_agent_setting(&opened, key, value, seen, cx);
    });
}

/// Asks `spec` first; on Yes, changes `key` for the connection in use when
/// it was asked, and nothing once another is in use. Cancel changes
/// nothing.
fn confirm_then_change(
    stores: &Stores,
    key: &str,
    value: HermesSettingValueDto,
    seen: HermesSettingValueDto,
    spec: SheetSpec,
    window: &mut Window,
    cx: &mut App,
) {
    let opened = stores.hermes_admin.read(cx).opened();
    let ask = present_sheet(window, spec, cx);
    let (stores, key) = (stores.clone(), key.to_string());
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        cx.update(|cx| {
            stores.hermes_admin.update(cx, |a, cx| {
                a.change_agent_setting(&opened, &key, value, seen, cx);
            })
        });
    })
    .detach();
}

/// A number typed in for `key`: saved when it is one the setting takes and
/// differs from what is shown; otherwise said, and nothing is sent.
fn commit_number(stores: &Stores, key: &str, typed: &str, cx: &mut App) {
    let Some(f) = stores.hermes_admin.read(cx).agent.field(key).cloned() else {
        return;
    };
    match agent::parse_number(key, typed) {
        Err(notice) => stores
            .hermes_admin
            .update(cx, |a, cx| a.refuse_agent_typed(key, notice, cx)),
        Ok(value) if value == f.value => {}
        Ok(value) => change(stores, key, value, f.value, cx),
    }
}

/// Adds `typed` to the always-allowed commands, sending the whole list as
/// shown. Whether it was sent.
fn add_command(stores: &Stores, typed: &str, cx: &mut App) -> bool {
    let Some(f) = stores
        .hermes_admin
        .read(cx)
        .agent
        .field(keys::ALLOWED_COMMANDS)
        .cloned()
    else {
        return false;
    };
    let list = f.value.items.clone().unwrap_or_default();
    if let Some(notice) = agent::command_problem(&list, typed) {
        stores.hermes_admin.update(cx, |a, cx| {
            a.refuse_agent_typed(keys::ALLOWED_COMMANDS, notice, cx)
        });
        return false;
    }
    let mut next = list;
    next.push(typed.to_string());
    let opened = stores.hermes_admin.read(cx).opened();
    stores.hermes_admin.update(cx, |a, cx| {
        a.change_agent_setting(
            &opened,
            keys::ALLOWED_COMMANDS,
            agent::items(next),
            f.value,
            cx,
        )
    })
}

fn personality_label(name: &str, l: &L10n) -> String {
    if name.is_empty() {
        return l.desktop_hermes_personality_none();
    }
    let mut chars = name.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

fn approval_label(mode: &str, l: &L10n) -> String {
    match mode {
        "manual" => l.desktop_hermes_approval_manual(),
        "smart" => l.desktop_hermes_approval_smart(),
        "off" => l.disabled(),
        other => other.to_string(),
    }
}

/// The unit a number is shown with, from its localized "{count} unit"
/// (the number taken out): "s", "days", "日".
fn unit_of(formatted: &str, n: i64) -> String {
    formatted.replacen(&n.to_string(), "", 1).trim().to_string()
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        HermesConnections, HermesSettingChange, HermesSettingDto, HermesSettingOutcome,
        HermesSettingsDto, methods,
    };
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::shell::sheet::{AutoAnswer, HeldAnswers};
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(active: &str) -> HermesConnections {
        serde_json::from_value(json!({
            "enabled": true,
            "activeId": active,
            "connection": format!("0a1b2c3d:{active}"),
            "connections": [
                {"id": "a", "name": "Potting shed", "baseUrl": "http://127.0.0.1:20401",
                 "mode": "desktop", "active": active == "a"},
                {"id": "b", "name": "Greenhouse", "baseUrl": "http://127.0.0.1:20402",
                 "mode": "desktop", "active": active == "b"},
            ],
        }))
        .unwrap()
    }

    fn settings(timeout: i64) -> HermesSettingsDto {
        let dto = |key: &str, value: HermesSettingValueDto, choices: &[&str]| HermesSettingDto {
            key: key.into(),
            value,
            choices: choices.iter().map(|c| c.to_string()).collect(),
        };
        HermesSettingsDto {
            available: true,
            settings: vec![
                dto(
                    keys::APPROVAL_MODE,
                    agent::text("smart"),
                    &["manual", "smart", "off"],
                ),
                dto(keys::APPROVAL_TIMEOUT, agent::number(timeout), &[]),
                dto(keys::REDACT_SECRETS, agent::flag(true), &[]),
                dto(keys::CHECKPOINTS, agent::flag(false), &[]),
            ],
        }
    }

    /// A gateway whose settings read `settings(timeout)` for the connection
    /// in use, and whose changes are made.
    fn setup(cx: &mut TestAppContext, name: &str) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = std::env::temp_dir().join(format!("conduit-{name}-{}", std::process::id()));
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesGatewaySettingsGet>(settings(300));
        daemon.on::<methods::HermesGatewaySettingsSet>(|params| {
            Ok(serde_json::to_value(HermesSettingChange {
                outcome: HermesSettingOutcome::Made,
                reason: None,
                setting: Some(HermesSettingDto {
                    key: params["key"].as_str().unwrap().into(),
                    value: serde_json::from_value(params["value"].clone()).unwrap(),
                    choices: vec![],
                }),
            })
            .unwrap())
        });
        stores.hermes_admin.update(cx, |a, cx| {
            a.adopt_connections(list("a"), cx);
            a.refresh_agent_settings(cx);
        });
        cx.run_until_parked();
        (daemon, stores)
    }

    fn shown(stores: &Stores, key: &str, cx: &mut TestAppContext) -> HermesSettingValueDto {
        stores
            .hermes_admin
            .read_with(cx, |a, _| a.agent.field(key).unwrap().value.clone())
    }

    /// A change still out when another connection comes into use ends
    /// under the connection it was made for: nothing of it shows, or
    /// stays busy, under the new one.
    #[gpui_kit::test]
    fn a_change_that_ends_after_a_switch_shows_nothing_under_the_new_connection(
        cx: &mut TestAppContext,
    ) {
        let (daemon, stores) = setup(cx, "agent-switch");
        let held = daemon.hold::<methods::HermesGatewaySettingsSet>();
        cx.update(|cx| {
            change(
                &stores,
                keys::CHECKPOINTS,
                agent::flag(true),
                agent::flag(false),
                cx,
            )
        });
        cx.run_until_parked();
        assert!(
            stores
                .hermes_admin
                .read_with(cx, |a, _| a.agent.busy(keys::CHECKPOINTS))
        );

        daemon.returns::<methods::HermesGatewaySettingsGet>(settings(90));
        stores
            .hermes_admin
            .update(cx, |a, cx| a.adopt_connections(list("b"), cx));
        cx.run_until_parked();
        drop(held);
        cx.run_until_parked();

        let sent = daemon.calls::<methods::HermesGatewaySettingsSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(
            sent[0]["connection"], "0a1b2c3d:a",
            "named the connection it was made for"
        );
        stores.hermes_admin.read_with(cx, |a, _| {
            assert!(
                !a.agent.busy(keys::CHECKPOINTS),
                "busy under the new connection"
            );
            assert_eq!(a.agent.notice(keys::CHECKPOINTS), None);
        });
        assert_eq!(shown(&stores, keys::CHECKPOINTS, cx), agent::flag(false));
        assert_eq!(
            shown(&stores, keys::APPROVAL_TIMEOUT, cx),
            agent::number(90)
        );
    }

    /// Approvals Off and Show Secrets are asked first: Cancel sends
    /// nothing and leaves the setting as it was; Yes sends it for the
    /// connection in use, with the value shown.
    #[gpui_kit::test]
    fn turning_approvals_off_or_secrets_shown_is_asked_first(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx, "agent-ask");
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| choose(&stores, keys::APPROVAL_MODE, "off", window, cx));
        vcx.run_until_parked();
        assert!(
            daemon
                .calls::<methods::HermesGatewaySettingsSet>()
                .is_empty()
        );
        assert_eq!(
            shown(&stores, keys::APPROVAL_MODE, vcx),
            agent::text("smart")
        );

        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        vcx.update(|window, cx| choose(&stores, keys::APPROVAL_MODE, "off", window, cx));
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewaySettingsSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["key"], keys::APPROVAL_MODE);
        assert_eq!(sent[0]["value"]["text"], "off");
        assert_eq!(sent[0]["seen"]["text"], "smart");
        assert_eq!(sent[0]["connection"], "0a1b2c3d:a");
        assert_eq!(shown(&stores, keys::APPROVAL_MODE, vcx), agent::text("off"));

        // Another choice, and turning secrets back on, are not asked.
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| choose(&stores, keys::APPROVAL_MODE, "manual", window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesGatewaySettingsSet>().len(), 2);
    }

    /// A change the gateway didn't keep leaves the settings read-only;
    /// Refresh reads them again and lets them change.
    #[gpui_kit::test]
    fn refresh_lifts_read_only_after_a_change_not_stored(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx, "agent-not-stored");
        daemon.returns::<methods::HermesStatus>(Default::default());
        daemon.once::<methods::HermesGatewaySettingsSet>(Ok(HermesSettingChange {
            outcome: HermesSettingOutcome::Refused,
            reason: Some(conduit_protocol::HermesSettingReason::NotStored),
            setting: None,
        }));
        cx.update(|cx| {
            change(
                &stores,
                keys::CHECKPOINTS,
                agent::flag(true),
                agent::flag(false),
                cx,
            )
        });
        cx.run_until_parked();
        assert!(
            stores
                .hermes_admin
                .read_with(cx, |a, _| a.agent.read_only())
        );
        stores.hermes_admin.update(cx, |a, cx| a.refresh_shown(cx));
        cx.run_until_parked();
        assert!(
            !stores
                .hermes_admin
                .read_with(cx, |a, _| a.agent.read_only())
        );
    }

    /// A Yes given after another connection came into use changes nothing.
    #[gpui_kit::test]
    fn a_yes_after_a_switch_changes_nothing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx, "agent-held");
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        vcx.update(|window, cx| choose(&stores, keys::APPROVAL_MODE, "off", window, cx));
        vcx.run_until_parked();
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.adopt_connections(list("b"), cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| {
            for answer in std::mem::take(&mut cx.global_mut::<HeldAnswers>().0) {
                let _ = answer.send(true);
            }
        });
        vcx.run_until_parked();
        assert!(
            daemon
                .calls::<methods::HermesGatewaySettingsSet>()
                .is_empty()
        );
    }
}

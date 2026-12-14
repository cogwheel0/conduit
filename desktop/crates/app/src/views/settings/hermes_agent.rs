//! Settings › Hermes Agent's gateway settings: **Model** (the default
//! model, its context length, reasoning effort and speed), **Chat**
//! (personality, time zone, reasoning, attached pictures), **Safety**
//! (approval mode and timeout, always-allowed commands, hidden secrets,
//! checkpoints) and **Archiving**, as the connection in use's Desktop
//! Gateway holds them.
//!
//! Each setting is saved when it is changed (a number on Return or when
//! its field loses focus); its control waits while its change is out.
//! Turning approvals off, and showing secrets, are asked first. What each
//! setting shows and when it can change is
//! [`crate::stores::hermes_agent_settings`]'s.

use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton, Switch, bare_input, field_frame};
use conduit_components::views::settings::settings_section;
use conduit_protocol::HermesSettingValueDto;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, Context, Entity, SharedString, Window, div, px};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_admin::Opened;
use crate::stores::hermes_agent_settings::{
    self as agent, AgentSettings, Field, Notice, Section, keys,
};

use super::controls::{Choice, popup, value};

/// The `SettingsChoice` menus of the settings' pop-ups: `hermes-setting:<key>`.
pub const MENU_PREFIX: &str = "hermes-setting:";

/// What is shown for a setting the gateway holds a value of another kind
/// for.
const UNREADABLE: &str = "—";

/// Where the pane's controls send a change from: the stores, and the
/// connection and profile the control was drawn under.
#[derive(Clone)]
struct Sender {
    stores: Stores,
    drawn: Opened,
}

/// The text fields: the three numbers and the command being added.
///
/// A number's text is a view of the store's value plus at most one
/// uncommitted edit, which keeps the value the field showed when typing
/// began (its `seen`) and the problem with what was typed. The edit ends
/// when it is sent, refused, or typed back to what is shown, and when
/// another connection or profile comes into use; the field then shows the
/// store's value again. While the setting's change is out, or the section
/// is read-only, the field takes no typing.
pub struct AgentFields {
    stores: Stores,
    pub timeout: Entity<InputState>,
    pub days: Entity<InputState>,
    pub context: Entity<InputState>,
    pub command: Entity<InputState>,
    numbers: [Number; 3],
    /// The always-allowed commands as last drawn: a command added is sent
    /// against this list.
    commands_drawn: Option<(HermesSettingValueDto, Opened)>,
    /// The store's gateway settings epoch the fields were last drawn for.
    epoch: Option<u64>,
}

#[derive(Default)]
struct Number {
    /// The store's value the field was last filled with, its text, and
    /// the connection and profile it was drawn under. None: fill it on the
    /// next draw.
    filled: Option<(HermesSettingValueDto, String, Opened)>,
    edit: Option<Edit>,
}

/// What is being typed in a number field.
struct Edit {
    /// The value the field showed when typing began.
    seen: HermesSettingValueDto,
    /// The connection and profile it began under.
    opened: Opened,
}

const NUMBERS: [&str; 3] = [
    keys::APPROVAL_TIMEOUT,
    keys::AUTO_ARCHIVE_DAYS,
    keys::CONTEXT_LENGTH,
];

impl AgentFields {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l = cx.l10n().clone();
        let timeout = crate::views::forms::input("", false, window, cx);
        let days = crate::views::forms::input("", false, window, cx);
        // Empty is automatic: the row says what that is.
        let context = crate::views::forms::input(l.desktop_effort_automatic(), false, window, cx);
        let command = crate::views::forms::input(l.desktop_hermes_add_command(), false, window, cx);
        for (i, input) in [&timeout, &days, &context].into_iter().enumerate() {
            cx.subscribe_in(
                input,
                window,
                move |this: &mut Self, input, e: &InputEvent, _, cx| match e {
                    InputEvent::Change => {
                        let text = input.read(cx).value().to_string();
                        this.typed(i, &text, cx);
                    }
                    InputEvent::PressEnter { .. } | InputEvent::Blur => {
                        let text = input.read(cx).value().to_string();
                        this.commit(i, &text, cx);
                    }
                    _ => {}
                },
            )
            .detach();
        }
        cx.subscribe_in(
            &command,
            window,
            |this: &mut Self, input, e: &InputEvent, window, cx| match e {
                InputEvent::Change if input.read(cx).value().trim().is_empty() => {
                    this.stores
                        .hermes_admin
                        .update(cx, |a, cx| a.clear_agent_typed(keys::ALLOWED_COMMANDS, cx));
                }
                InputEvent::PressEnter { .. } => this.add_command(input.clone(), window, cx),
                _ => {}
            },
        )
        .detach();
        Self {
            stores,
            timeout,
            days,
            context,
            command,
            numbers: Default::default(),
            commands_drawn: None,
            epoch: None,
        }
    }

    fn epoch_now(&self, cx: &App) -> u64 {
        self.stores.hermes_admin.read(cx).agent_epoch()
    }

    /// Number `i`'s text changed: an edit begins (against the value the
    /// field showed), or ends when typed back to it.
    /// An edit begins under the identity the field was drawn under; a field
    /// drawn for a connection or profile no longer in use starts none.
    fn typed(&mut self, i: usize, text: &str, cx: &mut Context<Self>) {
        let epoch = self.epoch_now(cx);
        let number = &mut self.numbers[i];
        let Some((shown, filled, drawn)) = &number.filled else {
            return;
        };
        if drawn.agent_epoch() != epoch {
            return;
        }
        if text == filled {
            if number.edit.take().is_some() {
                self.stores
                    .hermes_admin
                    .update(cx, |a, cx| a.clear_agent_typed(NUMBERS[i], cx));
            }
        } else if number.edit.is_none() {
            number.edit = Some(Edit {
                seen: shown.clone(),
                opened: drawn.clone(),
            });
        }
    }

    /// Return, or focus leaving number `i`: what was typed is sent against
    /// the value shown when typing began, or said to be no number it takes.
    fn commit(&mut self, i: usize, text: &str, cx: &mut Context<Self>) {
        let key = NUMBERS[i];
        let epoch = self.epoch_now(cx);
        let Some(edit) = self.numbers[i].edit.take() else {
            return;
        };
        if edit.opened.agent_epoch() != epoch {
            self.numbers[i].filled = None;
            return;
        }
        match agent::parse_number(key, text) {
            Err(notice) => {
                self.stores
                    .hermes_admin
                    .update(cx, |a, cx| a.refuse_agent_typed(key, notice, cx));
                // Still typed, still against what was shown.
                self.numbers[i].edit = Some(edit);
            }
            Ok(value) if value == edit.seen => {
                self.stores
                    .hermes_admin
                    .update(cx, |a, cx| a.clear_agent_typed(key, cx));
                self.numbers[i].filled = None;
            }
            Ok(value) => {
                change(&self.stores, &edit.opened, key, value, edit.seen, cx);
                // Sent or refused, the field shows the store's value.
                self.numbers[i].filled = None;
            }
        }
    }

    /// Fills each number from the settings, unless an edit is under way;
    /// another connection or profile ends every edit.
    pub fn sync(&mut self, settings: &AgentSettings, window: &mut Window, cx: &mut App) {
        let epoch = self.stores.hermes_admin.read(cx).agent_epoch();
        if self.epoch != Some(epoch) {
            // Another connection or profile: what was typed for the one
            // before goes, unsent.
            let first = self.epoch.is_none();
            self.epoch = Some(epoch);
            for number in &mut self.numbers {
                *number = Number::default();
            }
            if !first {
                self.command.update(cx, |f, cx| f.set_value("", window, cx));
            }
        }
        let opened = self.stores.hermes_admin.read(cx).opened();
        self.commands_drawn = settings
            .field(keys::ALLOWED_COMMANDS)
            .map(|f| (f.value.clone(), opened));
        for (i, input) in [
            self.timeout.clone(),
            self.days.clone(),
            self.context.clone(),
        ]
        .into_iter()
        .enumerate()
        {
            let Some(field) = settings.field(NUMBERS[i]) else {
                continue;
            };
            let number = &mut self.numbers[i];
            if number.edit.is_some()
                || number
                    .filled
                    .as_ref()
                    .is_some_and(|(v, _, _)| *v == field.value)
            {
                continue;
            }
            let text = match field.value.number {
                // An automatic context length is the empty field.
                Some(0) if NUMBERS[i] == keys::CONTEXT_LENGTH => String::new(),
                Some(n) => n.to_string(),
                None => String::new(),
            };
            let drawn = self.stores.hermes_admin.read(cx).opened();
            number.filled = Some((field.value.clone(), text.clone(), drawn));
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
        let Some((drawn, opened)) = self.commands_drawn.clone() else {
            return;
        };
        if add_command(&self.stores, &opened, &typed, drawn, cx) {
            input.update(cx, |f, cx| f.set_value("", window, cx));
        }
    }
}

/// Settings › Hermes Agent comes to be shown (Settings opening on it, or a
/// switch to it): the gateway's settings, when already read, are read
/// again, as another client may have changed them. What is shown stays
/// until the read lands; a change still out, or one that ended since the
/// read was asked, keeps its setting, and a number being typed keeps its
/// edit and the value it was begun against. Not read yet, the pane reads
/// them as it draws.
pub fn tab_shown(stores: &Stores, cx: &mut App) {
    stores.hermes_admin.update(cx, |a, cx| {
        // A connection list that failed is asked again on showing the tab.
        if a.connections.is_none() && a.connections_failed() {
            a.refresh_connections(cx);
        }
        if a.agent.section.is_some() {
            a.refresh_agent_settings(cx);
        }
    });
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
                        settings_row(
                            None,
                            l.desktop_hermes_settings_read_failed(),
                            None,
                            again,
                            cx,
                        )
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
    // What every control below sends is good only for the connection and
    // profile it was drawn under (`change_agent_setting` checks).
    let drawn = stores.hermes_admin.read(cx).opened();
    let sender = Sender {
        stores: stores.clone(),
        drawn: drawn.clone(),
    };
    let applies = Some(SharedString::from(
        l.desktop_hermes_settings_applies_to_new_chats(),
    ));
    let model = model_rows(stores, fields, s, &drawn, l, window, cx);
    let mut chat = vec![];
    if let Some(f) = s.field(keys::PERSONALITY) {
        let choices = f
            .choices
            .iter()
            .map(|c| Choice::new(c.clone(), personality_label(c, l)))
            .collect();
        chat.push(choice_row(
            &drawn,
            s,
            editable(stores, &f.key, cx),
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
            &drawn,
            s,
            editable(stores, &f.key, cx),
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
            &sender,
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
            &drawn,
            s,
            editable(stores, &f.key, cx),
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
            &drawn,
            s,
            editable(stores, &f.key, cx),
            f,
            l.desktop_hermes_approval_mode(),
            Some(l.desktop_hermes_approval_mode_help()),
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
            editable(stores, &f.key, cx),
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
        safety.extend(command_rows(&sender, fields, s, f, &input, l, cx));
    }
    if let Some(f) = s.field(keys::REDACT_SECRETS) {
        safety.push(toggle_row(
            &sender,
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
            &sender,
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
            &sender,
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
            editable(stores, &f.key, cx),
            f,
            l.desktop_hermes_auto_archive_after(),
            None,
            &input,
            unit,
            l,
            cx,
        ));
    }

    let fallbacks = super::hermes_fallbacks::fallback_section(stores, &drawn, l, cx);
    vec![
        settings_section(
            l.desktop_hermes_settings_model(),
            applies.clone(),
            model,
            cx,
        )
        .into_any_element(),
    ]
    .into_iter()
    .chain(fallbacks)
    .chain([
        settings_section(l.desktop_hermes_settings_chat(), applies.clone(), chat, cx)
            .into_any_element(),
        settings_section(l.desktop_hermes_settings_safety(), applies, safety, cx)
            .into_any_element(),
        settings_section(l.desktop_hermes_settings_archiving(), None, archiving, cx)
            .into_any_element(),
    ])
    .collect()
}

/// The Model section's rows: the default model, then its context length,
/// reasoning effort (unless the default model says it takes none) and
/// speed (where it offers a faster tier).
fn model_rows(
    stores: &Stores,
    fields: &Entity<AgentFields>,
    s: &AgentSettings,
    drawn: &Opened,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> Vec<AnyElement> {
    let model = stores.hermes_admin.read(cx).model.clone();
    // The rows that depend on the model follow the default the gateway
    // confirmed, not a pick still out.
    let offered = model.verified_option().cloned();
    let mut rows = vec![];
    rows.extend(super::hermes_model::default_model_row(stores, drawn, l, cx));
    rows.extend(super::hermes_tasks::stale_tasks_row(stores, drawn, l, cx));
    if let Some(f) = s.field(keys::CONTEXT_LENGTH) {
        let input = fields.read(cx).context.clone();
        let title = l.desktop_hermes_context_length();
        let help = match (f.value.number, model.detected()) {
            (Some(0), Some(size)) => l.desktop_hermes_context_detected(
                &crate::views::hermes_context_sheet::grouped_number(size, l.locale()),
            ),
            (Some(0), None) => l.desktop_effort_automatic(),
            _ => l.desktop_hermes_context_length_help(),
        };
        rows.push(number_row(
            s,
            editable(stores, &f.key, cx),
            f,
            title,
            Some(help),
            &input,
            String::new(),
            l,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::REASONING_EFFORT)
        && takes_reasoning(offered.as_ref())
    {
        let choices = f
            .choices
            .iter()
            .filter(|c| !c.is_empty())
            .map(|c| Choice::new(c.clone(), effort_label(c, l)))
            .collect();
        // Never set, Hermes uses medium: shown as such.
        let mut shown = f.clone();
        if shown.value.text.as_deref() == Some("") {
            shown.value = agent::text("medium");
        }
        rows.push(choice_row(
            drawn,
            s,
            editable(stores, &f.key, cx),
            &shown,
            l.desktop_reasoning_effort(),
            Some(l.desktop_hermes_reasoning_default_help()),
            choices,
            l,
            window,
            cx,
        ));
    }
    if let Some(f) = s.field(keys::SERVICE_TIER)
        && offers_fast(offered.as_ref())
    {
        let choices = vec![
            Choice::new("", l.desktop_hermes_speed_standard()),
            Choice::new("fast", l.desktop_hermes_speed_fast()),
        ];
        // `normal` is the standard tier by another name; any other tier
        // is shown as it is stored.
        let mut shown = f.clone();
        if shown.value.text.as_deref() == Some("normal") {
            shown.value = agent::text("");
        }
        rows.push(choice_row(
            drawn,
            s,
            editable(stores, &f.key, cx),
            &shown,
            l.desktop_hermes_speed(),
            Some(l.desktop_hermes_speed_help()),
            choices,
            l,
            window,
            cx,
        ));
    }
    rows.extend(super::hermes_tasks::tasks_row(stores, drawn, l, cx));
    rows
}

/// Whether `key`'s control is enabled: what its send asks
/// ([`HermesAdminStore::can_change_agent_setting`]).
///
/// [`HermesAdminStore::can_change_agent_setting`]: crate::stores::hermes_admin::HermesAdminStore::can_change_agent_setting
fn editable(stores: &Stores, key: &str, cx: &App) -> bool {
    stores.hermes_admin.read(cx).can_change_agent_setting(key)
}

/// Whether the default model takes a reasoning effort: yes unless the
/// gateway says it takes none (as the composer decides).
pub fn takes_reasoning(model: Option<&conduit_protocol::HermesGatewayModelOptionDto>) -> bool {
    model.and_then(|o| o.reasoning) != Some(false)
}

/// Whether the default model offers a faster tier: only when the gateway
/// says so.
pub fn offers_fast(model: Option<&conduit_protocol::HermesGatewayModelOptionDto>) -> bool {
    model.is_some_and(|o| o.fast)
}

/// A reasoning effort's name.
pub(super) fn effort_label(effort: &str, l: &L10n) -> String {
    match effort {
        "none" => l.reasoning_effort_none(),
        "minimal" => l.reasoning_effort_minimal(),
        "low" => l.reasoning_effort_low(),
        "medium" => l.reasoning_effort_medium(),
        "high" => l.reasoning_effort_high(),
        "xhigh" => l.reasoning_effort_extra_high(),
        "max" => l.reasoning_effort_maximum(),
        "ultra" => l.desktop_reasoning_effort_ultra(),
        other => other.to_string(),
    }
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
    drawn: &Opened,
    s: &AgentSettings,
    editable: bool,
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
        &format!("{MENU_PREFIX}{}:{}", drawn.agent_epoch(), f.key),
        &title,
        choices,
        &selected,
        !editable,
        window,
        cx,
    );
    settings_row(
        None,
        title.clone(),
        subtitle(s, &f.key, &title, help, l),
        control,
        cx,
    )
    .into_any_element()
}

fn toggle_row(
    sender: &Sender,
    s: &AgentSettings,
    f: &Field,
    title: String,
    help: Option<String>,
    l: &L10n,
    cx: &mut App,
) -> AnyElement {
    let on = f.value.flag.unwrap_or(false);
    let (sender, key, seen) = (sender.clone(), f.key.clone(), f.value.clone());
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
            confirm_then_change(&sender, &key, next, seen.clone(), spec, window, cx);
        } else {
            change(&sender.stores, &sender.drawn, &key, next, seen.clone(), cx);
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
    settings_row(
        None,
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
    editable: bool,
    f: &Field,
    title: String,
    help: Option<String>,
    input: &Entity<InputState>,
    unit: String,
    l: &L10n,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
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
                .child(bare_input(input, title.clone(), t.metrics.control).disabled(!editable)),
        )
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(unit)),
        );
    settings_row(
        None,
        title.clone(),
        subtitle(s, &f.key, &title, help, l),
        field,
        cx,
    )
    .into_any_element()
}

fn command_rows(
    sender: &Sender,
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
        settings_row(
            None,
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
        let (sender, seen, list, command_) = (
            sender.clone(),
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
                &sender.stores,
                &sender.drawn,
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
            .debug_selector(|| "hermes-command-add-row".into())
            .px(px(12.))
            .py(px(8.))
            .flex()
            .items_center()
            .gap(px(8.))
            .child(
                field_frame(false, t.metrics.control_height, cx)
                    .debug_selector(|| "hermes-command-field".into())
                    .flex_1()
                    .when(!editable, |d| d.opacity(0.45))
                    .child(
                        bare_input(input, l.desktop_hermes_add_command(), t.metrics.control)
                            .disabled(!editable),
                    ),
            )
            .child(add)
            .into_any_element(),
    );
    rows
}

/// A pop-up's pick ([`MENU_PREFIX`]`<epoch>:<key>`): the epoch is the one
/// the pop-up was drawn under.
pub fn choose(stores: &Stores, menu: &str, chosen: &str, window: &mut Window, cx: &mut App) {
    let Some((epoch, key)) = menu
        .split_once(':')
        .and_then(|(e, k)| Some((e.parse::<u64>().ok()?, k)))
    else {
        return;
    };
    let drawn = stores.hermes_admin.read(cx).opened().drawn_at(epoch);
    let Some(f) = stores.hermes_admin.read(cx).agent.field(key).cloned() else {
        return;
    };
    if f.value.text.as_deref() == Some(chosen) && !f.value.unreadable {
        return;
    }
    let next = agent::text(chosen);
    if key == keys::APPROVAL_MODE && chosen == "off" {
        let l = cx.l10n().clone();
        let sender = Sender {
            stores: stores.clone(),
            drawn,
        };
        confirm_then_change(
            &sender,
            key,
            next,
            f.value,
            approvals_off_sheet(&l),
            window,
            cx,
        );
    } else {
        change(stores, &drawn, key, next, f.value, cx);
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

/// Changes `key` from `seen` to `value`, for the connection and profile
/// the control was drawn (or typed, or asked) under: the store refuses it
/// once another is in use. Every change the pane sends comes through here.
fn change(
    stores: &Stores,
    drawn: &Opened,
    key: &str,
    value: HermesSettingValueDto,
    seen: HermesSettingValueDto,
    cx: &mut App,
) -> bool {
    stores.hermes_admin.update(cx, |a, cx| {
        a.change_agent_setting(drawn, key, value, seen, cx)
    })
}

/// Asks `spec` first; on Yes, changes `key` for the connection in use when
/// it was asked, and nothing once another is in use. Cancel changes
/// nothing.
fn confirm_then_change(
    sender: &Sender,
    key: &str,
    value: HermesSettingValueDto,
    seen: HermesSettingValueDto,
    spec: SheetSpec,
    window: &mut Window,
    cx: &mut App,
) {
    let ask = present_sheet(window, spec, cx);
    let (sender, key) = (sender.clone(), key.to_string());
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        cx.update(|cx| {
            change(&sender.stores, &sender.drawn, &key, value, seen, cx);
        });
    })
    .detach();
}

/// Adds `typed` to the always-allowed commands as last drawn (`drawn`),
/// sending the whole list. Whether it was sent.
fn add_command(
    stores: &Stores,
    opened: &Opened,
    typed: &str,
    drawn: HermesSettingValueDto,
    cx: &mut App,
) -> bool {
    let list = drawn.items.clone().unwrap_or_default();
    if let Some(notice) = agent::command_problem(&list, typed) {
        stores.hermes_admin.update(cx, |a, cx| {
            a.refuse_agent_typed(keys::ALLOWED_COMMANDS, notice, cx)
        });
        return false;
    }
    let mut next = list;
    next.push(typed.to_string());
    change(
        stores,
        opened,
        keys::ALLOWED_COMMANDS,
        agent::items(next),
        drawn,
        cx,
    )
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

    /// `settings(300)` with the always-allowed commands `list`.
    fn with_commands(list: &[&str]) -> HermesSettingsDto {
        let mut s = settings(300);
        s.settings.push(HermesSettingDto {
            key: keys::ALLOWED_COMMANDS.into(),
            value: agent::items(list.iter().map(|c| c.to_string()).collect()),
            choices: vec![],
        });
        s
    }

    /// A gateway whose settings read `settings(timeout)` for the connection
    /// in use, and whose changes are made.
    fn setup(cx: &mut TestAppContext) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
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

    /// A pop-up pick, from a pop-up drawn now.
    fn pick(stores: &Stores, key: &str, value: &str, window: &mut Window, cx: &mut App) {
        let epoch = stores.hermes_admin.read(cx).agent_epoch();
        choose(stores, &format!("{epoch}:{key}"), value, window, cx);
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
        let (daemon, stores) = setup(cx);
        let held = daemon.hold::<methods::HermesGatewaySettingsSet>();
        cx.update(|cx| {
            change(
                &stores,
                &stores.hermes_admin.read(cx).opened(),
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
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| pick(&stores, keys::APPROVAL_MODE, "off", window, cx));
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
        vcx.update(|window, cx| pick(&stores, keys::APPROVAL_MODE, "off", window, cx));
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
        vcx.update(|window, cx| pick(&stores, keys::APPROVAL_MODE, "manual", window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesGatewaySettingsSet>().len(), 2);
    }

    /// A change the gateway didn't keep leaves the settings read-only;
    /// Refresh reads them again and lets them change.
    #[gpui_kit::test]
    fn refresh_lifts_read_only_after_a_change_not_stored(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        daemon.returns::<methods::HermesStatus>(Default::default());
        daemon.once::<methods::HermesGatewaySettingsSet>(Ok(HermesSettingChange {
            outcome: HermesSettingOutcome::Refused,
            reason: Some(conduit_protocol::HermesSettingReason::NotStored),
            setting: None,
        }));
        cx.update(|cx| {
            change(
                &stores,
                &stores.hermes_admin.read(cx).opened(),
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

    fn fields_in_window<'a>(
        stores: &Stores,
        cx: &'a mut TestAppContext,
    ) -> (Entity<AgentFields>, &'a mut gpui_kit::VisualTestContext) {
        let vcx = cx.add_empty_window();
        let stores = stores.clone();
        let fields = vcx.update(|window, cx| cx.new(|cx| AgentFields::new(stores, window, cx)));
        (fields, vcx)
    }

    /// What the pane does on each draw: the fields follow the store.
    fn draw(stores: &Stores, fields: &Entity<AgentFields>, vcx: &mut gpui_kit::VisualTestContext) {
        vcx.update(|window, cx| {
            let s = stores.hermes_admin.read(cx).agent.clone();
            fields.update(cx, |f, cx| f.sync(&s, window, cx));
        });
    }

    fn typed(
        input: &Entity<InputState>,
        text: &str,
        end: Option<InputEvent>,
        vcx: &mut gpui_kit::VisualTestContext,
    ) {
        vcx.update(|window, cx| {
            input.update(cx, |i, cx| {
                i.set_value(text.to_string(), window, cx);
                cx.emit(InputEvent::Change);
                if let Some(end) = end {
                    cx.emit(end);
                }
            })
        });
        vcx.run_until_parked();
    }

    const RETURN: InputEvent = InputEvent::PressEnter {
        secondary: false,
        shift: false,
    };

    /// A number is sent against the value the field showed when typing
    /// began, even when a read lands meanwhile: the gateway then refuses it
    /// as changed elsewhere rather than it overwriting a value never seen.
    #[gpui_kit::test]
    fn a_number_is_sent_against_the_value_shown_when_typing_began(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let timeout = fields.read_with(vcx, |f, _| f.timeout.clone());
        assert_eq!(timeout.read_with(vcx, |i, _| i.value().to_string()), "300");
        typed(&timeout, "60", None, vcx);
        // Changed elsewhere to 120; read and drawn while 60 is being typed.
        daemon.returns::<methods::HermesGatewaySettingsGet>(settings(120));
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.refresh_agent_settings(cx));
        vcx.run_until_parked();
        draw(&stores, &fields, vcx);
        assert_eq!(
            timeout.read_with(vcx, |i, _| i.value().to_string()),
            "60",
            "the typing was kept"
        );
        typed(&timeout, "60", Some(RETURN), vcx);
        let sent = daemon.calls::<methods::HermesGatewaySettingsSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["value"]["number"], 60);
        assert_eq!(
            sent[0]["seen"]["number"], 300,
            "sent against a value the user never saw"
        );
    }

    /// What is typed while the setting's change is out sends nothing, and
    /// the field ends on the store's value.
    #[gpui_kit::test]
    fn typing_during_a_change_sends_nothing_and_ends_on_the_saved_value(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let timeout = fields.read_with(vcx, |f, _| f.timeout.clone());
        let held = daemon.hold::<methods::HermesGatewaySettingsSet>();
        typed(&timeout, "60", Some(RETURN), vcx);
        draw(&stores, &fields, vcx);
        typed(&timeout, "90", Some(RETURN), vcx);
        drop(held);
        vcx.run_until_parked();
        draw(&stores, &fields, vcx);
        assert_eq!(daemon.calls::<methods::HermesGatewaySettingsSet>().len(), 1);
        assert_eq!(timeout.read_with(vcx, |i, _| i.value().to_string()), "60");
    }

    /// A number's problem belongs to what was typed: correcting it back to
    /// the value shown clears it, with nothing sent.
    #[gpui_kit::test]
    fn a_number_corrected_back_to_the_value_shown_clears_its_problem(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let timeout = fields.read_with(vcx, |f, _| f.timeout.clone());
        typed(&timeout, "0", Some(RETURN), vcx);
        assert_eq!(
            stores
                .hermes_admin
                .read_with(vcx, |a, _| a.agent.notice(keys::APPROVAL_TIMEOUT).cloned()),
            Some(Notice::OutOfRange { min: 1, max: 3600 })
        );
        typed(&timeout, "300", Some(RETURN), vcx);
        assert_eq!(
            stores
                .hermes_admin
                .read_with(vcx, |a, _| a.agent.notice(keys::APPROVAL_TIMEOUT).cloned()),
            None
        );
        assert!(
            daemon
                .calls::<methods::HermesGatewaySettingsSet>()
                .is_empty()
        );
    }

    /// A command added is sent with the list as last drawn, even when a
    /// read landed since.
    #[gpui_kit::test]
    fn a_command_is_added_to_the_list_as_drawn(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let with = |list: &[&str]| {
            let mut s = settings(300);
            s.settings.push(HermesSettingDto {
                key: keys::ALLOWED_COMMANDS.into(),
                value: agent::items(list.iter().map(|c| c.to_string()).collect()),
                choices: vec![],
            });
            s
        };
        daemon.returns::<methods::HermesGatewaySettingsGet>(with(&["ls"]));
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.refresh_agent_settings(cx));
        vcx.run_until_parked();
        draw(&stores, &fields, vcx);
        // A read lands with another command, not drawn yet.
        daemon.returns::<methods::HermesGatewaySettingsGet>(with(&["ls", "pwd"]));
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.refresh_agent_settings(cx));
        vcx.run_until_parked();
        let command = fields.read_with(vcx, |f, _| f.command.clone());
        typed(&command, "git status", Some(RETURN), vcx);
        let sent = daemon.calls::<methods::HermesGatewaySettingsSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["seen"]["items"], serde_json::json!(["ls"]));
        assert_eq!(
            sent[0]["value"]["items"],
            serde_json::json!(["ls", "git status"])
        );
    }

    /// The pane's sections drawn `width` wide.
    struct Drawn {
        stores: Stores,
        fields: Entity<AgentFields>,
        width: f32,
    }

    impl Render for Drawn {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let l = cx.l10n().clone();
            div().w(px(self.width)).flex().flex_col().children(sections(
                &self.stores,
                &self.fields,
                &l,
                window,
                cx,
            ))
        }
    }

    /// The field a command is typed into takes the add row's width beside
    /// its button, at a narrow and a wide pane.
    #[gpui_kit::test]
    fn the_command_field_takes_the_rows_width(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        daemon.returns::<methods::HermesGatewaySettingsGet>(with_commands(&["ls"]));
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_agent_settings(cx));
        cx.run_until_parked();
        for width in [480., 650.] {
            let stores_ = stores.clone();
            let (_, vcx) = cx.add_window_view(|window, cx| {
                let fields = cx.new(|cx| AgentFields::new(stores_.clone(), window, cx));
                Drawn {
                    stores: stores_,
                    fields,
                    width,
                }
            });
            vcx.run_until_parked();
            let row = vcx
                .debug_bounds("hermes-command-add-row")
                .expect("add row drawn");
            let field = vcx
                .debug_bounds("hermes-command-field")
                .expect("field drawn");
            // Inside the row's padding (12 each side) and gap (8), the field
            // gets what the button leaves, at least half the row.
            let inner = row.size.width - px(32.);
            assert!(
                field.size.width >= inner / 2.,
                "at {width}: field {:?} of row {:?}",
                field.size.width,
                row.size.width
            );
        }
    }

    /// The connection in use as `list` names it, on another profile.
    fn on_profile(active: &str, profile: &str) -> HermesConnections {
        let mut l = list(active);
        for c in &mut l.connections {
            c.desktop_profile = profile.into();
        }
        l
    }

    /// A Yes is good only for the connection and profile it was asked on:
    /// one given after another profile of the same connection came into
    /// use sends nothing.
    #[gpui_kit::test]
    fn a_yes_after_a_profile_change_changes_nothing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        vcx.update(|window, cx| pick(&stores, keys::APPROVAL_MODE, "off", window, cx));
        vcx.run_until_parked();
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(on_profile("a", "research"), cx)
        });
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

    /// A number typed under one profile is dropped, unsent, when another
    /// comes into use; the field shows the new profile's value.
    #[gpui_kit::test]
    fn a_number_typed_before_a_profile_change_is_dropped(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let timeout = fields.read_with(vcx, |f, _| f.timeout.clone());
        typed(&timeout, "60", None, vcx);
        daemon.returns::<methods::HermesGatewaySettingsGet>(settings(120));
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(on_profile("a", "research"), cx)
        });
        vcx.run_until_parked();
        draw(&stores, &fields, vcx);
        // Return, with nothing typed since the switch.
        vcx.update(|_, cx| timeout.update(cx, |_, cx| cx.emit(RETURN)));
        vcx.run_until_parked();
        draw(&stores, &fields, vcx);
        assert!(
            daemon
                .calls::<methods::HermesGatewaySettingsSet>()
                .is_empty()
        );
        assert_eq!(timeout.read_with(vcx, |i, _| i.value().to_string()), "120");
    }

    /// What a control sends is good only for the profile it was drawn
    /// under: a command added, and a switch flipped, from a pane drawn
    /// before another profile came into use send nothing.
    #[gpui_kit::test]
    fn controls_drawn_before_a_profile_change_send_nothing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        daemon.returns::<methods::HermesGatewaySettingsGet>(with_commands(&["ls"]));
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_agent_settings(cx));
        cx.run_until_parked();
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let sets = || daemon.calls::<methods::HermesGatewaySettingsSet>();
        // Under the profile it was drawn for, an add is sent.
        let command = fields.read_with(vcx, |f, _| f.command.clone());
        typed(&command, "pwd", Some(RETURN), vcx);
        assert_eq!(sets().len(), 1, "an add on the profile drawn was not sent");
        assert_eq!(
            sets()[0]["value"]["items"],
            serde_json::json!(["ls", "pwd"])
        );
        draw(&stores, &fields, vcx);

        let drawn = stores.hermes_admin.read_with(vcx, |a, _| a.opened());
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(on_profile("a", "research"), cx)
        });
        vcx.run_until_parked();
        // Enter in the command field before the pane draws again.
        typed(&command, "git status", Some(RETURN), vcx);
        // A switch drawn before the change, clicked after it.
        vcx.update(|_, cx| {
            change(
                &stores,
                &drawn,
                keys::CHECKPOINTS,
                agent::flag(true),
                agent::flag(false),
                cx,
            );
        });
        vcx.run_until_parked();
        assert_eq!(
            sets().len(),
            1,
            "a control drawn for the profile before sent"
        );
    }

    /// A number field drawn for one profile starts no edit once another is
    /// in use, even before the pane draws again: nothing is sent.
    #[gpui_kit::test]
    fn a_key_in_a_field_drawn_for_the_profile_before_starts_no_edit(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (fields, vcx) = fields_in_window(&stores, cx);
        draw(&stores, &fields, vcx);
        let timeout = fields.read_with(vcx, |f, _| f.timeout.clone());
        // Another profile, also at 300, read but not drawn yet.
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(on_profile("a", "research"), cx)
        });
        vcx.run_until_parked();
        typed(&timeout, "60", Some(RETURN), vcx);
        assert!(
            daemon
                .calls::<methods::HermesGatewaySettingsSet>()
                .is_empty()
        );
    }

    #[test]
    fn the_model_rows_follow_what_the_default_model_offers() {
        let model =
            |reasoning: Option<bool>, fast: bool| conduit_protocol::HermesGatewayModelOptionDto {
                choice: conduit_protocol::HermesGatewayModelChoiceDto {
                    provider: "custom".into(),
                    model: "demo-model".into(),
                },
                name: "Demo Model".into(),
                provider_name: "custom".into(),
                reasoning,
                fast,
            };
        // Reasoning effort shows unless the model says it takes none, also
        // when the gateway says nothing of it or doesn't offer the model.
        assert!(takes_reasoning(None));
        assert!(takes_reasoning(Some(&model(None, false))));
        assert!(takes_reasoning(Some(&model(Some(true), false))));
        assert!(!takes_reasoning(Some(&model(Some(false), false))));
        // Speed shows only for a model that offers a faster tier.
        assert!(!offers_fast(None));
        assert!(!offers_fast(Some(&model(Some(true), false))));
        assert!(offers_fast(Some(&model(None, true))));
    }

    /// A Yes given after another connection came into use changes nothing.
    #[gpui_kit::test]
    fn a_yes_after_a_switch_changes_nothing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        vcx.update(|window, cx| pick(&stores, keys::APPROVAL_MODE, "off", window, cx));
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

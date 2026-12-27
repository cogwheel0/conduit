//! Settings › Hermes Agent › Fallback Models: the models a Hermes gateway
//! tries, in order, when its default model fails.
//!
//! Each row's menu moves it up or down or removes it, and Add Fallback
//! Model… adds one at the end through the Default Model's picker. Every
//! change sends the whole list, by place; what the list holds and when it
//! can change is [`crate::stores::hermes_fallbacks`]'s.

use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::views::settings::settings_section;
use conduit_protocol::HermesGatewayModelChoiceDto;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, SharedString, div, px};

use crate::actions::SettingsChoice;
use crate::l10n::L10n;
use crate::stores::Stores;
use crate::stores::hermes_admin::Opened;
use crate::stores::hermes_agent_settings::Section;
use crate::stores::hermes_fallbacks::{FALLBACK_LIMIT, FallbackEdit};

use super::controls;

/// A row menu's pick: `hermes-fallback:<epoch>`, the value
/// `<action>\u{1f}<place>\u{1f}<provider>\u{1f}<model>` (the row as drawn).
pub const MENU_PREFIX: &str = "hermes-fallback:";

const SEP: char = '\u{1f}';

/// The section, once the list was read on a Desktop Gateway; none on an API
/// server and while the first read is out.
pub fn fallback_section(
    stores: &Stores,
    drawn: &Opened,
    l: &L10n,
    cx: &mut App,
) -> Option<AnyElement> {
    let admin = stores.hermes_admin.read(cx);
    let list = admin.fallbacks.clone();
    let title = l.desktop_hermes_fallback_models();
    let mut rows = vec![];
    match list.section {
        Some(Section::Ready) => {}
        Some(Section::Failed) => {
            let store = stores.hermes_admin.clone();
            let again = Button::new("hermes-fallbacks-again", l.desktop_try_again()).on_click(
                Rc::new(move |_, _, cx| store.update(cx, |a, cx| a.refresh_agent_settings(cx))),
            );
            rows.push(
                settings_row(
                    None,
                    title.clone(),
                    Some(l.desktop_hermes_settings_read_failed().into()),
                    again,
                    cx,
                )
                .into_any_element(),
            );
            return Some(settings_section(title, None, rows, cx).into_any_element());
        }
        _ => return None,
    }
    let options = admin.model.options();
    let names = |c: &HermesGatewayModelChoiceDto| fallback_label(c, options);
    if let Some(notice) = list.notice() {
        rows.push(controls::note_row(
            super::hermes_model::notice_text(notice, &title, l),
            cx,
        ));
    }
    let lines = fallback_lines(list.entries().len(), list.legacy());
    if lines.contains(&FallbackLine::Empty) {
        rows.push(controls::note_row(l.desktop_hermes_fallback_empty(), cx));
    }
    let epoch = drawn.agent_epoch();
    for (i, choice) in list.entries().iter().enumerate() {
        let label = names(choice);
        let items: Vec<Option<(String, FallbackEdit)>> =
            row_menu(i, choice, |edit| admin.can_edit_fallbacks(edit))
                .into_iter()
                .map(|item| {
                    item.map(|edit| {
                        let name = match edit {
                            FallbackEdit::MoveUp(..) => l.desktop_move_up(),
                            FallbackEdit::MoveDown(..) => l.desktop_move_down(),
                            _ => l.desktop_workspace_remove(),
                        };
                        (name, edit)
                    })
                })
                .collect();
        let menu = format!("{MENU_PREFIX}{epoch}");
        let menu_button = IconButton::new(
            ElementId::NamedInteger("hermes-fallback-menu".into(), i as u64),
            IconName::Ellipsis,
            l.desktop_more_actions_for(&label),
        )
        .tooltip(l.desktop_more_actions_for(&label))
        .disabled(items.is_empty())
        .on_click(Rc::new(move |_, window, cx| {
            let mut native = NativeMenu::new();
            for item in &items {
                let Some((name, edit)) = item else {
                    native = native.separator();
                    continue;
                };
                native = native.menu(
                    name.clone(),
                    Box::new(SettingsChoice {
                        menu: menu.clone(),
                        value: menu_value(edit),
                    }),
                );
            }
            native.show(window.mouse_position(), window, cx);
        }));
        rows.push(
            settings_row(None, format!("{}. {label}", i + 1), None, menu_button, cx)
                .into_any_element(),
        );
    }
    for (i, line) in lines.into_iter().enumerate() {
        match line {
            // `note_row` is named by the place that calls it: one a line.
            FallbackLine::Legacy(legacy) => rows.push(
                div()
                    .id(("hermes-fallback-legacy", i))
                    .child(controls::note_row(
                        l.desktop_hermes_fallback_legacy(&names(legacy)),
                        cx,
                    ))
                    .into_any_element(),
            ),
            FallbackLine::Limit => rows.push(controls::note_row(
                l.desktop_hermes_fallback_limit(FALLBACK_LIMIT as i64),
                cx,
            )),
            FallbackLine::Empty => {}
        }
    }
    let can_add = admin
        .model
        .options()
        .iter()
        .any(|o| admin.can_edit_fallbacks(&FallbackEdit::Add(o.choice.clone())));
    let (stores_, drawn_) = (stores.clone(), drawn.clone());
    let add = Button::new("hermes-fallback-add", l.desktop_hermes_add_fallback())
        .icon(IconName::Plus)
        .disabled(!can_add)
        .on_click(Rc::new(move |_, window, cx| {
            super::hermes_model::open_fallback_picker(&stores_, &drawn_, window, cx)
        }));
    rows.push(
        div()
            .px(px(12.))
            .py(px(8.))
            .flex()
            .justify_end()
            .child(add)
            .into_any_element(),
    );
    Some(
        settings_section(
            title,
            Some(SharedString::from(l.desktop_hermes_fallback_help())),
            rows,
            cx,
        )
        .into_any_element(),
    )
}

/// Row `i`'s menu (`None` a separator): of Move Up, Move Down and Remove,
/// only what `can` says would be sent, with a separator before Remove only
/// when a move comes first.
fn row_menu(
    i: usize,
    choice: &HermesGatewayModelChoiceDto,
    can: impl Fn(&FallbackEdit) -> bool,
) -> Vec<Option<FallbackEdit>> {
    let mut items = vec![];
    for edit in [
        FallbackEdit::MoveUp(i, choice.clone()),
        FallbackEdit::MoveDown(i, choice.clone()),
        FallbackEdit::Remove(i, choice.clone()),
    ] {
        if !can(&edit) {
            continue;
        }
        if matches!(edit, FallbackEdit::Remove(..)) && !items.is_empty() {
            items.push(None);
        }
        items.push(Some(edit));
    }
    items
}

/// A line the section draws beside its rows.
#[derive(Clone, Debug, PartialEq)]
pub enum FallbackLine<'a> {
    /// This list holds nothing (said only of this list: an administrator's
    /// list isn't read here).
    Empty,
    /// A model Hermes also tries from its older setting.
    Legacy(&'a HermesGatewayModelChoiceDto),
    /// The list is full.
    Limit,
}

/// The lines under a list of `entries` models with the older setting's
/// `legacy` ones: the empty line only when nothing else is said, so it
/// never sits above a model Hermes also tries.
pub fn fallback_lines(
    entries: usize,
    legacy: &[HermesGatewayModelChoiceDto],
) -> Vec<FallbackLine<'_>> {
    let mut lines = vec![];
    if entries == 0 && legacy.is_empty() {
        lines.push(FallbackLine::Empty);
    }
    lines.extend(legacy.iter().map(FallbackLine::Legacy));
    if entries >= FALLBACK_LIMIT {
        lines.push(FallbackLine::Limit);
    }
    lines
}

/// A fallback model as its row (and the older entry's line) names it:
/// "name · provider name" when the gateway offers it, and "model · provider
/// name" when it doesn't, the provider's name taken from any model of it
/// the gateway offers (its id when none).
pub fn fallback_label(
    c: &HermesGatewayModelChoiceDto,
    options: &[conduit_protocol::HermesGatewayModelOptionDto],
) -> String {
    if let Some(o) = options.iter().find(|o| o.choice == *c) {
        return format!("{} · {}", o.name, o.provider_name);
    }
    let provider = options
        .iter()
        .find(|o| o.choice.provider == c.provider)
        .map_or(c.provider.as_str(), |o| o.provider_name.as_str());
    format!("{} · {provider}", c.model)
}

fn menu_value(edit: &FallbackEdit) -> String {
    let (action, i, c) = match edit {
        FallbackEdit::MoveUp(i, c) => ("up", i, c),
        FallbackEdit::MoveDown(i, c) => ("down", i, c),
        FallbackEdit::Remove(i, c) => ("remove", i, c),
        FallbackEdit::Add(_) => return String::new(),
    };
    format!("{action}{SEP}{i}{SEP}{}{SEP}{}", c.provider, c.model)
}

/// A row menu's pick (`<epoch>` after [`MENU_PREFIX`]): sent for the
/// connection and profile it was drawn under, and only if the row is still
/// where it was drawn ([`crate::stores::hermes_admin::HermesAdminStore::change_fallbacks`]).
pub fn choose(stores: &Stores, epoch: &str, value: &str, cx: &mut App) {
    let Ok(epoch) = epoch.parse::<u64>() else {
        return;
    };
    let mut parts = value.splitn(4, SEP);
    let (Some(action), Some(Ok(i)), Some(provider), Some(model)) = (
        parts.next(),
        parts.next().map(str::parse::<usize>),
        parts.next(),
        parts.next(),
    ) else {
        return;
    };
    let choice = HermesGatewayModelChoiceDto {
        provider: provider.to_string(),
        model: model.to_string(),
    };
    let edit = match action {
        "up" => FallbackEdit::MoveUp(i, choice),
        "down" => FallbackEdit::MoveDown(i, choice),
        "remove" => FallbackEdit::Remove(i, choice),
        _ => return,
    };
    let drawn = stores.hermes_admin.read(cx).opened().drawn_at(epoch);
    stores
        .hermes_admin
        .update(cx, |a, cx| a.change_fallbacks(&drawn, &edit, cx));
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        HermesConnections, HermesGatewayFallbacksChange, HermesGatewayFallbacksDto,
        HermesGatewayModelDto, HermesGatewayModelOptionDto, HermesSettingOutcome,
        HermesSettingReason, methods,
    };
    use gpui_kit::{Context, TestAppContext, Window};
    use serde_json::json;

    use super::*;
    use crate::l10n::ActiveL10n as _;
    use crate::stores::hermes_tasks::TaskEdit;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::settings::hermes_model::ModelPicker;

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

    fn c(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "harbor-labs".into(),
            model: model.into(),
        }
    }

    fn fallbacks(models: &[&str]) -> HermesGatewayFallbacksDto {
        HermesGatewayFallbacksDto {
            available: true,
            entries: models.iter().map(|m| c(m)).collect(),
            legacy: vec![],
        }
    }

    /// A gateway on `main` offering `main`, `a`, `b` and `d`, whose list is
    /// `a`, `b`; a change answers `answer`.
    fn setup(
        cx: &mut TestAppContext,
        name: &str,
        answer: HermesGatewayFallbacksChange,
    ) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = std::env::temp_dir().join(format!("conduit-{name}-{}", std::process::id()));
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesGatewaySettingsGet>(Default::default());
        let option = |m: &str| HermesGatewayModelOptionDto {
            choice: c(m),
            name: m.into(),
            provider_name: "Harbor Labs".into(),
            reasoning: None,
            fast: false,
        };
        daemon.returns::<methods::HermesGatewayModelGet>(HermesGatewayModelDto {
            available: true,
            current: Some(c("main")),
            options: ["main", "a", "b", "d"].into_iter().map(option).collect(),
            detected_context_length: None,
        });
        daemon.returns::<methods::HermesGatewayFallbacksGet>(fallbacks(&["a", "b"]));
        daemon.returns::<methods::HermesGatewayFallbacksSet>(answer);
        stores.hermes_admin.update(cx, |a, cx| {
            a.adopt_connections(list("a"), cx);
            a.refresh_agent_settings(cx);
        });
        cx.run_until_parked();
        (daemon, stores)
    }

    fn made(models: &[&str]) -> HermesGatewayFallbacksChange {
        HermesGatewayFallbacksChange {
            outcome: HermesSettingOutcome::Made,
            reason: None,
            current: Some(fallbacks(models)),
        }
    }

    /// A row's menu sends the whole list once, by place, for the
    /// connection it was drawn under; nothing for another connection or
    /// another profile of the same one.
    #[gpui_kit::test]
    fn an_edit_is_sent_once_for_the_connection_it_was_drawn_under(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx, "fallback-sent", made(&["b", "a"]));
        let drawn = stores.hermes_admin.read_with(cx, |a, _| a.opened());
        let epoch = drawn.agent_epoch().to_string();
        cx.update(|cx| {
            choose(
                &stores,
                &epoch,
                &format!("up{SEP}1{SEP}harbor-labs{SEP}b"),
                cx,
            )
        });
        cx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayFallbacksSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["rows"], json!([{"from": 1}, {"from": 0}]));
        assert_eq!(sent[0]["seen"][0]["model"], "a");
        assert_eq!(sent[0]["connection"], "0a1b2c3d:a");
        stores.hermes_admin.read_with(cx, |a, _| {
            assert_eq!(a.fallbacks.entries(), &[c("b"), c("a")]);
        });

        // Drawn under an older profile epoch, or another connection: none.
        cx.update(|cx| {
            choose(
                &stores,
                "0",
                &format!("remove{SEP}0{SEP}harbor-labs{SEP}b"),
                cx,
            )
        });
        stores
            .hermes_admin
            .update(cx, |a, cx| a.adopt_connections(list("b"), cx));
        cx.run_until_parked();
        assert!(!stores.hermes_admin.update(cx, |a, cx| a.change_fallbacks(
            &drawn,
            &FallbackEdit::Add(c("d")),
            cx
        )));
        assert_eq!(
            daemon.calls::<methods::HermesGatewayFallbacksSet>().len(),
            1
        );
    }

    /// An answer that comes after another connection came into use changes
    /// nothing of the list now shown.
    #[gpui_kit::test]
    fn an_answer_after_a_switch_changes_nothing(cx: &mut TestAppContext) {
        let (_daemon, stores) = setup(cx, "fallback-late", made(&["x", "y"]));
        stores.hermes_admin.update(cx, |a, cx| {
            let drawn = a.opened();
            assert!(a.change_fallbacks(&drawn, &FallbackEdit::Remove(0, c("a")), cx));
            a.adopt_connections(list("b"), cx);
        });
        cx.run_until_parked();
        stores.hermes_admin.read_with(cx, |a, _| {
            assert!(!a.fallbacks.entries().contains(&c("x")));
            assert!(!a.fallbacks.busy());
        });
    }

    /// A change the gateway didn't keep, of the fallback list, the default
    /// model or a background task, holds every row of the Model section
    /// (the default, context length, reasoning effort, speed, the list, the
    /// background tasks) until a read asked after it lands; the other
    /// sections keep their own rule. Each control is enabled exactly when
    /// its send would go.
    #[gpui_kit::test]
    fn not_stored_holds_every_row_of_the_model_section(cx: &mut TestAppContext) {
        use crate::stores::hermes_agent_settings::{self as agent, keys};
        let setting = |key: &str, value| conduit_protocol::HermesSettingDto {
            key: key.into(),
            value,
            choices: vec![],
        };
        let settings = conduit_protocol::HermesSettingsDto {
            available: true,
            settings: vec![
                setting(keys::CONTEXT_LENGTH, agent::number(0)),
                setting(keys::REASONING_EFFORT, agent::text("medium")),
                setting(keys::SERVICE_TIER, agent::text("")),
                setting(keys::PERSONALITY, agent::text("helpful")),
                setting(keys::APPROVAL_TIMEOUT, agent::number(60)),
                setting(keys::AUTO_ARCHIVE, agent::flag(false)),
            ],
        };
        let others = [
            keys::PERSONALITY,
            keys::APPROVAL_TIMEOUT,
            keys::AUTO_ARCHIVE,
        ];
        let model_not_stored: conduit_protocol::HermesGatewayModelChange =
            serde_json::from_value(json!({
                "outcome": "refused", "reason": "notStored",
                "current": {"provider": "harbor-labs", "model": "main"},
            }))
            .unwrap();
        let tasks: conduit_protocol::HermesGatewayTasksDto = serde_json::from_value(json!({
            "available": true,
            "tasks": [{"task": "vision", "onMainRoute": false, "route": {"choice": {"provider": "harbor-labs", "model": "a"}}}],
        }))
        .unwrap();
        let task_not_stored: conduit_protocol::HermesGatewayTasksChange =
            serde_json::from_value(json!({
                "outcome": "refused", "reason": "notStored", "current": tasks,
            }))
            .unwrap();
        let to_main = TaskEdit::Route {
            task: "vision".into(),
            seen: tasks.tasks[0].route.clone(),
            target: Default::default(),
        };
        for cause in ["fallbacks", "default", "task"] {
            let by_default = cause == "default";
            let (daemon, stores) = setup(
                cx,
                &format!("fallback-not-stored-{cause}"),
                HermesGatewayFallbacksChange {
                    outcome: HermesSettingOutcome::Refused,
                    reason: Some(HermesSettingReason::NotStored),
                    current: Some(fallbacks(&["a", "b"])),
                },
            );
            daemon.returns::<methods::HermesGatewaySettingsGet>(settings.clone());
            daemon.returns::<methods::HermesGatewayModelSet>(model_not_stored.clone());
            daemon.returns::<methods::HermesGatewayTasksGet>(tasks.clone());
            daemon.returns::<methods::HermesGatewayTasksSet>(task_not_stored.clone());
            stores
                .hermes_admin
                .update(cx, |a, cx| a.refresh_agent_settings(cx));
            cx.run_until_parked();
            let all_free = |a: &crate::stores::hermes_admin::HermesAdminStore| {
                a.can_change_model()
                    && a.can_edit_fallbacks(&FallbackEdit::Add(c("d")))
                    && a.can_edit_tasks(&to_main)
                    && a.can_edit_tasks(&a.tasks.use_main_for_all())
                    && keys::MODEL_SECTION
                        .iter()
                        .chain(&others)
                        .all(|k| a.can_change_agent_setting(k))
            };
            assert!(stores.hermes_admin.read_with(cx, |a, _| all_free(a)));

            stores.hermes_admin.update(cx, |a, cx| {
                let drawn = a.opened();
                match cause {
                    "default" => a
                        .change_default_model(&drawn, c("d"), Some(c("main")), false, cx)
                        .expect("sent")
                        .detach(),
                    "task" => a
                        .change_tasks(&drawn, &to_main, false, cx)
                        .expect("sent")
                        .detach(),
                    _ => assert!(a.change_fallbacks(&drawn, &FallbackEdit::Remove(0, c("a")), cx)),
                }
            });
            cx.run_until_parked();
            stores.hermes_admin.read_with(cx, |a, _| {
                assert!(a.model_section_read_only(), "{cause}");
                assert!(!a.can_change_model());
                assert!(!a.can_edit_fallbacks(&FallbackEdit::Add(c("d"))));
                assert!(!a.can_edit_tasks(&to_main), "{cause}");
                assert!(!a.can_edit_tasks(&a.tasks.use_main_for_all()), "{cause}");
                for key in keys::MODEL_SECTION {
                    assert!(
                        !a.can_change_agent_setting(key),
                        "{key}, by default: {by_default}"
                    );
                }
                for key in others {
                    assert!(
                        a.can_change_agent_setting(key),
                        "{key}, by default: {by_default}"
                    );
                }
            });
            // The send asks the same: nothing goes for a Model row.
            assert!(!stores.hermes_admin.update(cx, |a, cx| {
                let drawn = a.opened();
                a.change_agent_setting(
                    &drawn,
                    keys::CONTEXT_LENGTH,
                    agent::number(8192),
                    agent::number(0),
                    cx,
                )
            }));
            cx.run_until_parked();
            assert!(
                daemon
                    .calls::<methods::HermesGatewaySettingsSet>()
                    .is_empty()
            );

            stores.hermes_admin.update(cx, |a, cx| a.refresh_shown(cx));
            cx.run_until_parked();
            assert!(stores.hermes_admin.read_with(cx, |a, _| all_free(a)));
        }
    }

    /// A row's menu offers only the moves the row can make, then Remove,
    /// with a separator between them only when there is a move.
    #[test]
    fn a_rows_menu_offers_its_moves_then_remove() {
        use crate::stores::hermes_fallbacks::FallbackModels;
        let read = |models: &[&str]| {
            let mut s = FallbackModels::default();
            let t = s.ask_read();
            assert!(s.answer_read(t, Ok(fallbacks(models))));
            s
        };
        let menu = |s: &FallbackModels, i: usize| -> Vec<&'static str> {
            let choice = s.entries()[i].clone();
            row_menu(i, &choice, |e| {
                s.rows_for(e, Some(&c("main")), false, false).is_some()
            })
            .into_iter()
            .map(|item| match item {
                None => "—",
                Some(FallbackEdit::MoveUp(..)) => "up",
                Some(FallbackEdit::MoveDown(..)) => "down",
                Some(_) => "remove",
            })
            .collect()
        };
        let three = read(&["a", "b", "c"]);
        assert_eq!(menu(&three, 0), ["down", "—", "remove"]);
        assert_eq!(menu(&three, 1), ["up", "down", "—", "remove"]);
        assert_eq!(menu(&three, 2), ["up", "—", "remove"]);
        assert_eq!(menu(&read(&["a"]), 0), ["remove"]);
    }

    /// While any change of the Model section is out (the default model,
    /// the fallback list, a background task, or one of its settings), no
    /// other control of the section sends; the other sections still do.
    /// Once it ends, every control is free again.
    #[gpui_kit::test]
    fn a_change_out_holds_every_other_control_of_the_model_section(cx: &mut TestAppContext) {
        use crate::stores::hermes_agent_settings::{self as agent, keys};
        let setting = |key: &str, value| conduit_protocol::HermesSettingDto {
            key: key.into(),
            value,
            choices: vec![],
        };
        let settings = conduit_protocol::HermesSettingsDto {
            available: true,
            settings: vec![
                setting(keys::CONTEXT_LENGTH, agent::number(0)),
                setting(keys::REASONING_EFFORT, agent::text("medium")),
                setting(keys::PERSONALITY, agent::text("helpful")),
            ],
        };
        let tasks: conduit_protocol::HermesGatewayTasksDto = serde_json::from_value(json!({
            "available": true,
            "tasks": [{"task": "vision", "onMainRoute": false, "route": {"choice": {"provider": "harbor-labs", "model": "a"}}}],
        }))
        .unwrap();
        let to_main = TaskEdit::Route {
            task: "vision".into(),
            seen: tasks.tasks[0].route.clone(),
            target: Default::default(),
        };
        for cause in ["default", "fallbacks", "task", "context"] {
            let (daemon, stores) = setup(cx, &format!("section-busy-{cause}"), made(&["b", "a"]));
            daemon.returns::<methods::HermesGatewaySettingsGet>(settings.clone());
            daemon.returns::<methods::HermesGatewayTasksGet>(tasks.clone());
            stores
                .hermes_admin
                .update(cx, |a, cx| a.refresh_agent_settings(cx));
            cx.run_until_parked();
            // Each control, by kind; the one whose change is out is skipped.
            let free = |a: &crate::stores::hermes_admin::HermesAdminStore, skip: &str| {
                let mut said = vec![];
                if skip != "default" {
                    said.push(("default", a.can_change_model()));
                }
                if skip != "fallbacks" {
                    said.push((
                        "fallbacks add",
                        a.can_edit_fallbacks(&FallbackEdit::Add(c("d"))),
                    ));
                    said.push((
                        "fallbacks move",
                        a.can_edit_fallbacks(&FallbackEdit::MoveUp(1, c("b"))),
                    ));
                }
                if skip != "task" {
                    said.push(("task", a.can_edit_tasks(&to_main)));
                    said.push(("reset", a.can_edit_tasks(&a.tasks.use_main_for_all())));
                }
                if skip != "context" {
                    said.push(("context", a.can_change_agent_setting(keys::CONTEXT_LENGTH)));
                }
                said.push(("effort", a.can_change_agent_setting(keys::REASONING_EFFORT)));
                said
            };
            assert!(
                stores
                    .hermes_admin
                    .read_with(cx, |a, _| free(a, ""))
                    .iter()
                    .all(|(_, f)| *f),
                "{cause}: not all free before"
            );
            let holds: Vec<Box<dyn std::any::Any>> = vec![
                Box::new(daemon.hold::<methods::HermesGatewayModelSet>()),
                Box::new(daemon.hold::<methods::HermesGatewayFallbacksSet>()),
                Box::new(daemon.hold::<methods::HermesGatewayTasksSet>()),
                Box::new(daemon.hold::<methods::HermesGatewaySettingsSet>()),
            ];
            stores.hermes_admin.update(cx, |a, cx| {
                let drawn = a.opened();
                match cause {
                    "default" => a
                        .change_default_model(&drawn, c("d"), Some(c("main")), false, cx)
                        .expect("sent")
                        .detach(),
                    "fallbacks" => {
                        assert!(a.change_fallbacks(&drawn, &FallbackEdit::Remove(0, c("a")), cx))
                    }
                    "task" => a
                        .change_tasks(&drawn, &to_main, false, cx)
                        .expect("sent")
                        .detach(),
                    _ => assert!(a.change_agent_setting(
                        &drawn,
                        keys::CONTEXT_LENGTH,
                        agent::number(8192),
                        agent::number(0),
                        cx
                    )),
                }
            });
            stores.hermes_admin.read_with(cx, |a, _| {
                for (control, f) in free(a, cause) {
                    assert!(!f, "{cause} out: {control} still free");
                }
                assert!(
                    a.can_change_agent_setting(keys::PERSONALITY),
                    "{cause}: Chat held"
                );
            });
            drop(holds);
            cx.run_until_parked();
        }
    }

    /// Add Fallback Model… offers neither the default nor a model listed,
    /// and a pick is added at the end.
    #[gpui_kit::test]
    fn the_picker_adds_a_model_not_listed_and_not_the_default(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx, "fallback-pick", made(&["a", "b", "d"]));
        let vcx = cx.add_empty_window();
        let picker = vcx.update(|window, cx| {
            let drawn = stores.hermes_admin.read(cx).opened();
            let parent = window.window_handle();
            cx.new(|cx| ModelPicker::for_fallback(stores.clone(), drawn, parent, window, cx))
        });
        let offered = stores.hermes_admin.read_with(vcx, |a, _| {
            crate::views::settings::hermes_model::fallback_offers(
                a.model.options().to_vec(),
                a.model.current(),
                a.fallbacks.entries(),
            )
        });
        assert_eq!(
            offered
                .iter()
                .map(|o| o.choice.model.as_str())
                .collect::<Vec<_>>(),
            ["d"]
        );
        picker.update(vcx, |p, cx| p.pick(c("d"), cx));
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayFallbacksSet>();
        assert_eq!(
            sent.single_rows(),
            json!([{"from": 0}, {"from": 1}, {"added": {"provider": "harbor-labs", "model": "d"}}])
        );
    }

    /// A row names its provider as the gateway does, also for a model the
    /// gateway doesn't offer (hand-written, or older).
    #[test]
    fn a_row_names_its_provider_also_when_its_model_is_not_offered() {
        let options = vec![HermesGatewayModelOptionDto {
            choice: c("kestrel-mini"),
            name: "Kestrel Mini".into(),
            provider_name: "Harbor Labs".into(),
            reasoning: None,
            fast: false,
        }];
        assert_eq!(
            fallback_label(&c("kestrel-mini"), &options),
            "Kestrel Mini · Harbor Labs"
        );
        assert_eq!(
            fallback_label(&c("kestrel-old"), &options),
            "kestrel-old · Harbor Labs"
        );
        let other = HermesGatewayModelChoiceDto {
            provider: "lumen-ai".into(),
            model: "lumen-7b".into(),
        };
        assert_eq!(fallback_label(&other, &options), "lumen-7b · lumen-ai");
    }

    /// VoiceOver finds every model of the older setting, not only the first.
    #[gpui_kit::test]
    fn each_older_model_has_its_own_line(cx: &mut TestAppContext) {
        struct Section(Stores);
        impl Render for Section {
            fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
                let drawn = self.0.hermes_admin.read(cx).opened();
                let l = cx.l10n().clone();
                div()
                    .size_full()
                    .children(fallback_section(&self.0, &drawn, &l, cx))
            }
        }
        let (daemon, stores) = setup(cx, "fallback-legacy", made(&["a"]));
        daemon.returns::<methods::HermesGatewayFallbacksGet>(HermesGatewayFallbacksDto {
            legacy: vec![c("kestrel-old"), c("lumen-old")],
            ..fallbacks(&["a"])
        });
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_agent_settings(cx));
        cx.run_until_parked();
        let (_, vcx) = cx.add_window_view(|_, _| Section(stores));
        let nodes = crate::views::test_nodes(vcx);
        let l = vcx.update(|_, cx| cx.l10n().clone());
        for model in ["kestrel-old", "lumen-old"] {
            let line = l.desktop_hermes_fallback_legacy(&format!("{model} · Harbor Labs"));
            let found = nodes.iter().filter(|(_, label)| *label == line).count();
            assert_eq!(found, 1, "{line}: {nodes:?}");
        }
    }

    /// The empty line is drawn only when nothing else is said: never above
    /// a model Hermes also tries from its older setting.
    #[test]
    fn the_empty_line_stands_alone() {
        let old = [c("lumen-reasoner")];
        assert_eq!(fallback_lines(0, &[]), vec![FallbackLine::Empty]);
        assert_eq!(fallback_lines(0, &old), vec![FallbackLine::Legacy(&old[0])]);
        assert_eq!(fallback_lines(2, &old), vec![FallbackLine::Legacy(&old[0])]);
        assert_eq!(
            fallback_lines(FALLBACK_LIMIT, &[]),
            vec![FallbackLine::Limit]
        );
    }

    trait SingleRows {
        fn single_rows(&self) -> serde_json::Value;
    }

    impl SingleRows for Vec<serde_json::Value> {
        fn single_rows(&self) -> serde_json::Value {
            assert_eq!(self.len(), 1);
            self[0]["rows"].clone()
        }
    }
}

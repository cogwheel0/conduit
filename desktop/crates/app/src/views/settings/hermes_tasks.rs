//! Settings › Hermes Agent › Model's **Background Tasks**: the models a
//! Hermes gateway uses for work beside the chat (titles, summaries,
//! pictures), in a sheet with one row per task.
//!
//! Each row's model and effort are saved when picked, one task at a time.
//! The gateway may hold a model for a confirmation: nothing is written, and
//! its own words are put as a question whose Yes sends the same pick again,
//! confirmed, for the same task, connection and profile. **Use Main Model
//! for All** asks first. What the sheet shows and when it can change is
//! [`crate::stores::hermes_tasks`]'s.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::Button;
use conduit_protocol::{HermesGatewayModelChoiceDto, HermesGatewayTaskDto, HermesTaskRouteDto};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, Context, SharedString, Subscription, Window, div, px};

use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_admin::Opened;
use crate::stores::hermes_agent_settings::Section;
use crate::stores::hermes_tasks::{TASK_EFFORTS, TaskEdit, TasksEnded, TasksNotice};
use crate::views::sheet::{self, SheetBody};

use super::controls::{Choice, popup, popup_menu, value};
use super::hermes_agent::effort_label;
use super::hermes_fallbacks::fallback_label;
use super::hermes_model::notice_text;

const WIDTH: f32 = 600.;

/// A task menu's pick: `hermes-task:<epoch>␝<task>␝<route drawn>`, the
/// value the route picked (each route as JSON).
pub const MENU_PREFIX: &str = "hermes-task:";

const SEP: char = '\u{1d}';

/// The Background Tasks row, last in the Model section, for a usable
/// Desktop Gateway; none for an API server.
pub fn tasks_row(stores: &Stores, drawn: &Opened, l: &L10n, cx: &mut App) -> Option<AnyElement> {
    let section = stores.hermes_admin.read(cx).tasks.section.clone();
    let title = l.desktop_hermes_background_tasks();
    let row = match section {
        Some(Section::Unavailable) => return None,
        None | Some(Section::Loading) => settings_row(
            Some(IconName::ListTodo),
            title,
            None,
            value(l.loading_short(), cx),
            cx,
        ),
        Some(Section::Failed) => {
            let store = stores.hermes_admin.clone();
            let again = Button::new("hermes-tasks-again", l.desktop_try_again()).on_click(Rc::new(
                move |_, _, cx| store.update(cx, |a, cx| a.refresh_agent_settings(cx)),
            ));
            settings_row(
                Some(IconName::ListTodo),
                title,
                Some(l.desktop_hermes_settings_read_failed().into()),
                again,
                cx,
            )
        }
        Some(Section::Ready) => {
            let (stores, drawn) = (stores.clone(), drawn.clone());
            let open = Button::new("hermes-background-tasks", l.desktop_edit_ellipsis()).on_click(
                Rc::new(move |_, window, cx| open_sheet(&stores, &drawn, window, cx)),
            );
            settings_row(
                Some(IconName::ListTodo),
                title,
                Some(l.desktop_hermes_background_tasks_help().into()),
                open,
                cx,
            )
        }
    };
    Some(row.into_any_element())
}

/// Under the Default Model, after a change of it: how many tasks still use
/// another provider, with **Use Main Model for All**.
pub fn stale_tasks_row(
    stores: &Stores,
    drawn: &Opened,
    l: &L10n,
    cx: &mut App,
) -> Option<AnyElement> {
    let admin = stores.hermes_admin.read(cx);
    let stale = admin.model.notes()?.stale_tasks.len();
    if stale == 0 {
        return None;
    }
    let can = admin.can_edit_tasks(&admin.tasks.use_main_for_all());
    let (stores, drawn) = (stores.clone(), drawn.clone());
    let reset = Button::new(
        "hermes-stale-tasks-reset",
        l.desktop_hermes_use_main_for_all(),
    )
    .disabled(!can)
    .on_click(Rc::new(move |_, window, cx| {
        reset_from_stale(&stores, &drawn, window, cx)
    }));
    Some(
        settings_row(
            None,
            l.desktop_hermes_stale_tasks(stale as i64),
            None,
            reset,
            cx,
        )
        .into_any_element(),
    )
}

/// The stale-tasks row's Use Main Model for All: opens the sheet and asks
/// there, so the question, the wait (which holds Quit) and how it ended are
/// all in one place.
pub fn reset_from_stale(stores: &Stores, drawn: &Opened, window: &mut Window, cx: &mut App) {
    open_sheet(stores, drawn, window, cx);
    let Some(handle) = sheet::current_window(cx) else {
        return;
    };
    let (stores, drawn) = (stores.clone(), drawn.clone());
    cx.defer(move |cx| {
        let _ = handle.update(cx, |_, window, cx| {
            use_main_for_all(&stores, &drawn, window, cx)
        });
    });
}

/// Opens the sheet over Settings, for the connection and profile the row
/// was drawn under.
pub fn open_sheet(stores: &Stores, drawn: &Opened, window: &mut Window, cx: &mut App) {
    let (stores, drawn) = (stores.clone(), drawn.clone());
    sheet::open(window, WIDTH, cx, move |_, cx| {
        TasksSheet::new(stores, drawn, cx)
    });
}

/// A task's name: Conduit's for a built-in, the plugin's own (cleaned by
/// the daemon) for a plugin's, else Hermes's key.
pub fn task_label(task: &HermesGatewayTaskDto, l: &L10n) -> String {
    match task.task.as_str() {
        "vision" => l.desktop_hermes_task_vision(),
        "compression" => l.desktop_hermes_task_compression(),
        "approval" => l.desktop_hermes_task_approval(),
        "mcp" => l.desktop_hermes_task_mcp(),
        "title_generation" => l.desktop_hermes_task_titles(),
        "review" => l.desktop_hermes_task_review(),
        "voice_chat" => l.desktop_hermes_task_voice_chat(),
        "triage_specifier" => l.desktop_hermes_task_triage(),
        "kanban_decomposer" => l.desktop_hermes_task_kanban_planning(),
        "profile_describer" => l.desktop_hermes_task_profile_descriptions(),
        "curator" => l.desktop_hermes_task_curator(),
        key => task.label.clone().unwrap_or_else(|| key.to_string()),
    }
}

/// What a task's model control says: its model and provider, else the
/// main model, or for a plugin's task that follows another, that task.
/// What a task's model control says when it has no model of its own: the
/// task a plugin's task follows, else the main model. The row's label then,
/// and the model menu's item that clears a model of its own.
pub fn unpinned_label(
    task: &HermesGatewayTaskDto,
    tasks: &[HermesGatewayTaskDto],
    l: &L10n,
) -> String {
    match &task.inherits_from {
        Some(base) => {
            let name = tasks
                .iter()
                .find(|t| &t.task == base)
                .map_or_else(|| base.clone(), |t| task_label(t, l));
            l.desktop_hermes_task_same_as(&name)
        }
        None => l.desktop_hermes_task_main_model(),
    }
}

pub fn model_label(
    task: &HermesGatewayTaskDto,
    tasks: &[HermesGatewayTaskDto],
    options: &[conduit_protocol::HermesGatewayModelOptionDto],
    l: &L10n,
) -> String {
    match &task.route.choice {
        Some(c) => fallback_label(c, options),
        None => unpinned_label(task, tasks, l),
    }
}

/// The sheet: one row per task, Use Main Model for All and Done.
pub struct TasksSheet {
    stores: Stores,
    /// The connection and profile it was opened for: it closes once
    /// another is in use.
    drawn: Opened,
    _admin: Subscription,
}

impl TasksSheet {
    fn new(stores: Stores, drawn: Opened, cx: &mut Context<Self>) -> Self {
        let epoch = drawn.agent_epoch();
        let admin = cx.observe(&stores.hermes_admin, move |_, admin, cx| {
            if admin.read(cx).agent_epoch() != epoch {
                sheet::dismiss(cx);
            } else {
                cx.notify();
            }
        });
        Self {
            stores,
            drawn,
            _admin: admin,
        }
    }

    /// Whether Done, Esc or the window's close may close the sheet now:
    /// not while a change of a task is out (its outcome, or the gateway's
    /// question, is put in this sheet). A question up is window-modal, and
    /// Quit asks it first ([`sheet::quit_with`]).
    pub fn may_close(&self, cx: &App) -> bool {
        !self.busy(cx)
    }

    /// Done: closes the sheet when it may.
    pub fn done(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        if self.may_close(cx) {
            sheet::dismiss(cx);
        }
    }

    fn on_choice(&mut self, action: &SettingsChoice, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(rest) = action.menu.strip_prefix(MENU_PREFIX) {
            choose(&self.stores, rest, &action.value, window, cx);
        }
    }

    fn row(
        &self,
        task: &HermesGatewayTaskDto,
        tasks: &[HermesGatewayTaskDto],
        said: Option<String>,
        l: &L10n,
        window: &mut Window,
        cx: &mut App,
    ) -> AnyElement {
        let name = task_label(task, l);
        let epoch = self.drawn.agent_epoch();
        let seen = task.route.clone();
        let menu = menu_id(epoch, &task.task, &seen);
        let efforts: Vec<Option<String>> = std::iter::once(None)
            .chain(TASK_EFFORTS.iter().map(|e| Some((*e).to_string())))
            .collect();
        // Each control is enabled when at least one of its picks would be
        // sent.
        let (options, any_model, any_effort) = {
            let admin = self.stores.hermes_admin.read(cx);
            let options = admin.model.options().to_vec();
            let any_model = std::iter::once(None)
                .chain(options.iter().map(|o| Some(o.choice.clone())))
                .any(|c| admin.can_edit_tasks(&edit(task, with_choice(&seen, c))));
            let any_effort = efforts
                .iter()
                .any(|e| admin.can_edit_tasks(&edit(task, with_effort(&seen, e.clone()))));
            (options, any_model, any_effort)
        };
        let model_menu = {
            let (menu, seen, options) = (menu.clone(), seen.clone(), options.clone());
            let main = unpinned_label(task, tasks, l);
            Rc::new(move || model_menu(&menu, &seen, &options, &main))
        };
        let model = popup_menu(
            &format!("{}-model", task.task),
            &l.desktop_hermes_task_model_for(&name),
            &model_label(task, tasks, &options, l),
            !any_model,
            model_menu,
            window,
            cx,
        );
        // Its effort is shown with a model of its own, and also without one
        // when it has an effort of its own (then it can't be changed here:
        // Use Main Model for All clears it).
        let effort = if seen.choice.is_some() || !task.on_main_route {
            let mut choices: Vec<Choice> = efforts
                .into_iter()
                .map(|effort| {
                    let label = match &effort {
                        None => l.desktop_hermes_task_effort_inherit(),
                        Some(e) => effort_label(e, l),
                    };
                    Choice::new(route_json(&with_effort(&seen, effort)), label)
                })
                .collect();
            // An effort written as Hermes doesn't list it: shown as written.
            if let Some(e) = &seen.effort
                && !TASK_EFFORTS.contains(&e.as_str())
            {
                choices.push(Choice::new(route_json(&seen), e.clone()));
            }
            Some(popup(
                &menu,
                &l.desktop_hermes_task_effort_for(&name),
                choices,
                &route_json(&seen),
                !any_effort,
                window,
                cx,
            ))
        } else {
            None
        };
        let controls = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .child(model)
            .children(effort);
        settings_row(None, name, said.map(SharedString::from), controls, cx).into_any_element()
    }
}

impl Render for TasksSheet {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let admin = self.stores.hermes_admin.read(cx);
        let tasks = admin.tasks.tasks().to_vec();
        let notice = admin.tasks.notice().cloned();
        let mut rows = vec![];
        // How the last change ended: under its task's row, so it says which
        // task it is about; above the list for Use Main Model for All.
        if let Some(n) = notice.as_ref().filter(|n| notice_above(n, &tasks)) {
            let title = l.desktop_hermes_background_tasks();
            rows.push(note(notice_text(&n.notice, &title, &l), cx));
        }
        for task in &tasks {
            let said = notice
                .as_ref()
                .filter(|n| n.task.as_deref() == Some(task.task.as_str()))
                .map(|n| notice_text(&n.notice, &task_label(task, &l), &l));
            rows.push(self.row(task, &tasks, said, &l, window, cx));
        }
        div()
            .id("hermes-background-tasks")
            .w_full()
            .flex()
            .flex_col()
            .gap(px(12.))
            .text_size(px(t.metrics.control))
            .child(
                div()
                    .text_size(px(t.metrics.body + 2.))
                    .font_weight(gpui_kit::FontWeight::SEMIBOLD)
                    .text_color(t.roles.text)
                    .child(SharedString::from(l.desktop_hermes_background_tasks())),
            )
            .child(
                div()
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(l.desktop_hermes_background_tasks_help())),
            )
            .child(conduit_components::views::settings::settings_section(
                String::new(),
                None,
                rows,
                cx,
            ))
    }
}

impl SheetBody for TasksSheet {
    fn choose(&mut self, choice: &SettingsChoice, window: &mut Window, cx: &mut Context<Self>) {
        self.on_choice(choice, window, cx);
    }

    /// A change of a task is out: its outcome is said in this sheet, so
    /// Esc waits for it and Quit beeps (the request would go with the app).
    fn busy(&self, cx: &App) -> bool {
        self.stores.hermes_admin.read(cx).tasks.busy()
    }

    fn cancel(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.done(window, cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        cx.l10n().desktop_hermes_background_tasks().into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let can = self
            .stores
            .hermes_admin
            .read(cx)
            .can_edit_tasks(&self.stores.hermes_admin.read(cx).tasks.use_main_for_all());
        let (stores, drawn) = (self.stores.clone(), self.drawn.clone());
        let may_close = self.may_close(cx);
        let this = cx.entity().downgrade();
        Some(
            div()
                .w_full()
                .flex()
                .items_center()
                .gap(px(8.))
                .child(
                    Button::new("hermes-tasks-use-main", l.desktop_hermes_use_main_for_all())
                        .disabled(!can)
                        .on_click(Rc::new(move |_, window, cx| {
                            use_main_for_all(&stores, &drawn, window, cx)
                        })),
                )
                .child(div().flex_1())
                .child(
                    Button::new("hermes-tasks-done", l.done())
                        .primary()
                        .disabled(!may_close)
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = this.update(cx, |s, cx| s.done(window, cx));
                        })),
                )
                .into_any_element(),
        )
    }
}

/// Whether the last change's notice is said above the list: one about
/// every task, or about a task the list no longer has (said there rather
/// than lost); one about a task shown goes under its row.
fn notice_above(notice: &TasksNotice, tasks: &[HermesGatewayTaskDto]) -> bool {
    notice
        .task
        .as_ref()
        .is_none_or(|key| !tasks.iter().any(|t| &t.task == key))
}

/// A task's model menu: the item for no model of its own (`main`, what the
/// row says then: [`unpinned_label`]), then each provider's models in a
/// submenu, the task's own checked. Every item names the route it was
/// drawn with, so a pick for a task that changed since does nothing.
fn model_menu(
    menu: &str,
    seen: &HermesTaskRouteDto,
    options: &[conduit_protocol::HermesGatewayModelOptionDto],
    main: &str,
) -> NativeMenu {
    let item = |route: HermesTaskRouteDto| {
        Box::new(SettingsChoice {
            menu: menu.to_string(),
            value: route_json(&route),
        })
    };
    let mut native = NativeMenu::new()
        .menu_with_check(
            main.to_string(),
            seen.choice.is_none(),
            item(HermesTaskRouteDto::default()),
        )
        .separator();
    let mut providers: Vec<(&str, &str)> = vec![];
    for o in options {
        if !providers.iter().any(|(slug, _)| *slug == o.choice.provider) {
            providers.push((&o.choice.provider, &o.provider_name));
        }
    }
    for (slug, name) in providers {
        let mut sub = NativeMenu::new();
        for o in options.iter().filter(|o| o.choice.provider == slug) {
            sub = sub.menu_with_check(
                o.name.clone(),
                seen.choice.as_ref() == Some(&o.choice),
                item(with_choice(seen, Some(o.choice.clone()))),
            );
        }
        native = native.submenu(name.to_string(), sub);
    }
    native
}

/// A menu's pick (after [`MENU_PREFIX`]): sent for the connection and
/// profile it was drawn under, and only if the task still uses the route
/// it was drawn with ([`crate::stores::hermes_tasks::BackgroundTasks::can`]).
pub fn choose(stores: &Stores, rest: &str, value: &str, window: &mut Window, cx: &mut App) {
    let mut parts = rest.splitn(3, SEP);
    let (Some(Ok(epoch)), Some(task), Some(Ok(seen)), Ok(target)) = (
        parts.next().map(str::parse::<u64>),
        parts.next(),
        parts.next().map(serde_json::from_str::<HermesTaskRouteDto>),
        serde_json::from_str::<HermesTaskRouteDto>(value),
    ) else {
        return;
    };
    let drawn = stores.hermes_admin.read(cx).opened().drawn_at(epoch);
    let edit = TaskEdit::Route {
        task: task.to_string(),
        seen,
        target,
    };
    change(stores, &drawn, edit, false, window, cx);
}

/// Sends `edit` for the connection and profile `drawn` names. When the
/// gateway asks first, its question is put on `window`'s; Yes sends the
/// same edit again, confirmed, for the same connection and profile (the
/// store refuses it once another is in use, or the task changed).
fn change(
    stores: &Stores,
    drawn: &Opened,
    edit: TaskEdit,
    confirmed: bool,
    window: &mut Window,
    cx: &mut App,
) {
    let Some(task) = stores
        .hermes_admin
        .update(cx, |a, cx| a.change_tasks(drawn, &edit, confirmed, cx))
    else {
        return;
    };
    let (stores, drawn, handle) = (stores.clone(), drawn.clone(), window.window_handle());
    cx.spawn(async move |cx: &mut AsyncApp| {
        let Some(TasksEnded::Confirm { edit, warning }) = task.await else {
            return;
        };
        let _ = handle.update(cx, |_, window, cx| {
            let l = cx.l10n().clone();
            let Some(spec) = confirm_sheet(&stores, &edit, warning, &l, cx) else {
                return;
            };
            let ask = present_sheet(window, spec, cx);
            let (stores, drawn, handle) = (stores.clone(), drawn.clone(), window.window_handle());
            cx.spawn(async move |cx: &mut AsyncApp| {
                if !ask.await {
                    return;
                }
                let _ = handle.update(cx, |_, window, cx| {
                    change(&stores, &drawn, edit, true, window, cx);
                });
            })
            .detach();
        });
    })
    .detach();
}

/// The question the gateway asks about `edit` (a task's model): "Use
/// {model} for {task}?" with its own words, else Conduit's.
fn confirm_sheet(
    stores: &Stores,
    edit: &TaskEdit,
    warning: Option<String>,
    l: &L10n,
    cx: &App,
) -> Option<SheetSpec> {
    let TaskEdit::Route { task, target, .. } = edit else {
        return None;
    };
    let choice = target.choice.as_ref()?;
    let admin = stores.hermes_admin.read(cx);
    let name = admin
        .tasks
        .task(task)
        .map_or_else(|| task.clone(), |t| task_label(t, l));
    Some(SheetSpec::new(
        l.desktop_hermes_use_task_model_title(
            &fallback_label(choice, admin.model.options()),
            &name,
        ),
        warning.unwrap_or_else(|| l.desktop_hermes_use_model_message()),
        l.desktop_hermes_use_model(),
        l.cancel(),
    ))
}

/// Use Main Model for All: asked first, then sent once for the connection
/// and profile `drawn` names.
fn use_main_for_all(stores: &Stores, drawn: &Opened, window: &mut Window, cx: &mut App) {
    // The question is good for the tasks as shown now, nothing else.
    let edit = stores.hermes_admin.read(cx).tasks.use_main_for_all();
    if !stores.hermes_admin.read(cx).can_edit_tasks(&edit) {
        return;
    }
    let l = cx.l10n().clone();
    let ask = present_sheet(
        window,
        SheetSpec::new(
            l.desktop_hermes_use_main_for_all_title(),
            l.desktop_hermes_use_main_for_all_message(),
            l.desktop_hermes_use_main_for_all(),
            l.cancel(),
        ),
        cx,
    );
    let (stores, drawn, handle) = (stores.clone(), drawn.clone(), window.window_handle());
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        let _ = handle.update(cx, |_, window, cx| {
            change(&stores, &drawn, edit, false, window, cx);
        });
    })
    .detach();
}

fn edit(task: &HermesGatewayTaskDto, target: HermesTaskRouteDto) -> TaskEdit {
    TaskEdit::Route {
        task: task.task.clone(),
        seen: task.route.clone(),
        target,
    }
}

/// `seen` with another model: the main model clears the effort with it.
fn with_choice(
    seen: &HermesTaskRouteDto,
    choice: Option<HermesGatewayModelChoiceDto>,
) -> HermesTaskRouteDto {
    match choice {
        None => HermesTaskRouteDto::default(),
        Some(c) => HermesTaskRouteDto {
            choice: Some(c),
            effort: seen.effort.clone(),
        },
    }
}

fn with_effort(seen: &HermesTaskRouteDto, effort: Option<String>) -> HermesTaskRouteDto {
    HermesTaskRouteDto {
        choice: seen.choice.clone(),
        effort,
    }
}

fn route_json(route: &HermesTaskRouteDto) -> String {
    serde_json::to_string(route).unwrap_or_default()
}

fn menu_id(epoch: u64, task: &str, seen: &HermesTaskRouteDto) -> String {
    format!("{MENU_PREFIX}{epoch}{SEP}{task}{SEP}{}", route_json(seen))
}

fn note(text: String, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .px(px(12.))
        .py(px(10.))
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .child(SharedString::from(text))
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        HermesConnections, HermesGatewayModelDto, HermesGatewayModelOptionDto,
        HermesGatewayTasksChange, HermesGatewayTasksDto, HermesModelChangeOutcome, methods,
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

    fn c(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "harbor-labs".into(),
            model: model.into(),
        }
    }

    fn pinned(model: &str) -> HermesTaskRouteDto {
        HermesTaskRouteDto {
            choice: Some(c(model)),
            effort: None,
        }
    }

    /// `vision` on kestrel; `compression` on the main model.
    fn tasks() -> HermesGatewayTasksDto {
        serde_json::from_value(json!({
            "available": true,
            "tasks": [
                {"task": "vision", "onMainRoute": false, "route": {"choice": {"provider": "harbor-labs", "model": "kestrel"}}},
                {"task": "compression"},
            ],
        }))
        .unwrap()
    }

    fn made() -> HermesGatewayTasksChange {
        HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Made,
            reason: None,
            current: Some(tasks()),
            warning: None,
        }
    }

    /// A gateway on `main` offering `main`, `kestrel` and `lumen`, with
    /// [`tasks`].
    fn setup(cx: &mut TestAppContext) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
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
            options: ["main", "kestrel", "lumen"]
                .into_iter()
                .map(option)
                .collect(),
            detected_context_length: None,
        });
        daemon.returns::<methods::HermesGatewayFallbacksGet>(Default::default());
        daemon.returns::<methods::HermesGatewayTasksGet>(tasks());
        daemon.returns::<methods::HermesGatewayTasksSet>(made());
        daemon.returns::<methods::HermesGatewayTasksUseMainForAll>(made());
        stores.hermes_admin.update(cx, |a, cx| {
            a.adopt_connections(list("a"), cx);
            a.refresh_agent_settings(cx);
        });
        cx.run_until_parked();
        (daemon, stores)
    }

    /// A menu pick for `task`, drawn with `seen` under `epoch`.
    fn pick(
        stores: &Stores,
        epoch: u64,
        task: &str,
        seen: &HermesTaskRouteDto,
        target: &HermesTaskRouteDto,
        window: &mut Window,
        cx: &mut App,
    ) {
        let menu = menu_id(epoch, task, seen);
        choose(
            stores,
            &menu[MENU_PREFIX.len()..],
            &route_json(target),
            window,
            cx,
        );
    }

    /// A pick is sent once, for the task, the route it was drawn with and
    /// the connection; nothing for a menu drawn under an older profile, on
    /// a task whose route changed since, or on a task that is gone.
    #[gpui_kit::test]
    fn a_pick_is_sent_once_for_the_task_and_connection_it_was_drawn_under(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        let epoch = stores.hermes_admin.read_with(vcx, |a, _| a.agent_epoch());
        vcx.update(|window, cx| {
            pick(
                &stores,
                epoch + 1,
                "vision",
                &pinned("kestrel"),
                &pinned("lumen"),
                window,
                cx,
            );
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("other"),
                &pinned("lumen"),
                window,
                cx,
            );
            pick(
                &stores,
                epoch,
                "curator",
                &HermesTaskRouteDto::default(),
                &pinned("lumen"),
                window,
                cx,
            );
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesGatewayTasksSet>().is_empty());

        vcx.update(|window, cx| {
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("kestrel"),
                &pinned("lumen"),
                window,
                cx,
            )
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayTasksSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["task"], "vision");
        assert_eq!(sent[0]["seen"]["choice"]["model"], "kestrel");
        assert_eq!(sent[0]["target"]["choice"]["model"], "lumen");
        assert_eq!(sent[0]["confirmed"], false);
        assert_eq!(sent[0]["connection"], "0a1b2c3d:a");
    }

    /// When the gateway asks first, Yes sends the same task and model again,
    /// confirmed; Cancel nothing; a Yes after another connection came into
    /// use sends nothing.
    #[gpui_kit::test]
    fn a_yes_is_good_only_for_the_task_and_model_it_asked_about(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        // Asks first; confirmed, it is made, and the read after shows the
        // pick (asked, it shows what was there).
        daemon.on::<methods::HermesGatewayTasksSet>(|params| {
            let confirmed = params["confirmed"].as_bool() == Some(true);
            let mut current = tasks();
            let shown = if confirmed {
                &params["target"]
            } else {
                &params["seen"]
            };
            current.tasks[0].route = serde_json::from_value(shown.clone()).unwrap();
            Ok(serde_json::to_value(HermesGatewayTasksChange {
                outcome: if confirmed {
                    HermesModelChangeOutcome::Made
                } else {
                    HermesModelChangeOutcome::Confirm
                },
                reason: None,
                current: Some(current),
                warning: Some("synthetic warning".into()),
            })
            .unwrap())
        });
        let vcx = cx.add_empty_window();
        let epoch = stores.hermes_admin.read_with(vcx, |a, _| a.agent_epoch());

        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| {
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("kestrel"),
                &pinned("lumen"),
                window,
                cx,
            )
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesGatewayTasksSet>().len(), 1);

        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        vcx.update(|window, cx| {
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("kestrel"),
                &pinned("lumen"),
                window,
                cx,
            )
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayTasksSet>();
        assert_eq!(sent.len(), 3);
        for call in &sent[1..] {
            assert_eq!(call["task"], "vision");
            assert_eq!(call["target"]["choice"]["model"], "lumen");
            assert_eq!(call["seen"]["choice"]["model"], "kestrel");
        }
        assert_eq!(sent[1]["confirmed"], false);
        assert_eq!(sent[2]["confirmed"], true);

        // Made: the task now shows lumen. Asked again from there, then
        // another connection comes into use before the Yes.
        stores.hermes_admin.read_with(vcx, |a, _| {
            assert_eq!(a.tasks.task("vision").unwrap().route, pinned("lumen"))
        });
        vcx.update(|_, cx| {
            cx.remove_global::<AutoAnswer>();
            cx.set_global(HeldAnswers::default());
        });
        vcx.update(|window, cx| {
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("lumen"),
                &pinned("kestrel"),
                window,
                cx,
            )
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesGatewayTasksSet>().len(), 4);
        assert_eq!(
            vcx.update(|_, cx| cx.global::<HeldAnswers>().0.len()),
            1,
            "the gateway's question wasn't asked"
        );
        // The other connection reads the task as the question showed it, so
        // only the connection the Yes was asked under stops it.
        let mut same = tasks();
        same.tasks[0].route = pinned("lumen");
        daemon.returns::<methods::HermesGatewayTasksGet>(same);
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
        assert_eq!(daemon.calls::<methods::HermesGatewayTasksSet>().len(), 4);
    }

    /// A task's model menu clears its own model with the label the row would
    /// show then: for a plugin's task that follows another, that task, not
    /// the main model.
    #[gpui_kit::test]
    fn the_menu_names_what_clearing_a_model_leads_to(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let follower: HermesGatewayTaskDto = serde_json::from_value(json!({
            "task": "synthetic_digest", "plugin": true, "label": "Digest",
            "inheritsFrom": "vision", "onMainRoute": false,
            "route": {"choice": {"provider": "harbor-labs", "model": "kestrel"}},
        }))
        .unwrap();
        let all = vec![tasks().tasks[0].clone(), follower.clone()];
        let unpinned = |t: &HermesGatewayTaskDto| HermesGatewayTaskDto {
            route: HermesTaskRouteDto::default(),
            ..t.clone()
        };
        cx.update(|cx| {
            let l = cx.l10n().clone();
            assert_eq!(
                unpinned_label(&follower, &all, &l),
                model_label(&unpinned(&follower), &all, &[], &l)
            );
            assert_ne!(
                unpinned_label(&follower, &all, &l),
                l.desktop_hermes_task_main_model()
            );
            let plain = &all[0];
            assert_eq!(
                unpinned_label(plain, &all, &l),
                l.desktop_hermes_task_main_model()
            );
        });
    }

    /// A notice about every task, or about a task no longer listed, is said
    /// above the list; one about a task shown, under its row.
    #[test]
    fn a_notice_is_said_where_its_task_is() {
        use crate::stores::hermes_default_model::ModelNotice;
        let listed = tasks().tasks;
        let about = |task: Option<&str>| TasksNotice {
            task: task.map(str::to_string),
            notice: ModelNotice::ChangedElsewhere,
        };
        assert!(notice_above(&about(None), &listed));
        assert!(notice_above(&about(Some("synthetic_gone")), &listed));
        assert!(!notice_above(&about(Some("vision")), &listed));
    }

    /// Use Main Model for All asks first: Cancel sends nothing, Yes sends
    /// once, with the tasks shown.
    #[gpui_kit::test]
    fn use_main_for_all_asks_first_then_sends_once(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        let drawn = stores.hermes_admin.read_with(vcx, |a, _| a.opened());
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| use_main_for_all(&stores, &drawn, window, cx));
        vcx.run_until_parked();
        assert!(
            daemon
                .calls::<methods::HermesGatewayTasksUseMainForAll>()
                .is_empty()
        );

        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        vcx.update(|window, cx| use_main_for_all(&stores, &drawn, window, cx));
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayTasksUseMainForAll>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["seen"][0]["task"], "vision");
        assert_eq!(sent[0]["connection"], "0a1b2c3d:a");
    }

    /// Quit while a change of a task is out, or while Hermes's question is
    /// up on the sheet: a beep, no quit, and the sheet stays. Idle again,
    /// Quit closes it and quits.
    #[gpui_kit::test]
    fn quit_waits_for_a_change_out_and_a_question_up(cx: &mut TestAppContext) {
        use std::cell::Cell;
        let (daemon, stores) = setup(cx);
        let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::Beeps::default()));
        let drawn = stores.hermes_admin.read_with(vcx, |a, _| a.opened());
        vcx.update(|window, cx| open_sheet(&stores, &drawn, window, cx));
        vcx.run_until_parked();
        let up = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<TasksSheet>(cx))
                .is_some()
        };
        let beeps = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| cx.global::<crate::shell::sheet::Beeps>().0)
        };
        let quits = Rc::new(Cell::new(0));
        let quit = |vcx: &mut gpui_kit::VisualTestContext, quits: &Rc<Cell<u32>>| {
            let counted = quits.clone();
            vcx.update(|_, cx| {
                sheet::quit_with(cx, Rc::new(move |_| counted.set(counted.get() + 1)))
            });
            vcx.run_until_parked();
        };
        assert!(up(vcx));

        // A change out.
        let held = daemon.hold::<methods::HermesGatewayTasksSet>();
        stores.hermes_admin.update(vcx, |a, cx| {
            let edit = TaskEdit::Route {
                task: "vision".into(),
                seen: pinned("kestrel"),
                target: pinned("lumen"),
            };
            a.change_tasks(&drawn, &edit, false, cx)
                .expect("sent")
                .detach();
        });
        quit(vcx, &quits);
        assert_eq!(beeps(vcx), 1);
        assert!(up(vcx));
        assert_eq!(quits.get(), 0);
        held.release();
        vcx.run_until_parked();

        // Hermes's question up on the sheet.
        daemon.returns::<methods::HermesGatewayTasksSet>(HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Confirm,
            reason: None,
            current: Some(tasks()),
            warning: None,
        });
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        let window = vcx
            .update(|_, cx| sheet::current_window(cx))
            .expect("sheet window");
        let epoch = drawn.agent_epoch();
        let _ = window.update(vcx, |_, window, cx| {
            pick(
                &stores,
                epoch,
                "vision",
                &pinned("kestrel"),
                &pinned("lumen"),
                window,
                cx,
            )
        });
        vcx.run_until_parked();
        quit(vcx, &quits);
        assert_eq!(beeps(vcx), 2);
        assert!(up(vcx));
        assert_eq!(quits.get(), 0);

        // Cancelled and idle: Quit closes the sheet and quits.
        vcx.update(|_, cx| {
            for answer in std::mem::take(&mut cx.global_mut::<HeldAnswers>().0) {
                let _ = answer.send(false);
            }
        });
        vcx.run_until_parked();
        quit(vcx, &quits);
        for _ in 0..2 {
            vcx.run_until_parked();
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(5));
        }
        vcx.run_until_parked();
        assert!(!up(vcx));
        assert_eq!(quits.get(), 1);
    }

    /// The sheet opened over a window, as Settings opens it, with beeps
    /// counted.
    fn open_over<'a>(
        stores: &Stores,
        cx: &'a mut TestAppContext,
    ) -> (Opened, &'a mut gpui_kit::VisualTestContext) {
        let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::Beeps::default()));
        let drawn = stores.hermes_admin.read_with(vcx, |a, _| a.opened());
        vcx.update(|window, cx| open_sheet(stores, &drawn, window, cx));
        vcx.run_until_parked();
        (drawn, vcx)
    }

    /// A pick from a task's menu reaches the sheet the way a native menu
    /// sends it: dispatched on the sheet's window from its focus, here the
    /// sheet host's own, outside the body as a footer button is (a click
    /// on a pop-up takes no focus).
    #[gpui_kit::test]
    fn a_menu_pick_reaches_the_sheet_from_focus_outside_its_body(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (drawn, vcx) = open_over(&stores, cx);
        let window = vcx
            .update(|_, cx| sheet::current_window(cx))
            .expect("the sheet is up");
        let menu = menu_id(drawn.agent_epoch(), "vision", &pinned("kestrel"));
        let _ = window.update(vcx, |_, window, cx| {
            window.dispatch_action(
                Box::new(SettingsChoice {
                    menu: menu.clone(),
                    value: route_json(&pinned("lumen")),
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayTasksSet>();
        assert_eq!(sent.len(), 1, "the pick never reached the sheet");
        assert_eq!(sent[0]["target"]["choice"]["model"], "lumen");
    }

    /// Done, Esc and the window's close ask one thing: while a change of a
    /// task is out the sheet stays (Done is off), and once it ends Done
    /// closes it.
    #[gpui_kit::test]
    fn the_sheet_stays_while_a_change_is_out(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let (drawn, vcx) = open_over(&stores, cx);
        let sheet_up = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<TasksSheet>(cx))
        };
        let body = sheet_up(vcx).expect("the sheet is up");
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let held = daemon.hold::<methods::HermesGatewayTasksSet>();
        stores.hermes_admin.update(vcx, |a, cx| {
            let edit = TaskEdit::Route {
                task: "vision".into(),
                seen: pinned("kestrel"),
                target: pinned("lumen"),
            };
            a.change_tasks(&drawn, &edit, false, cx)
                .expect("sent")
                .detach();
        });
        assert!(!body.read_with(vcx, |s, cx| s.may_close(cx)));
        let _ = window.update(vcx, |_, window, cx| {
            body.update(cx, |s, cx| {
                s.done(window, cx);
                s.cancel(window, cx);
            })
        });
        vcx.run_until_parked();
        assert!(
            sheet_up(vcx).is_some(),
            "Done or Esc closed the sheet with a change out"
        );
        held.release();
        vcx.run_until_parked();
        assert!(body.read_with(vcx, |s, cx| s.may_close(cx)));
        let _ = window.update(vcx, |_, window, cx| {
            body.update(cx, |s, cx| s.done(window, cx))
        });
        for _ in 0..2 {
            vcx.run_until_parked();
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(5));
        }
        assert!(sheet_up(vcx).is_none());
    }

    /// Use Main Model for All from the stale-tasks row opens the sheet and
    /// asks there: the wait holds Quit, and how it ended (here, not stored)
    /// is said in the sheet that stays up.
    #[gpui_kit::test]
    fn the_stale_tasks_reset_asks_and_ends_in_the_sheet(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        daemon.returns::<methods::HermesGatewayTasksUseMainForAll>(HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Refused,
            reason: Some(conduit_protocol::HermesModelChangeReason::NotStored),
            current: Some(tasks()),
            warning: None,
        });
        let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
        vcx.update(|_, cx| {
            cx.set_global(crate::shell::sheet::Beeps::default());
            cx.set_global(AutoAnswer(Some(true)));
        });
        let drawn = stores.hermes_admin.read_with(vcx, |a, _| a.opened());
        let held = daemon.hold::<methods::HermesGatewayTasksUseMainForAll>();
        vcx.update(|window, cx| reset_from_stale(&stores, &drawn, window, cx));
        vcx.run_until_parked();
        assert!(
            vcx.update(|_, cx| sheet::current::<TasksSheet>(cx))
                .is_some(),
            "the reset ran without the sheet"
        );
        assert_eq!(
            daemon
                .calls::<methods::HermesGatewayTasksUseMainForAll>()
                .len(),
            1
        );
        vcx.update(|_, cx| sheet::quit_with(cx, Rc::new(|_| panic!("quit during the reset"))));
        vcx.run_until_parked();
        assert_eq!(
            vcx.update(|_, cx| cx.global::<crate::shell::sheet::Beeps>().0),
            1
        );
        held.release();
        vcx.run_until_parked();
        assert!(
            vcx.update(|_, cx| sheet::current::<TasksSheet>(cx))
                .is_some()
        );
        stores.hermes_admin.read_with(vcx, |a, _| {
            assert_eq!(
                a.tasks.notice().map(|n| n.notice.clone()),
                Some(crate::stores::hermes_default_model::ModelNotice::NotStored)
            );
            assert!(a.model_section_read_only());
        });
    }

    /// The note that tasks still use another provider follows the tasks as
    /// last read: a change of them that is made tells it again from the
    /// read after it (none left: no note); one whose outcome isn't known
    /// leaves it as it was.
    #[gpui_kit::test]
    fn the_stale_tasks_note_follows_the_tasks(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let changed: conduit_protocol::HermesGatewayModelChange = serde_json::from_value(json!({
            "outcome": "made",
            "current": {"provider": "lumen-ai", "model": "lumen"},
            "staleTasks": ["vision"],
        }))
        .unwrap();
        daemon.returns::<methods::HermesGatewayModelSet>(changed);
        stores.hermes_admin.update(cx, |a, cx| {
            let drawn = a.opened();
            a.change_default_model(&drawn, c("lumen"), Some(c("main")), false, cx)
                .expect("sent")
                .detach();
        });
        cx.run_until_parked();
        let stale = |stores: &Stores, cx: &mut TestAppContext| {
            stores
                .hermes_admin
                .read_with(cx, |a, _| a.model.notes().map(|n| n.stale_tasks.len()))
        };
        assert_eq!(stale(&stores, cx), Some(1));

        // Made, another task now on a model of its own: the note is about
        // the tasks Hermes named, and a pick made since isn't one of them.
        let both: HermesGatewayTasksDto = serde_json::from_value(json!({
            "available": true,
            "tasks": [
                {"task": "vision", "onMainRoute": false, "route": {"choice": {"provider": "harbor-labs", "model": "kestrel"}}},
                {"task": "compression", "onMainRoute": false, "route": {"choice": {"provider": "harbor-labs", "model": "kestrel"}}},
            ],
        }))
        .unwrap();
        daemon.returns::<methods::HermesGatewayTasksSet>(HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Made,
            reason: None,
            current: Some(both),
            warning: None,
        });
        stores.hermes_admin.update(cx, |a, cx| {
            let drawn = a.opened();
            let edit = TaskEdit::Route {
                task: "compression".into(),
                seen: Default::default(),
                target: pinned("kestrel"),
            };
            a.change_tasks(&drawn, &edit, false, cx)
                .expect("sent")
                .detach();
        });
        cx.run_until_parked();
        assert_eq!(stale(&stores, cx), Some(1));

        // Not known: what the note says stays.
        daemon.returns::<methods::HermesGatewayTasksUseMainForAll>(HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Unknown,
            reason: Some(conduit_protocol::HermesModelChangeReason::Unverified),
            current: None,
            warning: None,
        });
        stores.hermes_admin.update(cx, |a, cx| {
            let drawn = a.opened();
            a.change_tasks(&drawn, &a.tasks.use_main_for_all(), false, cx)
                .expect("sent")
                .detach();
        });
        cx.run_until_parked();
        assert_eq!(stale(&stores, cx), Some(1));

        // Made, every task on the main model: no note.
        let all_main: HermesGatewayTasksDto = serde_json::from_value(json!({
            "available": true, "tasks": [{"task": "vision"}, {"task": "compression"}],
        }))
        .unwrap();
        daemon.returns::<methods::HermesGatewayTasksUseMainForAll>(HermesGatewayTasksChange {
            outcome: HermesModelChangeOutcome::Made,
            reason: None,
            current: Some(all_main),
            warning: None,
        });
        stores.hermes_admin.update(cx, |a, cx| {
            let drawn = a.opened();
            a.change_tasks(&drawn, &a.tasks.use_main_for_all(), false, cx)
                .expect("sent")
                .detach();
        });
        cx.run_until_parked();
        assert_eq!(stale(&stores, cx), Some(0));
    }

    /// No task changes while a change of the default model is out.
    #[gpui_kit::test]
    fn nothing_changes_while_the_default_model_is_changing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let held = daemon.hold::<methods::HermesGatewayModelSet>();
        let to_lumen = TaskEdit::Route {
            task: "vision".into(),
            seen: pinned("kestrel"),
            target: pinned("lumen"),
        };
        stores.hermes_admin.update(cx, |a, cx| {
            assert!(a.can_edit_tasks(&to_lumen));
            let drawn = a.opened();
            a.change_default_model(&drawn, c("lumen"), Some(c("main")), false, cx)
                .expect("sent")
                .detach();
            assert!(!a.can_edit_tasks(&to_lumen));
            assert!(!a.can_edit_tasks(&a.tasks.use_main_for_all()));
            assert!(a.change_tasks(&drawn, &to_lumen, false, cx).is_none());
        });
        held.release();
    }
}

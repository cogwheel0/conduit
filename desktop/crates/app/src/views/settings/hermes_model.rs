//! Settings › Hermes Agent › Model's **Default Model**: the model a Hermes
//! gateway starts new chats on, picked from the models it offers.
//!
//! A pick is saved at once. The gateway may hold it for a confirmation (a
//! model above its price threshold, or a tier that trains on prompts):
//! nothing is written, and its own words are put as a question. Yes sends
//! the same pick again, confirmed, for the connection and profile the
//! question was asked under; Cancel changes nothing. What the row shows
//! and when it can change is [`crate::stores::hermes_default_model`]'s.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_components::views::kit::Button;
use conduit_protocol::{HermesGatewayModelChoiceDto, HermesGatewayModelOptionDto};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AnyWindowHandle, App, AsyncApp, Context, Entity, FocusHandle, FontWeight,
    KeyBinding, Pixels, Role, ScrollHandle, SharedString, Subscription, Window, actions, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_admin::Opened;
use crate::stores::hermes_agent_settings::Section;
use crate::stores::hermes_default_model::{DefaultModel, Ended, ModelNotice};
use crate::stores::hermes_fallbacks::FallbackEdit;
use crate::views::forms;
use crate::views::sheet::{self, SheetBody};

use super::controls::value;

const WIDTH: f32 = 460.;

/// The picker's key context: ↑ and ↓ move between Search and the models.
pub const PICKER_CONTEXT: &str = "HermesModelPicker";

actions!(hermes_model_picker, [SelectPrevious, SelectNext]);

/// The picker's own keys. A single-line field passes ↑ and ↓ on, so they
/// reach the picker from Search too.
pub fn bindings() -> Vec<KeyBinding> {
    let c = Some(PICKER_CONTEXT);
    vec![
        KeyBinding::new("up", SelectPrevious, c),
        KeyBinding::new("down", SelectNext, c),
    ]
}

/// How a change of the Model section's `title` ended, as said under it.
pub fn notice_text(notice: &ModelNotice, title: &str, l: &L10n) -> String {
    match notice {
        ModelNotice::SaveFailed => l.desktop_hermes_setting_save_failed(title),
        ModelNotice::OutcomeUnknown => l.desktop_hermes_setting_outcome_unknown(),
        ModelNotice::OutcomeUnverified => l.desktop_hermes_setting_outcome_unverified(),
        ModelNotice::ChangedElsewhere => l.desktop_hermes_setting_changed_elsewhere(title),
        ModelNotice::NotStored => l.desktop_hermes_settings_not_stored(),
        ModelNotice::RestartRequired => l.desktop_hermes_model_restart_required(),
        ModelNotice::Rejected => l.desktop_hermes_model_rejected(),
        ModelNotice::Locked => l.desktop_hermes_setting_locked(),
    }
}

/// The Default Model row, for a usable Desktop Gateway; none for an API
/// server.
pub fn default_model_row(
    stores: &Stores,
    drawn: &Opened,
    l: &L10n,
    cx: &mut App,
) -> Option<AnyElement> {
    let model = stores.hermes_admin.read(cx).model.clone();
    let title = l.default_model();
    let row = match model.section {
        Some(Section::Unavailable) => return None,
        None | Some(Section::Loading) => settings_row(
            Some(IconName::Cpu),
            title,
            None,
            value(l.loading_short(), cx),
            cx,
        ),
        Some(Section::Failed) => {
            let store = stores.hermes_admin.clone();
            let again = Button::new("hermes-model-again", l.desktop_try_again()).on_click(Rc::new(
                move |_, _, cx| store.update(cx, |a, cx| a.refresh_agent_settings(cx)),
            ));
            settings_row(
                Some(IconName::Cpu),
                title,
                Some(l.desktop_hermes_settings_read_failed().into()),
                again,
                cx,
            )
        }
        Some(Section::Ready) => {
            let shown = shown_label(&model, l);
            let (stores, drawn_) = (stores.clone(), drawn.clone());
            let can_change = stores.hermes_admin.read(cx).can_change_model();
            let pick = Button::new("hermes-default-model", shown)
                .disabled(!can_change)
                .on_click(Rc::new(move |_, window, cx| {
                    open_picker(&stores, &drawn_, window, cx);
                }));
            settings_row(
                Some(IconName::Cpu),
                title.clone(),
                subtitle(&model, &title, l),
                pick,
                cx,
            )
        }
    };
    Some(row.into_any_element())
}

/// The default model as the row names it.
fn shown_label(model: &DefaultModel, l: &L10n) -> String {
    match model.current() {
        None => l.desktop_hermes_default_model_none(),
        Some(current) => {
            let (name, provider) = model.current_option().map_or_else(
                || (current.model.clone(), current.provider.clone()),
                |o| (o.name.clone(), o.provider_name.clone()),
            );
            format!("{name} · {provider}")
        }
    }
}

/// Under the row: how the last change ended, what the gateway reported
/// with a change it made, else what the default model is for.
fn subtitle(model: &DefaultModel, title: &str, l: &L10n) -> Option<SharedString> {
    if let Some(notice) = model.notice() {
        return Some(notice_text(notice, title, l).into());
    }
    if let Some(notes) = model.notes() {
        let mut said = vec![];
        // Background tasks still on another provider are said in a row of
        // their own, with Use Main Model for All (`hermes_tasks`).
        if !notes.routed_tools.is_empty() {
            said.push(l.desktop_hermes_routed_tools(&notes.routed_tools.join(", ")));
        }
        if let Some(notice) = &notes.notice {
            said.push(notice.clone());
        }
        if !said.is_empty() {
            return Some(said.join(" ").into());
        }
    }
    Some(l.desktop_hermes_default_model_help().into())
}

/// Opens the picker over the models the gateway offers, for the
/// connection and profile the row was drawn under.
/// Add Fallback Model…: the same picker, for a model added at the end.
pub fn open_fallback_picker(stores: &Stores, drawn: &Opened, window: &mut Window, cx: &mut App) {
    let (stores, drawn, parent) = (stores.clone(), drawn.clone(), window.window_handle());
    sheet::open(window, WIDTH, cx, move |w, cx| {
        ModelPicker::for_fallback(stores, drawn, parent, w, cx)
    });
}

fn open_picker(stores: &Stores, drawn: &Opened, window: &mut Window, cx: &mut App) {
    let (stores, drawn, parent) = (stores.clone(), drawn.clone(), window.window_handle());
    sheet::open(window, WIDTH, cx, move |w, cx| {
        ModelPicker::new(stores, drawn, parent, w, cx)
    });
}

/// Makes `choice` the default, where the row showed `seen`, for the
/// connection and profile `drawn` names. When the gateway asks first, its
/// question is put on `window`'s; Yes sends the same pick again,
/// confirmed, for the same connection and profile (the store refuses it
/// once another is in use).
pub fn change(
    stores: &Stores,
    drawn: &Opened,
    choice: HermesGatewayModelChoiceDto,
    seen: Option<HermesGatewayModelChoiceDto>,
    confirmed: bool,
    window: &mut Window,
    cx: &mut App,
) {
    let Some(task) = stores.hermes_admin.update(cx, |a, cx| {
        a.change_default_model(drawn, choice, seen, confirmed, cx)
    }) else {
        return;
    };
    let (stores, drawn, handle) = (stores.clone(), drawn.clone(), window.window_handle());
    cx.spawn(async move |cx: &mut AsyncApp| {
        let Some(Ended::Confirm {
            choice,
            seen,
            warning,
        }) = task.await
        else {
            return;
        };
        let _ = handle.update(cx, |_, window, cx| {
            let ask = present_sheet(
                window,
                confirm_sheet(&choice, warning, &cx.l10n().clone()),
                cx,
            );
            let (stores, drawn, handle) = (stores.clone(), drawn.clone(), window.window_handle());
            cx.spawn(async move |cx: &mut AsyncApp| {
                if !ask.await {
                    return;
                }
                let _ = handle.update(cx, |_, window, cx| {
                    change(&stores, &drawn, choice, seen, true, window, cx);
                });
            })
            .detach();
        });
    })
    .detach();
}

/// The question the gateway asks before using `choice`: its own words,
/// as plain text, else Conduit's.
pub fn confirm_sheet(
    choice: &HermesGatewayModelChoiceDto,
    warning: Option<String>,
    l: &L10n,
) -> SheetSpec {
    SheetSpec::new(
        l.desktop_hermes_use_model_title(&choice.model),
        warning.unwrap_or_else(|| l.desktop_hermes_use_model_message()),
        l.desktop_hermes_use_model(),
        l.cancel(),
    )
}

/// What Add Fallback Model… offers: the models the gateway offers but the
/// default and those listed already.
pub fn fallback_offers(
    options: Vec<HermesGatewayModelOptionDto>,
    default: Option<&HermesGatewayModelChoiceDto>,
    listed: &[HermesGatewayModelChoiceDto],
) -> Vec<HermesGatewayModelOptionDto> {
    options
        .into_iter()
        .filter(|o| default != Some(&o.choice) && !listed.contains(&o.choice))
        .collect()
}

/// The models `options` holds that `query` names (in their name, id, or
/// provider's slug or name, ignoring case), grouped by provider in the
/// order given, each group under its provider's name.
pub fn filtered<'a>(
    options: &'a [HermesGatewayModelOptionDto],
    query: &str,
) -> Vec<(String, Vec<&'a HermesGatewayModelOptionDto>)> {
    let query = query.trim().to_lowercase();
    let mut groups: Vec<(&str, String, Vec<&HermesGatewayModelOptionDto>)> = vec![];
    for option in options {
        let matches = query.is_empty()
            || option.name.to_lowercase().contains(&query)
            || option.choice.model.to_lowercase().contains(&query)
            || option.choice.provider.to_lowercase().contains(&query)
            || option.provider_name.to_lowercase().contains(&query);
        if !matches {
            continue;
        }
        match groups
            .iter_mut()
            .find(|(provider, _, _)| *provider == option.choice.provider)
        {
            Some((_, _, list)) => list.push(option),
            None => groups.push((
                &option.choice.provider,
                option.provider_name.clone(),
                vec![option],
            )),
        }
    }
    groups
        .into_iter()
        .map(|(_, name, list)| (name, list))
        .collect()
}

/// What a pick in the picker is for.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum PickFor {
    /// The gateway's default model.
    Default,
    /// A model added at the end of the fallback list: the default and the
    /// models listed already aren't offered.
    Fallback,
}

/// The Default Model picker (and Add Fallback Model…'s): a search field
/// over the models the gateway offers. A pick closes it and is sent for
/// the connection and profile the row was drawn under, against what the
/// row showed then.
pub struct ModelPicker {
    stores: Stores,
    purpose: PickFor,
    drawn: Opened,
    /// The window the picker hangs from: a question the gateway asks after
    /// the pick is put on it.
    parent: AnyWindowHandle,
    seen: Option<HermesGatewayModelChoiceDto>,
    options: Vec<HermesGatewayModelOptionDto>,
    pub search: Entity<InputState>,
    /// The list's scroll; its children are the headings and rows.
    scroll: ScrollHandle,
    /// The rows as last drawn, in order: each one's focus and its place
    /// among the list's children.
    rows: Vec<(FocusHandle, usize)>,
    /// The focused row last scrolled into view.
    revealed: Option<usize>,
    /// The whole list's height, kept while a search filters it so the
    /// sheet doesn't change size under the field.
    list_height: Option<Pixels>,
    _subscriptions: Vec<Subscription>,
}

impl ModelPicker {
    pub fn new(
        stores: Stores,
        drawn: Opened,
        parent: AnyWindowHandle,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        Self::with_purpose(stores, drawn, parent, PickFor::Default, window, cx)
    }

    /// The picker for Add Fallback Model….
    pub fn for_fallback(
        stores: Stores,
        drawn: Opened,
        parent: AnyWindowHandle,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        Self::with_purpose(stores, drawn, parent, PickFor::Fallback, window, cx)
    }

    fn with_purpose(
        stores: Stores,
        drawn: Opened,
        parent: AnyWindowHandle,
        purpose: PickFor,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let l = cx.l10n().clone();
        let search = forms::input(l.desktop_search(), false, window, cx);
        let subscriptions =
            vec![
                cx.subscribe_in(&search, window, |_: &mut Self, _, e: &InputEvent, _, cx| {
                    if matches!(e, InputEvent::Change) {
                        cx.notify();
                    }
                }),
            ];
        search.update(cx, |i, cx| i.focus(window, cx));
        let admin = stores.hermes_admin.read(cx);
        let model = &admin.model;
        let (seen, mut options) = (model.current().cloned(), model.options().to_vec());
        if purpose == PickFor::Fallback {
            options = fallback_offers(options, seen.as_ref(), admin.fallbacks.entries());
        }
        Self {
            stores,
            purpose,
            drawn,
            parent,
            seen,
            options,
            search,
            scroll: ScrollHandle::new(),
            rows: vec![],
            revealed: None,
            list_height: None,
            _subscriptions: subscriptions,
        }
    }

    /// ↑ or ↓: focus moves `delta` rows on, from Search to the first row
    /// and from the first row back to Search.
    pub fn step(&mut self, delta: isize, window: &mut Window, cx: &mut Context<Self>) {
        let at = self.rows.iter().position(|(h, _)| h.is_focused(window));
        let next = match at {
            None if delta > 0 => Some(0),
            None => return,
            Some(0) if delta < 0 => None,
            Some(i) => Some((i as isize + delta).clamp(0, self.rows.len() as isize - 1) as usize),
        };
        match next.and_then(|i| self.rows.get(i)) {
            Some((handle, _)) => window.focus(handle, cx),
            None if next.is_none() => self.search.update(cx, |i, cx| i.focus(window, cx)),
            None => {}
        }
        cx.notify();
    }

    /// `choice` picked: the picker closes, and it is sent unless it is the
    /// default already.
    pub fn pick(&mut self, choice: HermesGatewayModelChoiceDto, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
        if self.purpose == PickFor::Fallback {
            let edit = FallbackEdit::Add(choice);
            self.stores
                .hermes_admin
                .update(cx, |a, cx| a.change_fallbacks(&self.drawn, &edit, cx));
            return;
        }
        if self.seen.as_ref() == Some(&choice) {
            return;
        }
        let parent = self.parent;
        let (stores, drawn, seen) = (self.stores.clone(), self.drawn.clone(), self.seen.clone());
        cx.defer(move |cx| {
            let _ = parent.update(cx, |_, window, cx| {
                change(&stores, &drawn, choice, seen, false, window, cx);
            });
        });
    }
}

impl SheetBody for ModelPicker {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        match self.purpose {
            PickFor::Default => cx.l10n().default_model().into(),
            PickFor::Fallback => cx.l10n().desktop_hermes_fallback_models().into(),
        }
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        Some(
            forms::form_buttons(vec![
                Button::new("hermes-model-cancel", l.cancel())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.cancel(window, cx));
                    }))
                    .into_any_element(),
            ])
            .into_any_element(),
        )
    }
}

impl Render for ModelPicker {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let query = forms::raw(&self.search, cx);
        let groups = filtered(&self.options, &query);
        // One child of the scroll per heading and row, so a row's place is
        // its index for the scroll handle.
        let mut items: Vec<AnyElement> = vec![];
        let mut rows = vec![];
        if self.options.is_empty() {
            items.push(value(l.desktop_hermes_models_empty(), cx).into_any_element());
        } else if groups.is_empty() {
            items.push(value(l.no_results(), cx).into_any_element());
        }
        let view = cx.entity().downgrade();
        for (group, (provider, options)) in groups.into_iter().enumerate() {
            items.push(
                div()
                    .id(("hermes-model-group", group))
                    .pt(px(8.))
                    .pb(px(2.))
                    .role(Role::Heading)
                    .text_size(px(t.metrics.small))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(r.text_subtle)
                    .child(SharedString::from(provider.clone()))
                    .into_any_element(),
            );
            for option in options {
                let choice = option.choice.clone();
                let selected =
                    self.purpose == PickFor::Default && self.seen.as_ref() == Some(&choice);
                let view = view.clone();
                let id = SharedString::from(format!(
                    "hermes-model-{}-{}",
                    choice.provider, choice.model
                ));
                let focus = conduit_components::views::focus::control_focus_handle(
                    &id.clone().into(),
                    window,
                    cx,
                );
                rows.push((focus, items.len()));
                items.push(
                    div()
                        .id(id)
                        .role(Role::Button)
                        .aria_label(SharedString::from(format!(
                            "{} · {}",
                            option.name, option.provider_name
                        )))
                        .px(px(8.))
                        .py(px(5.))
                        .rounded(t.control_radius())
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .cursor_pointer()
                        .hover(|s| s.bg(r.hover))
                        .text_size(px(t.metrics.control))
                        .text_color(r.text)
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .child(SharedString::from(option.name.clone())),
                        )
                        .when(option.name != choice.model, |d| {
                            d.child(
                                div()
                                    .flex_none()
                                    .max_w(px(180.))
                                    .truncate()
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(choice.model.clone())),
                            )
                        })
                        .when(selected, |d| {
                            d.child(conduit_components::assets::icon(
                                conduit_components::assets::IconName::Check,
                                13.,
                                r.text,
                            ))
                        })
                        .on_click(move |_, _, cx| {
                            let choice = choice.clone();
                            let _ = view.update(cx, |v, cx| v.pick(choice, cx));
                        })
                        .keyboard_list_item(Ring::Inset(6.), window, cx)
                        .into_any_element(),
                );
            }
        }
        // A row Tab or an arrow focused is scrolled into view.
        let focused = rows.iter().position(|(h, _)| h.is_focused(window));
        if let Some(i) = focused
            && self.revealed != Some(i)
        {
            // The first row brings its group's heading with it.
            self.scroll
                .scroll_to_item(if i == 0 { 0 } else { rows[i].1 });
        }
        self.revealed = focused;
        self.rows = rows;
        // The whole list's height, as last laid out with no search.
        let laid = self.scroll.bounds().size.height;
        if query.trim().is_empty() && laid > px(0.) {
            self.list_height = Some(laid);
        }
        div()
            .id("hermes-model-picker")
            .role(Role::Dialog)
            .aria_modal()
            .aria_label(SheetBody::label(self, cx))
            .key_context(PICKER_CONTEXT)
            .on_action(
                cx.listener(|this, _: &SelectPrevious, window, cx| this.step(-1, window, cx)),
            )
            .on_action(cx.listener(|this, _: &SelectNext, window, cx| this.step(1, window, cx)))
            .w_full()
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(forms::field(
                l.desktop_search(),
                &self.search,
                None,
                None,
                window,
                cx,
            ))
            .child(
                div()
                    .id("hermes-model-list")
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .max_h(px(360.))
                    .when_some(self.list_height, |d, h| d.h(h))
                    .track_scroll(&self.scroll)
                    .overflow_y_scroll()
                    .children(items),
            )
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        HermesConnections, HermesGatewayModelChange, HermesGatewayModelDto,
        HermesModelChangeOutcome, methods,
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

    fn choice(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "custom".into(),
            model: model.into(),
        }
    }

    /// A gateway on `demo-model` offering `demo-fast`, which it holds for a
    /// confirmation until one is given.
    fn setup(cx: &mut TestAppContext) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesGatewaySettingsGet>(Default::default());
        daemon.returns::<methods::HermesGatewayModelGet>(HermesGatewayModelDto {
            available: true,
            current: Some(choice("demo-model")),
            options: vec![
                option("custom", "demo-model", "Demo Model"),
                option("custom", "demo-fast", "demo-fast"),
            ],
            detected_context_length: None,
        });
        daemon.on::<methods::HermesGatewayModelSet>(|params| {
            let confirmed = params["confirmed"].as_bool() == Some(true);
            let model = params["choice"]["model"].as_str().unwrap().to_string();
            Ok(serde_json::to_value(HermesGatewayModelChange {
                outcome: if confirmed {
                    HermesModelChangeOutcome::Made
                } else {
                    HermesModelChangeOutcome::Confirm
                },
                reason: None,
                current: Some(choice(if confirmed { &model } else { "demo-model" })),
                warning: (!confirmed).then(|| "Above the price threshold.".to_string()),
                stale_tasks: vec![],
                routed_tools: vec![],
                notice: None,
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

    fn pick_fast(stores: &Stores, window: &mut Window, cx: &mut App) {
        let drawn = stores.hermes_admin.read(cx).opened();
        change(
            stores,
            &drawn,
            choice("demo-fast"),
            Some(choice("demo-model")),
            false,
            window,
            cx,
        );
    }

    /// A pick the gateway holds is asked about with its own words: Cancel
    /// sends nothing more; Yes sends the same pick once more, confirmed,
    /// for the connection it was asked on.
    #[gpui_kit::test]
    fn a_held_pick_is_asked_and_yes_sends_it_once_confirmed(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        vcx.update(|window, cx| pick_fast(&stores, window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesGatewayModelSet>().len(), 1);
        stores.hermes_admin.read_with(vcx, |a, _| {
            assert_eq!(a.model.current(), Some(&choice("demo-model")));
            assert!(!a.model.busy());
        });

        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        vcx.update(|window, cx| pick_fast(&stores, window, cx));
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayModelSet>();
        assert_eq!(sent.len(), 3);
        assert_eq!(sent[2]["confirmed"], true);
        assert_eq!(sent[2]["choice"]["model"], "demo-fast");
        assert_eq!(sent[2]["seen"]["model"], "demo-model");
        assert_eq!(sent[2]["connection"], "0a1b2c3d:a");
        stores.hermes_admin.read_with(vcx, |a, _| {
            assert_eq!(a.model.current(), Some(&choice("demo-fast")));
        });
    }

    /// The question's Yes is good only for the connection it was asked on.
    #[gpui_kit::test]
    fn a_yes_after_a_switch_sends_nothing(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        vcx.update(|window, cx| pick_fast(&stores, window, cx));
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
        assert_eq!(daemon.calls::<methods::HermesGatewayModelSet>().len(), 1);
    }

    /// No pick or Yes is sent while the gateway settings are read-only (a
    /// change Hermes didn't keep): a picker or a question already open
    /// sends nothing.
    #[gpui_kit::test]
    fn nothing_is_sent_while_the_settings_are_read_only(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        daemon.returns::<methods::HermesGatewaySettingsGet>(conduit_protocol::HermesSettingsDto {
            available: true,
            settings: vec![conduit_protocol::HermesSettingDto {
                key: crate::stores::hermes_agent_settings::keys::CHECKPOINTS.into(),
                value: crate::stores::hermes_agent_settings::flag(false),
                choices: vec![],
            }],
        });
        daemon.returns::<methods::HermesGatewaySettingsSet>(
            conduit_protocol::HermesSettingChange {
                outcome: conduit_protocol::HermesSettingOutcome::Refused,
                reason: Some(conduit_protocol::HermesSettingReason::NotStored),
                setting: None,
            },
        );
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_agent_settings(cx));
        cx.run_until_parked();
        stores.hermes_admin.update(cx, |a, cx| {
            let opened = a.opened();
            a.change_agent_setting(
                &opened,
                crate::stores::hermes_agent_settings::keys::CHECKPOINTS,
                crate::stores::hermes_agent_settings::flag(true),
                crate::stores::hermes_agent_settings::flag(false),
                cx,
            );
        });
        cx.run_until_parked();
        assert!(
            stores
                .hermes_admin
                .read_with(cx, |a, _| !a.can_change_model())
        );

        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        vcx.update(|window, cx| pick_fast(&stores, window, cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesGatewayModelSet>().is_empty());
    }

    /// The picker sends a pick once, against the default it showed, and
    /// the default itself not at all.
    #[gpui_kit::test]
    fn a_pick_in_the_picker_is_sent_once_against_the_default_shown(cx: &mut TestAppContext) {
        let (daemon, stores) = setup(cx);
        let vcx = cx.add_empty_window();
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
        let picker = vcx.update(|window, cx| {
            let drawn = stores.hermes_admin.read(cx).opened();
            let parent = window.window_handle();
            cx.new(|cx| ModelPicker::new(stores.clone(), drawn, parent, window, cx))
        });
        picker.update(vcx, |p, cx| p.pick(choice("demo-model"), cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesGatewayModelSet>().is_empty());
        picker.update(vcx, |p, cx| p.pick(choice("demo-fast"), cx));
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::HermesGatewayModelSet>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["seen"]["model"], "demo-model");
        assert_eq!(sent[0]["confirmed"], false);
    }

    /// ↑ and ↓ move focus from Search to the models and between them, and
    /// from the first model back to Search; Search keeps the keys going.
    #[gpui_kit::test]
    fn up_and_down_move_between_search_and_the_models(cx: &mut TestAppContext) {
        let (_daemon, stores) = setup(cx);
        cx.update(|cx| cx.bind_keys(bindings()));
        let (picker, vcx) = cx.add_window_view(|window, cx| {
            let drawn = stores.hermes_admin.read(cx).opened();
            let parent = window.window_handle();
            ModelPicker::new(stores.clone(), drawn, parent, window, cx)
        });
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        // Where focus is: a row's place, or None for Search.
        let at = |keys: &str, vcx: &mut gpui_kit::VisualTestContext| {
            vcx.simulate_keystrokes(keys);
            vcx.run_until_parked();
            picker.update_in(vcx, |p, window, cx| {
                let row = p.rows.iter().position(|(h, _)| h.is_focused(window));
                if row.is_none() {
                    assert!(
                        gpui_kit::Focusable::focus_handle(p.search.read(cx), cx).is_focused(window)
                    );
                }
                row
            })
        };
        assert_eq!(at("down", vcx), Some(0));
        assert_eq!(at("down", vcx), Some(1));
        assert_eq!(at("down", vcx), Some(1), "the last model keeps focus");
        assert_eq!(at("up", vcx), Some(0));
        assert_eq!(at("up", vcx), None, "the first model gives it to Search");
        assert_eq!(at("up", vcx), None);
    }

    fn option(provider: &str, model: &str, name: &str) -> HermesGatewayModelOptionDto {
        HermesGatewayModelOptionDto {
            choice: HermesGatewayModelChoiceDto {
                provider: provider.into(),
                model: model.into(),
            },
            name: name.into(),
            // A provider Hermes names, and one it doesn't.
            provider_name: if provider == "custom" {
                "Demo Lab".into()
            } else {
                provider.into()
            },
            reasoning: None,
            fast: false,
        }
    }

    #[test]
    fn the_picker_finds_models_by_name_id_or_provider_grouped_under_its_name() {
        let options = vec![
            option("custom", "demo-model", "Demo Model"),
            option("openrouter", "vendor/fast-one", "Fast One"),
            option("custom", "demo-fast", "demo-fast"),
        ];
        let names = |query: &str| -> Vec<(String, Vec<String>)> {
            filtered(&options, query)
                .into_iter()
                .map(|(p, list)| (p, list.iter().map(|o| o.choice.model.clone()).collect()))
                .collect()
        };
        assert_eq!(
            names(""),
            vec![
                (
                    "Demo Lab".to_string(),
                    vec!["demo-model".to_string(), "demo-fast".to_string()]
                ),
                (
                    "openrouter".to_string(),
                    vec!["vendor/fast-one".to_string()]
                ),
            ]
        );
        assert_eq!(
            names(" FAST "),
            vec![
                (
                    "openrouter".to_string(),
                    vec!["vendor/fast-one".to_string()]
                ),
                ("Demo Lab".to_string(), vec!["demo-fast".to_string()]),
            ]
        );
        assert_eq!(
            names("openrouter"),
            vec![(
                "openrouter".to_string(),
                vec!["vendor/fast-one".to_string()]
            )]
        );
        // Under its provider's name, and found by it.
        assert_eq!(
            names("demo lab"),
            vec![(
                "Demo Lab".to_string(),
                vec!["demo-model".to_string(), "demo-fast".to_string()]
            )]
        );
        assert!(names("nothing like it").is_empty());
    }
}

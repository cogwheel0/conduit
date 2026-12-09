//! An ordered list of model ids, edited in place: per row Move Up, Move
//! Down and Remove, and Add Model… (a native menu of the models the Open
//! WebUI server lists that the list doesn't hold). Settings › Models and a group's General tab draw
//! it; each row is its model id, so a move or a remove names the id, never
//! a place in the list.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton, setting_row};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, Window, div, px};

use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};

use super::settings::Catalog;

/// Moves a row's model id one place (−1 up, +1 down).
pub(super) type MoveId = Rc<dyn Fn(&str, isize, &mut App)>;
/// Removes a row's model id.
pub(super) type RemoveId = Rc<dyn Fn(&str, &mut App)>;

/// What a row's buttons do, by the row's model id.
pub(super) struct RowActions {
    pub on_move: MoveId,
    pub on_remove: RemoveId,
}

/// A model id as a row names it: the model's name, or, with the server's
/// models read (or kept from the last read) and this one not among them,
/// "{id} (not available)".
pub(super) fn model_label(id: &str, models: Catalog<'_>, l: &L10n) -> String {
    match models.models() {
        Some(list) => list
            .iter()
            .find(|m| m.id == id)
            .map(|m| m.name.clone())
            .unwrap_or_else(|| l.desktop_admin_model_not_available(id)),
        None => id.to_string(),
    }
}

/// One row per id, in order.
pub(super) fn rows(
    prefix: &str,
    ids: &[String],
    models: Catalog<'_>,
    locked: bool,
    actions: &RowActions,
    l: &L10n,
    cx: &App,
) -> Vec<AnyElement> {
    let mut rows = vec![];
    for (pos, id) in ids.iter().enumerate() {
        let name = model_label(id, models, l);
        let mut trailing = div().flex().items_center().gap(px(2.));
        for (by, icon, text, enabled) in [
            (-1isize, IconName::ChevronUp, l.desktop_move_up(), pos > 0),
            (
                1,
                IconName::ChevronDown,
                l.desktop_move_down(),
                pos + 1 < ids.len(),
            ),
        ] {
            let on_move = actions.on_move.clone();
            let target = id.clone();
            trailing = trailing.child(
                IconButton::new(
                    ElementId::Name(format!("{prefix}-move-{by}-{id}").into()),
                    icon,
                    format!("{text}: {name}"),
                )
                .size(24., 13.)
                .disabled(locked || !enabled)
                .on_click(Rc::new(move |_, _, cx| on_move(&target, by, cx))),
            );
        }
        let on_remove = actions.on_remove.clone();
        let target = id.clone();
        trailing = trailing.child(
            IconButton::new(
                ElementId::Name(format!("{prefix}-remove-{id}").into()),
                IconName::Trash,
                format!("{}: {name}", l.desktop_workspace_remove()),
            )
            .size(24., 13.)
            .disabled(locked)
            .on_click(Rc::new(move |_, _, cx| on_remove(&target, cx))),
        );
        rows.push(setting_row(name, None, trailing, cx).into_any_element());
    }
    rows
}

/// What Add Model… offers: the server's models `ids` doesn't hold, as (id,
/// name); none with the server's models not read.
pub(super) fn addable(ids: &[String], models: Catalog<'_>) -> Vec<(String, String)> {
    match models.models() {
        Some(list) => list
            .iter()
            .filter(|m| !ids.contains(&m.id))
            .map(|m| (m.id.clone(), m.name.clone()))
            .collect(),
        None => vec![],
    }
}

/// Add Model…: a native menu of the server's models `ids` doesn't hold,
/// whose pick sends [`SettingsChoice`] `{menu, value: id}`. Off while
/// locked, with the models unread, or with none left to add.
pub(super) fn add_button(
    menu: &str,
    ids: &[String],
    models: Catalog<'_>,
    locked: bool,
    l: &L10n,
) -> Button {
    let addable = addable(ids, models);
    let menu_id = menu.to_string();
    let disabled = locked || addable.is_empty();
    Button::new(
        ElementId::Name(SharedString::from(format!("{menu}-button"))),
        l.desktop_admin_add_model_ellipsis(),
    )
    .disabled(disabled)
    .on_click(Rc::new(move |_, window: &mut Window, cx| {
        let mut native = NativeMenu::new();
        for (id, name) in &addable {
            native = native.menu(
                name.clone(),
                Box::new(SettingsChoice {
                    menu: menu_id.clone(),
                    value: id.clone(),
                }),
            );
        }
        native.show(window.mouse_position(), window, cx);
    }))
}

/// When the latest ask couldn't list the server's models: a line saying so,
/// with Try Again (beside the last list read, if any).
pub(super) fn unread_line(
    id: &str,
    models: Catalog<'_>,
    busy: bool,
    on_try_again: Rc<dyn Fn(&mut App)>,
    cx: &App,
) -> Option<AnyElement> {
    if !models.failed() {
        return None;
    }
    let l = cx.l10n();
    let t = cx.conduit();
    let said = l.desktop_ollama_models_failed();
    Some(
        div()
            .flex()
            .items_center()
            .gap(px(10.))
            .py(px(4.))
            .child(
                div()
                    .id(SharedString::from(format!("{id}-said")))
                    .role(Role::Status)
                    .aria_label(SharedString::from(said.clone()))
                    .flex_1()
                    .min_w_0()
                    .text_size(px(t.metrics.small))
                    .text_color(t.roles.text_subtle)
                    .child(said),
            )
            .child(
                Button::new(
                    ElementId::Name(format!("{id}-try-again").into()),
                    l.desktop_try_again(),
                )
                .disabled(busy)
                .on_click(Rc::new(move |_, _, cx| on_try_again(cx))),
            )
            .into_any_element(),
    )
}

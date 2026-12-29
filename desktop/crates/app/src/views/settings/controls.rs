//! Controls the Settings panes share beyond Kit's: a native pop-up button
//! (an `NSMenu` of choices with the current one checked), a checkbox, a
//! value in the secondary colour, and a pane's lead paragraph.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_components::views::focus::{ControlExt as _, Ring, pressed_fill};
use conduit_components::views::kit::{Button, ClickHandler, settings_row};
use conduit_components::views::settings::settings_section;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Div, ElementId, Hsla, Role, SharedString, Stateful, Toggled, Window, div, px,
    relative,
};

use crate::actions::SettingsChoice;
use crate::l10n::ActiveL10n as _;

/// One item of a [`popup`]: what it stores and what it says.
#[derive(Clone, Debug, PartialEq)]
pub struct Choice {
    pub value: String,
    pub label: String,
    /// A separator goes above it.
    pub separated: bool,
}

impl Choice {
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            separated: false,
        }
    }

    pub fn separated(mut self) -> Self {
        self.separated = true;
        self
    }
}

/// A macOS pop-up button: the chosen item's name and ⌃⌄; a click opens a
/// native menu of `choices` with `selected` checked, and picking one sends
/// [`SettingsChoice`] `{menu, value}` up from the window's focus.
pub fn popup(
    menu: &str,
    label: &str,
    choices: Vec<Choice>,
    selected: &str,
    disabled: bool,
    window: &mut Window,
    cx: &mut App,
) -> Stateful<Div> {
    let shown = choices
        .iter()
        .find(|c| c.value == selected)
        .map(|c| c.label.clone())
        .unwrap_or_else(|| selected.to_string());
    let menu_id = menu.to_string();
    let chosen = selected.to_string();
    popup_menu(
        menu,
        label,
        &shown,
        disabled,
        Rc::new(move || {
            let mut native = NativeMenu::new();
            for choice in &choices {
                if choice.separated {
                    native = native.separator();
                }
                native = native.menu_with_check(
                    choice.label.clone(),
                    choice.value == chosen,
                    Box::new(SettingsChoice {
                        menu: menu_id.clone(),
                        value: choice.value.clone(),
                    }),
                );
            }
            native
        }),
        window,
        cx,
    )
}

/// [`popup`] showing `shown`, whose click opens the menu `build` makes
/// (one with submenus, say).
pub fn popup_menu(
    menu: &str,
    label: &str,
    shown: &str,
    disabled: bool,
    build: Rc<dyn Fn() -> NativeMenu>,
    window: &mut Window,
    cx: &mut App,
) -> Stateful<Div> {
    let t = cx.conduit().clone();
    let r = t.roles;
    let el = div()
        .id(ElementId::Name(format!("popup-{menu}").into()))
        .role(gpui_kit::Role::ComboBox)
        .aria_label(SharedString::from(format!("{label}: {shown}")))
        // SPEC "Mac Popup": 22 tall, padding [0,6,0,9], radius 6, a
        // half-point edge, label 13, chevrons 11.
        .h(px(conduit_components::views::settings::POPUP_HEIGHT))
        .max_w(px(280.))
        .pl(px(9.))
        .pr(px(6.))
        .flex()
        .flex_none()
        .items_center()
        .gap(px(6.))
        .rounded(px(6.))
        .border(px(conduit_components::theme::HAIRLINE))
        .border_color(r.border_strong)
        .bg(conduit_components::views::kit::field_fill(&t))
        .shadow(conduit_components::views::kit::control_shadow(&t))
        .text_size(px(13.))
        .text_color(r.text)
        .when(disabled, |d| d.opacity(0.45))
        .child(
            div()
                .min_w_0()
                .truncate()
                .child(SharedString::from(shown.to_string())),
        )
        .child(icon(IconName::ChevronsUpDown, 11., r.text_subtle));
    if disabled {
        return el;
    }
    el.cursor_pointer()
        .hover(|s| s.bg(conduit_components::views::kit::field_fill_hover(&t)))
        .on_click(move |_, window, cx| {
            build().show(window.mouse_position(), window, cx);
        })
        .keyboard_control(Ring::Outset(f32::from(t.control_radius())), window, cx)
}

/// A checkbox (AppKit's): a rounded square, filled and checked when on.
pub fn checkbox(
    id: impl Into<ElementId>,
    label: impl Into<SharedString>,
    on: bool,
    on_click: ClickHandler,
    window: &mut Window,
    cx: &mut App,
) -> Stateful<Div> {
    let t = cx.conduit().clone();
    let r = t.roles;
    let fill = check_fill(on, &t);
    div()
        .id(id)
        .role(gpui_kit::Role::CheckBox)
        .aria_label(label.into())
        .aria_toggled(if on { Toggled::True } else { Toggled::False })
        .size(px(16.))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(4.))
        .bg(fill)
        .when(!on, |d| d.border_1().border_color(r.control_edge))
        .cursor_pointer()
        .active(|s| s.bg(pressed_fill(fill, &t)))
        .when(on, |d| {
            d.child(icon(IconName::Check, 11., r.control_accent_foreground))
        })
        .on_click(move |e, w, cx| on_click(e, w, cx))
        .keyboard_control(Ring::Outset(4.), window, cx)
}

fn check_fill(on: bool, t: &ConduitTheme) -> Hsla {
    if on {
        // The system accent on the Mac (native-style control).
        t.roles.control_accent
    } else {
        conduit_components::views::kit::field_fill(t)
    }
}

/// A checkbox's drawing alone, for a row that is itself the checkbox (it
/// takes the click, the keys and VoiceOver's press, once).
pub fn check_mark(on: bool, t: &ConduitTheme) -> Div {
    let r = t.roles;
    div()
        .size(px(16.))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(4.))
        .bg(check_fill(on, t))
        .when(!on, |d| d.border_1().border_color(r.control_edge))
        .when(on, |d| {
            d.child(icon(IconName::Check, 11., r.control_accent_foreground))
        })
}

/// A setting's value, in the secondary colour (an email, a version).
pub fn value(text: impl Into<SharedString>, cx: &App) -> Div {
    let t = cx.conduit();
    div()
        .max_w(px(360.))
        .truncate()
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .child(text.into())
}

/// A paragraph above a pane's groups, in the footer's voice.
#[track_caller]
pub fn lead(text: impl Into<SharedString>, cx: &App) -> Stateful<Div> {
    let t = cx.conduit();
    div()
        .id(ElementId::CodeLocation(*std::panic::Location::caller()))
        .role(Role::Label)
        .px(px(4.))
        .text_size(px(t.metrics.small + 0.5))
        .line_height(relative(1.4))
        .text_color(t.roles.text_subtle)
        .says(text)
}

/// A part of a pane whose first read failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unread {
    Failed,
    /// Try Again was pressed.
    AskedAgain,
}

/// The row that stands for what couldn't be read, with Try Again.
pub fn unread_row(
    id: &'static str,
    unread: Unread,
    retry: ClickHandler,
    cx: &mut App,
) -> AnyElement {
    let l10n = cx.l10n().clone();
    let asked = unread == Unread::AskedAgain;
    let button = Button::new(id, l10n.desktop_try_again())
        .disabled(asked)
        .on_click(retry);
    let says = if asked {
        l10n.desktop_loading()
    } else {
        l10n.desktop_action_failed()
    };
    settings_row(
        None,
        says,
        None,
        div().debug_selector(|| id.into()).child(button),
        cx,
    )
    .into_any_element()
}

/// The section `title` in its place, with [`unread_row`] in it.
pub fn unread_section(
    id: &'static str,
    title: String,
    unread: Unread,
    retry: ClickHandler,
    cx: &mut App,
) -> AnyElement {
    let row = unread_row(id, unread, retry, cx);
    settings_section(title, None, vec![row], cx).into_any_element()
}

/// A row of a group that says something in place of others: why there are none,
/// that they are being read.
#[track_caller]
pub fn note_row(text: impl Into<SharedString>, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .id(ElementId::CodeLocation(*std::panic::Location::caller()))
        .role(Role::Label)
        .px(px(12.))
        .py(px(10.))
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .says(text)
        .into_any_element()
}

/// A row of push buttons at a group's trailing edge.
pub fn buttons(children: Vec<gpui_kit::AnyElement>) -> Div {
    div()
        .w_full()
        .flex()
        .justify_end()
        .gap(px(8.))
        .children(children)
}

/// A handler that does nothing (a control drawn disabled).
pub fn noop() -> ClickHandler {
    Rc::new(|_, _, _| {})
}

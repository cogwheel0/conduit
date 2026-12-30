//! Keyboard reach, focus rings, tooltips and pressed fills: what makes a
//! drawn control behave like a Mac control.
//!
//! * **Full Keyboard Access.** With System Settings › Keyboard ›
//!   Keyboard Navigation on ([`KeyboardAccess`]), Tab reaches every control;
//!   off, it reaches text fields and lists only, as in AppKit. The app keeps
//!   the global in step with the system.
//! * **Focus ring.** A control reached from the keyboard draws a ring in the
//!   label colour at 55%, 2 pt wide and 2 pt outside its edge, following its
//!   radius ([`Ring::Outset`]); a row inside a card draws it on its own edge
//!   ([`Ring::Inset`]). A click never moves focus to a button, as on macOS.
//! * **The key loop.** A disabled control is no stop. A radio group or
//!   segmented control is one stop ([`RadioGroupExt`], [`radio_keys`]): the
//!   arrows choose inside it and the chosen option rings.
//! * **Lists.** A selected row is a wash of the text colour, whether or not
//!   its list has keyboard focus ([`selection_fill`]); a list with keyboard
//!   focus rings its selected row inside its edge ([`key_selection_ring`]),
//!   as the redesign decided (DECISIONS.md: "2 pt focus ring plus the wash
//!   on a keyboard-focused row; never the old inverted black row"). Text on
//!   a selection keeps its colours ([`on_selection`]).
//! * **Tooltips.** Every icon-only control names itself, with its shortcut
//!   when it has one ("New Chat ⌘N"), after [`TOOLTIP_DELAY`].
//! * **Pressed.** Pressed reads darker than hover: the hover fill plus a
//!   wash of the label colour, so a ghost row lands on the sheet's `press`
//!   (13% / 19%) ([`pressed_fill`]).

use std::sync::Arc;
use std::time::Duration;

use gpui_kit::prelude::*;
use gpui_kit::{
    AnyView, App, BoxShadow, Context, Div, ElementId, FocusHandle, Global, Hsla, MouseButton,
    SharedString, Stateful, Window, div, point, px,
};

use crate::theme::{ActiveConduitTheme, ConduitTheme, composite, ui_font, with_alpha};

/// How long the pointer rests on a control before its first tooltip shows
/// (MOTION.md); a neighbour's then shows at once.
pub const TOOLTIP_DELAY: Duration = Duration::from_millis(600);

/// The ring's width and its gap from the control's edge.
pub const RING_WIDTH: f32 = 2.;
pub const RING_GAP: f32 = 2.;

/// Whether Tab reaches every control (System Settings › Keyboard ›
/// Keyboard Navigation), or only text fields and lists.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyboardAccess {
    pub all_controls: bool,
}

impl Default for KeyboardAccess {
    /// Every control: the gallery and tests, which have no system setting
    /// to follow.
    fn default() -> Self {
        Self { all_controls: true }
    }
}

impl Global for KeyboardAccess {}

/// Whether Tab reaches buttons, switches and the like.
pub fn full_keyboard_access(cx: &App) -> bool {
    cx.try_global::<KeyboardAccess>()
        .copied()
        .unwrap_or_default()
        .all_controls
}

/// The chords the app binds for the commands its icon buttons also carry,
/// as menus write them (`⌘N`), so tooltips can teach them. The app installs
/// it and replaces it when a shortcut is rebound.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShortcutHints {
    pub new_chat: Option<SharedString>,
    pub toggle_sidebar: Option<SharedString>,
    pub settings: Option<SharedString>,
    pub palette: Option<SharedString>,
    pub model_picker: Option<SharedString>,
    pub stop: Option<SharedString>,
    pub send: Option<SharedString>,
    pub copy_last_reply: Option<SharedString>,
    pub quick_ask: Option<SharedString>,
    pub find: Option<SharedString>,
    /// File › New Temporary Chat (the toolbar's temporary switch).
    pub temporary_chat: Option<SharedString>,
    /// Chat › Regenerate (the last answer's Regenerate).
    pub regenerate: Option<SharedString>,
    /// Start or Stop Dictation (the composer's mic).
    pub dictate: Option<SharedString>,
    /// Chat › Read Aloud (the last answer's Read Aloud).
    pub read_aloud: Option<SharedString>,
    /// Chat › Start Voice Call (the composer's call button).
    pub voice_call: Option<SharedString>,
}

impl Global for ShortcutHints {}

/// The installed [`ShortcutHints`] (none in the gallery).
pub fn hints(cx: &App) -> ShortcutHints {
    cx.try_global::<ShortcutHints>()
        .cloned()
        .unwrap_or_default()
}

/// Where a control draws its focus ring.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Ring {
    /// Outside the edge, for a control with this corner radius.
    Outset(f32),
    /// On the edge, for a row inside a list with this corner radius.
    Inset(f32),
}

/// The ring's colour (SPEC `focus`, #8E8E93), never an accent: its
/// lightness moved (darker in light mode, lighter in dark) until it reads
/// at 3:1 on everything it is drawn over or inside: the page, the window,
/// the sidebar's surface or material, and a selected row's wash on each,
/// since a key list rings its selected row inside the wash.
pub fn ring_color(t: &ConduitTheme) -> Hsla {
    let r = &t.roles;
    let mut under = vec![r.content, r.window, t.colors.sidebar_background];
    if t.prefs.sidebar == crate::theme::SidebarStyle::Material {
        under.push(crate::theme::material_backdrop(t.dark));
    }
    let layers: Vec<Hsla> = under
        .iter()
        .flat_map(|bg| {
            [
                *bg,
                composite(r.selected, *bg),
                composite(r.selected_material, *bg),
            ]
        })
        .collect();
    crate::theme::legible_lightness(gpui_kit::rgb(0x8E8E93).into(), &layers, t.dark, 3.0)
}

/// The ring itself, as an overlay of the control (which must be
/// `relative`). It takes no clicks.
pub fn ring_overlay(ring: Ring, t: &ConduitTheme) -> Div {
    let color = ring_color(t);
    match ring {
        Ring::Outset(radius) => {
            let o = RING_GAP + RING_WIDTH;
            div()
                .debug_selector(|| "focus-ring".into())
                .absolute()
                .top(px(-o))
                .left(px(-o))
                .right(px(-o))
                .bottom(px(-o))
                .rounded(px(radius + o))
                .border_2()
                .border_color(color)
        }
        Ring::Inset(radius) => div()
            .debug_selector(|| "focus-ring".into())
            .absolute()
            .top_0()
            .left_0()
            .right_0()
            .bottom_0()
            .rounded(px(radius))
            .border_2()
            .border_color(color),
    }
}

/// A rounded rectangle's outset ring as a shadow, for a control drawn as a
/// single element that cannot hold an overlay (a text field's frame).
pub fn ring_shadow(t: &ConduitTheme) -> Vec<BoxShadow> {
    vec![BoxShadow {
        color: ring_color(t),
        offset: point(px(0.), px(0.)),
        blur_radius: px(0.),
        spread_radius: px(RING_WIDTH + 1.),
        inset: false,
    }]
}

/// The fill a control shows while the pointer presses it: `hover` plus a
/// wash of the label colour (9% / 14%), so pressed always reads darker
/// than hover and a hovered ghost row lands on the sheet's `press`.
pub fn pressed_fill(hover: Hsla, t: &ConduitTheme) -> Hsla {
    let wash = with_alpha(t.roles.text, if t.dark { 0.14 } else { 0.09 });
    if hover.a >= 0.999 {
        composite(wash, hover)
    } else {
        // Both translucent: stack the washes.
        with_alpha(hover, (hover.a + wash.a).min(1.))
    }
}

/// A list's selection fill: the wash of the text colour, whether or not
/// the list has keyboard focus (`key`): a key list shows its focus with
/// [`key_selection_ring`], never by inverting the row.
pub fn selection_fill(t: &ConduitTheme, key: bool) -> Hsla {
    let _ = key;
    t.roles.selected
}

/// The ring a list with keyboard focus draws inside its selected row's
/// edge (rows of `radius`): the wash stays, the ring says where the keys
/// act.
pub fn key_selection_ring(radius: f32, t: &ConduitTheme) -> Div {
    ring_overlay(Ring::Inset(radius), t).debug_selector(|| "key-selection".into())
}

/// A selectable row's selection, for every row a list with keyboard focus
/// can stand on: the wash when `selected`, and the ring inside its edge
/// when its list has the keyboard (`key`). The two always come together,
/// so no row shows the wash alone while its list is key.
pub trait SelectionExt: Styled + ParentElement + Sized {
    fn selection(self, selected: bool, key: bool, t: &ConduitTheme) -> Self {
        self.selection_in(selected, key, t.roles.selected, t)
    }

    /// [`SelectionExt::selection`] on the sidebar's material: its own
    /// wash (SPEC `sel-material`, 10% / 14%), the same ring.
    fn sidebar_selection(self, selected: bool, key: bool, t: &ConduitTheme) -> Self {
        self.selection_in(selected, key, t.roles.selected_material, t)
    }

    /// The selection in `wash`.
    fn selection_in(self, selected: bool, key: bool, wash: Hsla, t: &ConduitTheme) -> Self {
        let mut el = self;
        if selected {
            el = el.bg(wash);
        }
        if selected && key {
            el = el
                .relative()
                .child(key_selection_ring(f32::from(t.row_radius()), t));
        }
        el
    }
}

impl<E: Styled + ParentElement> SelectionExt for E {}

/// `color` (a selected row's title, date or glyph) as drawn on its
/// selection: unchanged, since the selection is a light wash whether or
/// not its list is key.
pub fn on_selection(color: Hsla, t: &ConduitTheme, key: bool) -> Hsla {
    let _ = (t, key);
    color
}

/// Text on a key list's selection: the text colour (the row is a wash,
/// not inverted).
pub fn selection_ink(t: &ConduitTheme) -> Hsla {
    t.roles.text
}

/// Secondary text on a key list's selection: the selected row's
/// secondary colour (AA on the wash).
pub fn selection_ink_subtle(t: &ConduitTheme) -> Hsla {
    t.roles.selected_text_subtle
}

/// Where a key takes the choice in a radio group or segmented control of
/// `count` options from `selected`: ← and ↑ the option before, → and ↓ the
/// one after (stopping at the ends, as AppKit's), Home and End the ends.
/// `None` for any other key, or when the choice would not change.
pub fn radio_step(key: &str, selected: usize, count: usize) -> Option<usize> {
    radio_step_past(key, selected, count, |_| false)
}

/// [`radio_step`], passing over the options `off` says are disabled (an
/// arrow takes the next one it may choose; Home and End the first and
/// last).
pub fn radio_step_past(
    key: &str,
    selected: usize,
    count: usize,
    off: impl Fn(usize) -> bool,
) -> Option<usize> {
    let mut on = (0..count).filter(|&i| !off(i));
    let next = match key {
        "left" | "up" => (0..selected.min(count)).rev().find(|&i| !off(i))?,
        "right" | "down" => on.find(|&i| i > selected)?,
        "home" => on.next()?,
        "end" => on.next_back()?,
        _ => return None,
    };
    (next != selected).then_some(next)
}

/// A radio group's key handler: an arrow chooses through `on_select`
/// ([`radio_step`]); one pressed at an end stays in the group.
pub fn radio_keys(
    selected: usize,
    count: usize,
    on_select: Option<crate::views::kit::SelectHandler>,
) -> impl Fn(&gpui_kit::KeyDownEvent, &mut Window, &mut App) + 'static {
    radio_keys_past(selected, vec![false; count], on_select)
}

/// [`radio_keys`] for options some of which are disabled (`off[i]`): the
/// arrows pass over those ([`radio_step_past`]).
pub fn radio_keys_past(
    selected: usize,
    off: Vec<bool>,
    on_select: Option<crate::views::kit::SelectHandler>,
) -> impl Fn(&gpui_kit::KeyDownEvent, &mut Window, &mut App) + 'static {
    move |ev, window, cx| {
        let k = &ev.keystroke;
        if k.modifiers.modified() {
            return;
        }
        let step = radio_step_past(&k.key, selected, off.len(), |i| off[i]);
        if let Some(next) = step {
            if let Some(h) = &on_select {
                h(next, window, cx);
            }
            cx.stop_propagation();
        } else if matches!(k.key.as_str(), "left" | "right" | "up" | "down") {
            cx.stop_propagation();
        }
    }
}

/// A radio group drawn where no window is at hand (a builder taking
/// `&App`) as one key-view stop, as AppKit's: its chosen option is the stop.
pub trait RadioGroupExt: Sized {
    /// The group: with Full Keyboard Access, the arrows choose
    /// ([`radio_step`]) while its chosen option has focus.
    fn radio_group(
        self,
        selected: usize,
        count: usize,
        on_select: Option<crate::views::kit::SelectHandler>,
        cx: &App,
    ) -> Self;
    /// An option with no fill of its own. The chosen one is the group's one
    /// stop, with its ring `RING_GAP` outside its content while it has
    /// keyboard focus (laid out so nothing moves, as
    /// [`ControlExt::keyboard_outline`]); a click focuses none. The option's
    /// id must come from [`radio_option_id`], so focus stays with the
    /// choice as the arrows move it.
    fn radio_option_outline(self, on: bool, radius: f32, cx: &App) -> Self;
}

/// A radio option's element id: the chosen option keeps one id whichever
/// it is, so its focus (kept under its id) follows the choice.
pub fn radio_option_id(group: &str, index: usize, on: bool) -> ElementId {
    if on {
        ElementId::Name(format!("{group}-chosen").into())
    } else {
        ElementId::NamedInteger(group.to_string().into(), index as u64)
    }
}

impl RadioGroupExt for Stateful<Div> {
    fn radio_group(
        self,
        selected: usize,
        count: usize,
        on_select: Option<crate::views::kit::SelectHandler>,
        cx: &App,
    ) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        self.on_key_down(radio_keys(selected, count, on_select))
    }

    fn radio_option_outline(self, on: bool, radius: f32, cx: &App) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        let color = ring_color(cx.conduit());
        let o = RING_GAP + RING_WIDTH;
        let el = self
            // No button's click focuses it (a right click would, else).
            .on_any_mouse_down(|_, window, _| window.prevent_default())
            .border_2()
            .border_color(with_alpha(color, 0.))
            .rounded(px(radius + o))
            .p(px(RING_GAP))
            .m(px(-o));
        if on {
            el.tab_index(0)
                .focus_visible(move |s| s.border_color(color))
        } else {
            el
        }
    }
}

/// The element's focus handle, kept across frames under its id.
pub fn control_focus_handle(id: &ElementId, window: &mut Window, cx: &mut App) -> FocusHandle {
    let key = ElementId::NamedChild(Arc::new(id.clone()), "focus".into());
    window
        .use_keyed_state(key, cx, |_, cx| cx.focus_handle())
        .read(cx)
        .clone()
}

/// What makes a drawn `Stateful<Div>` a Mac control.
pub trait ControlExt: Sized {
    /// Tab reaches it (with Full Keyboard Access on, unless `always`), it
    /// draws `ring` while focused, and a click leaves focus where it was.
    /// The element needs its id set first.
    fn keyboard_control(self, ring: Ring, window: &mut Window, cx: &mut App) -> Self;
    /// [`Self::keyboard_control`] for a list or text-like control Tab reaches
    /// whatever the system setting (as AppKit's lists and fields).
    fn keyboard_list_item(self, ring: Ring, window: &mut Window, cx: &mut App) -> Self;
    /// A tooltip naming it, with its shortcut.
    fn tip(self, label: impl Into<SharedString>, shortcut: Option<SharedString>) -> Self;
    /// For a control drawn where no window is at hand (a builder taking
    /// `&App`) with no fill of its own: Tab reaches it (with Full Keyboard
    /// Access) and its ring is a border `RING_GAP` outside its content,
    /// laid out so nothing moves. The element must have no padding or
    /// margin of its own.
    fn keyboard_outline(self, radius: f32, cx: &App) -> Self;
    /// The same for an opaque control: its ring hugs its edge.
    fn keyboard_shadow(self, cx: &App) -> Self;
    /// The same for a control with a hairline border (a pill, a card
    /// row): the border thickens to the ring while it has focus.
    fn keyboard_border(self, cx: &App) -> Self;
}

fn attach_focus(el: Stateful<Div>, ring: Ring, window: &mut Window, cx: &mut App) -> Stateful<Div> {
    let mut el = el;
    let Some(id) = el.interactivity().element_id.clone() else {
        return el;
    };
    let handle = control_focus_handle(&id, window, cx).tab_stop(true);
    let focused = handle.is_focused(window);
    let t = cx.conduit().clone();
    el.track_focus(&handle)
        // A click does not take focus from the field being typed in, as
        // AppKit's buttons do not.
        .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
        .relative()
        .when(focused, |d| d.child(ring_overlay(ring, &t)))
}

impl ControlExt for Stateful<Div> {
    fn keyboard_control(self, ring: Ring, window: &mut Window, cx: &mut App) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        attach_focus(self, ring, window, cx)
    }

    fn keyboard_list_item(self, ring: Ring, window: &mut Window, cx: &mut App) -> Self {
        attach_focus(self, ring, window, cx)
    }

    fn tip(self, label: impl Into<SharedString>, shortcut: Option<SharedString>) -> Self {
        let label = label.into();
        self.tooltip(tooltip_builder(label, shortcut))
            .tooltip_show_delay(TOOLTIP_DELAY)
    }

    fn keyboard_outline(self, radius: f32, cx: &App) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        let color = ring_color(cx.conduit());
        let o = RING_GAP + RING_WIDTH;
        self.tab_index(0)
            .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
            .border_2()
            .border_color(with_alpha(color, 0.))
            .rounded(px(radius + o))
            .p(px(RING_GAP))
            .m(px(-o))
            .focus_visible(move |s| s.border_color(color))
    }

    fn keyboard_shadow(self, cx: &App) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        let ring = ring_shadow(cx.conduit());
        self.tab_index(0)
            .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
            .focus_visible(move |s| s.shadow(ring))
    }

    fn keyboard_border(self, cx: &App) -> Self {
        if !full_keyboard_access(cx) {
            return self;
        }
        let color = ring_color(cx.conduit());
        self.tab_index(0)
            .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
            .focus_visible(move |s| s.border_2().border_color(color))
    }
}

/// A tooltip's fill and edge: SPEC's `menu` and `menu-line` (the
/// system's tooltip card).
pub fn tip_colors(t: &ConduitTheme) -> (gpui_kit::Hsla, gpui_kit::Hsla) {
    if t.dark {
        (
            gpui_kit::rgba(0x2A2A2CEB).into(),
            gpui_kit::rgba(0xFFFFFF26).into(),
        )
    } else {
        (
            gpui_kit::rgba(0xF4F4F4EB).into(),
            gpui_kit::rgba(0x00000026).into(),
        )
    }
}

/// A tooltip: the name and, after it in the secondary tone, the shortcut,
/// on the menu surface (the system draws its tooltips on a pale card).
pub struct Tip {
    pub label: SharedString,
    pub shortcut: Option<SharedString>,
}

impl Render for Tip {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        // The pointer's own height: the card starts under the cursor, as
        // AppKit places its tooltips.
        div().pl(px(2.)).pt(px(18.)).child(
            div()
                .id("tooltip")
                .debug_selector(|| "tooltip".into())
                .relative()
                // Kept whole by a list's faded edge, and over a page.
                .child(crate::views::overlays::card_marker(px(5.)))
                .flex()
                .items_center()
                .gap(px(10.))
                .px(px(7.))
                .py(px(3.))
                .rounded(px(5.))
                .bg(tip_colors(&t).0)
                .border(px(crate::theme::HAIRLINE))
                .border_color(tip_colors(&t).1)
                .shadow(vec![BoxShadow {
                    color: with_alpha(gpui_kit::black(), if t.dark { 0.45 } else { 0.14 }),
                    offset: point(px(0.), px(2.)),
                    blur_radius: px(6.),
                    spread_radius: px(0.),
                    inset: false,
                }])
                .font_family(ui_font())
                .text_size(px(11.))
                .text_color(r.text)
                .map(|d| match self.label.contains('\n') {
                    // More than a name, and as long as a server likes.
                    true => d.child(div().max_w(px(320.)).child(self.label.clone())),
                    false => d.whitespace_nowrap().child(self.label.clone()),
                })
                .when_some(self.shortcut.clone(), |d, keys| {
                    d.child(div().text_color(r.text_subtle).child(keys))
                }),
        )
    }
}

/// The builder GPUI's `tooltip` takes, for a [`Tip`].
pub fn tooltip_builder(
    label: SharedString,
    shortcut: Option<SharedString>,
) -> impl Fn(&mut Window, &mut App) -> AnyView + 'static {
    move |_, cx| {
        let (label, shortcut) = (label.clone(), shortcut.clone());
        cx.new(|_| Tip { label, shortcut }).into()
    }
}

/// A tooltip's text as one line, the way the capture notes and tests read
/// it: the name, then the shortcut after a space.
pub fn tip_text(label: &str, shortcut: Option<&str>) -> String {
    match shortcut {
        Some(k) if !k.is_empty() => format!("{label} {k}"),
        _ => label.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A control's tooltip doesn't come back once it was pressed (its menu
    /// may be open over it) until the pointer leaves the control and
    /// returns, as AppKit's tooltips (the vendored GPUI's patch 10).
    #[gpui_kit::test]
    fn a_pressed_controls_tooltip_waits_for_the_pointer_to_leave(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use std::cell::Cell;
        use std::rc::Rc;
        use std::time::Duration;

        use gpui_kit::{Modifiers, point};

        struct Blank;
        impl Render for Blank {
            fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
                div()
            }
        }
        struct Bench(Rc<Cell<usize>>);
        impl Render for Bench {
            fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
                let shown = self.0.clone();
                div().size_full().child(
                    div()
                        .id("control")
                        .absolute()
                        .top(px(10.))
                        .left(px(10.))
                        .size(px(40.))
                        .on_click(|_, _, _| {})
                        .tooltip(move |_, cx| {
                            shown.set(shown.get() + 1);
                            cx.new(|_| Blank).into()
                        }),
                )
            }
        }
        let shown = Rc::new(Cell::new(0));
        let s = shown.clone();
        let (_view, vcx) = cx.add_window_view(move |_, _| Bench(s));
        let wait = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor().advance_clock(Duration::from_secs(3));
            vcx.run_until_parked();
        };
        let on = point(px(20.), px(20.));
        vcx.simulate_mouse_move(on, None, Modifiers::none());
        wait(vcx);
        assert_eq!(shown.get(), 1, "hovered: the tooltip shows");
        vcx.simulate_click(on, Modifiers::none());
        vcx.simulate_mouse_move(point(px(22.), px(21.)), None, Modifiers::none());
        wait(vcx);
        assert_eq!(
            shown.get(),
            1,
            "pressed: it came back while the pointer stayed"
        );
        vcx.simulate_mouse_move(point(px(200.), px(200.)), None, Modifiers::none());
        wait(vcx);
        vcx.simulate_mouse_move(on, None, Modifiers::none());
        wait(vcx);
        assert_eq!(shown.get(), 2, "left and back: the tooltip shows again");
    }

    /// The first tooltip waits [`TOOLTIP_DELAY`] (600 ms, MOTION.md); while
    /// one shows, or just after, the next control's shows at once.
    #[gpui_kit::test]
    fn a_neighbouring_tooltip_shows_at_once(cx: &mut gpui_kit::TestAppContext) {
        use std::cell::Cell;
        use std::rc::Rc;
        use std::time::Duration;

        use gpui_kit::{Modifiers, point};

        struct Blank;
        impl Render for Blank {
            fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
                div()
            }
        }
        struct Bench(Rc<Cell<usize>>, Rc<Cell<usize>>);
        impl Render for Bench {
            fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
                let control = |id: &'static str, left: f32, shown: Rc<Cell<usize>>| {
                    div()
                        .id(id)
                        .absolute()
                        .top(px(10.))
                        .left(px(left))
                        .size(px(40.))
                        .tooltip(move |_, cx| {
                            shown.set(shown.get() + 1);
                            cx.new(|_| Blank).into()
                        })
                        .tooltip_show_delay(TOOLTIP_DELAY)
                };
                div()
                    .size_full()
                    .child(control("a", 10., self.0.clone()))
                    .child(control("b", 54., self.1.clone()))
            }
        }
        let (a, b) = (Rc::new(Cell::new(0)), Rc::new(Cell::new(0)));
        let (sa, sb) = (a.clone(), b.clone());
        let (_view, vcx) = cx.add_window_view(move |_, _| Bench(sa, sb));
        let advance = |vcx: &mut gpui_kit::VisualTestContext, ms: u64| {
            vcx.executor().advance_clock(Duration::from_millis(ms));
            vcx.run_until_parked();
        };
        vcx.simulate_mouse_move(point(px(30.), px(30.)), None, Modifiers::none());
        advance(vcx, 500);
        assert_eq!(a.get(), 0, "the first tooltip came early");
        advance(vcx, 150);
        assert_eq!(a.get(), 1, "the first tooltip waits 600 ms, not longer");
        vcx.simulate_mouse_move(point(px(52.), px(30.)), None, Modifiers::none());
        vcx.simulate_mouse_move(point(px(74.), px(30.)), None, Modifiers::none());
        vcx.run_until_parked();
        assert_eq!(b.get(), 1, "the neighbour's tooltip waited");
    }

    #[test]
    fn pressed_reads_darker_than_hover() {
        for dark in [false, true] {
            let t = ConduitTheme::new(
                "conduit",
                dark,
                crate::theme::DesignPrefs::default(),
                gpui_kit::rgb(crate::theme::DEFAULT_SYSTEM_ACCENT).into(),
            );
            let hover = t.roles.hover;
            let pressed = pressed_fill(hover, &t);
            assert!(
                pressed.a > hover.a,
                "pressed {pressed:?} must be stronger than hover {hover:?}"
            );
            // An opaque fill gets darker in light mode, lighter in dark.
            let solid = t.surfaces.panel;
            assert_ne!(pressed_fill(solid, &t), solid);
        }
    }

    #[test]
    fn arrows_step_through_a_radio_group_and_stop_at_its_ends() {
        assert_eq!(radio_step("right", 0, 3), Some(1));
        assert_eq!(radio_step("down", 1, 3), Some(2));
        assert_eq!(radio_step("left", 2, 3), Some(1));
        assert_eq!(radio_step("up", 1, 3), Some(0));
        // No wrapping, as AppKit's radio groups and segments.
        assert_eq!(radio_step("right", 2, 3), None);
        assert_eq!(radio_step("left", 0, 3), None);
        assert_eq!(radio_step("home", 2, 3), Some(0));
        assert_eq!(radio_step("end", 0, 3), Some(2));
        assert_eq!(radio_step("end", 2, 3), None);
        assert_eq!(radio_step("tab", 0, 3), None);
        assert_eq!(radio_step("right", 0, 0), None);
    }

    /// A key list keeps the wash under its selected row (DECISIONS.md: the
    /// ring marks the focus), and the row's text keeps its colours, which
    /// read at AA on the wash; with the system accent chosen the wash takes
    /// the accent's tint, still never a solid fill.
    #[test]
    fn a_key_list_keeps_the_wash_under_its_selection() {
        use crate::theme::contrast_ratio;
        for dark in [false, true] {
            let t = ConduitTheme::new(
                "conduit",
                dark,
                crate::theme::DesignPrefs::default(),
                gpui_kit::rgb(crate::theme::DEFAULT_SYSTEM_ACCENT).into(),
            );
            let key = composite(selection_fill(&t, true), t.roles.content);
            assert_eq!(selection_fill(&t, true), selection_fill(&t, false));
            assert!(selection_fill(&t, true).a < 0.2, "{dark}");
            let title = on_selection(t.roles.sidebar_text, &t, true);
            let date = on_selection(t.roles.selected_text_subtle, &t, true);
            assert_eq!(title, t.roles.sidebar_text);
            assert!(contrast_ratio(title, key) >= 7., "title {dark}");
            assert!(contrast_ratio(date, key) >= 4.5, "date {dark}");
            assert!(contrast_ratio(selection_ink_subtle(&t), key) >= 4.5);
            let accented = ConduitTheme::new(
                "conduit",
                dark,
                crate::theme::DesignPrefs {
                    accent: crate::theme::AccentPolicy::System,
                    ..Default::default()
                },
                gpui_kit::rgb(crate::theme::DEFAULT_SYSTEM_ACCENT).into(),
            );
            assert!(selection_fill(&accented, true).a < 0.5);
        }
    }

    struct Row {
        selected: bool,
        key: bool,
    }

    impl gpui_kit::Render for Row {
        fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let t = cx.conduit().clone();
            div()
                .size_full()
                .child(div().h(px(32.)).selection(self.selected, self.key, &t))
        }
    }

    /// A selected row in a key list rings; one in a list without the
    /// keyboard, or one not selected, does not.
    #[gpui_kit::test]
    fn a_key_lists_selected_row_rings(cx: &mut gpui_kit::TestAppContext) {
        cx.update(|cx| {
            cx.set_global(ConduitTheme::new(
                "conduit",
                false,
                crate::theme::DesignPrefs::default(),
                gpui_kit::blue(),
            ))
        });
        for (selected, key, rings) in [
            (true, true, true),
            (true, false, false),
            (false, true, false),
        ] {
            let (_, vcx) = cx.add_window_view(move |_, _| Row { selected, key });
            vcx.run_until_parked();
            assert_eq!(
                vcx.debug_bounds("key-selection").is_some(),
                rings,
                "selected {selected}, key {key}"
            );
        }
    }

    #[test]
    fn tooltips_read_name_then_shortcut() {
        assert_eq!(tip_text("New Chat", Some("⌘N")), "New Chat ⌘N");
        assert_eq!(tip_text("Copy", None), "Copy");
        assert_eq!(tip_text("Copy", Some("")), "Copy");
    }
}

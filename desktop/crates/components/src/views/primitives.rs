//! The redesign's shared primitives (slice R1): the pieces the header,
//! sidebar, chat and Settings slices are built from, sized by
//! [`Metrics`](crate::theme::Metrics) and coloured by [`Roles`] and the glass
//! recipe ([`ConduitTheme::glass`]). Each one's look and states follow the
//! component sheet and SPEC.md §3.
//!
//! * **Press.** Every pressable primitive that is not a menu button or a
//!   native-style control scales to [`motion::PRESS_SCALE`] while the
//!   pointer holds it ([`motion::press`]: 100 ms down, 160 ms back, from
//!   where it is), over the darker `pressed` fill. GPUI draws no transform
//!   on a div, so the scale is drawn: the face shrinks inside a box that
//!   keeps its size (nothing beside it moves) and the glyph is an SVG
//!   scaled with it. Keyboard presses never animate.
//! * **Demo states.** [`Demo`] lets the gallery draw a state it cannot
//!   hold still (hovered, pressed, focused) on a live control.
//!
//! [`Roles`]: crate::theme::Roles

use std::rc::Rc;
use std::sync::Arc;

use gpui_kit::AnimationExt as _;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, BoxShadow, ClickEvent, Div, ElementId, Entity, FontWeight, Hsla, MouseButton,
    Role, SharedString, Stateful, Styled, Toggled, Transformation, Window, div, px, radians,
    relative, size,
};

use crate::assets::{IconName, icon};
use crate::motion::{self, Reduced, press_scale, specs};
use crate::theme::{ActiveConduitTheme, ConduitTheme, HAIRLINE, composite, with_alpha};
use crate::views::focus::{ControlExt as _, Ring, ring_overlay};
use crate::views::kit::{ClickHandler, IconButton, on_click_or_noop};

/// A state the gallery forces on a control, so a still image can show it.
/// `Live` is the control as the app draws it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Demo {
    #[default]
    Live,
    Hover,
    Pressed,
    Focused,
    Disabled,
}

/// `el` with a [`HAIRLINE`] border in `color` on every side.
pub fn hairline<E: Styled>(mut el: E, color: Hsla) -> E {
    let w = px(HAIRLINE);
    let b = &mut el.style().border_widths;
    b.top = Some(w.into());
    b.right = Some(w.into());
    b.bottom = Some(w.into());
    b.left = Some(w.into());
    el.border_color(color)
}

fn child_id(id: &ElementId, name: &'static str) -> ElementId {
    ElementId::NamedChild(Arc::new(id.clone()), name.into())
}

/// Whether the pointer holds control `id` down, kept across frames.
fn held_state(id: &ElementId, window: &mut Window, cx: &mut App) -> Entity<bool> {
    window.use_keyed_state(child_id(id, "held"), cx, |_, _| false)
}

/// How far control `id` shows its press (0 … 1), and its held flag for
/// [`track_press`]. A forced `Demo::Pressed` is fully pressed.
pub fn press_progress(
    id: &ElementId,
    demo: Demo,
    window: &mut Window,
    cx: &mut App,
) -> (f32, Entity<bool>) {
    let held = held_state(id, window, cx);
    let down = *held.read(cx);
    let p = motion::press(child_id(id, "press"), down, window, cx);
    (if demo == Demo::Pressed { 1. } else { p }, held)
}

/// Marks `held` while the left button is down on `el`, and clears it when
/// the button comes up anywhere.
pub fn track_press(el: Stateful<Div>, held: Entity<bool>) -> Stateful<Div> {
    let set = |held: Entity<bool>, value: bool| {
        move |_: &gpui_kit::MouseDownEvent, window: &mut Window, cx: &mut App| {
            held.update(cx, |h, _| *h = value);
            window.refresh();
        }
    };
    let release = |held: Entity<bool>| {
        move |_: &gpui_kit::MouseUpEvent, window: &mut Window, cx: &mut App| {
            if *held.read(cx) {
                held.update(cx, |h, _| *h = false);
                window.refresh();
            }
        }
    };
    el.on_mouse_down(MouseButton::Left, set(held.clone(), true))
        .on_mouse_up(MouseButton::Left, release(held.clone()))
        .on_mouse_up_out(MouseButton::Left, release(held))
}

/// The fills of a round control's face.
#[derive(Clone)]
struct Face {
    fill: Hsla,
    hover: Hsla,
    pressed: Hsla,
    border: Option<Hsla>,
    shadow: Vec<BoxShadow>,
    glyph: Hsla,
}

/// What a round control is: its look, its size and its glyph.
struct Round {
    id: ElementId,
    icon: IconName,
    label: SharedString,
    size: f32,
    glyph: f32,
    face: Face,
    tooltip: Option<SharedString>,
    shortcut: Option<SharedString>,
    toggled: Option<bool>,
    demo: Demo,
    disabled: bool,
    /// Drawn in its own colours when unavailable (the empty send disc),
    /// not dimmed.
    keep_colours: bool,
    /// Shrinks while held. A button that opens a menu does not: it shows
    /// the pressed fill only, as AppKit's pull-downs.
    scales: bool,
    /// The face's debug name (tests).
    face_selector: &'static str,
    /// How far it has come in (0 … 1 of its size; 1 at rest): a control
    /// that appears scales its face as a press does, its box kept.
    appear: f32,
    on_click: Option<ClickHandler>,
}

/// The group every round face hovers with.
const ROUND_GROUP: &str = "conduit-round";

fn round(c: Round, window: &mut Window, cx: &mut App) -> Stateful<Div> {
    let t = cx.conduit().clone();
    let disabled = c.disabled || c.demo == Demo::Disabled;
    let (p, held) = press_progress(&c.id, c.demo, window, cx);
    // Becoming disabled releases a press: its release listeners go with
    // it, so a held flag kept now would draw it pressed once enabled.
    if disabled && *held.read(cx) {
        held.update(cx, |h, _| *h = false);
    }
    let s = press_scale(if disabled || !c.scales { 0. } else { p }) * c.appear;
    let down = !disabled && (*held.read(cx) || c.demo == Demo::Pressed);
    let fill = if down {
        c.face.pressed
    } else if c.demo == Demo::Hover && !disabled {
        c.face.hover
    } else {
        c.face.fill
    };
    let hover = c.face.hover;
    let face = div()
        .debug_selector(move || c.face_selector.into())
        .size(px(c.size * s))
        .flex_none()
        .rounded_full()
        .flex()
        .items_center()
        .justify_center()
        .bg(fill)
        .when_some(c.face.border, hairline)
        .when(!c.face.shadow.is_empty(), |d| {
            d.shadow(c.face.shadow.clone())
        })
        .when(!down && !disabled, |d| {
            d.group_hover(ROUND_GROUP, move |st| st.bg(hover))
        })
        .child(
            icon(c.icon, c.glyph, c.face.glyph)
                .with_transformation(Transformation::scale(size(s, s))),
        );
    let radius = c.size / 2.;
    let el = div()
        .id(c.id)
        .group(ROUND_GROUP)
        .role(Role::Button)
        .aria_label(c.label.clone())
        .when_some(c.toggled, |d, on| d.aria_toggled(Toggled::from(on)))
        .when_some(c.shortcut.clone(), |d, k| d.aria_keyshortcuts(k))
        .relative()
        .size(px(c.size))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .when(disabled && !c.keep_colours, |d| d.opacity(0.4))
        .child(face)
        .when(c.demo == Demo::Focused, |d| {
            d.child(ring_overlay(Ring::Outset(radius), &t))
        });
    if disabled {
        // An unavailable control still says why, when it has a reason (the
        // send disc waiting on the connection, Save Chat while the answer
        // is written): only its press, click and Tab stop go.
        return match c.tooltip {
            Some(why) => el.tip(why, None),
            None => el,
        };
    }
    let tip = c.tooltip.unwrap_or(c.label);
    track_press(el, held)
        .cursor_pointer()
        .on_click(on_click_or_noop(c.on_click))
        .keyboard_control(Ring::Outset(radius), window, cx)
        .tip(tip, c.shortcut)
}

/// The glyph size for a round button `size` points across (SPEC: 16 in a
/// 32, 18 in a 36; the phone's 44 takes 20).
fn glyph_for(size: f32) -> f32 {
    if size >= 44. {
        20.
    } else if size >= 36. {
        18.
    } else {
        16.
    }
}

/// A round glass button (SPEC "Glass Button"): the sidebar toggle, search,
/// compose, scroll to the bottom. 32 (Comfortable 36) by default;
/// [`GlassButton::large`] is the phone's 44.
#[derive(IntoElement)]
pub struct GlassButton {
    id: ElementId,
    icon: IconName,
    label: SharedString,
    size: Option<f32>,
    tooltip: Option<SharedString>,
    shortcut: Option<SharedString>,
    toggled: Option<bool>,
    tint: Option<Hsla>,
    demo: Demo,
    disabled: bool,
    appear: f32,
    on_click: Option<ClickHandler>,
}

impl GlassButton {
    pub fn new(id: impl Into<ElementId>, icon: IconName, label: impl Into<SharedString>) -> Self {
        Self {
            id: id.into(),
            icon,
            label: label.into(),
            size: None,
            tooltip: None,
            shortcut: None,
            toggled: None,
            tint: None,
            demo: Demo::Live,
            disabled: false,
            appear: 1.,
            on_click: None,
        }
    }
    /// How far it has come in as it appears (its face scaled by this, its
    /// box kept): the scroll-to-bottom button's 0.9 → 1.
    pub fn appear(mut self, scale: f32) -> Self {
        self.appear = scale.clamp(0., 1.);
        self
    }
    /// A button that shows a state: read as a toggle by VoiceOver and
    /// drawn in its pressed fill while on (the sidebar's search while
    /// its field is open, the side pane while it shows).
    pub fn toggled(mut self, on: bool) -> Self {
        self.toggled = Some(on);
        self
    }
    /// The glyph in another tone (a warning's danger red).
    pub fn tint(mut self, color: Hsla) -> Self {
        self.tint = Some(color);
        self
    }
    /// The phone's 44 pt size.
    pub fn large(mut self) -> Self {
        self.size = Some(44.);
        self
    }
    pub fn tooltip(mut self, text: impl Into<SharedString>) -> Self {
        self.tooltip = Some(text.into());
        self
    }
    pub fn shortcut(mut self, keys: Option<SharedString>) -> Self {
        self.shortcut = keys.filter(|k| !k.is_empty());
        self
    }
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

impl RenderOnce for GlassButton {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let g = t.glass();
        let size = self.size.unwrap_or(t.metrics.glass_button);
        let pressed = composite(t.roles.pressed, g.fill);
        let on = self.toggled == Some(true);
        round(
            Round {
                id: self.id,
                icon: self.icon,
                label: self.label,
                size,
                glyph: glyph_for(size),
                face: Face {
                    fill: if on { pressed } else { g.fill },
                    hover: if on { pressed } else { g.hover },
                    pressed,
                    border: Some(g.border),
                    shadow: g.shadow,
                    glyph: self.tint.unwrap_or(t.roles.text),
                },
                tooltip: self.tooltip,
                shortcut: self.shortcut,
                toggled: self.toggled,
                demo: self.demo,
                disabled: self.disabled,
                keep_colours: false,
                scales: true,
                face_selector: "press-face",
                appear: self.appear,
                on_click: self.on_click,
            },
            window,
            cx,
        )
    }
}

/// One button of a [`GlassPair`].
pub struct PairItem {
    pub id: ElementId,
    pub icon: IconName,
    pub label: SharedString,
    pub shortcut: Option<SharedString>,
    /// Its hover label when not its name (why it is off).
    pub tooltip: Option<SharedString>,
    pub disabled: bool,
    pub on_click: Option<ClickHandler>,
    /// It opens a menu (the header's More): pressed, it shows the pressed
    /// fill without shrinking.
    pub opens_menu: bool,
}

impl PairItem {
    pub fn new(id: impl Into<ElementId>, icon: IconName, label: impl Into<SharedString>) -> Self {
        Self {
            id: id.into(),
            icon,
            label: label.into(),
            shortcut: None,
            tooltip: None,
            disabled: false,
            on_click: None,
            opens_menu: false,
        }
    }
    pub fn shortcut(mut self, keys: Option<SharedString>) -> Self {
        self.shortcut = keys.filter(|k| !k.is_empty());
        self
    }
    /// Its hover label in place of its name.
    pub fn tooltip(mut self, text: impl Into<SharedString>) -> Self {
        self.tooltip = Some(text.into());
        self
    }
    /// Unavailable for now (Save Chat before the chat has an answer).
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
    /// The button opens a menu.
    pub fn opens_menu(mut self) -> Self {
        self.opens_menu = true;
        self
    }
}

/// Two round buttons in one glass capsule (SPEC "Glass Pair"): the
/// header's compose and More. 32 tall (Comfortable 36), padding 2.
#[derive(IntoElement)]
pub struct GlassPair {
    id: ElementId,
    items: [PairItem; 2],
    /// Forced on the first button.
    demo: Demo,
}

impl GlassPair {
    pub fn new(id: impl Into<ElementId>, first: PairItem, second: PairItem) -> Self {
        Self {
            id: id.into(),
            items: [first, second],
            demo: Demo::Live,
        }
    }
    /// A state forced on the first button.
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
}

impl RenderOnce for GlassPair {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let g = t.glass();
        let height = t.metrics.glass_button;
        let inner = height - 4.;
        let clear = with_alpha(r.text, 0.);
        let mut buttons = vec![];
        for (i, item) in self.items.into_iter().enumerate() {
            buttons.push(round(
                Round {
                    id: item.id,
                    icon: item.icon,
                    label: item.label,
                    size: inner,
                    glyph: glyph_for(height),
                    face: Face {
                        fill: clear,
                        hover: r.hover,
                        pressed: r.pressed,
                        border: None,
                        shadow: vec![],
                        glyph: r.text,
                    },
                    tooltip: item.tooltip,
                    shortcut: item.shortcut,
                    toggled: None,
                    demo: if i == 0 { self.demo } else { Demo::Live },
                    disabled: item.disabled,
                    keep_colours: false,
                    scales: !item.opens_menu,
                    face_selector: if item.opens_menu {
                        "press-face-menu"
                    } else {
                        "press-face"
                    },
                    appear: 1.,
                    on_click: item.on_click,
                },
                window,
                cx,
            ));
        }
        hairline(
            div()
                .id(self.id)
                .h(px(height))
                // The hairline is inside the 2 pt padding: 60 × 32 overall
                // (SPEC), not 61.
                .p(px(2. - HAIRLINE))
                .flex()
                .flex_none()
                .items_center()
                .rounded_full()
                .bg(g.fill)
                .shadow(g.shadow),
            g.border,
        )
        .children(buttons)
    }
}

/// What the send disc shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiscState {
    /// Nothing to send: grey, not pressable.
    Empty,
    /// A draft to send: the strong colour with an up arrow.
    Ready,
    /// An answer is on its way: stop.
    Streaming,
    /// A voice call is live.
    Voice,
}

/// The composer's send disc (SPEC "Send Disc"): 28 (Comfortable 30).
#[derive(IntoElement)]
pub struct SendDisc {
    id: ElementId,
    state: DiscState,
    label: SharedString,
    tooltip: Option<SharedString>,
    shortcut: Option<SharedString>,
    demo: Demo,
    disabled: bool,
    on_click: Option<ClickHandler>,
}

impl SendDisc {
    pub fn new(id: impl Into<ElementId>, state: DiscState, label: impl Into<SharedString>) -> Self {
        Self {
            id: id.into(),
            state,
            label: label.into(),
            tooltip: None,
            shortcut: None,
            demo: Demo::Live,
            disabled: false,
            on_click: None,
        }
    }
    /// What the tooltip says, in place of the label (why it waits).
    pub fn tooltip(mut self, text: impl Into<SharedString>) -> Self {
        self.tooltip = Some(text.into());
        self
    }
    pub fn shortcut(mut self, keys: Option<SharedString>) -> Self {
        self.shortcut = keys.filter(|k| !k.is_empty());
        self
    }
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
    /// Unavailable for now (a call not ready yet): dimmed, no press. The
    /// empty disc is unavailable by its state, in its own colours.
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

impl RenderOnce for SendDisc {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let (glyph, glyph_size) = match self.state {
            DiscState::Empty | DiscState::Ready => (IconName::ArrowUp, 16.),
            DiscState::Streaming => (IconName::Square, 11.),
            DiscState::Voice => (IconName::AudioLines, 15.),
        };
        let face = if self.state == DiscState::Empty {
            Face {
                fill: r.disc_empty,
                hover: r.disc_empty,
                pressed: r.disc_empty,
                border: None,
                shadow: vec![],
                glyph: r.disc_empty_glyph,
            }
        } else {
            Face {
                fill: r.primary,
                hover: r.primary_hover,
                pressed: r.primary_pressed,
                border: None,
                shadow: vec![],
                glyph: r.primary_foreground,
            }
        };
        let size = t.metrics.disc;
        round(
            Round {
                id: self.id,
                icon: glyph,
                label: self.label,
                size,
                glyph: glyph_size,
                face,
                tooltip: self.tooltip,
                shortcut: self.shortcut,
                toggled: None,
                demo: self.demo,
                disabled: self.state == DiscState::Empty || self.disabled,
                keep_colours: self.state == DiscState::Empty,
                scales: true,
                face_selector: "press-face",
                appear: 1.,
                on_click: self.on_click,
            },
            window,
            cx,
        )
    }
}

/// The header's title over its model (SPEC "Title Block"): a borderless
/// button that opens the model picker. It opens a menu-like popover, so
/// it shows the pressed fill but does not scale (MOTION.md: menu buttons
/// press as AppKit's pull-downs do).
///
/// It gives way before its neighbours: up to 360 wide, narrower when the
/// header has less room, both lines ending in an ellipsis. A page's header
/// uses it without a picker ([`TitleBlock::pickable`]): a heading with no
/// chevron.
#[derive(IntoElement)]
pub struct TitleBlock {
    id: ElementId,
    title: SharedString,
    /// The title it had, fading out (with how far the new one is in, 0…1).
    previous: Option<(SharedString, f32)>,
    model_line: SharedString,
    label: Option<SharedString>,
    shortcut: Option<SharedString>,
    leading: Option<AnyElement>,
    read_only: bool,
    pickable: bool,
    open: bool,
    demo: Demo,
    on_click: Option<ClickHandler>,
}

/// The widest a title block draws before both lines end in an ellipsis.
pub const TITLE_BLOCK_MAX_WIDTH: f32 = 360.;

impl TitleBlock {
    /// `model_line` is the second line as shown: the model's name, or, for
    /// a read-only chat, "Read-only · {model}" in the user's language.
    pub fn new(
        id: impl Into<ElementId>,
        title: impl Into<SharedString>,
        model_line: impl Into<SharedString>,
    ) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            previous: None,
            model_line: model_line.into(),
            label: None,
            shortcut: None,
            leading: None,
            read_only: false,
            pickable: true,
            open: false,
            demo: Demo::Live,
            on_click: None,
        }
    }
    /// A lock leads the block.
    pub fn read_only(mut self, read_only: bool) -> Self {
        self.read_only = read_only;
        self
    }
    /// The picker it opens is showing.
    pub fn open(mut self, open: bool) -> Self {
        self.open = open;
        self
    }
    /// Whether it opens a picker (the default). Without one it is the
    /// page's heading: no chevron, no hover, nothing to press.
    pub fn pickable(mut self, pickable: bool) -> Self {
        self.pickable = pickable;
        self
    }
    /// What VoiceOver reads (default "{title}, {model line}").
    pub fn label(mut self, label: impl Into<SharedString>) -> Self {
        self.label = Some(label.into());
        self
    }
    /// The keys that open its picker, read with it.
    pub fn shortcut(mut self, keys: Option<SharedString>) -> Self {
        self.shortcut = keys.filter(|k| !k.is_empty());
        self
    }
    /// Drawn before the lines in place of the lock (a bot's face).
    pub fn leading(mut self, el: impl IntoElement) -> Self {
        self.leading = Some(el.into_any_element());
        self
    }
    /// The title it showed until now, `progress` (0…1) of the way through a
    /// crossfade into the new one (MOTION.md: the old text fades out, the
    /// new fades in; the block does not move).
    pub fn previous(mut self, previous: Option<(SharedString, f32)>) -> Self {
        self.previous = previous.filter(|(t, p)| !t.is_empty() && *p < 1.);
        self
    }
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

impl RenderOnce for TitleBlock {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let radius = t.radii().title_block;
        let disabled = self.demo == Demo::Disabled;
        let rest = if self.open {
            r.selected
        } else {
            with_alpha(r.text, 0.)
        };
        let forced = match self.demo {
            Demo::Hover if self.pickable => Some(r.hover),
            Demo::Pressed if self.pickable => Some(r.pressed),
            _ => None,
        };
        let label = self
            .label
            .unwrap_or_else(|| format!("{}, {}", self.title, self.model_line).into());
        let line = |text: SharedString| {
            div()
                .min_w_0()
                .truncate()
                .text_size(px(m.title))
                .line_height(relative(1.25))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(r.text)
                .child(text)
        };
        let title_line = match self.previous {
            // The new title fades in where the old one fades out, on the
            // same line; the block takes the new one's width.
            Some((old, p)) => div()
                .relative()
                .min_w_0()
                .flex()
                .child(line(self.title).opacity(p))
                .child(
                    div()
                        .absolute()
                        .top_0()
                        .left_0()
                        .right_0()
                        .flex()
                        .opacity(1. - p)
                        .child(line(old)),
                ),
            None => div().min_w_0().flex().child(line(self.title)),
        };
        let el = div()
            .id(self.id)
            .debug_selector(|| "title-block".into())
            .role(if self.pickable {
                Role::Button
            } else {
                Role::Heading
            })
            .aria_label(label)
            .when(self.pickable, |d| d.aria_expanded(self.open))
            .when(!self.pickable, |d| d.aria_level(1))
            .when_some(self.shortcut, |d, k| d.aria_keyshortcuts(k))
            .relative()
            .flex()
            .flex_shrink(1.)
            .min_w_0()
            .items_center()
            .gap(px(5.))
            .px(px(8.))
            .py(px(3.))
            .max_w(px(TITLE_BLOCK_MAX_WIDTH))
            .rounded(px(radius))
            .bg(forced.unwrap_or(rest))
            .when(disabled, |d| d.opacity(0.4))
            .map(|d| match self.leading {
                Some(el) => d.child(div().flex_none().child(el)),
                None => d.when(self.read_only, |d| {
                    d.child(icon(IconName::Lock, 11., r.text_subtle))
                }),
            })
            .child(
                div()
                    .min_w_0()
                    .overflow_hidden()
                    .flex()
                    .flex_col()
                    .child(title_line)
                    // A page with nothing to say under its title shows
                    // one line.
                    .when(!self.model_line.is_empty(), |d| {
                        d.child(
                            div()
                                .min_w_0()
                                .truncate()
                                .text_size(px(m.model_line))
                                .line_height(relative(1.25))
                                .text_color(with_alpha(r.text, 0.6))
                                .child(self.model_line),
                        )
                    }),
            )
            .when(self.pickable, |d| {
                d.child(
                    div()
                        .flex_none()
                        .child(icon(IconName::ChevronDown, 10., r.text_subtle)),
                )
            })
            .when(self.demo == Demo::Focused, |d| {
                d.child(ring_overlay(Ring::Outset(radius), &t))
            });
        if disabled || !self.pickable {
            return el;
        }
        let pressed = r.pressed;
        let hover = if self.open { r.selected } else { r.hover };
        el.cursor_pointer()
            .hover(move |s| s.bg(hover))
            .active(move |s| s.bg(pressed))
            .on_click(on_click_or_noop(self.on_click))
            .keyboard_control(Ring::Outset(radius), window, cx)
    }
}

/// One key-cap (SPEC "Keycap"): height 20, the card grey, a half-point
/// edge with a 1 pt bottom, the key at 11/500.
pub fn key_cap(key: impl Into<SharedString>, t: &ConduitTheme) -> Div {
    let r = t.roles;
    let mut cap = div()
        .flex_none()
        .h(px(20.))
        .min_w(px(20.))
        .px(px(6.))
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(t.radii().keycap))
        .bg(t.colors.card)
        .text_size(px(11.))
        .font_weight(FontWeight::MEDIUM)
        .text_color(r.text);
    cap = hairline(cap, r.border_strong);
    cap.style().border_widths.bottom = Some(px(1.).into());
    cap.child(key.into())
}

/// A chord as key-caps, 3 apart (`⇧`, `⌘`, `O`).
pub fn key_caps<S: Into<SharedString>>(keys: impl IntoIterator<Item = S>, t: &ConduitTheme) -> Div {
    div()
        .flex()
        .flex_none()
        .items_center()
        .gap(px(3.))
        .children(keys.into_iter().map(|k| key_cap(k, t)))
}

/// A grouped card's fill and the rule between its rows (SPEC
/// `group-card`, `separator`): the page in light, the card grey in dark.
pub fn group_tones(t: &ConduitTheme) -> (Hsla, Hsla) {
    let card = if t.dark {
        t.colors.card
    } else {
        crate::views::kit::grouped_tones(t).1
    };
    (card, t.roles.separator)
}

/// A grouped card (SPEC "Group Card"): radius 12, the group-card fill, a
/// half-point border; it clips its rows, which draw their own rules.
pub fn group_card(rows: Vec<AnyElement>, cx: &App) -> Div {
    let t = cx.conduit();
    let (card, _) = group_tones(t);
    hairline(
        div()
            .w_full()
            .flex()
            .flex_col()
            .rounded(px(t.radii().card))
            .bg(card)
            .overflow_hidden(),
        t.roles.border,
    )
    .children(rows)
}

/// What a [`CardRow`] ends with.
pub enum Trailing {
    None,
    /// A chevron: the row opens a page.
    Chevron,
    /// A value in secondary text, then a chevron.
    Value(SharedString),
    /// A control: a switch, a pop-up, a text field, key-caps, a slider.
    Control(AnyElement),
    /// A connection's state (dot or spinner and its word), then a chevron.
    Status(Status, SharedString),
}

/// One row of a [`group_card`] (SPEC "Settings Row"): a 40 pt icon column,
/// then the label (and a sub-label) over a half-point rule inset to the
/// label, then what it ends with. Rows that open something are buttons:
/// they take the hover and pressed fills but do not scale (as System
/// Settings' rows; the card's rules would move with them).
#[derive(IntoElement)]
pub struct CardRow {
    id: ElementId,
    icon: Option<IconName>,
    label: SharedString,
    sublabel: Option<SharedString>,
    trailing: Trailing,
    destructive: bool,
    last: bool,
    demo: Demo,
    selected: bool,
    on_click: Option<ClickHandler>,
}

impl CardRow {
    pub fn new(id: impl Into<ElementId>, label: impl Into<SharedString>) -> Self {
        Self {
            id: id.into(),
            icon: None,
            label: label.into(),
            sublabel: None,
            trailing: Trailing::None,
            destructive: false,
            last: false,
            demo: Demo::Live,
            selected: false,
            on_click: None,
        }
    }
    /// The row a list beside a detail has chosen: the page's selection
    /// fill, and VoiceOver says it is selected.
    pub fn selected(mut self, selected: bool) -> Self {
        self.selected = selected;
        self
    }
    pub fn icon(mut self, icon: IconName) -> Self {
        self.icon = Some(icon);
        self
    }
    pub fn sublabel(mut self, text: impl Into<SharedString>) -> Self {
        self.sublabel = Some(text.into());
        self
    }
    pub fn trailing(mut self, trailing: Trailing) -> Self {
        self.trailing = trailing;
        self
    }
    /// Red label and glyph (a destructive action such as Delete All Chats).
    pub fn destructive(mut self) -> Self {
        self.destructive = true;
        self
    }
    /// The card's last row: no rule under it.
    pub fn last(mut self, last: bool) -> Self {
        self.last = last;
        self
    }
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

/// What a card row's button is called for VoiceOver: its label, and the
/// state a status row shows (Connection Health, Connected), which is
/// drawn as text beside it and is no sublabel.
pub fn card_row_spoken(label: &SharedString, trailing: &Trailing) -> SharedString {
    match trailing {
        Trailing::Status(_, state) if !state.is_empty() => format!("{label}, {state}").into(),
        _ => label.clone(),
    }
}

impl RenderOnce for CardRow {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let (_, separator) = group_tones(&t);
        let tone = if self.destructive { r.danger } else { r.text };
        let pressable = !matches!(self.trailing, Trailing::Control(_));
        let disabled = self.demo == Demo::Disabled;
        let forced = match self.demo {
            Demo::Hover => Some(r.hover),
            Demo::Pressed => Some(r.pressed),
            _ => self.selected.then_some(r.selected),
        };
        if self.icon.is_some() {
            crate::views::kit::note_row_label(&self.label);
        }
        let height = if self.sublabel.is_some() { 54. } else { 40. };
        let spoken = card_row_spoken(&self.label, &self.trailing);
        let trailing: Option<AnyElement> = match self.trailing {
            Trailing::None => None,
            Trailing::Chevron => {
                Some(icon(IconName::ChevronRight, 13., r.text_faint).into_any_element())
            }
            Trailing::Value(v) => Some(
                div()
                    .flex()
                    .flex_none()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(13.))
                    .text_color(r.text_subtle)
                    .child(v)
                    .child(icon(IconName::ChevronRight, 13., r.text_faint))
                    .into_any_element(),
            ),
            Trailing::Control(c) => Some(c),
            Trailing::Status(status, label) => Some(
                div()
                    .flex()
                    .flex_none()
                    .items_center()
                    .gap(px(8.))
                    .child(status_line(status, label, cx))
                    .child(icon(IconName::ChevronRight, 13., r.text_faint))
                    .into_any_element(),
            ),
        };
        let main = div()
            .flex_1()
            .min_w_0()
            .py(px(7.))
            .pr(px(12.))
            .flex()
            .items_center()
            .gap(px(8.))
            .when(!self.last, |d| {
                d.border_b(px(HAIRLINE)).border_color(separator)
            })
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(1.))
                    .child(
                        div()
                            .truncate()
                            .text_size(px(13.))
                            .text_color(tone)
                            .child(self.label.clone()),
                    )
                    .when_some(self.sublabel.clone(), |d, s| {
                        d.child(div().text_size(px(11.)).text_color(r.text_subtle).child(s))
                    }),
            )
            .children(trailing);
        let el = div()
            .id(self.id)
            .when(pressable, |d| d.role(Role::Button).aria_label(spoken))
            .when(self.selected, |d| d.aria_selected(true))
            .when_some(self.sublabel.filter(|_| pressable), |d, s| {
                d.aria_description(s)
            })
            .debug_selector(|| "card-row".into())
            .relative()
            .w_full()
            // SPEC's 40 (54 with a sub-label) is the least: a long
            // explanation or translation wraps and the row grows with it.
            .min_h(px(height))
            .flex()
            .when_some(forced, |d, bg| d.bg(bg))
            .when(disabled, |d| d.opacity(0.4))
            .child(
                div()
                    .w(px(40.))
                    .flex_none()
                    .flex()
                    .items_center()
                    .justify_center()
                    .when_some(self.icon, |d, i| {
                        d.child(icon(
                            i,
                            16.,
                            if self.destructive {
                                r.danger
                            } else {
                                r.text_subtle
                            },
                        ))
                    }),
            )
            .child(main)
            .when(self.demo == Demo::Focused, |d| {
                d.child(ring_overlay(Ring::Inset(0.), &t))
            });
        if !pressable || disabled {
            return el;
        }
        let (hover, pressed) = (r.hover, r.pressed);
        el.cursor_pointer()
            .hover(move |s| s.bg(hover))
            .active(move |s| s.bg(pressed))
            .on_click(on_click_or_noop(self.on_click))
            .keyboard_control(Ring::Inset(0.), window, cx)
    }
}

/// A heading over a group with its explanation (SPEC "Settings
/// Heading"): 13/600 over 11 in secondary text.
pub fn settings_heading(
    id: impl Into<ElementId>,
    title: impl Into<SharedString>,
    note: Option<SharedString>,
    cx: &App,
) -> Div {
    let t = cx.conduit();
    let r = t.roles;
    div()
        .px(px(12.))
        .flex()
        .flex_col()
        .gap(px(2.))
        .child(crate::views::kit::heading(
            id,
            title,
            2,
            13.,
            FontWeight::SEMIBOLD,
            r.text,
        ))
        .when_some(note, |d, n| {
            d.child(div().text_size(px(11.)).text_color(r.text_subtle).child(n))
        })
}

/// What a connection or sync is doing, for [`status_line`]: the only
/// place green and red mean state (the maintainer's answer 5).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Connected,
    Failed,
    /// Signing in, syncing: a spinner instead of a dot.
    Working,
}

/// A 7 pt status dot: green when connected, red when failed.
pub fn status_dot(ok: bool, t: &ConduitTheme) -> Div {
    div().size(px(7.)).flex_none().rounded_full().bg(if ok {
        t.roles.success
    } else {
        t.roles.danger
    })
}

/// A connection's state (SPEC "Connection Row" status): the dot or a
/// spinner, then the label at 12 (red when failed).
pub fn status_line(status: Status, label: impl Into<SharedString>, cx: &App) -> Div {
    let label: SharedString = label.into();
    let t = cx.conduit();
    let r = t.roles;
    div()
        .flex()
        .flex_none()
        .items_center()
        .gap(px(5.))
        .text_size(px(12.))
        .text_color(if status == Status::Failed {
            r.danger
        } else {
            r.text_subtle
        })
        .child(match status {
            Status::Connected => status_dot(true, t).into_any_element(),
            Status::Failed => status_dot(false, t).into_any_element(),
            Status::Working => spinner(
                SharedString::from(format!("status-spinner-{label}")),
                12.,
                r.text_subtle,
                cx,
            ),
        })
        .child(label)
}

/// A connection in a [`group_card`] (SPEC "Connection Row"): a 28 plate
/// with its letters, the name over its meta, then its state and a
/// chevron; 50 tall, a half-point rule under it (none on the last). Its
/// state is the only colour on the page (green connected, red failed);
/// a connection whose state isn't known shows none, or a plain word.
#[derive(IntoElement)]
pub struct ConnectionRow {
    id: SharedString,
    letters: SharedString,
    name: SharedString,
    meta: SharedString,
    status: Option<(Status, SharedString)>,
    /// A plain word in secondary text where no state is known ("Active").
    note: Option<SharedString>,
    last: bool,
    selected: bool,
    on_click: Option<ClickHandler>,
}

impl ConnectionRow {
    /// `id` names the row's element and, in tests, its debug selector.
    pub fn new(
        id: impl Into<SharedString>,
        letters: impl Into<SharedString>,
        name: impl Into<SharedString>,
    ) -> Self {
        Self {
            id: id.into(),
            letters: letters.into(),
            name: name.into(),
            meta: SharedString::default(),
            status: None,
            note: None,
            last: false,
            selected: false,
            on_click: None,
        }
    }
    /// The row a list beside a detail has chosen (as [`CardRow::selected`]).
    pub fn selected(mut self, selected: bool) -> Self {
        self.selected = selected;
        self
    }
    pub fn meta(mut self, meta: impl Into<SharedString>) -> Self {
        self.meta = meta.into();
        self
    }
    pub fn status(mut self, status: Status, label: impl Into<SharedString>) -> Self {
        self.status = Some((status, label.into()));
        self
    }
    pub fn note(mut self, note: impl Into<SharedString>) -> Self {
        self.note = Some(note.into());
        self
    }
    pub fn last(mut self, last: bool) -> Self {
        self.last = last;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

/// A connection row's least height (SPEC: 50).
pub const CONNECTION_ROW: f32 = 50.;

impl RenderOnce for ConnectionRow {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let (_, separator) = group_tones(&t);
        // Name, meta and state read as one, so VoiceOver says them together.
        let spoken = [
            Some(self.name.clone()),
            (!self.meta.is_empty()).then(|| self.meta.clone()),
            self.status.as_ref().map(|(_, l)| l.clone()),
            self.note.clone(),
        ]
        .into_iter()
        .flatten()
        .map(|s| s.to_string())
        .collect::<Vec<_>>()
        .join(", ");
        let (hover, pressed) = (r.hover, r.pressed);
        let selector = self.id.to_string();
        div()
            .id(ElementId::Name(self.id))
            .role(Role::Button)
            .aria_label(SharedString::from(spoken))
            .debug_selector(move || selector)
            .when(self.selected, |d| {
                d.aria_selected(true).child(
                    // The page's selection wash, inset and rounded as a
                    // row's (SPEC), never to the card's edge.
                    div()
                        .absolute()
                        .inset(px(3.))
                        .rounded(px(t.radii().row))
                        .bg(r.selected),
                )
            })
            .relative()
            .w_full()
            .min_h(px(CONNECTION_ROW))
            .px(px(12.))
            .py(px(7.))
            .flex()
            .items_center()
            .gap(px(10.))
            .when(!self.last, |d| {
                d.border_b(px(HAIRLINE)).border_color(separator)
            })
            .cursor_pointer()
            .hover(move |s| s.bg(hover))
            .active(move |s| s.bg(pressed))
            .child(
                div()
                    .size(px(28.))
                    .flex_none()
                    .rounded(px(7.))
                    // SPEC `plate`: the text colour at 12%.
                    .bg(crate::theme::with_alpha(r.text, 0.12))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(px(10.))
                    .font_weight(FontWeight::BOLD)
                    .text_color(r.text)
                    .child(self.letters),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(1.))
                    .child(
                        div()
                            .truncate()
                            .text_size(px(13.))
                            .text_color(r.text)
                            .child(self.name),
                    )
                    .when(!self.meta.is_empty(), |d| {
                        d.child(
                            div()
                                .truncate()
                                .text_size(px(11.))
                                .text_color(r.text_subtle)
                                .child(self.meta),
                        )
                    }),
            )
            .when_some(self.status, |d, (status, label)| {
                d.child(status_line(status, label, cx))
            })
            .when_some(self.note, |d, note| {
                d.child(
                    div()
                        .flex_none()
                        .text_size(px(12.))
                        .text_color(r.text_subtle)
                        .child(note),
                )
            })
            .child(icon(IconName::ChevronRight, 13., r.text_faint))
            .on_click(on_click_or_noop(self.on_click))
            .keyboard_control(Ring::Inset(0.), window, cx)
    }
}

/// A spinner: the loader glyph turning once every 900 ms, as the chat's
/// own; still under Reduce Motion.
pub fn spinner(id: impl Into<ElementId>, size: f32, color: Hsla, cx: &App) -> AnyElement {
    let glyph = icon(IconName::LoaderCircle, size, color);
    if cx.reduce_motion() {
        return div()
            .debug_selector(|| "spinner-still".into())
            .flex_none()
            .child(glyph)
            .into_any_element();
    }
    div()
        .debug_selector(|| "spinner-turning".into())
        .flex_none()
        .child(glyph.with_animation(
            id,
            gpui_kit::Animation::new(std::time::Duration::from_millis(900)).repeat(),
            |svg, delta| {
                svg.with_transformation(Transformation::rotate(gpui_kit::percentage(delta)))
            },
        ))
        .into_any_element()
}

/// A trailing action on a [`SectionHeading`] (new folder).
pub struct HeadingAction {
    pub id: ElementId,
    pub icon: IconName,
    pub label: SharedString,
    pub on_click: Option<ClickHandler>,
}

/// A collapsible section heading (SPEC "Section Heading"): a leading
/// chevron that turns as it opens (180 ms, snapping under Reduce Motion),
/// the label at 12/600 (Comfortable 15/600), an optional count and an
/// optional trailing action.
#[derive(IntoElement)]
pub struct SectionHeading {
    id: ElementId,
    label: SharedString,
    open: bool,
    count: Option<SharedString>,
    action: Option<HeadingAction>,
    demo: Demo,
    on_toggle: Option<ClickHandler>,
}

impl SectionHeading {
    pub fn new(id: impl Into<ElementId>, label: impl Into<SharedString>, open: bool) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            open,
            count: None,
            action: None,
            demo: Demo::Live,
            on_toggle: None,
        }
    }
    pub fn count(mut self, count: impl Into<SharedString>) -> Self {
        self.count = Some(count.into());
        self
    }
    pub fn action(mut self, action: HeadingAction) -> Self {
        self.action = Some(action);
        self
    }
    pub fn demo(mut self, demo: Demo) -> Self {
        self.demo = demo;
        self
    }
    pub fn on_toggle(mut self, handler: ClickHandler) -> Self {
        self.on_toggle = Some(handler);
        self
    }
}

/// How far a heading's chevron has turned (0 closed … 1 open): a 180 ms
/// turn as it opens or closes, snapping under Reduce Motion. Keyed by `id`.
pub fn heading_turn(id: &ElementId, open: bool, window: &mut Window, cx: &mut App) -> f32 {
    motion::tween(
        child_id(id, "turn"),
        if open { 1. } else { 0. },
        specs::DISCLOSURE,
        Reduced::Snap,
        window,
        cx,
    )
}

/// The inside of a section heading (SPEC "Section Heading"), shared by
/// [`SectionHeading`] and the sidebar's list headings: the leading chevron
/// turned by `turn` (none for a heading that never closes), the label at
/// 12/600 (Comfortable 15/600) in the secondary tone, an optional count in
/// the tertiary tone, then a spacer the caller's trailing controls follow.
/// 28 (36) tall, padded 6 before and 8 after, 4 apart.
pub fn heading_face(
    label: SharedString,
    turn: Option<f32>,
    count: Option<SharedString>,
    t: &ConduitTheme,
) -> Div {
    let r = t.roles;
    let m = t.metrics;
    let comfortable = m.section > 12.;
    div()
        .relative()
        .w_full()
        .h(px(m.section_height))
        .pl(px(6.))
        .pr(px(8.))
        .flex()
        .items_center()
        .gap(px(4.))
        .rounded(px(t.radii().row))
        .when_some(turn, |d, turn| {
            d.child(
                icon(
                    IconName::ChevronRight,
                    if comfortable { 13. } else { 12. },
                    r.text_subtle,
                )
                .flex_none()
                .with_transformation(Transformation::rotate(radians(
                    turn * std::f32::consts::FRAC_PI_2,
                ))),
            )
        })
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(m.section))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(r.text_subtle)
                .child(label),
        )
        .when_some(count, |d, c| {
            d.child(
                div()
                    .flex_none()
                    .text_size(px(m.section))
                    .text_color(r.text_faint)
                    .child(c),
            )
        })
        .child(div().flex_1())
}

impl RenderOnce for SectionHeading {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let turn = heading_turn(&self.id, self.open, window, cx);
        let radius = t.radii().row;
        let forced = match self.demo {
            Demo::Hover => Some(r.hover),
            Demo::Pressed => Some(r.pressed),
            _ => None,
        };
        let el = heading_face(self.label.clone(), Some(turn), self.count, &t)
            .id(self.id)
            .role(Role::Button)
            .aria_label(self.label)
            .aria_expanded(self.open)
            .when_some(forced, |d, bg| d.bg(bg))
            .when_some(self.action, |d, a| {
                d.child(
                    IconButton::new(a.id, a.icon, a.label)
                        .size(22., 15.)
                        // The action is its own: the heading under it does
                        // not open or close as well.
                        .on_click({
                            let action = a.on_click;
                            Rc::new(move |ev, window, cx| {
                                cx.stop_propagation();
                                if let Some(h) = &action {
                                    h(ev, window, cx)
                                }
                            })
                        }),
                )
            })
            .when(self.demo == Demo::Focused, |d| {
                d.child(ring_overlay(Ring::Inset(radius), &t))
            });
        let (hover, pressed) = (r.hover, r.pressed);
        el.cursor_pointer()
            .hover(move |s| s.bg(hover))
            .active(move |s| s.bg(pressed))
            .on_click(on_click_or_noop(self.on_toggle))
            .keyboard_control(Ring::Inset(radius), window, cx)
    }
}

/// The space each tree depth indents by (SPEC: 18).
pub const TREE_INDENT: f32 = 18.;
/// How far into its column a guide line runs (SPEC: 8).
pub const TREE_GUIDE_INSET: f32 = 8.;
/// A guide line's width (SPEC: 0.75).
pub const TREE_GUIDE_WIDTH: f32 = 0.75;

/// Where a nested row sits in its tree, for [`tree_guides`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TreePlace {
    /// For each ancestor level above the parent's, outermost first: whether
    /// that ancestor has siblings after it (its guide carries on past this
    /// row).
    pub carries: Vec<bool>,
    /// The row is its parent's last child: its guide stops at half height
    /// with a tick into the row.
    pub last: bool,
}

impl TreePlace {
    /// The row's depth (1 for a child of a top-level row).
    pub fn depth(&self) -> usize {
        self.carries.len() + 1
    }
}

/// The guide lines of one nested row (SPEC "Folder Row" tree guides): an
/// overlay the row draws behind its content, `start` points from its
/// leading edge to the top level's column, `height` tall. They belong to
/// the row, so they travel with it when a folder opens or closes.
pub fn tree_guides(place: &TreePlace, start: f32, height: f32, t: &ConduitTheme) -> Div {
    let color = t.roles.border_strong;
    let line = |x: f32, top: f32, h: f32| {
        div()
            .absolute()
            .left(px(x))
            .top(px(top))
            .w(px(TREE_GUIDE_WIDTH))
            .h(px(h))
            .bg(color)
    };
    let x_at = |level: usize| start + level as f32 * TREE_INDENT + TREE_GUIDE_INSET;
    let mut guides = div()
        .debug_selector(|| "tree-guides".into())
        .absolute()
        .top_0()
        .left_0()
        .size_full();
    for (level, carries) in place.carries.iter().enumerate() {
        if *carries {
            guides = guides.child(line(x_at(level), 0., height));
        }
    }
    let parent = x_at(place.carries.len());
    if place.last {
        guides = guides.child(line(parent, 0., height / 2.)).child(
            div()
                .absolute()
                .left(px(parent))
                .top(px(height / 2.))
                .w(px(TREE_GUIDE_INSET))
                .h(px(TREE_GUIDE_WIDTH))
                .bg(color),
        );
    } else {
        guides = guides.child(line(parent, 0., height));
    }
    guides
}

/// A checkbox's drawing (SPEC "Mac Checkbox"): 14, radius 4; on, the
/// control accent with a white check 11; off, the control fill with a
/// half-point strong edge.
pub fn check_box(on: bool, t: &ConduitTheme) -> Div {
    let r = t.roles;
    let off = if t.dark {
        gpui_kit::rgb(0x3A3A3C).into()
    } else {
        gpui_kit::white()
    };
    let b = div()
        .size(px(14.))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(4.))
        .bg(if on { r.control_accent } else { off });
    if on {
        b.child(icon(IconName::Check, 11., r.control_accent_foreground))
    } else {
        hairline(b, r.border_strong)
    }
}

/// Keeps `ClickEvent` in the public signature of handlers built here.
#[doc(hidden)]
pub type _Click = ClickEvent;

#[cfg(test)]
mod tests;

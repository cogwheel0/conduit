//! The switch (SPEC "Mac Switch"), moved out of `kit.rs` whole.

use super::*;
use gpui_kit::rgb;

/// A switch, drawn as each OS draws its own (SPEC "Native controls"): the
/// Mac's, Windows' ToggleSwitch, libadwaita's GtkSwitch.
#[derive(IntoElement)]
pub struct Switch {
    id: ElementId,
    label: SharedString,
    /// The row's explanation, read after the label and state.
    description: Option<SharedString>,
    on: bool,
    disabled: bool,
    on_click: Option<ClickHandler>,
    /// The OS look drawn (default: this build's; the gallery shows others).
    style: Option<Option<crate::chrome::ChromeStyle>>,
}

impl Switch {
    pub fn new(id: impl Into<ElementId>, label: impl Into<SharedString>, on: bool) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            description: None,
            on,
            disabled: false,
            on_click: None,
            style: None,
        }
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
    /// The row's explanation (its sub-label), so a screen reader reads the
    /// label, the state and the explanation together.
    pub fn description(mut self, text: impl Into<SharedString>) -> Self {
        self.description = Some(text.into());
        self
    }
    /// Drawn as `style`'s switch (`None`: the Mac's), whatever this build is.
    pub fn style(mut self, style: Option<crate::chrome::ChromeStyle>) -> Self {
        self.style = Some(style);
        self
    }
    /// Shown dimmed and not switchable (what it controls is unavailable).
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
}

impl RenderOnce for Switch {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let shape = SwitchShape::of(
            self.style
                .unwrap_or_else(crate::chrome::ChromeStyle::native),
            self.on,
            &t,
        );
        let track = shape.track;
        let knob = shape.knob;
        let disabled = self.disabled;
        let el = div()
            .id(self.id)
            .role(Role::Switch)
            .aria_label(self.label)
            .when_some(self.description, |d, text| d.aria_description(text))
            .aria_toggled(if self.on {
                Toggled::True
            } else {
                Toggled::False
            })
            .w(px(shape.size.0))
            .h(px(shape.size.1))
            .flex_none()
            .rounded_full()
            .bg(track)
            .active(|s| s.bg(pressed_fill(track, &t)))
            .when_some(shape.outline, |d, c| d.border_1().border_color(c))
            .items_center()
            .px(px(shape.pad))
            .flex()
            .when(self.on, |d| d.justify_end())
            .when(self.disabled, |d| d.opacity(0.45))
            .when(!self.disabled, |d| d.cursor_pointer())
            .child(
                div()
                    .debug_selector(|| "switch-knob".into())
                    .size(px(shape.knob_size))
                    .rounded_full()
                    .bg(knob)
                    .when(shape.shadow, |d| d.shadow(knob_shadow(&t))),
            );
        // As a disabled button: no action and no Tab stop.
        if disabled {
            el
        } else {
            let pressed = self.on_click.clone();
            el.on_click(on_click_or_noop(self.on_click))
                // A screen reader's toggle or press (UIA's Toggle, AT-SPI's
                // "click", VoiceOver's press) switches it here. GPUI's own
                // answer presses the pointer at the node's place on screen,
                // which missed a switch scrolled into view (A-B1).
                .on_a11y_action(gpui_kit::AccessibleAction::Click, move |_, window, cx| {
                    if let Some(h) = &pressed {
                        h(&ClickEvent::default(), window, cx)
                    }
                })
                .keyboard_control(Ring::Outset(shape.size.1 / 2.), window, cx)
        }
    }
}

/// A switch's knob (SPEC "Mac Switch": 16 in a 32 × 18 track).
pub const SWITCH_KNOB: f32 = 16.;

/// A switch's track: the checked colour when on; off, a grey a white knob
/// stands out on (light #D1D1D1, about System Settings' off track, where
/// the old 12% wash left the knob at 1.3:1 to the card around it).
pub fn switch_track(on: bool, t: &ConduitTheme) -> Hsla {
    let r = t.roles;
    if on {
        r.control_accent
    } else if t.dark {
        with_alpha(r.text, 0.22)
    } else {
        with_alpha(r.text, 0.19)
    }
}

/// The knob's edge and shadow, as AppKit draws its switch: a half-point
/// ring (so a white knob keeps its edge on a white card) and a soft 1 pt
/// drop shadow.
fn knob_shadow(t: &ConduitTheme) -> Vec<BoxShadow> {
    vec![
        BoxShadow {
            color: with_alpha(gpui_kit::black(), if t.dark { 0.30 } else { 0.16 }),
            offset: point(px(0.), px(0.)),
            blur_radius: px(0.),
            spread_radius: px(0.5),
            inset: false,
        },
        BoxShadow {
            color: with_alpha(gpui_kit::black(), if t.dark { 0.35 } else { 0.14 }),
            offset: point(px(0.), px(1.)),
            blur_radius: px(1.5),
            spread_radius: px(0.),
            inset: false,
        },
    ]
}

/// One OS's switch: its size, knob and colours, on or off.
struct SwitchShape {
    size: (f32, f32),
    knob_size: f32,
    /// From the track's end to the knob's edge.
    pad: f32,
    track: Hsla,
    knob: Hsla,
    outline: Option<Hsla>,
    shadow: bool,
}

impl SwitchShape {
    fn of(style: Option<crate::chrome::ChromeStyle>, on: bool, t: &ConduitTheme) -> Self {
        use crate::chrome::ChromeStyle;
        let r = t.roles;
        let white: Hsla = gpui_kit::white();
        match style {
            // The Mac's: 32 × 18, knob 16.
            None => Self {
                size: (32., 18.),
                knob_size: SWITCH_KNOB,
                pad: 1.,
                track: switch_track(on, t),
                knob: if on {
                    r.control_accent_foreground
                } else {
                    white
                },
                outline: None,
                shadow: true,
            },
            // Windows 11's ToggleSwitch: 40 × 20, knob 12; off, an outline
            // with a dark knob (light #8A8A8A / #5D5D5D).
            Some(ChromeStyle::Windows) => {
                let (edge, off_knob): (Hsla, Hsla) = if t.dark {
                    (rgb(0x9E9E9E).into(), rgb(0xCECECE).into())
                } else {
                    (rgb(0x8A8A8A).into(), rgb(0x5D5D5D).into())
                };
                Self {
                    size: (40., 20.),
                    knob_size: 12.,
                    pad: 3.,
                    track: if on {
                        r.control_accent
                    } else {
                        with_alpha(white, 0.)
                    },
                    knob: if on {
                        r.control_accent_foreground
                    } else {
                        off_knob
                    },
                    outline: Some(if on { r.control_accent } else { edge }),
                    shadow: false,
                }
            }
            // libadwaita's GtkSwitch: 46 × 26, knob 20; off, a light grey
            // track (light #D6D6D8).
            Some(ChromeStyle::Gnome) => Self {
                size: (46., 26.),
                knob_size: 20.,
                pad: 3.,
                track: if on {
                    r.control_accent
                } else if t.dark {
                    rgb(0x48484C).into()
                } else {
                    rgb(0xD6D6D8).into()
                },
                knob: white,
                outline: None,
                shadow: true,
            },
        }
    }
}

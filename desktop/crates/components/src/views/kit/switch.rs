//! The switch (SPEC "Mac Switch"), moved out of `kit.rs` whole.

use super::*;

/// A macOS switch.
#[derive(IntoElement)]
pub struct Switch {
    id: ElementId,
    label: SharedString,
    /// The row's explanation, read after the label and state.
    description: Option<SharedString>,
    on: bool,
    disabled: bool,
    on_click: Option<ClickHandler>,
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
    /// Shown dimmed and not switchable (what it controls is unavailable).
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
}

impl RenderOnce for Switch {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let track = switch_track(self.on, &t);
        let knob = if self.on {
            r.control_accent_foreground
        } else {
            gpui_kit::white()
        };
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
            .w(px(32.))
            .h(px(18.))
            .flex_none()
            .rounded_full()
            .bg(track)
            .active(|s| s.bg(pressed_fill(track, &t)))
            .p(px(1.))
            .flex()
            .when(self.on, |d| d.justify_end())
            .when(self.disabled, |d| d.opacity(0.45))
            .when(!self.disabled, |d| d.cursor_pointer())
            .child(
                div()
                    .debug_selector(|| "switch-knob".into())
                    .size(px(SWITCH_KNOB))
                    .rounded_full()
                    .bg(knob)
                    .shadow(knob_shadow(&t)),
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
                .keyboard_control(Ring::Outset(9.), window, cx)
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

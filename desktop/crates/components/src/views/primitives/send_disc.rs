//! The composer's send disc.

use gpui_kit::AccessibleAction;

use super::*;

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
        let disabled = self.state == DiscState::Empty || self.disabled;
        let press = self.on_click.clone().filter(|_| !disabled);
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
                disabled,
                keep_colours: self.state == DiscState::Empty,
                scales: true,
                face_selector: "press-face",
                appear: 1.,
                on_click: self.on_click,
            },
            window,
            cx,
        )
        // VoiceOver's press comes as a key's does, not as a click of the
        // mouse: whoever holds a second click back lets it through.
        .when_some(press, |disc, press| {
            disc.on_a11y_action(AccessibleAction::Click, move |_, window, cx| {
                press(&ClickEvent::default(), window, cx)
            })
        })
    }
}

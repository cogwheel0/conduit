//! The edge between two panes that resizes one of them: the sidebar's
//! trailing edge, the side pane's leading one. A drag moves it, a
//! double-click puts the pane back at its default width, and with Full
//! Keyboard Access it is a Tab stop that ← and → move by a step and Home
//! and End take to the narrowest and widest. VoiceOver hears a splitter
//! named for what it does, its value the pane's width.

use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{
    App, CursorStyle, ElementId, KeyDownEvent, MouseButton, MouseDownEvent, MouseMoveEvent,
    MouseUpEvent, Orientation, Role, SharedString, Window, canvas, div, px,
};

use crate::views::focus::{ControlExt as _, Ring};

/// Which pane the edge sizes, as seen from the edge.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sizes {
    /// The pane before it (the sidebar): it widens as the edge moves right.
    Before,
    /// The pane after it (the side pane): it widens as the edge moves left.
    After,
}

/// What a key or a pointer makes of the pane's width.
pub type OnResize = Rc<dyn Fn(f32, &mut Window, &mut App)>;
pub type OnReset = Rc<dyn Fn(&mut Window, &mut App)>;
/// Told when the edge is taken hold of and let go.
pub type OnHold = Rc<dyn Fn(bool, &mut Window, &mut App)>;

/// The pane's width after a key, as ← and → move the edge itself (so ←
/// narrows a pane before the edge and widens one after it); `None` for a
/// key the edge does not take.
pub fn stepped(key: &str, width: f32, min: f32, max: f32, step: f32, sizes: Sizes) -> Option<f32> {
    let toward_right = match sizes {
        Sizes::Before => step,
        Sizes::After => -step,
    };
    let to = match key {
        "left" => width - toward_right,
        "right" => width + toward_right,
        "home" => min,
        "end" => max,
        _ => return None,
    };
    Some(to.clamp(min, max))
}

/// The pane's width with the pointer at `x` (window coordinates), the
/// pane's far side at `anchor` (a pane before the edge: its left; after
/// it: its right).
pub fn dragged(x: f32, anchor: f32, min: f32, max: f32, sizes: Sizes) -> f32 {
    match sizes {
        Sizes::Before => x - anchor,
        Sizes::After => anchor - x,
    }
    .clamp(min, max)
}

#[derive(IntoElement)]
pub struct SplitEdge {
    id: SharedString,
    label: SharedString,
    width: f32,
    min: f32,
    max: f32,
    step: f32,
    sizes: Sizes,
    anchor: f32,
    on_resize: OnResize,
    on_reset: OnReset,
    on_hold: Option<OnHold>,
}

impl SplitEdge {
    /// An edge sizing a pane `width` wide within `min`–`max`, its far side
    /// at `anchor` in the window.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: impl Into<SharedString>,
        label: impl Into<SharedString>,
        sizes: Sizes,
        anchor: f32,
        width: f32,
        (min, max): (f32, f32),
        step: f32,
        on_resize: OnResize,
        on_reset: OnReset,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            width,
            min,
            max: max.max(min),
            step,
            sizes,
            anchor,
            on_resize,
            on_reset,
            on_hold: None,
        }
    }

    /// Tells the owner while the edge is held (a page under the pointer
    /// would take the moves).
    pub fn on_hold(mut self, on_hold: OnHold) -> Self {
        self.on_hold = Some(on_hold);
        self
    }
}

impl RenderOnce for SplitEdge {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let held = window.use_keyed_state(
            ElementId::Name(format!("{}-held", self.id).into()),
            cx,
            |_, _| false,
        );
        let (min, max, step, sizes, anchor) =
            (self.min, self.max, self.step, self.sizes, self.anchor);
        let width = self.width;
        let tracker = held.read(cx).then(|| {
            let (held, on_resize, on_hold) =
                (held.clone(), self.on_resize.clone(), self.on_hold.clone());
            canvas(
                |_, _, _| {},
                move |_, _, window, _| {
                    let on_resize = on_resize.clone();
                    window.on_mouse_event(move |e: &MouseMoveEvent, phase, window, cx| {
                        if phase.bubble() {
                            on_resize(
                                dragged(f32::from(e.position.x), anchor, min, max, sizes),
                                window,
                                cx,
                            );
                        }
                    });
                    let (held, on_hold) = (held.clone(), on_hold.clone());
                    window.on_mouse_event(move |_: &MouseUpEvent, phase, window, cx| {
                        if phase.bubble() {
                            held.update(cx, |h, cx| {
                                *h = false;
                                cx.notify();
                            });
                            if let Some(on_hold) = &on_hold {
                                on_hold(false, window, cx);
                            }
                        }
                    });
                },
            )
            .absolute()
            .size_0()
        });
        let (down_held, on_reset, down_hold) =
            (held.clone(), self.on_reset.clone(), self.on_hold.clone());
        let on_key = self.on_resize.clone();
        div()
            .id(ElementId::Name(self.id.clone()))
            .role(Role::Splitter)
            .aria_label(self.label.clone())
            .aria_orientation(Orientation::Vertical)
            .aria_numeric_value(f64::from(width.round()))
            .aria_min_numeric_value(f64::from(min))
            .aria_max_numeric_value(f64::from(max))
            .aria_numeric_value_step(f64::from(step))
            .h_full()
            .w(px(6.))
            .cursor(CursorStyle::ResizeLeftRight)
            .on_mouse_down(MouseButton::Left, move |e: &MouseDownEvent, window, cx| {
                cx.stop_propagation();
                if e.click_count >= 2 {
                    down_held.update(cx, |h, cx| {
                        *h = false;
                        cx.notify();
                    });
                    on_reset(window, cx);
                    return;
                }
                down_held.update(cx, |h, cx| {
                    *h = true;
                    cx.notify();
                });
                if let Some(on_hold) = &down_hold {
                    on_hold(true, window, cx);
                }
            })
            .on_key_down(move |e: &KeyDownEvent, window, cx| {
                let k = &e.keystroke;
                if k.modifiers.modified() {
                    return;
                }
                if let Some(to) = stepped(&k.key, width, min, max, step, sizes) {
                    cx.stop_propagation();
                    on_key(to, window, cx);
                }
            })
            .keyboard_control(Ring::Inset(0.), window, cx)
            .children(tracker)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ← and → move the edge itself, so they narrow or widen the pane by
    /// which side of the edge it is; Home and End are its narrowest and
    /// widest; every result stays in range.
    #[test]
    fn keys_move_the_edge_within_the_range() {
        let at = |key, width, sizes| stepped(key, width, 220., 480., 10., sizes);
        assert_eq!(at("left", 300., Sizes::Before), Some(290.));
        assert_eq!(at("right", 300., Sizes::Before), Some(310.));
        assert_eq!(at("left", 300., Sizes::After), Some(310.));
        assert_eq!(at("right", 300., Sizes::After), Some(290.));
        assert_eq!(at("home", 300., Sizes::Before), Some(220.));
        assert_eq!(at("end", 300., Sizes::Before), Some(480.));
        assert_eq!(at("left", 225., Sizes::Before), Some(220.));
        assert_eq!(at("right", 475., Sizes::Before), Some(480.));
        assert_eq!(at("up", 300., Sizes::Before), None);
        // The pointer: a pane before the edge is as wide as the pointer is
        // far from its left; one after it, from its right.
        assert_eq!(dragged(350., 0., 220., 480., Sizes::Before), 350.);
        assert_eq!(dragged(900., 0., 220., 480., Sizes::Before), 480.);
        assert_eq!(dragged(700., 1280., 300., 900., Sizes::After), 580.);
    }
}

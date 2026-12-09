//! The edge between two panes that resizes one of them: the sidebar's
//! trailing edge, the side pane's leading one. A drag moves it, a
//! double-click puts the pane back at its default width, and with Full
//! Keyboard Access it is a Tab stop that ← and → move by a step and Home
//! and End take to the narrowest and widest. VoiceOver hears a splitter
//! named for what it does, its value the pane's width, and its own
//! increment, decrement and set-value change it as the keys do.

use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{
    AccessibleAction, App, CursorStyle, ElementId, Entity, KeyDownEvent, MouseButton,
    MouseDownEvent, MouseMoveEvent, MouseUpEvent, Orientation, Role, SharedString, Window, canvas,
    div, px,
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

/// What asks the edge to move, other than the pointer.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Move<'a> {
    /// A key, by its name: ← and → move the edge itself (so ← narrows a
    /// pane before the edge and widens one after it), Home and End.
    Key(&'a str),
    /// A screen reader's increment and decrement of the width.
    Increment,
    Decrement,
    /// A screen reader setting the width.
    To(f64),
}

/// What an edge's listener makes of the pane's width.
pub type OnResize = Rc<dyn Fn(f32, &mut Window, &mut App)>;
pub type OnReset = Rc<dyn Fn(&mut Window, &mut App)>;
/// Told when the edge is taken hold of and let go.
pub type OnHold = Rc<dyn Fn(bool, &mut Window, &mut App)>;

/// The pane's width after `ask`, within `min`–`max`; `None` for a key the
/// edge does not take.
pub fn moved(ask: Move, width: f32, min: f32, max: f32, step: f32, sizes: Sizes) -> Option<f32> {
    let toward_right = match sizes {
        Sizes::Before => step,
        Sizes::After => -step,
    };
    let to = match ask {
        Move::Key("left") => width - toward_right,
        Move::Key("right") => width + toward_right,
        Move::Key("home") => min,
        Move::Key("end") => max,
        Move::Key(_) => return None,
        Move::Increment => width + step,
        Move::Decrement => width - step,
        Move::To(to) if to.is_finite() => to as f32,
        Move::To(_) => return None,
    };
    Some(to.clamp(min, max))
}

/// The pane's width with the pointer at `x`, the pane's far side at
/// `anchor` (a pane before the edge: its left; after it: its right).
pub fn dragged(x: f32, anchor: f32, min: f32, max: f32, sizes: Sizes) -> f32 {
    match sizes {
        Sizes::Before => x - anchor,
        Sizes::After => anchor - x,
    }
    .clamp(min, max)
}

/// Where the pane's far side is, taken from the press on the edge: the
/// pane is `width` wide from there, wherever the window's content starts,
/// and the edge keeps the offset the press had.
fn anchor_at(x: f32, width: f32, sizes: Sizes) -> f32 {
    match sizes {
        Sizes::Before => x - width,
        Sizes::After => x + width,
    }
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
    on_resize: OnResize,
    on_reset: OnReset,
    on_hold: Option<OnHold>,
}

impl SplitEdge {
    /// An edge sizing a pane `width` wide within `min`–`max`.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: impl Into<SharedString>,
        label: impl Into<SharedString>,
        sizes: Sizes,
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

/// Lets go of a held edge.
fn let_go(grab: &Entity<Option<f32>>, on_hold: &Option<OnHold>, window: &mut Window, cx: &mut App) {
    grab.update(cx, |g, cx| {
        *g = None;
        cx.notify();
    });
    if let Some(on_hold) = on_hold {
        on_hold(false, window, cx);
    }
}

impl RenderOnce for SplitEdge {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        // The pane's far side while the edge is held, else `None`.
        let grab = window.use_keyed_state(
            ElementId::Name(format!("{}-held", self.id).into()),
            cx,
            |_, _| None::<f32>,
        );
        let (min, max, step, sizes, width) =
            (self.min, self.max, self.step, self.sizes, self.width);
        // Every frame, held or not, so a release that comes before the
        // frame after the press is still heard.
        let tracker = {
            let (grab, on_resize, on_hold) =
                (grab.clone(), self.on_resize.clone(), self.on_hold.clone());
            canvas(
                |_, _, _| {},
                move |_, _, window, _| {
                    let (move_grab, move_hold) = (grab.clone(), on_hold.clone());
                    window.on_mouse_event(move |e: &MouseMoveEvent, phase, window, cx| {
                        if !phase.bubble() {
                            return;
                        }
                        let Some(anchor) = *move_grab.read(cx) else {
                            return;
                        };
                        if e.pressed_button != Some(MouseButton::Left) {
                            let_go(&move_grab, &move_hold, window, cx);
                            return;
                        }
                        on_resize(
                            dragged(f32::from(e.position.x), anchor, min, max, sizes),
                            window,
                            cx,
                        );
                    });
                    let (grab, on_hold) = (grab.clone(), on_hold.clone());
                    window.on_mouse_event(move |_: &MouseUpEvent, phase, window, cx| {
                        if phase.bubble() && grab.read(cx).is_some() {
                            let_go(&grab, &on_hold, window, cx);
                        }
                    });
                },
            )
            .absolute()
            .size_0()
        };
        let (down_grab, on_reset, down_hold) =
            (grab.clone(), self.on_reset.clone(), self.on_hold.clone());
        // Keys and a screen reader's own controls: one path to the width.
        let ask = {
            let on_resize = self.on_resize.clone();
            Rc::new(move |m: Move, window: &mut Window, cx: &mut App| {
                if let Some(to) = moved(m, width, min, max, step, sizes) {
                    on_resize(to, window, cx);
                }
            })
        };
        let (on_key, on_increment, on_decrement, on_set) =
            (ask.clone(), ask.clone(), ask.clone(), ask);
        div()
            .id(ElementId::Name(self.id.clone()))
            .role(Role::Splitter)
            .aria_label(self.label.clone())
            .aria_orientation(Orientation::Vertical)
            .aria_numeric_value(f64::from(width.round()))
            .aria_min_numeric_value(f64::from(min))
            .aria_max_numeric_value(f64::from(max))
            .aria_numeric_value_step(f64::from(step))
            .on_a11y_action(AccessibleAction::Increment, move |_, window, cx| {
                on_increment(Move::Increment, window, cx)
            })
            .on_a11y_action(AccessibleAction::Decrement, move |_, window, cx| {
                on_decrement(Move::Decrement, window, cx)
            })
            .on_a11y_action(AccessibleAction::SetValue, move |data, window, cx| {
                if let Some(gpui_kit::accesskit::ActionData::NumericValue(to)) = data {
                    on_set(Move::To(*to), window, cx);
                }
            })
            .h_full()
            .w(px(6.))
            // Over the toolbar's strip the edge, not the title bar's drag
            // area, takes the press.
            .occlude()
            .cursor(CursorStyle::ResizeLeftRight)
            .on_mouse_down(MouseButton::Left, move |e: &MouseDownEvent, window, cx| {
                cx.stop_propagation();
                if e.click_count >= 2 {
                    let held = down_grab.read(cx).is_some();
                    down_grab.update(cx, |g, cx| {
                        *g = None;
                        cx.notify();
                    });
                    if held && let Some(on_hold) = &down_hold {
                        on_hold(false, window, cx);
                    }
                    on_reset(window, cx);
                    return;
                }
                let anchor = anchor_at(f32::from(e.position.x), width, sizes);
                down_grab.update(cx, |g, cx| {
                    *g = Some(anchor);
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
                if moved(Move::Key(&k.key), width, min, max, step, sizes).is_some() {
                    cx.stop_propagation();
                    on_key(Move::Key(&k.key), window, cx);
                }
            })
            .keyboard_control(Ring::Inset(0.), window, cx)
            .child(tracker)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ← and → move the edge itself, so they narrow or widen the pane by
    /// which side of the edge it is; Home and End are its narrowest and
    /// widest; every result stays in range.
    #[test]
    fn keys_and_a_screen_reader_move_the_edge_within_the_range() {
        let at = |key, width, sizes| moved(Move::Key(key), width, 220., 480., 10., sizes);
        assert_eq!(at("left", 300., Sizes::Before), Some(290.));
        assert_eq!(at("right", 300., Sizes::Before), Some(310.));
        assert_eq!(at("left", 300., Sizes::After), Some(310.));
        assert_eq!(at("right", 300., Sizes::After), Some(290.));
        assert_eq!(at("home", 300., Sizes::Before), Some(220.));
        assert_eq!(at("end", 300., Sizes::Before), Some(480.));
        assert_eq!(at("left", 225., Sizes::Before), Some(220.));
        assert_eq!(at("right", 475., Sizes::Before), Some(480.));
        assert_eq!(at("up", 300., Sizes::Before), None);
        // A screen reader's controls change the width itself, on either
        // side, within the same range.
        let asked = |m, width, sizes| moved(m, width, 220., 480., 10., sizes);
        assert_eq!(asked(Move::Increment, 300., Sizes::After), Some(310.));
        assert_eq!(asked(Move::Decrement, 300., Sizes::Before), Some(290.));
        assert_eq!(asked(Move::Increment, 475., Sizes::Before), Some(480.));
        assert_eq!(asked(Move::To(2000.), 300., Sizes::Before), Some(480.));
        assert_eq!(asked(Move::To(f64::NAN), 300., Sizes::Before), None);
        // The pointer: a pane before the edge is as wide as the pointer is
        // far from its left; one after it, from its right.
        assert_eq!(dragged(350., 0., 220., 480., Sizes::Before), 350.);
        assert_eq!(dragged(900., 0., 220., 480., Sizes::Before), 480.);
        assert_eq!(dragged(700., 1280., 300., 900., Sizes::After), 580.);
    }

    /// A sidebar's edge inside GNOME's floating frame, whose shadow puts the
    /// content 20 pt in from the window's left.
    struct Framed {
        width: Rc<std::cell::Cell<f32>>,
    }

    impl Render for Framed {
        fn render(&mut self, _: &mut Window, _: &mut gpui_kit::Context<Self>) -> impl IntoElement {
            let w = self.width.get();
            let kept = self.width.clone();
            crate::chrome::ClientFrame::new(
                crate::chrome::ChromeStyle::Gnome,
                gpui_kit::Decorations::Client {
                    tiling: gpui_kit::Tiling::default(),
                },
                false,
                true,
                div().size_full().relative().child(
                    div()
                        .absolute()
                        .top_0()
                        .bottom_0()
                        .left(px(w - 3.))
                        .child(SplitEdge::new(
                            "edge",
                            "Resize",
                            Sizes::Before,
                            w,
                            (220., 480.),
                            10.,
                            Rc::new(move |to, window, _| {
                                kept.set(to);
                                window.refresh();
                            }),
                            Rc::new(|_, _| {}),
                        )),
                ),
            )
        }
    }

    /// Wherever the content starts in the window, the edge stays under the
    /// pointer that drags it.
    #[gpui_kit::test]
    fn a_drag_keeps_the_edge_under_the_pointer_in_a_framed_window(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use gpui_kit::{Modifiers, point};
        cx.update(|cx| {
            cx.set_global(crate::theme::ConduitTheme::new(
                "conduit",
                false,
                crate::theme::DesignPrefs::default(),
                gpui_kit::blue(),
            ))
        });
        let width = Rc::new(std::cell::Cell::new(260.));
        let shown = width.clone();
        let (_, vcx) = cx.add_window_view(move |_, _| Framed { width: shown });
        vcx.run_until_parked();
        let shadow = crate::chrome::controls::SHADOW;
        let at = |x: f32| point(px(x), px(300.));
        let none = Modifiers::default();
        vcx.simulate_mouse_down(at(shadow + 260.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(shadow + 330.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_up(at(shadow + 330.), MouseButton::Left, none);
        vcx.run_until_parked();
        assert_eq!(width.get(), 330.);
    }

    /// A click on the edge too quick for a frame between its press and its
    /// release lets go of the edge: the pointer moving on leaves the width.
    #[gpui_kit::test]
    fn a_quick_click_lets_go_of_the_edge(cx: &mut gpui_kit::TestAppContext) {
        use gpui_kit::{Modifiers, MouseDownEvent, MouseUpEvent, PlatformInput, point};
        cx.update(|cx| {
            cx.set_global(crate::theme::ConduitTheme::new(
                "conduit",
                false,
                crate::theme::DesignPrefs::default(),
                gpui_kit::blue(),
            ))
        });
        let width = Rc::new(std::cell::Cell::new(260.));
        let shown = width.clone();
        let (_, vcx) = cx.add_window_view(move |_, _| Framed { width: shown });
        vcx.run_until_parked();
        let shadow = crate::chrome::controls::SHADOW;
        let at = |x: f32| point(px(x), px(300.));
        let none = Modifiers::default();
        vcx.simulate_mouse_move(at(shadow + 260.), None, none);
        vcx.update(|window, cx| {
            window.dispatch_event(
                PlatformInput::MouseDown(MouseDownEvent {
                    button: MouseButton::Left,
                    position: at(shadow + 260.),
                    modifiers: none,
                    click_count: 1,
                    first_mouse: false,
                }),
                cx,
            );
            window.dispatch_event(
                PlatformInput::MouseUp(MouseUpEvent {
                    button: MouseButton::Left,
                    position: at(shadow + 260.),
                    modifiers: none,
                    click_count: 1,
                }),
                cx,
            );
        });
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(shadow + 400.), None, none);
        vcx.run_until_parked();
        assert_eq!(width.get(), 260.);
    }
}

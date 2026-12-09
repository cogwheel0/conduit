use std::time::Duration;

use gpui_kit::prelude::*;
use gpui_kit::{
    Context, Modifiers, MouseButton, TestAppContext, VisualTestContext, Window, div, point, px,
};

use super::GlassButton;
use crate::assets::IconName;

/// One glass button at the window's top-left corner, 32 pt (the default
/// density's size).
struct OneButton;

impl Render for OneButton {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(GlassButton::new(
            "press-me",
            IconName::PanelLeft,
            "Hide Sidebar",
        ))
    }
}

fn open(cx: &mut TestAppContext, reduce_motion: bool) -> &mut VisualTestContext {
    cx.update(|cx| {
        cx.set_reduce_motion(reduce_motion);
        cx.set_global(crate::theme::ConduitTheme::new_on(
            "conduit",
            false,
            crate::theme::DesignPrefs::default(),
            gpui_kit::blue(),
            true,
        ));
    });
    let (_, vcx) = cx.add_window_view(|_, _| OneButton);
    vcx.run_until_parked();
    vcx
}

/// The face's width after `ms` milliseconds more, drawn afresh.
fn face_after(vcx: &mut VisualTestContext, ms: u64) -> f32 {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    let bounds = vcx.debug_bounds("press-face").expect("the face is drawn");
    f32::from(bounds.size.width)
}

/// Holding the pointer on a glass button shrinks its face to 0.97 within
/// the press's 100 ms; letting go brings it back within 160 ms. The box it
/// sits in keeps its size, so nothing beside it moves.
#[gpui_kit::test]
fn a_press_shrinks_the_face_and_a_release_brings_it_back(cx: &mut TestAppContext) {
    let vcx = open(cx, false);
    assert_eq!(face_after(vcx, 0), 32.);
    let at = point(px(16.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    // 32 × 0.97 = 31.04, which layout lays out on a whole point.
    let pressed = face_after(vcx, 150);
    assert!((pressed - 32. * 0.97).abs() < 0.5, "pressed face {pressed}");
    vcx.simulate_mouse_up(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    assert_eq!(face_after(vcx, 200), 32.);
}

/// Under Reduce Motion a press does not scale (the brief: press feedback
/// off); the pressed fill alone shows it.
#[gpui_kit::test]
fn under_reduce_motion_a_press_does_not_scale(cx: &mut TestAppContext) {
    let vcx = open(cx, true);
    let at = point(px(16.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    assert_eq!(face_after(vcx, 50), 32.);
    assert_eq!(face_after(vcx, 150), 32.);
}

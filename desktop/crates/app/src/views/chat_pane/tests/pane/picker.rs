//! The model picker's place and size, moved out of `chat_pane.rs` whole.

use super::*;

/// The model picker stays inside the pane as it is this frame (a
/// narrow chat beside the side pane), not the window's width or a
/// width measured before: hung from the title block (54) it would
/// end at 374 in a 360 pt pane.
#[gpui_kit::test]
fn the_model_picker_is_clamped_by_this_frames_pane_width(cx: &mut TestAppContext) {
    let (_, _, pane, vcx) = bench(cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1000.), gpui_kit::px(700.)));
    vcx.update(|_, cx| {
        cx.set_global(crate::views::main_window::PaneWidth(360.));
    });
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.toggle_picker(window, cx))
    });
    vcx.run_until_parked();
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    let picker = vcx.debug_bounds("model-menu").expect("the picker is open");
    assert!(
        f32::from(picker.right()) <= 360. - 8. + 0.5,
        "the picker ends at {:?}, past the 360 pt pane",
        picker.right()
    );
}

/// The model picker at SPEC's size ("Model Picker"): 340 wide.
#[gpui_kit::test]
fn the_model_picker_is_specs_width(cx: &mut TestAppContext) {
    let (_, _, pane, vcx) = bench(cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1280.), gpui_kit::px(860.)));
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.toggle_picker(window, cx))
    });
    vcx.run_until_parked();
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    let picker = vcx.debug_bounds("model-menu").expect("the picker is open");
    assert_eq!(f32::from(picker.size.width), 340.);
}

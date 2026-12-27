//! The keyboard in the dock: the message box, and the waiting messages and
//! question over it.

use super::*;

fn draw(vcx: &mut VisualTestContext) {
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
}

#[gpui_kit::test]
fn a_click_in_the_dock_leaves_the_keyboard_in_the_message_box(cx: &mut TestAppContext) {
    let (_daemon, _stores, pane, vcx) = bench(cx);
    // A window in the back has no focus to tell of.
    vcx.update(|window, _| window.activate_window());
    draw(vcx);
    // As a click on a waiting message's button does, which takes no focus.
    pane.update_in(vcx, |p, window, cx| {
        let dock = p.dock_focus.clone();
        window.focus(&dock, cx);
    });
    draw(vcx);
    vcx.simulate_input("And the north side?");
    let typed = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(typed, "And the north side?");
}

#[gpui_kit::test]
fn what_took_the_keyboard_elsewhere_keeps_it(cx: &mut TestAppContext) {
    let (_daemon, _stores, pane, vcx) = bench(cx);
    // A window in the back has no focus to tell of.
    vcx.update(|window, _| window.activate_window());
    draw(vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.find_open = true;
        let dock = p.dock_focus.clone();
        window.focus(&dock, cx);
        p.find_input.update(cx, |s, cx| s.focus(window, cx));
    });
    draw(vcx);
    pane.update_in(vcx, |p, window, cx| {
        assert!(!p.composer.read(cx).has_keyboard(window, cx));
    });
}

//! Whether a notification's banner could be seen in the main window.

use gpui_kit::{TestAppContext, VisualTestContext, WindowVisibility};

use crate::stores::rpc::fake::FakeDaemon;

/// Closed to the menu bar, minimized, hidden with ⌘H or fully covered, the
/// window shows no banner; back on screen it does.
#[gpui_kit::test]
fn a_banner_is_seen_only_while_the_main_window_is_on_screen(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.update(|_, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        cx.global_mut::<crate::AppState>().main_view = Some(view.clone());
    });
    let seen = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        vcx.update(|_, cx| crate::desktop::on_screen(cx).banner_seen)
    };
    assert!(seen(vcx));
    view.update(vcx, |v, cx| v.leaving_screen(cx));
    assert!(!seen(vcx), "closed to the menu bar");
    // macOS orders it out just after, and shows it again.
    vcx.simulate_visibility_change(WindowVisibility::Hidden);
    vcx.simulate_visibility_change(WindowVisibility::Visible);
    assert!(seen(vcx));
    vcx.simulate_visibility_change(WindowVisibility::Hidden);
    assert!(!seen(vcx), "minimized, hidden or covered");
}

//! The composer's menus and their keys (moved whole from `composer.rs`).

use super::*;

#[test]
fn the_arrows_wrap_a_menu_from_its_last_row_to_its_first() {
    assert_eq!(menu_step("down", 0, 3), 1);
    assert_eq!(menu_step("down", 2, 3), 0, "↓ on the last wraps");
    assert_eq!(menu_step("up", 0, 3), 2, "↑ on the first wraps");
    assert_eq!(menu_step("up", 2, 3), 1);
    assert_eq!(menu_step("down", 0, 1), 0);
    assert_eq!(menu_step("down", 0, 0), 0, "nothing to move through");
    assert_eq!(menu_step("down", 7, 3), 0, "a list that shrank");
}

/// Over a page in an answer the menu takes the page's clicks, so one beside
/// it has to close it there as well as over the chat.
#[gpui_kit::test]
fn a_click_beside_a_menu_closes_it(cx: &mut TestAppContext) {
    let (view, cx, _) = composer(cx);
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::PromptsList>(
        serde_json::from_value(serde_json::json!({
            "prompts": [{"command": "/tides", "title": "Tides"}]
        }))
        .unwrap(),
    );
    let store = cx.new(|_| ComposerStore::new(daemon.rpc(), None));
    view.update(cx, |c, _| c.composer = store);
    cx.simulate_input("/");
    cx.run_until_parked();
    let open = |cx: &mut gpui_kit::VisualTestContext| view.read_with(cx, |c, _| c.menu.is_some());
    assert!(open(cx));
    let corner = cx.update(|window, _| window.viewport_size());
    cx.simulate_click(
        gpui_kit::point(corner.width - px(2.), corner.height - px(2.)),
        Default::default(),
    );
    cx.run_until_parked();
    assert!(!open(cx));
}

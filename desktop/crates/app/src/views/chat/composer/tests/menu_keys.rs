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

/// VoiceOver hears the line in place of rows as it comes and as it changes,
/// with the caret in the field.
#[gpui_kit::test]
fn the_line_of_an_empty_menu_is_spoken(cx: &mut TestAppContext) {
    use conduit_components::announce::AnnouncementLog;
    let (view, cx, _) = composer(cx);
    let daemon = FakeDaemon::new();
    daemon.once::<conduit_protocol::methods::PromptsList>(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::ConnectionFailed,
    )));
    let store = cx.new(|_| ComposerStore::new(daemon.rpc(), None));
    view.update(cx, |c, _| c.composer = store);
    cx.update(|_, cx| AnnouncementLog::install(cx));
    let held = daemon.hold::<conduit_protocol::methods::PromptsList>();
    cx.simulate_input("/");
    cx.run_until_parked();
    let l10n = L10n::new("en");
    let heard = |cx: &mut VisualTestContext| cx.update(|_, cx| AnnouncementLog::texts(cx));
    assert_eq!(heard(cx), [l10n.desktop_loading()]);
    held.release();
    cx.run_until_parked();
    assert_eq!(heard(cx), [l10n.desktop_loading(), l10n.error_message()]);
    // Drawn again, it is no news.
    view.update(cx, |_, cx| cx.notify());
    cx.run_until_parked();
    assert_eq!(heard(cx).len(), 2);
}

/// A command's words say that they are being looked up, until the gateway has
/// had nothing for them: then they are just words, whatever follows.
#[gpui_kit::test]
fn a_commands_words_are_looked_up_until_nothing_came(cx: &mut TestAppContext) {
    use conduit_protocol::{HermesCompletions, methods::HermesCompleteSlash};
    let daemon = FakeDaemon::new();
    let store = cx.new(|_| ComposerStore::new(daemon.rpc(), None));
    let says = |text: &str, cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let state = s.search_state(crate::stores::composer::Search::HermesArgs);
            empty_menu::says_of_args(state, text, s)
        })
    };
    let ask = |text: &str, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| s.complete_hermes_args(text, cx));
    };
    let wait = |cx: &mut TestAppContext| {
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(200));
        cx.run_until_parked();
    };
    daemon.returns::<HermesCompleteSlash>(HermesCompletions::default());
    ask("/queue t", cx);
    assert!(says("/queue t", cx), "loading");
    wait(cx);
    assert!(!says("/queue t", cx), "nothing to complete");
    ask("/queue ti", cx);
    assert!(!says("/queue ti", cx), "more of the same words");
    wait(cx);
    ask("/model t", cx);
    assert!(says("/model t", cx), "another command");
    wait(cx);
    assert!(!says("/model t", cx), "nothing to complete there either");
    ask(" /queue t", cx);
    wait(cx);
    assert!(!says(" /queue t", cx), "nothing to complete after a blank");
    ask(" /model t", cx);
    assert!(says(" /model t", cx), "another command after a blank");

    // A lookup that failed is no answer.
    daemon.once::<HermesCompleteSlash>(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::ConnectionFailed,
    )));
    ask("/tide t", cx);
    wait(cx);
    assert!(says("/tide t", cx), "it says that it failed");
    ask("/tide t", cx);
    assert!(says("/tide t", cx), "loading, as it is asked again");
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

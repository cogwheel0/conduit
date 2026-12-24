//! The channel in front of the user (`channels.focus`) as its window goes.

use conduit_protocol::methods;
use gpui_kit::{Entity, TestAppContext, VisualTestContext};
use serde_json::Value;

use super::*;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;

/// The main window with channel `c1` in front.
fn on_a_channel<'a>(
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
    let (stores, main, vcx) = super::chat_menu_tests::bench(daemon, cx);
    vcx.update(|window, _| window.activate_window());
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Channel("c1".into()), cx));
    vcx.run_until_parked();
    assert_eq!(front(daemon), "c1", "the channel was never in front");
    (stores, main, vcx)
}

/// What the daemon was told last.
fn front(daemon: &FakeDaemon) -> Value {
    let told = daemon.calls::<methods::ChannelsFocus>();
    told.last().map(|p| p["id"].clone()).unwrap_or_default()
}

/// Closed with ⌘W while the app runs on: its view is kept until the window
/// opens again.
#[gpui_kit::test]
fn a_closed_main_window_has_no_channel_in_front(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, main, vcx) = on_a_channel(&daemon, cx);
    vcx.update(|window, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        cx.global_mut::<crate::AppState>().main_view = Some(main.clone());
        if crate::desktop::main_should_close(cx) {
            window.remove_window();
        }
    });
    vcx.run_until_parked();
    assert_eq!(front(&daemon), Value::Null);
}

/// Removed with its view, as when no session is left to show.
#[gpui_kit::test]
fn a_main_window_let_go_has_no_channel_in_front(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (_stores, main, vcx) = on_a_channel(&daemon, cx);
    drop(main);
    vcx.update(|window, _| window.remove_window());
    vcx.run_until_parked();
    assert_eq!(front(&daemon), Value::Null);
}

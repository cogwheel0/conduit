//! A question whose alert was held back because its chat was seen.

use conduit_protocol::{NotificationRoute, NotifySurface, UiRequest, methods};
use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::*;
use crate::desktop::{Front, alerts};
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;

/// The app in front with the main window the key one, or behind another
/// app's.
fn front(on: bool, vcx: &mut VisualTestContext) {
    in_front(on, on, vcx);
}

fn in_front(app_active: bool, main_key: bool, vcx: &mut VisualTestContext) {
    vcx.update(|_, cx| {
        cx.set_global(Front {
            app_active,
            main_key,
            ..Front::default()
        })
    });
}

/// What was left has settled.
fn settle(vcx: &mut VisualTestContext) {
    vcx.run_until_parked();
    vcx.executor().advance_clock(alerts::LEAVING_SETTLES);
    vcx.run_until_parked();
}

fn question(chat: &str) -> UiRequest {
    serde_json::from_value(serde_json::json!({
        "requestId": "r1",
        "kind": "inputPrompt",
        "messageCode": "server.prompt",
        "defaultChoice": "deny",
        "detail": {"chatId": chat},
    }))
    .unwrap()
}

/// The main window on chat `c1`, whose question `r1` was held back; the core
/// answers each alert with a banner.
fn held(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<MainWindow>,
    &mut VisualTestContext,
) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Banner,
        ..Default::default()
    });
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.update(|_, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        cx.global_mut::<crate::AppState>().main_view = Some(view.clone());
    });
    front(true, vcx);
    vcx.update(|window, _| window.activate_window());
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| alerts::hold_for_test(&question("c1"), cx));
    (daemon, stores, view, vcx)
}

/// The questions the notices on screen are about.
fn notices(stores: &Stores, vcx: &mut VisualTestContext) -> Vec<String> {
    stores.toasts.read_with(vcx, |t, _| {
        let about = |a: &&str| a.starts_with("waiting:");
        (t.toasts.iter())
            .filter_map(|t| t.about.as_deref())
            .filter(about)
            .map(String::from)
            .collect()
    })
}

/// Whether the core was asked about an alert with the app in front, each
/// time.
fn asked(daemon: &FakeDaemon) -> Vec<bool> {
    let calls = daemon.calls::<methods::NotificationsRoute>();
    assert!(
        calls
            .iter()
            .all(|c| c["kind"] == "waiting" && c["viewing"] != true)
    );
    calls.iter().map(|c| c["foreground"] == true).collect()
}

/// Leaving the chat for a note alerts once, and the alert goes with the
/// question. Opening the same chat again asks nothing.
#[gpui_kit::test]
fn a_question_alerts_when_its_chat_is_left(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    settle(vcx);
    assert!(asked(&daemon).is_empty());
    for _ in 0..2 {
        let note = AreaItem::Note("n1".into());
        stores.navigation.update(vcx, |n, cx| n.open_item(note, cx));
        settle(vcx);
        assert_eq!(asked(&daemon), [true], "it alerts once");
        assert_eq!(notices(&stores, vcx), ["waiting:c1"]);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        settle(vcx);
    }
    vcx.update(|_, cx| alerts::settled("r1", cx));
    assert!(notices(&stores, vcx).is_empty());
}

/// Closed with its red button, with the app still active and the window still
/// the key one until macOS takes it away: the core is told that the app isn't
/// in front, so the alert is no banner in a window that goes.
#[gpui_kit::test]
fn a_question_alerts_when_its_window_is_closed(cx: &mut TestAppContext) {
    let (daemon, _stores, _view, vcx) = held(cx);
    assert!(vcx.update(|_, cx| crate::desktop::main_should_close(cx)));
    settle(vcx);
    assert_eq!(asked(&daemon), [false]);
}

/// Another app in front, the window still in view: the question alerts, once.
/// Back in front before the core has answered, nothing shows, and the next
/// time it does.
#[gpui_kit::test]
fn a_question_alerts_when_the_app_loses_the_focus(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    let slow = daemon.hold::<methods::NotificationsRoute>();
    front(false, vcx);
    vcx.deactivate_window();
    settle(vcx);
    assert_eq!(asked(&daemon), [false]);
    front(true, vcx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    drop(slow);
    vcx.run_until_parked();
    assert!(notices(&stores, vcx).is_empty(), "back in time");

    for _ in 0..2 {
        front(false, vcx);
        vcx.deactivate_window();
        settle(vcx);
        assert_eq!(asked(&daemon), [false, false]);
        assert_eq!(notices(&stores, vcx), ["waiting:c1"]);
        front(true, vcx);
        vcx.update(|window, _| window.activate_window());
        settle(vcx);
    }
}

/// The window loses the key while it is in view and the app active. Hidden or
/// minimized just after, it can't show a banner. With another window of
/// Conduit in front instead, it can.
#[gpui_kit::test]
fn a_question_alerts_where_the_window_ends_up(cx: &mut TestAppContext) {
    for hides in [true, false] {
        let (daemon, _stores, _view, vcx) = held(cx);
        in_front(true, false, vcx);
        vcx.deactivate_window();
        vcx.run_until_parked();
        if hides {
            vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
        }
        settle(vcx);
        assert_eq!(asked(&daemon), [!hides], "hides: {hides}");
    }
}

/// Asked while its chat had an id of this device, and due once it has the
/// server's: the chat in view holds it back, and it alerts under the new id.
#[gpui_kit::test]
fn a_question_is_due_in_its_chat_of_today(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    vcx.update(|_, cx| alerts::settled("r1", cx));
    stores.navigation.update(vcx, |n, cx| n.open("local:1", cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| {
        alerts::asked(&question("local:1"), cx);
        stores.on_route_remap("local:1".into(), "c42".into(), cx);
    });
    vcx.run_until_parked();
    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Suppressed,
        ..Default::default()
    });
    vcx.executor()
        .advance_clock(crate::shell::notify::WAITING_GRACE);
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::NotificationsRoute>();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["viewing"], true, "the open chat was not known");

    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Banner,
        ..Default::default()
    });
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    settle(vcx);
    assert_eq!(notices(&stores, vcx), ["waiting:c42"]);
}

/// Its chat gets the server's id while the core is asked about the alert:
/// with the chat open by then, nothing shows; else the alert opens the chat
/// under its id of today.
#[gpui_kit::test]
fn an_alert_follows_a_chat_that_moves_while_it_is_routed(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    vcx.update(|_, cx| alerts::settled("r1", cx));
    for (from, to, opened) in [("local:1", "c42", true), ("local:2", "c43", false)] {
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let slow = daemon.hold::<methods::NotificationsRoute>();
        vcx.update(|_, cx| alerts::asked(&question(from), cx));
        vcx.executor()
            .advance_clock(crate::shell::notify::WAITING_GRACE);
        vcx.run_until_parked();
        vcx.update(|_, cx| stores.on_route_remap(from.into(), to.into(), cx));
        if opened {
            stores.navigation.update(vcx, |n, cx| n.open(to, cx));
        }
        vcx.run_until_parked();
        drop(slow);
        vcx.run_until_parked();
        assert_eq!(notices(&stores, vcx).is_empty(), opened, "{to}");
        vcx.update(|_, cx| alerts::settled("r1", cx));
    }
    let old = crate::shell::deep_link::OpenRequest::Chat {
        id: "local:2".into(),
    };
    vcx.update(|_, cx| crate::desktop::dispatch(old, cx));
    vcx.run_until_parked();
    let shown = stores
        .navigation
        .read_with(vcx, |n, _| n.selection().chat_id());
    assert_eq!(shown.as_deref(), Some("c43"));
}

//! A question whose alert was held back because its chat was seen.

use conduit_protocol::{
    NotificationRoute, NotificationSettingsDto, NotifySurface, UiRequest, methods,
};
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
    question_as("r1", chat)
}

fn question_as(id: &str, chat: &str) -> UiRequest {
    serde_json::from_value(serde_json::json!({
        "requestId": id,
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

/// The window loses the key while it is in view and the app active; then it
/// goes, or not. Whether the core is told that the app is in front.
fn told_after_the_key_is_lost(hides: bool, cx: &mut TestAppContext) -> Vec<bool> {
    let (daemon, _stores, _view, vcx) = held(cx);
    in_front(true, false, vcx);
    vcx.deactivate_window();
    vcx.run_until_parked();
    if hides {
        vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
    }
    settle(vcx);
    asked(&daemon)
}

/// Hidden with ⌘H or minimized: it can't show a banner any more.
#[gpui_kit::test]
fn a_question_alerts_where_a_window_that_hides_ends_up(cx: &mut TestAppContext) {
    assert_eq!(told_after_the_key_is_lost(true, cx), [false]);
}

/// Another window of Conduit in front, such as Settings: it still can.
#[gpui_kit::test]
fn a_question_alerts_in_the_window_that_stays_in_view(cx: &mut TestAppContext) {
    assert_eq!(told_after_the_key_is_lost(false, cx), [true]);
}

/// The chat was left, and `goes` happens while the core is asked, which then
/// answers with a banner: whether it was asked with the app in front, each
/// time.
fn asked_when_a_banner_is_missed(
    goes: impl FnOnce(&mut VisualTestContext),
    cx: &mut TestAppContext,
) -> Vec<bool> {
    let (daemon, stores, _view, vcx) = held(cx);
    let slow = daemon.hold::<methods::NotificationsRoute>();
    let note = AreaItem::Note("n1".into());
    stores.navigation.update(vcx, |n, cx| n.open_item(note, cx));
    settle(vcx);
    assert_eq!(asked(&daemon), [true]);
    goes(vcx);
    vcx.run_until_parked();
    drop(slow);
    vcx.run_until_parked();
    assert!(notices(&stores, vcx).is_empty());
    settle(vcx);
    asked(&daemon)
}

/// Its banner would go with the window.
#[gpui_kit::test]
fn a_banner_for_a_window_that_closed_is_asked_about_again(cx: &mut TestAppContext) {
    let closes = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| crate::desktop::main_should_close(cx));
    };
    assert_eq!(asked_when_a_banner_is_missed(closes, cx), [true, false]);
}

/// Its banner would be in a window behind another app's.
#[gpui_kit::test]
fn a_banner_for_an_app_that_was_left_is_asked_about_again(cx: &mut TestAppContext) {
    let leaves = |vcx: &mut VisualTestContext| front(false, vcx);
    assert_eq!(asked_when_a_banner_is_missed(leaves, cx), [true, false]);
}

/// The settings refused the alert while the chat was in view: it is not asked
/// for again on leaving, though they allow it by then.
#[gpui_kit::test]
fn an_alert_the_settings_refused_stays_refused(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    vcx.update(|_, cx| alerts::settled("r1", cx));
    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Suppressed,
        ..Default::default()
    });
    let allow = |waiting: bool, vcx: &mut VisualTestContext| {
        daemon.returns::<methods::NotificationsGet>(NotificationSettingsDto {
            waiting,
            ..crate::stores::notifications::desktop_defaults()
        });
        stores.notifications.update(vcx, |s, cx| s.refresh(cx));
        vcx.run_until_parked();
    };
    allow(false, vcx);
    vcx.update(|_, cx| alerts::asked(&question("c1"), cx));
    vcx.executor()
        .advance_clock(crate::shell::notify::WAITING_GRACE);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotificationsRoute>().len(), 1);
    allow(true, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    settle(vcx);
    assert_eq!(daemon.calls::<methods::NotificationsRoute>().len(), 1);
}

/// Back in the chat while macOS asks whether Conduit may notify: nothing is
/// posted, and the next time of leaving alerts.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn a_notification_is_not_posted_for_a_chat_seen_by_then(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    let leave = |vcx: &mut VisualTestContext| {
        let note = AreaItem::Note("n1".into());
        stores.navigation.update(vcx, |n, cx| n.open_item(note, cx));
        settle(vcx);
    };
    let due = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| alerts::still_due("waiting:c1", &None, cx))
    };
    leave(vcx);
    assert!(due(vcx));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    settle(vcx);
    assert!(!due(vcx));
    assert_eq!(asked(&daemon), [true]);
    leave(vcx);
    assert_eq!(asked(&daemon), [true, true]);
}

/// macOS takes no notification (here there is none to give it to): the chat's
/// next question, told by the server, shows its own banner.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn an_alert_macos_refused_stands_for_no_other_question(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    let answers = |surface: NotifySurface| {
        daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
            surface,
            ..Default::default()
        });
    };
    answers(NotifySurface::System);
    front(false, vcx);
    vcx.deactivate_window();
    settle(vcx);
    assert_eq!(asked(&daemon), [false]);

    answers(NotifySurface::Banner);
    front(true, vcx);
    let note = AreaItem::Note("n1".into());
    stores.navigation.update(vcx, |n, cx| n.open_item(note, cx));
    let notice = conduit_protocol::WaitingNotice {
        key: "k1".into(),
        chat_id: "c1".into(),
        open: true,
    };
    vcx.update(|_, cx| alerts::told(&notice, cx));
    vcx.executor()
        .advance_clock(crate::shell::notify::WAITING_GRACE);
    vcx.run_until_parked();
    assert_eq!(asked(&daemon), [false, true]);
    assert_eq!(notices(&stores, vcx), ["waiting:c1"]);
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

/// An alert keeps the id its chat had then. Another question of the chat, in
/// front under its id of today, is one the user is looking at.
#[gpui_kit::test]
fn a_question_beside_an_older_alert_is_seen_in_its_chat(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    let ask = |id: &str, chat: &str, vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| alerts::asked(&question_as(id, chat), cx));
        vcx.executor()
            .advance_clock(crate::shell::notify::WAITING_GRACE);
        vcx.run_until_parked();
    };
    ask("r2", "local:1", vcx);
    vcx.update(|_, cx| stores.on_route_remap("local:1".into(), "c42".into(), cx));
    stores.navigation.update(vcx, |n, cx| n.open("c42", cx));
    settle(vcx);
    ask("r3", "c42", vcx);
    let calls = daemon.calls::<methods::NotificationsRoute>();
    assert_eq!(calls.last().unwrap()["viewing"], true);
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

/// Another chat's approval has its card under the chat on screen: it alerts only
/// once the window with the card isn't in front.
#[gpui_kit::test]
fn a_question_whose_card_shows_elsewhere_is_seen(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    vcx.update(|_, cx| alerts::settled("r1", cx));
    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Suppressed,
        ..Default::default()
    });
    let mut approval = question_as("r2", "c2");
    approval.kind = conduit_protocol::UiRequestKind::HermesDecision;
    let ask = approval.clone();
    (stores.ui_requests).update(vcx, |u, cx| u.on_request(ask, cx));
    vcx.update(|_, cx| alerts::asked(&approval, cx));
    vcx.executor()
        .advance_clock(crate::shell::notify::WAITING_GRACE);
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::NotificationsRoute>();
    assert_eq!(calls.last().expect("asked")["viewing"], true);
    front(false, vcx);
    vcx.deactivate_window();
    settle(vcx);
    let calls = daemon.calls::<methods::NotificationsRoute>();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[1]["viewing"], false);
}

/// A new chat's first answer that fails at once is told before the answer to
/// its send, which opens the chat, and a channel can be opened while the core
/// is asked about a message in it: nothing is said over what is on screen, and
/// what the user is not in is told as ever.
#[gpui_kit::test]
fn what_opens_meanwhile_gets_no_notice_over_it(cx: &mut TestAppContext) {
    let (daemon, stores, _view, vcx) = held(cx);
    daemon.on::<methods::NotificationsRoute>(|params| {
        let surface = if params["viewing"] == true {
            "suppressed"
        } else {
            "banner"
        };
        Ok(serde_json::json!({"surface": surface, "cue": false, "systemSound": false}))
    });
    let notices = |vcx: &mut VisualTestContext| {
        stores.toasts.read_with(vcx, |t, _| {
            let about = t.toasts.iter().filter_map(|t| t.about.clone());
            about
                .filter(|a| a.starts_with("chat:") || a.starts_with("channel:"))
                .collect::<Vec<_>>()
        })
    };
    for (chat, opens, told) in [("n1", true, vec![]), ("n2", false, vec!["chat:n2"])] {
        let routing = daemon.hold::<methods::NotificationsRoute>();
        let failed: conduit_protocol::TurnFinished = serde_json::from_value(
            serde_json::json!({"chatId": chat, "messageId": "a1", "ok": false}),
        )
        .unwrap();
        vcx.update(|_, cx| {
            let asked = crate::desktop::notification_scope(cx);
            crate::desktop::notify_turn_finished(&failed, asked, cx)
        });
        vcx.run_until_parked();
        if opens {
            stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        }
        drop(routing);
        vcx.run_until_parked();
        assert_eq!(notices(vcx), told, "{chat}");
    }
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    for (channel, opens, told) in [("p1", true, vec![]), ("p2", false, vec!["channel:p2"])] {
        let routing = daemon.hold::<methods::NotificationsRoute>();
        let posted: conduit_protocol::ChannelPosted = serde_json::from_value(
            serde_json::json!({"channelId": channel, "messageId": "m1", "author": "Wren"}),
        )
        .unwrap();
        vcx.update(|_, cx| crate::desktop::on_channel_posted(&posted, cx));
        vcx.run_until_parked();
        if opens {
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(AreaItem::Channel(channel.into()), cx)
            });
        }
        drop(routing);
        vcx.run_until_parked();
        assert_eq!(notices(vcx), told, "{channel}");
    }
}

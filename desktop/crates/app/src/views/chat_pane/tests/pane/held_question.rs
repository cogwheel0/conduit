//! A question whose alert the chat on screen held back.

use conduit_protocol::{NotificationRoute, NotifySurface, UiRequest};

use super::*;
use crate::desktop::alerts;

/// The questions the notices on screen are about.
fn notices(stores: &Stores, vcx: &mut VisualTestContext) -> Vec<String> {
    stores.toasts.read_with(vcx, |t, _| {
        t.toasts.iter().filter_map(|t| t.about.clone()).collect()
    })
}

/// Leaving the chat for a note alerts once, and the alert goes with the
/// question. Opening the same chat again asks nothing.
#[gpui_kit::test]
fn a_question_alerts_when_its_chat_is_left(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::NotificationsRoute>(NotificationRoute {
        surface: NotifySurface::Banner,
        ..Default::default()
    });
    let request: UiRequest = serde_json::from_value(serde_json::json!({
        "requestId": "r1",
        "kind": "inputPrompt",
        "messageCode": "server.prompt",
        "defaultChoice": "deny",
        "detail": {"chatId": "c1"},
    }))
    .unwrap();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| alerts::hold_for_test(&request, cx));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotificationsRoute>().len(), 0);

    let note = crate::stores::navigation::AreaItem::Note("n1".into());
    for _ in 0..2 {
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(note.clone(), cx));
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::NotificationsRoute>();
        assert_eq!(asked.len(), 1, "it alerts once");
        assert_eq!(asked[0]["kind"], "waiting");
        assert_ne!(asked[0]["viewing"], true);
        assert_eq!(notices(&stores, vcx), ["waiting:c1"]);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
    }

    vcx.update(|_, cx| alerts::settled("r1", cx));
    assert!(notices(&stores, vcx).is_empty());
}

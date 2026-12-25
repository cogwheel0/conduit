//! What waits on the user in Quick Ask's chat is asked there.

use super::*;
use crate::actions::{AllowRequest, DenyRequest};
use crate::views::approvals::ApprovalsView;
use conduit_protocol::{AcceptedResult, UiRequest, UiRequestKind};

fn asked(id: &str, kind: UiRequestKind, chat: Option<&str>) -> UiRequest {
    serde_json::from_value(serde_json::json!({
        "requestId": id,
        "kind": kind,
        "messageCode": "server.prompt",
        "messageArgs": {"title": "Switch to Harbour?"},
        "detail": chat.map(|c| serde_json::json!({"chatId": c})).unwrap_or_default(),
        "defaultChoice": "deny",
    }))
    .unwrap()
}

/// Each kind that names Quick Ask's chat shows there, and in the main window
/// only with that chat open; one that names none, or another, does not.
#[gpui_kit::test]
fn a_question_shows_where_its_message_was_sent_from(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::UiRespond>(AcceptedResult { accepted: true });
    let main = vcx.update(|window, cx| cx.new(|cx| ApprovalsView::new(stores.clone(), window, cx)));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    vcx.run_until_parked();
    let shown = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            (
                view.read(cx).requests.approvals.read(cx).has_request(cx),
                main.read(cx).has_request(cx),
            )
        })
    };
    let ask = |vcx: &mut VisualTestContext, request: UiRequest| {
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_request(request, cx));
        vcx.run_until_parked();
    };
    let settle = |vcx: &mut VisualTestContext, id: &str| {
        stores.ui_requests.update(vcx, |u, cx| u.on_settled(id, cx));
        vcx.run_until_parked();
    };

    for kind in [
        UiRequestKind::Confirm,
        UiRequestKind::McpApproval,
        UiRequestKind::HermesDecision,
        UiRequestKind::HermesModelSwitch,
    ] {
        ask(vcx, asked("mine", kind, Some("chat-q")));
        assert_eq!(shown(vcx), (true, false), "{kind:?}");
        settle(vcx, "mine");
    }
    for chat in [None, Some("chat-other")] {
        ask(vcx, asked("theirs", UiRequestKind::Confirm, chat));
        assert_eq!(shown(vcx), (false, true), "{chat:?}");
        settle(vcx, "theirs");
    }

    // Its shortcuts answer it in the panel.
    for (id, choice) in [("yes", "allow"), ("no", "deny")] {
        ask(vcx, asked(id, UiRequestKind::Confirm, Some("chat-q")));
        if choice == "allow" {
            vcx.dispatch_action(AllowRequest);
        } else {
            vcx.dispatch_action(DenyRequest);
        }
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::UiRespond>();
        let last = sent.last().expect("answered");
        assert_eq!(
            (&last["requestId"], &last["choice"]),
            (&id.into(), &choice.into())
        );
        settle(vcx, id);
    }

    // The main window opens the chat: asked in both. Quick Ask lets it go:
    // asked in the main window, whatever it shows.
    ask(vcx, asked("both", UiRequestKind::Confirm, Some("chat-q")));
    stores.navigation.update(vcx, |n, cx| n.open("chat-q", cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (true, true));
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (true, false));
    view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (false, true));
}

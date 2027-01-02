//! Which card the Allow and Deny shortcuts go to, and how high it is over a page that is
//! no chat.

use conduit_protocol::{UiRequest, methods};
use gpui_kit::TestAppContext;
use serde_json::json;

use crate::stores::rpc::fake::FakeDaemon;

/// A form of the chat, not filled in, over a tool approval that was drawn
/// before it: neither key reaches the approval. Once the form has gone, it
/// does.
#[gpui_kit::test]
fn a_key_the_first_card_cannot_take_answers_no_other(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ChatPromptsGet>(|_| {
        Ok(json!({"chatId": "chat-a", "prompt": {
            "id": "live:1", "chatId": "chat-a", "kind": "toolApproval", "title": "tide_table",
        }}))
    });
    daemon.on::<methods::ChatPromptsDecide>(|_| Ok(json!({"accepted": true})));
    let (stores, view, vcx) = super::chat_menu_tests::bench_on_a_chat(&daemon, cx);
    let form: UiRequest = serde_json::from_value(json!({
        "requestId": "form",
        "kind": "hermesClarify",
        "messageCode": "hermes.clarify",
        "defaultChoice": "deny",
        "detail": {"chatId": "chat-a", "questions": [
            {"id": "q1", "text": "Which room?", "choices": [{"value": "a"}]},
        ]},
    }))
    .unwrap();
    stores
        .ui_requests
        .update(vcx, |u, cx| u.on_request(form, cx));
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.answer_request(true, cx));
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::ChatPromptsDecide>().is_empty());

    stores
        .ui_requests
        .update(vcx, |u, cx| u.on_settled("form", cx));
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.answer_request(true, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ChatPromptsDecide>().len(), 1);
}

/// A card over the Calendar has the window's room, not that of the chat drawn before it:
/// a long command begins under the header with its buttons in sight, in a window made
/// lower since, and takes more in one made higher.
#[gpui_kit::test]
fn a_card_over_another_page_has_the_windows_room(cx: &mut TestAppContext) {
    use conduit_components::ActiveConduitTheme as _;
    use conduit_components::views::shell::header;
    use gpui_kit::px;

    let daemon = super::chat_menu_tests::chats();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    let sized = |height: f32, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.simulate_resize(gpui_kit::size(px(1100.), px(height)));
        super::area_toasts_tests::drawn(&view, vcx);
    };
    let command: UiRequest = serde_json::from_value(json!({
        "requestId": "long",
        "kind": "hermesDecision",
        "messageCode": "hermes.approval",
        "messageArgs": {"summary": "rsync -a harbour/tides/ backup/tides/ && ".repeat(200)},
        "detail": {"choices": ["once", "deny"]},
        "defaultChoice": "deny",
    }))
    .unwrap();
    (stores.navigation).update(vcx, |n, cx| n.open("chat-a", cx));
    (stores.ui_requests).update(vcx, |u, cx| u.on_request(command, cx));
    sized(900., vcx);
    assert!(vcx.debug_bounds("approval-card").is_some(), "in the chat");

    let calendar = crate::stores::navigation::AreaItem::Calendar;
    (stores.navigation).update(vcx, |n, cx| n.open_item(calendar, cx));
    let header = vcx.update(|_, cx| px(header::height_for(&cx.conduit().metrics)));
    let mut heights = vec![];
    for height in [480., 1000.] {
        sized(height, vcx);
        assert!(vcx.debug_bounds("composer-capsule").is_none(), "a chat");
        let card = vcx.debug_bounds("approval-card").expect("card");
        let buttons = vcx.debug_bounds("approval-buttons").expect("buttons");
        let edges = [header, card.top(), buttons.top(), card.bottom(), px(height)];
        assert!(edges.is_sorted(), "{height}: {edges:?}");
        heights.push(card.size.height);
    }
    assert!(heights[0] + px(400.) < heights[1], "{heights:?}");
}

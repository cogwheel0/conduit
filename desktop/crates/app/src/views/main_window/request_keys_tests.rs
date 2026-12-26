//! Which card the Allow and Deny shortcuts go to.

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

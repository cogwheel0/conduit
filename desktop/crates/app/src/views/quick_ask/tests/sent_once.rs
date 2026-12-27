//! A question sent in Quick Ask stands there once, though its stored copy is
//! read before the send is answered.

use conduit_protocol::{ChatsChanged, Event};
use serde_json::json;

use super::*;

#[gpui_kit::test]
fn a_follow_up_stands_there_once(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    let stored = |turns: u32| -> conduit_protocol::ChatResult {
        let messages = (1..=turns).flat_map(|n| {
            let said = |id: String, role: &str| {
                json!({"id": id, "role": role, "content": "High water?", "timestampMs": n})
            };
            [said(format!("u{n}"), "user"), said(format!("a{n}"), "assistant")]
        });
        let messages: Vec<_> = messages.collect();
        serde_json::from_value(json!({"chat": {
            "summary": {"id": "chat-q", "title": "Quick", "updatedAtMs": 1,
                "pinned": false, "archived": false, "tags": [], "shared": false,
                "readOnly": false},
            "messages": messages, "readOnly": false
        }}))
        .unwrap()
    };
    daemon.returns::<methods::ChatsGet>(stored(1));
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(json!({"chatId": "chat-q", "userMessageId": "u2", "assistantMessageId": "a2"}))
    });
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx)
    });
    vcx.run_until_parked();
    let store = view.read_with(vcx, |v, _| v.chat.as_ref().unwrap().store.clone());
    let keys = |vcx: &mut VisualTestContext| -> Vec<String> {
        store.read_with(vcx, |s, _| s.rows().iter().map(|r| s.row_key(*r)).collect())
    };
    let answer = daemon.hold::<methods::TurnsSend>();
    view.update_in(vcx, |v, window, cx| {
        v.send_text("High water?".into(), vec![], window, cx)
    });
    daemon.returns::<methods::ChatsGet>(stored(2));
    store.update(vcx, |s, cx| {
        let chat_id = Some("chat-q".into());
        s.on_event(&Event::ChatsChanged(ChatsChanged { chat_id }), cx)
    });
    vcx.run_until_parked();
    assert_eq!(keys(vcx), ["u1", "a1", "pending", "waiting"]);
    answer.release();
    vcx.run_until_parked();
    assert_eq!(keys(vcx), ["u1", "a1", "u2", "a2"]);
}

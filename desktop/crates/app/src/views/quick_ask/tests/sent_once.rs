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

/// Without a model, as after the account's couldn't be read: the first question
/// goes with the one that comes, by one press.
#[gpui_kit::test]
fn a_first_question_waits_for_a_model(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    notices::connect(&stores, vcx);
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
        account_unread: true,
        ..Default::default()
    });
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(json!({"chatId": "chat-q", "userMessageId": "u1", "assistantMessageId": "a1"}))
    });
    view.update(vcx, |v, cx| {
        v.composer_store.update(cx, |c, cx| c.models_changed(cx))
    });
    vcx.run_until_parked();
    let held = daemon.hold::<methods::ModelsRefresh>();
    view.update_in(vcx, |v, window, cx| {
        v.composer.update(cx, |c, cx| {
            c.set_text("High water?", window, cx);
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
        models: vec![serde_json::from_value(json!({"id": "k", "name": "Kestrel"})).unwrap()],
        selected_id: Some("k".into()),
        ..Default::default()
    });
    held.release();
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["text"], "High water?");
    assert_eq!(sent[0]["model"], "k");
}

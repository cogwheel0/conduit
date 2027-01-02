//! The buttons under a question Hermes asks, in Quick Ask.

use serde_json::json;

use super::*;

/// As in the main window, they rest until the chat's own list of models is there, and a
/// press puts nothing into the message box either.
#[gpui_kit::test]
fn the_buttons_rest_until_a_message_can_go(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    let chat = json!({"chat": {
        "summary": {"id": "a", "title": "Tides", "updatedAtMs": 1, "pinned": false,
            "archived": false, "tags": [], "shared": false, "readOnly": false},
        "messages": [
            {"id": "u1", "role": "user", "content": "When do we sail?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Which tide?", "timestampMs": 2,
                "model": "k", "blocks": [{"kind": "text", "markdown": "Which tide?"}],
                "answer": {"canRegenerate": false, "footerActions": [],
                    "question": {"options": ["High", "Low"]}}},
        ],
        "readOnly": false,
    }});
    daemon.on::<methods::ChatsGet>(move |_| Ok(chat.clone()));
    let draw = |vcx: &mut VisualTestContext| {
        for _ in 0..8 {
            vcx.run_until_parked();
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(100));
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx)
            });
        }
    };
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    draw(vcx);
    let listing = daemon.hold::<methods::ModelsList>();
    view.update(vcx, |v, cx| {
        v.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    draw(vcx);
    let press = |vcx: &mut VisualTestContext| {
        let low = vcx.debug_bounds("answer-a1-1-button").expect("Low");
        vcx.simulate_click(low.center(), gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx))
    };
    assert_eq!(press(vcx), "");
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());

    listing.release();
    draw(vcx);
    assert_eq!(press(vcx), "");
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Low");
}

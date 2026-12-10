//! A send that fails gives back only to the exchange it came from: not
//! after New Chat, another account, or a send dropped on its way.

use super::*;

#[gpui_kit::test]
fn a_failed_send_in_its_chat_gives_nothing_back_after_new_chat(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::ChatsGet>(
        serde_json::from_value(serde_json::json!({"chat": {
            "summary": {"id": "chat-q", "title": "Quick", "updatedAtMs": 1,
                "pinned": false, "archived": false, "tags": [], "shared": false,
                "readOnly": false},
            "messages": [], "readOnly": false
        }}))
        .unwrap(),
    );
    daemon
        .on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
    });
    vcx.run_until_parked();
    let held = daemon.hold::<methods::TurnsSend>();
    view.update_in(vcx, |v, window, cx| {
        v.composer_store
            .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
        v.send_text("In the chat".into(), vec![], window, cx);
        v.new_chat(window, cx);
    });
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert!(v.composer_store.read(cx).attachments.is_empty());
        assert_eq!(v.composer.read(cx).text(cx), "");
    });
}

#[gpui_kit::test]
fn a_failed_first_send_gives_nothing_back_after_another_account(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon
        .on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    let held = daemon.hold::<methods::TurnsSend>();
    view.update_in(vcx, |v, window, cx| {
        v.composer_store.update(cx, |c, cx| {
            c.adopt_attachments(vec![uploaded("first.txt")], cx)
        });
        v.send_text("First".into(), vec![], window, cx);
    });
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert!(v.composer_store.read(cx).attachments.is_empty());
        assert_eq!(v.composer.read(cx).text(cx), "");
    });
}

#[gpui_kit::test]
fn new_chat_drops_a_first_send_still_on_its_way(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "chat-late",
            "userMessageId": "m",
            "assistantMessageId": "a",
        }))
        .unwrap(),
    );
    let held = daemon.hold::<methods::TurnsSend>();
    view.update_in(vcx, |v, window, cx| {
        v.composer_store.update(cx, |c, cx| {
            c.adopt_attachments(vec![uploaded("old.txt")], cx)
        });
        v.send_text("hello".into(), vec![], window, cx);
        v.composer_store.update(cx, |c, cx| {
            c.adopt_attachments(vec![uploaded("next.txt")], cx)
        });
        v.new_chat(window, cx);
    });
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert!(v.chat.is_none(), "the late reply opened its chat");
        assert!(v.composer_store.read(cx).attachments.is_empty());
    });
}

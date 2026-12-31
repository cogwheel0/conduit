//! Another person's chat that takes this account's messages.

use super::first_message::switch_account;
use super::*;

fn shared(takes_replies: bool) -> conduit_protocol::ChatResult {
    let mut chat = chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Any herons?", "timestampMs": 1,
         "authorName": "Wren"},
    ]));
    if let Some(d) = chat.chat.as_mut() {
        d.summary.read_only = true;
        d.read_only = true;
        d.abilities.takes_replies = takes_replies;
    }
    chat
}

/// The message box is there, but no call. Once the owner allows no replies any
/// more, the words stay, the window says why, and the notice is back.
#[gpui_kit::test]
fn a_chat_shared_with_replies_has_the_message_box(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(shared(true));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        assert!(p.composer_drawn(cx) && p.has_composer(cx));
        assert!(!p.composer.read(cx).call_offer, "a call is offered");
        let store = p.chat.as_ref().unwrap().store.read(cx);
        assert_eq!(
            store.item(store.rows()[0]).unwrap().author.as_deref(),
            Some("Wren")
        );
        assert!(!store.can_branch(), "its owner's actions are offered");
    });

    let mut refused = conduit_daemon::protocol::error("rpc.unauthorized", "refused");
    refused.args.insert("reason".into(), "sharedReplies".into());
    daemon.once::<methods::TurnsSend>(Err(refused));
    daemon.returns::<methods::ChatsGet>(shared(false));
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("And storks?".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer.read(cx).text(cx), "And storks?");
        assert!(!p.composer_drawn(cx), "the message box is still there");
        let why = crate::l10n::ActiveL10n::l10n(cx).read_only_shared_chat();
        let toasts = &stores.toasts.read(cx).toasts;
        assert!(toasts.iter().any(|t| t.message == why), "no notice");
        assert_eq!(p.chat.as_ref().unwrap().store.read(cx).rows().len(), 1);
    });

    // Allowed again: with the words, once the chat is opened again.
    daemon.returns::<methods::ChatsGet>(shared(true));
    for id in ["chat-b", "chat-a"] {
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
    }
    assert!(pane.read_with(vcx, |p, cx| p.composer_drawn(cx)));

    // Not shared at all any more.
    daemon.returns::<methods::ChatsGet>(conduit_protocol::ChatResult { chat: None });
    let chat = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    chat.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert!(!pane.read_with(vcx, |p, cx| p.composer_drawn(cx)));

    // Nor as it is opened again.
    for (id, there) in [("chat-b", true), ("chat-a", false)] {
        daemon.returns::<methods::ChatsGet>(match there {
            true => shared(true),
            false => conduit_protocol::ChatResult { chat: None },
        });
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| {
            assert_eq!((p.composer_drawn(cx), p.has_composer(cx)), (there, there));
        });
    }
}

/// Words nothing stores are the account's that wrote them: the next one on that
/// server, who opens the same chat, finds an empty box.
#[gpui_kit::test]
fn unsent_words_go_with_their_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let first = list(vec![account("a", "Avery", true, true)]);
    stores.accounts.update(vcx, |a, cx| a.adopt(first, cx));
    vcx.run_until_parked();
    daemon.returns::<methods::ChatsGet>(shared(true));
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
    daemon
        .on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"], "stored": false})));
    let open = |id: &str, vcx: &mut VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
    };
    open("chat-a", vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("And storks?", window, cx))
    });
    assert_eq!(open("c9", vcx), "");
    assert_eq!(open("chat-a", vcx), "And storks?");
    assert_eq!(open("c9", vcx), "");
    switch_account(&stores, vcx);
    assert_eq!(open("chat-a", vcx), "");
}

/// The read before a send can show that an earlier reply did not arrive: its
/// words are in the box of the chat it was sent in once the send is over, whichever
/// chat is shown by then, and in none of another account.
#[gpui_kit::test]
fn words_of_a_reply_that_did_not_arrive_come_back(cx: &mut TestAppContext) {
    for then in ["stays", "leaves", "another account"] {
        words_come_back(then, cx);
    }
}

fn words_come_back(then: &str, cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let first = list(vec![account("a", "Avery", true, true)]);
    stores.accounts.update(vcx, |a, cx| a.adopt(first, cx));
    vcx.run_until_parked();
    daemon.returns::<methods::ChatsGet>(shared(true));
    daemon
        .on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"], "stored": false})));
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
        }))
        .unwrap(),
    );
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Or egrets?".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    match then {
        "leaves" => {
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            vcx.run_until_parked();
        }
        "another account" => switch_account(&stores, vcx),
        _ => {}
    }
    // The daemon gives them once, and only for that chat.
    let left = std::sync::Mutex::new(Some("And storks?"));
    daemon.on::<methods::DraftsGet>(move |p| {
        let of_it = p["chatId"] == "chat-a";
        let words = of_it.then(|| left.lock().unwrap().take()).flatten();
        Ok(serde_json::json!({"text": words.unwrap_or_default(), "stored": false}))
    });
    let asked = daemon.calls::<methods::DraftsGet>().len();
    held.release();
    vcx.run_until_parked();
    let text =
        |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    if then == "another account" {
        assert_eq!(text(vcx), "");
        assert_eq!(daemon.calls::<methods::DraftsGet>().len(), asked);
        return;
    }
    if then == "leaves" {
        assert_eq!(text(vcx), "", "the words are in another chat's box");
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
    }
    assert_eq!(text(vcx), "And storks?", "{then}");
}

/// So are those of one that was looked for by itself, as the window is told that
/// the chat changed.
#[gpui_kit::test]
fn words_come_back_without_another_send(cx: &mut TestAppContext) {
    for sending in [false, true] {
        words_come_back_by_themselves(sending, cx);
    }
}

fn words_come_back_by_themselves(sending: bool, cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(shared(true));
    daemon
        .on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"], "stored": false})));
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    daemon.on::<methods::DraftsGet>(|_| {
        Ok(serde_json::json!({"text": "And storks?", "stored": false}))
    });
    let changed = |vcx: &mut VisualTestContext| {
        stores.connection.update(vcx, |_, cx| {
            cx.emit(crate::stores::connection::ConnectionEvent::Daemon(
                Box::new(conduit_protocol::Event::ChatsChanged(
                    conduit_protocol::ChatsChanged {
                        chat_id: Some("chat-a".into()),
                    },
                )),
            ))
        });
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
    };
    if !sending {
        assert_eq!(changed(vcx), "And storks?");
        return;
    }
    // Not into the box of a message on its way: once that is over.
    let held = daemon.hold::<methods::TurnsSend>();
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
        }))
        .unwrap(),
    );
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Or egrets?".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    assert_eq!(changed(vcx), "");
    held.release();
    vcx.run_until_parked();
    let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(text, "And storks?");
}

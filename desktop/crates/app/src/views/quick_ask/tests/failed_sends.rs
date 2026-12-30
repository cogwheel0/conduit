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

/// Review (4882892040): a send the daemon refuses for one of its files
/// marks that file's chip, with its sentence, in Quick Ask as in the main
/// window: a first send and one in its chat alike.
#[gpui_kit::test]
fn a_send_refused_for_a_file_marks_its_chip(cx: &mut TestAppContext) {
    for in_chat in [false, true] {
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
        daemon.on::<methods::TurnsSend>(|_| {
            let mut e = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
            e.args.insert("reason".into(), "imagesTooLarge".into());
            e.args.insert("fileId".into(), "direct-local:held-7".into());
            Err(e)
        });
        // A Direct model's message: its files are held on this computer.
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
        });
        if in_chat {
            view.update_in(vcx, |v, window, cx| {
                v.open_chat("chat-q".into(), window, cx)
            });
        }
        view.update(vcx, |v, cx| {
            v.composer_store.update(cx, |c, cx| c.refresh_options(cx))
        });
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.composer_store.update(cx, |c, _| {
                c.hold_for_test(7, "Heron.png", "direct-local:held-7")
            });
            v.send_text("Look at this".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        let want = crate::l10n::L10n::new("en").desktop_direct_file_images_too_large();
        view.read_with(vcx, |v, cx| {
            let a = &v.composer_store.read(cx).attachments[0];
            assert_eq!(
                a.refusal(),
                Some(crate::stores::composer::Refusal::NotYetForModel),
                "in its chat: {in_chat}"
            );
            assert_eq!(
                v.notice.as_deref(),
                Some(want.as_str()),
                "in its chat: {in_chat}"
            );
        });
    }
}

/// The account was switched before the refusal: the last one's file is let go of, and
/// the panel says nothing of it.
#[gpui_kit::test]
fn a_file_refused_after_another_account_is_not_named(cx: &mut TestAppContext) {
    for reason in ["heldFileGone", "imagesTooLarge"] {
        let (daemon, stores, view, vcx, _temp) = bench(cx);
        daemon.on::<methods::TurnsSend>(move |_| {
            let mut e = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::NotFound);
            e.args.insert("reason".into(), reason.into());
            e.args.insert("fileId".into(), "direct-local:held-7".into());
            Err(e)
        });
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
        });
        daemon.returns::<methods::FilesReleaseHeld>(conduit_protocol::OkResult { ok: true });
        view.update_in(vcx, |v, window, cx| {
            v.open_chat("chat-q".into(), window, cx)
        });
        view.update(vcx, |v, cx| {
            v.composer_store.update(cx, |c, cx| c.refresh_options(cx))
        });
        vcx.run_until_parked();
        let held = daemon.hold::<methods::TurnsSend>();
        view.update_in(vcx, |v, window, cx| {
            v.composer_store.update(cx, |c, _| {
                c.hold_for_test(7, "Heron.png", "direct-local:held-7")
            });
            v.send_text("Look at this".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(
            sent[0]["fileIds"],
            serde_json::json!(["direct-local:held-7"])
        );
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
        view.read_with(vcx, |v, _| assert_eq!(v.notice, None, "{reason}"));
        let let_go = daemon.calls::<methods::FilesReleaseHeld>();
        assert!(
            let_go
                .iter()
                .any(|call| call["ids"][0] == "direct-local:held-7")
        );
    }
}

/// A suggested follow-up goes out alone here, too, and leaves the composer as it
/// is when it is refused.
#[gpui_kit::test]
fn a_suggested_follow_up_takes_no_file_along(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
    });
    vcx.run_until_parked();
    view.update_in(vcx, |v, _, cx| {
        v.composer_store
            .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
    });
    let sink = crate::views::chat::rows::RowSink::QuickAsk(view.downgrade());
    vcx.update(|window, cx| sink.send("And the tests?".into(), window, cx));
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "not sent");
    assert_eq!(sent[0]["text"], "And the tests?");
    let files = &sent[0]["fileIds"];
    assert!(
        files.is_null() || files == &serde_json::json!([]),
        "{files}"
    );
    view.read_with(vcx, |v, cx| {
        assert_eq!(v.composer_store.read(cx).attachments.len(), 1);
        assert_eq!(v.composer.read(cx).text(cx), "");
    });
}

/// A connection saved in the demo ends it, and no account changes with that.
#[gpui_kit::test]
fn the_demos_exchange_goes_with_the_demo(cx: &mut TestAppContext) {
    let (_daemon, stores, view, vcx, _temp) = bench(cx);
    let demo = |on: bool, vcx: &mut VisualTestContext| {
        stores.session.update(vcx, |s, cx| {
            let auth = serde_json::json!({"phase": "unauthenticated", "isReviewerMode": on});
            s.auth = Some(serde_json::from_value(auth).unwrap());
            cx.notify();
        });
        vcx.run_until_parked();
    };
    demo(true, vcx);
    // Quick Ask is made as it is first used: that can be in the demo.
    let settings = view.read_with(vcx, |v, _| v.settings.clone());
    let made_in_it = vcx
        .update(|window, cx| cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx)));
    for view in [&view, &made_in_it] {
        view.update_in(vcx, |v, window, cx| {
            v.open_chat("demo-conv-1".into(), window, cx);
        });
        view.read_with(vcx, |v, cx| assert!(v.chat_id(cx).is_some()));
    }
    demo(false, vcx);
    for (view, name) in [(&view, "made before"), (&made_in_it, "made in it")] {
        view.read_with(vcx, |v, cx| assert_eq!(v.chat_id(cx), None, "{name}"));
    }
}

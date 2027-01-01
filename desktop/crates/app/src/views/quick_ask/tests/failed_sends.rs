//! A send that fails gives back to its chat's box or the panel's, after New Chat
//! too, but not to another account.

use super::*;

/// Files go to the server: until that is known, no message with one is sent.
fn files_go_to_the_server(
    daemon: &FakeDaemon,
    view: &Entity<QuickAskView>,
    vcx: &mut VisualTestContext,
) {
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "openWebUi"}}))
    });
    view.update(vcx, |v, cx| {
        v.composer_store.update(cx, |c, cx| c.refresh_options(cx))
    });
    vcx.run_until_parked();
}

/// New Chat was pressed while a message was on its way to a stored chat: it is in
/// that chat's message box, shown in the main window or not, and Quick Ask says so.
#[gpui_kit::test]
fn a_failed_message_goes_to_its_chats_box_after_new_chat(cx: &mut TestAppContext) {
    use crate::views::main_window::chat_menu_tests as main_window;
    for shown in [true, false] {
        let daemon = main_window::chats();
        keeps_drafts(&daemon);
        daemon.on::<methods::ModelsList>(|_| {
            Ok(serde_json::json!({"models": [{"id": "k", "name": "Kestrel"}], "selectedId": "k"}))
        });
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        });
        let (stores, main, vcx) = main_window::bench_on_a_chat(&daemon, cx);
        let view = vcx.update(|window, cx| {
            let settings = cx.global::<crate::AppState>().settings.clone();
            cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx))
        });
        view.update_in(vcx, |v, window, cx| {
            v.open_chat("chat-a".into(), window, cx);
        });
        files_go_to_the_server(&daemon, &view, vcx);
        let other = if shown { "chat-a" } else { "chat-b" };
        stores.navigation.update(vcx, |n, cx| n.open(other, cx));
        vcx.run_until_parked();

        let held = daemon.hold::<methods::TurnsSend>();
        view.update_in(vcx, |v, window, cx| {
            v.composer_store
                .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
            v.send_text("Which herons?".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
        view.update_in(vcx, |v, window, cx| {
            v.new_chat(window, cx);
            v.composer
                .update(cx, |c, cx| c.set_text("And egrets?", window, cx));
        });
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert!(v.composer_store.read(cx).attachments.is_empty(), "{shown}");
            assert_eq!(v.composer.read(cx).text(cx), "And egrets?", "{shown}");
            let said = cx.l10n().desktop_quick_ask_not_sent_in_chat();
            assert_eq!(v.notice.as_ref(), Some(&said), "{shown}");
        });
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        let in_box = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, cx| {
                let files = &p.composer_store.read(cx).attachments;
                let names: Vec<_> = files.iter().map(|a| a.name.clone()).collect();
                (p.composer.read(cx).text(cx), names)
            })
        };
        if !shown {
            assert_eq!(
                in_box(vcx),
                (String::new(), vec![]),
                "in another chat's box"
            );
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
        }
        let its = ("Which herons?".to_string(), vec!["q.txt".to_string()]);
        assert_eq!(in_box(vcx), its, "{shown}");
    }
}

/// Each chat's draft, as the daemon keeps it.
fn keeps_drafts(daemon: &FakeDaemon) {
    let kept = Arc::new(std::sync::Mutex::new(std::collections::BTreeMap::<
        String,
        serde_json::Value,
    >::new()));
    let from = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let text = from.lock().unwrap().get(&p["chatId"].to_string()).cloned();
        Ok(serde_json::json!({"text": text.unwrap_or_else(|| "".into())}))
    });
    let to = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let text = p["text"].clone();
        // A save of files alone leaves the words.
        if text.is_string() {
            let chat = p["chatId"].to_string();
            to.lock().unwrap().insert(chat, text.clone());
        }
        Ok(serde_json::json!({"text": text}))
    });
}

/// The chat was deleted while the message was on its way, here or elsewhere: no box
/// of its takes it, so it is in Quick Ask's again, which doesn't say it is there.
/// A model or a file that wasn't found leaves the chat as it is: it is in its box.
#[gpui_kit::test]
fn a_failed_message_of_a_deleted_chat_comes_back_after_new_chat(cx: &mut TestAppContext) {
    use crate::views::main_window::chat_menu_tests as main_window;
    for (arg, comes_back) in [
        // Deleted here.
        (None, true),
        (Some(("chatId", "chat-b")), true),
        (Some(("status", "404")), true),
        // The chat is there, a model or a file isn't.
        (Some(("model", "k")), false),
        (Some(("reason", "heldFileGone")), false),
        (Some(("", "")), false),
    ] {
        let here = arg.is_none();
        let daemon = main_window::chats();
        keeps_drafts(&daemon);
        daemon.on::<methods::ModelsList>(|_| {
            Ok(serde_json::json!({"models": [{"id": "k", "name": "Kestrel"}], "selectedId": "k"}))
        });
        daemon.on::<methods::TurnsSend>(move |_| {
            let Some((name, value)) = arg else {
                return Err(conduit_daemon::protocol::error("rpc.timeout", "slow"));
            };
            let mut e = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::NotFound);
            if !name.is_empty() {
                e.args.insert(name.into(), value.into());
            }
            Err(e)
        });
        let (stores, main, vcx) = main_window::bench_on_a_chat(&daemon, cx);
        let view = vcx.update(|window, cx| {
            let settings = cx.global::<crate::AppState>().settings.clone();
            cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx))
        });
        view.update_in(vcx, |v, window, cx| {
            v.open_chat("chat-b".into(), window, cx);
        });
        files_go_to_the_server(&daemon, &view, vcx);
        let held = daemon.hold::<methods::TurnsSend>();
        view.update_in(vcx, |v, window, cx| {
            v.composer_store
                .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
            v.send_text("Which herons?".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
        view.update_in(vcx, |v, window, cx| {
            v.new_chat(window, cx);
            v.composer
                .update(cx, |c, cx| c.set_text("And egrets?", window, cx));
        });
        if here {
            stores.chat_list.update(vcx, |_, cx| {
                cx.emit(crate::stores::chat_list::ChatsDeleted(vec![
                    "chat-b".into(),
                ]))
            });
        }
        held.release();
        vcx.run_until_parked();
        let elsewhere = vcx.update(|_, cx| cx.l10n().desktop_quick_ask_not_sent_in_chat());
        if !comes_back {
            view.read_with(vcx, |v, cx| {
                assert_eq!(v.composer.read(cx).text(cx), "And egrets?", "{arg:?}");
                assert_eq!(v.notice.as_ref(), Some(&elsewhere), "{arg:?}");
            });
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            vcx.run_until_parked();
            let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
            pane.read_with(vcx, |p, cx| {
                assert_eq!(p.composer.read(cx).text(cx), "Which herons?", "{arg:?}");
            });
            continue;
        }
        view.read_with(vcx, |v, cx| {
            let files = &v.composer_store.read(cx).attachments;
            let names: Vec<_> = files.iter().map(|a| a.name.as_str()).collect();
            assert_eq!(names, ["q.txt"], "{arg:?}");
            let text = v.composer.read(cx).text(cx);
            assert_eq!(text, "Which herons?\n\nAnd egrets?", "{arg:?}");
            assert!(v.notice.as_ref().is_some_and(|said| *said != elsewhere));
        });
        let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(toasts, 0, "said twice, {arg:?}");
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        pane.read_with(vcx, |p, cx| assert_eq!(p.composer.read(cx).text(cx), ""));
    }
}

/// New Chat was pressed while the message was on its way, and there is no chat's box
/// for it: its words and its file are in Quick Ask's again, with what was typed there
/// since, and the notice says why.
#[gpui_kit::test]
fn a_failed_message_is_in_the_box_after_new_chat(cx: &mut TestAppContext) {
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
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        });
        if in_chat {
            view.update_in(vcx, |v, window, cx| {
                v.open_chat("chat-q".into(), window, cx);
            });
        }
        files_go_to_the_server(&daemon, &view, vcx);
        let held = daemon.hold::<methods::TurnsSend>();
        view.update_in(vcx, |v, window, cx| {
            v.composer_store
                .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
            v.send_text("Which herons?".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
        view.update_in(vcx, |v, window, cx| {
            v.new_chat(window, cx);
            v.composer
                .update(cx, |c, cx| c.set_text("And egrets?", window, cx));
        });
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            let files = &v.composer_store.read(cx).attachments;
            let names: Vec<_> = files.iter().map(|a| a.name.as_str()).collect();
            assert_eq!(names, ["q.txt"], "in its chat: {in_chat}");
            let text = v.composer.read(cx).text(cx);
            assert_eq!(
                text, "Which herons?\n\nAnd egrets?",
                "in its chat: {in_chat}"
            );
            assert!(v.notice.is_some(), "in its chat: {in_chat}");
            assert!(v.chat.is_none(), "in its chat: {in_chat}");
        });
    }
}

#[gpui_kit::test]
fn a_failed_first_send_gives_nothing_back_after_another_account(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon
        .on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    files_go_to_the_server(&daemon, &view, vcx);
    let held = daemon.hold::<methods::TurnsSend>();
    view.update_in(vcx, |v, window, cx| {
        v.composer_store.update(cx, |c, cx| {
            c.adopt_attachments(vec![uploaded("first.txt")], cx)
        });
        v.send_text("First".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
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
        assert_eq!(v.notice, None);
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

/// Hermes's connection in use goes by `name`.
fn hermes_as(name: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    let list = serde_json::json!({
        "enabled": true,
        "activeId": "a",
        "connection": name,
        "connections": [
            {"id": "a", "name": "Harbour", "baseUrl": "http://127.0.0.1:20401",
             "mode": "desktop", "active": true},
        ],
    });
    let list = serde_json::from_value(list).unwrap();
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(list, cx));
    vcx.run_until_parked();
}

/// What was written in a Hermes chat goes with the connection it was written under: it
/// can be a sign-out. Any other chat's stays, and a new chat's.
#[gpui_kit::test]
fn what_is_unsent_in_a_hermes_chat_goes_with_its_connection(cx: &mut TestAppContext) {
    for (chat, stays) in [("local:hermes_s1", false), ("chat-a", true), ("", true)] {
        let (_daemon, stores, view, vcx, _temp) = bench(cx);
        hermes_as("run:1", &stores, vcx);
        view.update_in(vcx, |v, window, cx| {
            if !chat.is_empty() {
                v.open_chat(chat.into(), window, cx);
            }
            v.composer_store
                .update(cx, |c, cx| c.adopt_attachments(vec![uploaded("q.txt")], cx));
            v.composer
                .update(cx, |c, cx| c.set_text("Which herons?", window, cx));
        });
        vcx.run_until_parked();
        hermes_as("run:2", &stores, vcx);
        view.read_with(vcx, |v, cx| {
            let files = v.composer_store.read(cx).attachments.len();
            let want = if stays { ("Which herons?", 1) } else { ("", 0) };
            assert_eq!((&*v.composer.read(cx).text(cx), files), want, "{chat}");
        });
    }
}

/// A message to a Hermes chat that is refused once the connection has changed comes back
/// nowhere: not here, and after New Chat not in its chat's box or draft.
#[gpui_kit::test]
fn a_message_refused_after_hermes_changed_comes_back_nowhere(cx: &mut TestAppContext) {
    use crate::views::main_window::chat_menu_tests as main_window;
    const CHAT: &str = "local:hermes_s1";
    for moved_on in [false, true] {
        let daemon = main_window::chats();
        keeps_drafts(&daemon);
        daemon.on::<methods::ModelsList>(|_| {
            Ok(serde_json::json!({"models": [{"id": "k", "name": "Kestrel"}], "selectedId": "k"}))
        });
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::protocol::error("rpc.serverError", "no"))
        });
        let (stores, main, vcx) = main_window::bench_on_a_chat(&daemon, cx);
        hermes_as("run:1", &stores, vcx);
        let view = vcx.update(|window, cx| {
            let settings = cx.global::<crate::AppState>().settings.clone();
            cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx))
        });
        view.update_in(vcx, |v, window, cx| v.open_chat(CHAT.into(), window, cx));
        vcx.run_until_parked();
        let held = daemon.hold::<methods::TurnsSend>();
        view.update_in(vcx, |v, window, cx| {
            v.send_text("Which herons?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
        if moved_on {
            view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
        }
        hermes_as("run:2", &stores, vcx);
        held.release();
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.composer.read(cx).text(cx), "", "{moved_on}")
        });
        stores.navigation.update(vcx, |n, cx| n.open(CHAT, cx));
        vcx.run_until_parked();
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        pane.read_with(vcx, |p, cx| {
            assert_eq!(p.composer.read(cx).text(cx), "", "{moved_on}")
        });
        let saved = daemon.calls::<methods::DraftsSave>();
        assert!(
            !saved.iter().any(|p| p["text"] == "Which herons?"),
            "{moved_on}"
        );
    }
}

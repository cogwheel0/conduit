//! A chat that couldn't be read.

use super::*;
use conduit_protocol::Event;

use crate::stores::connection::ConnectionEvent;
use crate::stores::session::SessionEvent;

/// The page says it, with no passing notice beside it, until the chat is read:
/// by Try Again, or once the server can be reached again. A later read that
/// fails leaves the messages there, and is a notice.
#[gpui_kit::test]
fn a_chat_that_cannot_be_read_says_so_until_it_is(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let refuse = || {
        let away = conduit_daemon::protocol::error("net.connectionFailed", "away");
        daemon.once::<methods::ChatsGet>(Err(away));
    };
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1}
    ])));
    let said = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
        let notices = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        (vcx.debug_bounds("chat-not-loaded").is_some(), notices)
    };
    let read = |vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.clone();
            store.update(cx, |s, cx| s.fetch(cx));
        })
    };
    refuse();
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    assert_eq!(said(vcx), (true, 0));
    refuse();
    read(vcx);
    assert_eq!(said(vcx), (true, 0), "failed again");
    // The Mac's network is back, or the server while the network never went.
    pane.update(vcx, |p, cx| {
        p.on_connection(&ConnectionEvent::Reachable, cx)
    });
    assert_eq!(said(vcx), (false, 0));
    refuse();
    stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
    assert_eq!(said(vcx), (true, 0));
    stores
        .session
        .update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack));
    assert_eq!(said(vcx), (false, 0));
    refuse();
    read(vcx);
    assert_eq!(said(vcx), (false, 1), "with its messages there");
}

/// A chat with an answer on screen keeps it when the read after its end fails, a
/// new one too, which is stored nowhere before that read. The next good reason
/// reads it again. A Hermes chat an undo took turns from doesn't.
#[gpui_kit::test]
fn an_answer_on_screen_stays_when_the_read_after_it_fails(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let settle = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
    };
    let shown = |vcx: &mut VisualTestContext| {
        settle(vcx);
        let answers = pane.read_with(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.read(cx);
            let answer = store.live.as_ref().map(|l| l.text.clone());
            answer.or_else(|| store.messages().last().map(|m| m.content.clone()))
        });
        let failed = vcx.debug_bounds("chat-not-loaded").is_some();
        (answers.unwrap_or_default(), failed)
    };
    // LibreChat's, Open WebUI's, a Hermes session and a chat of this device.
    for chat in ["loom-1", "chat-a", "local:hermes_s1", "direct-local:1"] {
        for (new, stale) in [(true, false), (false, false), (false, true)] {
            if stale && !chat.contains("hermes") {
                continue;
            }
            let case = format!("{chat}, new: {new}, after an undo: {stale}");
            let id = format!("{chat}-{new}-{stale}");
            let question = serde_json::json!(
                {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1}
            );
            let answer = serde_json::json!(
                {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
            );
            let stored = |messages: serde_json::Value| -> conduit_protocol::ChatResult {
                serde_json::from_value(serde_json::json!({"chat": {
                    "summary": {"id": id, "title": "Beans", "updatedAtMs": 1},
                    "messages": messages,
                }}))
                .unwrap()
            };
            daemon.returns::<methods::ChatsGet>(match new {
                true => serde_json::from_value(serde_json::json!({"chat": null})).unwrap(),
                false => stored(serde_json::json!([question])),
            });
            let tell = |event: serde_json::Value, vcx: &mut VisualTestContext| {
                let name = event["event"].as_str().unwrap().to_string();
                let event = Event::decode(&name, event["payload"].clone()).unwrap();
                pane.update(vcx, |p, cx| {
                    p.on_connection(&ConnectionEvent::Daemon(Box::new(event)), cx)
                });
            };
            stores
                .navigation
                .update(vcx, |n, cx| n.open(id.clone(), cx));
            tell(
                serde_json::json!({"event": "turn.started", "payload":
                    {"chatId": id, "messageId": "a1", "model": "heron"}}),
                vcx,
            );
            settle(vcx);
            let mut away = conduit_daemon::protocol::error("net.connectionFailed", "away");
            if stale {
                away.args.insert("reason".into(), "staleNotRead".into());
            }
            daemon.once::<methods::ChatsGet>(Err(away));
            tell(
                serde_json::json!({"event": "turn.completed", "payload":
                    {"chatId": id, "messageId": "a1", "text": "Runner beans."}}),
                vcx,
            );
            let kept = if stale { "" } else { "Runner beans." };
            assert_eq!(shown(vcx), (kept.to_string(), stale), "{case}");
            // The network is back.
            daemon.returns::<methods::ChatsGet>(stored(serde_json::json!([question, answer])));
            pane.update(vcx, |p, cx| {
                p.on_connection(&ConnectionEvent::Reachable, cx)
            });
            assert_eq!(shown(vcx), ("Runner beans.".into(), false), "{case}: again");
            pane.read_with(vcx, |p, cx| {
                let store = p.chat.as_ref().unwrap().store.read(cx);
                assert_eq!(store.messages().len(), 2, "{case}: stored now");
            });
            let reads = daemon.calls::<methods::ChatsGet>().len();
            pane.update(vcx, |p, cx| {
                p.on_connection(&ConnectionEvent::Reachable, cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsGet>().len(),
                reads,
                "{case}: read"
            );
        }
    }
}

/// Behind inbuilt Tailscale, it is read once that is up: also the second time.
#[gpui_kit::test]
fn a_chat_that_cannot_be_read_is_once_tailscale_is_up(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    vcx.update(|_, cx| crate::stores::tailscale::wire(&stores, cx));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1}
    ])));
    let node = |state: &str, vcx: &mut VisualTestContext| {
        stores.tailscale.update(vcx, |t, cx| {
            let mut snapshot = t.snapshot.clone();
            snapshot.status.state = state.into();
            t.apply_event(snapshot, cx);
        });
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| {
            p.chat
                .as_ref()
                .unwrap()
                .store
                .read(cx)
                .load_failed
                .is_some()
        })
    };
    for chat in ["chat-a", "chat-b"] {
        let refused = conduit_daemon::protocol::error("net.tailscaleNotConnected", "starting");
        daemon.once::<methods::ChatsGet>(Err(refused));
        stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        assert!(node("starting", vcx), "{chat}: still starting");
        assert!(!node("connected", vcx), "{chat}: up");
    }
    // One that fails with Tailscale up is not read each time that is said.
    let refused = conduit_daemon::protocol::error("net.unreachable", "refused");
    daemon.once::<methods::ChatsGet>(Err(refused));
    stores.navigation.update(vcx, |n, cx| n.open("chat-c", cx));
    vcx.run_until_parked();
    let reads = daemon.calls::<methods::ChatsGet>().len();
    assert!(node("connected", vcx), "chat-c: it was up");
    assert_eq!(daemon.calls::<methods::ChatsGet>().len(), reads);
}

/// Its page is headed as the sidebar calls the chat, on either side.
#[gpui_kit::test]
fn a_chat_that_cannot_be_read_keeps_its_listed_title(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [{"id": "chat-a", "title": "Bean rows", "updatedAtMs": 1}]
        }))
        .unwrap(),
    );
    stores.chat_list.update(vcx, |l, cx| l.on_chats_changed(cx));
    let sessions = serde_json::json!({
        "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": "Kite repairs"}]
    });
    stores.areas.update(vcx, |a, cx| {
        a.adopt_hermes(serde_json::from_value(sessions).unwrap(), cx)
    });
    for (chat, title) in [
        ("chat-a", Some("Bean rows")),
        ("local:hermes_s1", Some("Kite repairs")),
        ("chat-b", None),
    ] {
        let away = conduit_daemon::protocol::error("net.connectionFailed", "away");
        daemon.once::<methods::ChatsGet>(Err(away));
        stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        vcx.run_until_parked();
        let listed = pane.read_with(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.read(cx);
            crate::views::chat_pane::not_loaded::listed_title(&p.stores, store, cx)
        });
        assert_eq!(listed.as_deref(), title, "{chat}");
    }
}

/// Opened from a notification before the sidebar's list is read, it is headed as the
/// notification calls it, under its id of today too; the list's name goes first.
#[gpui_kit::test]
fn a_chat_from_a_notification_is_called_by_its_name(cx: &mut TestAppContext) {
    use crate::views::chat_pane::not_loaded::{listed_title, told_name};
    let (daemon, stores, pane, vcx) = bench(cx);
    let away = || conduit_daemon::protocol::error("net.connectionFailed", "away");
    daemon.on::<methods::ChatsGet>(move |_| Err(away()));
    let title = |chat: &str, vcx: &mut VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.read(cx);
            listed_title(&p.stores, store, cx)
        })
    };
    for chat in ["chat-a", "local:hermes_s1"] {
        vcx.update(|_, cx| told_name(chat.into(), "Bean rows".into(), cx));
        assert_eq!(title(chat, vcx).as_deref(), Some("Bean rows"), "{chat}");
        assert_eq!(title("chat-b", vcx), None, "another chat's");
    }
    vcx.update(|_, cx| told_name("local:new".into(), "Bean rows".into(), cx));
    (stores.router).update(vcx, |r, cx| {
        r.on_remap("local:new".into(), "chat-c".into(), cx)
    });
    assert_eq!(title("chat-c", vcx).as_deref(), Some("Bean rows"));
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [{"id": "chat-c", "title": "Bean poles", "updatedAtMs": 1}]
        }))
        .unwrap(),
    );
    stores.chat_list.update(vcx, |l, cx| l.on_chats_changed(cx));
    vcx.run_until_parked();
    assert_eq!(title("chat-c", vcx).as_deref(), Some("Bean poles"));
}

/// A regeneration that failed is a notice, unless its answer says so itself.
#[gpui_kit::test]
fn a_failed_regeneration_is_told_once(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    for (in_answer, notices) in [(true, 0), (false, 1)] {
        let mut away = conduit_daemon::protocol::error("net.connectionFailed", "away");
        if in_answer {
            away.args.insert("inAnswer".into(), "true".into());
        }
        daemon.once::<methods::TurnsRegenerate>(Err(away));
        pane.update(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.clone();
            store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        });
        vcx.run_until_parked();
        let shown = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(shown, notices, "in the answer: {in_answer}");
    }
}

//! A chat that couldn't be read.

use super::*;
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

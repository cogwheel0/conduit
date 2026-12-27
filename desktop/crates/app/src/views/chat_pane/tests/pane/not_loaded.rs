//! A chat that couldn't be read.

use super::*;
use crate::stores::connection::ConnectionEvent;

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
    pane.update(vcx, |p, cx| {
        p.on_connection(&ConnectionEvent::Reachable, cx)
    });
    assert_eq!(said(vcx), (false, 0));
    refuse();
    read(vcx);
    assert_eq!(said(vcx), (false, 1), "with its messages there");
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

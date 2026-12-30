//! A read of Quick Ask's chat that failed.

use super::*;
use crate::stores::session::SessionEvent;

/// It is read again once the network or the server is back, not without a reason.
#[gpui_kit::test]
fn a_chat_not_read_is_read_again_once_it_can_be(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::ChatsGet>(
        serde_json::from_value(serde_json::json!({"chat": {
            "summary": {"id": "chat-q", "title": "Beans", "updatedAtMs": 1},
            "messages": [
                {"id": "u1", "role": "user", "content": "Which beans?", "timestampMs": 1}
            ],
        }}))
        .unwrap(),
    );
    let store = view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx)
    });
    vcx.run_until_parked();
    let reads = || daemon.calls::<methods::ChatsGet>().len();
    let network = |vcx: &mut VisualTestContext| {
        view.update(vcx, |v, cx| {
            v.on_connection(&ConnectionEvent::Reachable, cx)
        })
    };
    let server = |vcx: &mut VisualTestContext| {
        (stores.session).update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack))
    };
    for back in [&network as &dyn Fn(&mut VisualTestContext), &server] {
        let away = conduit_daemon::protocol::error("net.connectionFailed", "away");
        daemon.once::<methods::ChatsGet>(Err(away));
        store.update(vcx, |s, cx| s.fetch(cx));
        vcx.run_until_parked();
        assert_eq!(store.read_with(vcx, |s, _| s.messages().len()), 1);
        for more in [1, 0] {
            let before = reads();
            back(vcx);
            vcx.run_until_parked();
            assert_eq!(reads() - before, more);
        }
    }
}

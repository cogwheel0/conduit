//! Stop, for an answer that only waits to be sent.

use super::*;

/// Escape and Stop Generating leave an answer that only waits to be
/// sent alone (Cancel is on it), and stop it once it goes out.
#[gpui_kit::test]
fn stop_leaves_a_waiting_answer_alone(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(queued_chat(serde_json::json!({"offline": true})));
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let press = |vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| p.stop(cx));
        vcx.run_until_parked();
        let composer = pane.read_with(vcx, |p, _| p.composer.clone());
        let waits = composer.read_with(vcx, |c, _| c.waits);
        (waits, daemon.calls::<methods::TurnsStop>().len())
    };
    assert_eq!(press(vcx), (true, 0));
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| {
        let mut queue = crate::stores::chat::empty_queue("chat-a".into());
        (queue.answering, queue.stop) = (true, true);
        s.on_event(&conduit_protocol::Event::QueueChanged(queue), cx);
    });
    vcx.run_until_parked();
    assert_eq!(press(vcx), (false, 1));
}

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
    assert_eq!(press(vcx), (false, 0));
    let mut written = queued_chat(serde_json::json!({}));
    let last = written.chat.as_mut().unwrap().messages.last_mut().unwrap();
    (last.queued, last.streaming) = (None, true);
    daemon.returns::<methods::ChatsGet>(written);
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(press(vcx), (false, 1));
}

/// Events were lost, `queue.changed` among them: what there is to stop is
/// read again with the chat. Until it is, the button and a press on it go
/// by the last answer.
#[gpui_kit::test]
fn a_gap_in_the_events_reads_what_there_is_to_stop_again(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let queue = |stop: bool| {
        let mut queue = crate::stores::chat::empty_queue("chat-a".into());
        (queue.answering, queue.stop) = (true, stop);
        queue
    };
    let mut written = queued_chat(serde_json::json!({}));
    let last = written.chat.as_mut().unwrap().messages.last_mut().unwrap();
    (last.queued, last.streaming) = (None, true);
    daemon.returns::<methods::ChatsGet>(written);
    daemon.returns::<methods::QueueGet>(queue(true));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let waits = |vcx: &mut VisualTestContext| {
        let composer = pane.read_with(vcx, |p, _| p.composer.clone());
        composer.read_with(vcx, |c, _| c.waits)
    };
    assert!(!waits(vcx));
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    daemon.returns::<methods::QueueGet>(queue(false));
    let held = daemon.hold::<methods::QueueGet>();
    pane.update(vcx, |p, cx| {
        p.on_connection(&crate::stores::connection::ConnectionEvent::Gap, cx)
    });
    vcx.run_until_parked();
    assert!(!waits(vcx), "Stop shows");
    pane.update(vcx, |p, cx| p.stop(cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsStop>().len(), 1);
    drop(held);
    vcx.run_until_parked();
    assert!(waits(vcx));
}

/// Another person's reply in a shared chat is followed by nobody here: the
/// daemon is asked whose it is as it shows, and it has no Stop. One a crash
/// left running has.
#[gpui_kit::test]
fn a_stored_reply_is_stopped_only_where_the_daemon_says_so(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let reply = |streaming: bool| {
        let mut chat = queued_chat(serde_json::json!({"offline": true}));
        let last = chat.chat.as_mut().unwrap().messages.last_mut().unwrap();
        last.queued = None;
        last.streaming = streaming;
        if !streaming {
            last.content = "Done.".into();
        }
        chat
    };
    daemon.returns::<methods::ChatsGet>(reply(false));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    for (stop, waits) in [(false, true), (true, false)] {
        let mut queue = crate::stores::chat::empty_queue("chat-a".into());
        (queue.answering, queue.stop) = (true, stop);
        daemon.returns::<methods::QueueGet>(queue);
        for streaming in [false, true] {
            daemon.returns::<methods::ChatsGet>(reply(streaming));
            store.update(vcx, |s, cx| s.fetch(cx));
            vcx.run_until_parked();
        }
        store.read_with(vcx, |s, _| {
            assert!(s.is_streaming());
            assert_eq!(s.answer_waits(), waits, "stop: {stop}");
        });
    }
    // Events lost: the last answer stands while the queue is read again.
    // Once that fails nothing is known, so the reply keeps its Stop.
    let mut queue = crate::stores::chat::empty_queue("chat-a".into());
    (queue.answering, queue.stop) = (true, false);
    store.update(vcx, |s, cx| {
        s.on_event(&conduit_protocol::Event::QueueChanged(queue), cx)
    });
    daemon.once::<methods::QueueGet>(Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    let held = daemon.hold::<methods::QueueGet>();
    store.update(vcx, |s, cx| s.on_gap(cx));
    vcx.run_until_parked();
    store.read_with(vcx, |s, _| assert!(s.answer_waits()));
    drop(held);
    vcx.run_until_parked();
    store.read_with(vcx, |s, _| assert!(!s.answer_waits()));
}

/// The events that end an answer are lost: its stored copy, read after the
/// gap, ends it here once the daemon says that no reply runs.
#[gpui_kit::test]
fn a_finished_answer_whose_end_was_lost_is_finished_after_the_gap(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let written = |streaming: bool| {
        let mut chat = queued_chat(serde_json::json!({"offline": true}));
        let last = chat.chat.as_mut().unwrap().messages.last_mut().unwrap();
        last.queued = None;
        last.streaming = streaming;
        if !streaming {
            last.content = "The kettle is on.".into();
        }
        (last.id.clone(), chat)
    };
    let (id, running) = written(true);
    daemon.returns::<methods::ChatsGet>(running);
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| {
        let started = conduit_protocol::TurnStarted {
            display_names: Default::default(),
            queued_here: false,
            chat_id: "chat-a".into(),
            message_id: id,
            model: "m".into(),
            over: vec![],
            companion_ids: vec![],
        };
        s.on_event(&conduit_protocol::Event::TurnStarted(started), cx);
    });
    let after_gap = |running: bool, vcx: &mut VisualTestContext| {
        let mut queue = crate::stores::chat::empty_queue("chat-a".into());
        (queue.answering, queue.stop) = (running, running);
        daemon.returns::<methods::QueueGet>(queue);
        store.update(vcx, |s, cx| s.on_gap(cx));
        vcx.run_until_parked();
        store.read_with(vcx, |s, _| s.is_streaming())
    };
    assert!(after_gap(true, vcx), "still being written");
    daemon.returns::<methods::ChatsGet>(written(false).1);
    assert!(!after_gap(false, vcx));
}

/// The news of another device's answer comes before the chat is read for it: Stop is
/// there from then on. The copy that is read says that the answer is being written, and
/// once its end is heard, an older copy doesn't keep it going.
#[gpui_kit::test]
fn the_news_of_an_answer_offers_stop_before_the_chat_is_read(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let copy = |streaming: Option<bool>| {
        let mut chat = queued_chat(serde_json::json!({"offline": true}));
        let messages = &mut chat.chat.as_mut().unwrap().messages;
        let last = messages.last_mut().unwrap();
        last.queued = None;
        last.content = "The kettle".into();
        last.streaming = streaming.unwrap_or_default();
        let id = last.id.clone();
        if streaming.is_none() {
            messages.pop();
        }
        (id, chat)
    };
    daemon.returns::<methods::ChatsGet>(copy(None).1);
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let queue = |running: bool, vcx: &mut VisualTestContext| {
        let mut queue = crate::stores::chat::empty_queue("chat-a".into());
        (queue.answering, queue.stop) = (running, running);
        daemon.returns::<methods::QueueGet>(queue.clone());
        let told = conduit_protocol::Event::QueueChanged(queue);
        store.update(vcx, |s, cx| s.on_event(&told, cx));
        vcx.run_until_parked();
    };
    // Whether the button stops an answer that is written, or one only told of, and the
    // Stops asked for once it is pressed.
    let press = |vcx: &mut VisualTestContext| {
        let composer = pane.read_with(vcx, |p, _| p.composer.clone());
        let shown = composer.read_with(vcx, |c, _| (c.streaming, c.told));
        pane.update(vcx, |p, cx| p.stop(cx));
        vcx.run_until_parked();
        (shown, daemon.calls::<methods::TurnsStop>().len())
    };
    assert_eq!(press(vcx), ((false, false), 0));
    let held = daemon.hold::<methods::ChatsGet>();
    queue(true, vcx);
    assert_eq!(press(vcx), ((false, true), 1), "the read is out");
    drop(held);

    let (id, written) = copy(Some(true));
    daemon.returns::<methods::ChatsGet>(written);
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(press(vcx), ((true, false), 2), "read, and no turn yet");

    let started = conduit_protocol::TurnStarted {
        display_names: Default::default(),
        queued_here: false,
        chat_id: "chat-a".into(),
        message_id: id.clone(),
        model: "m".into(),
        over: vec![],
        companion_ids: vec![],
    };
    let completed = conduit_protocol::TurnCompleted {
        chat_id: "chat-a".into(),
        message_id: id,
        text: "The kettle is on.".into(),
        reasoning: None,
        usage: None,
    };
    let last_read = daemon.hold::<methods::ChatsGet>();
    for event in [
        conduit_protocol::Event::TurnStarted(started),
        conduit_protocol::Event::TurnCompleted(completed),
    ] {
        store.update(vcx, |s, cx| s.on_event(&event, cx));
    }
    vcx.run_until_parked();
    assert_eq!(press(vcx), ((false, false), 2), "over, by its turn's end");
    queue(false, vcx);
    drop(last_read);
}

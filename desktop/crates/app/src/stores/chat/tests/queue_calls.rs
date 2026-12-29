//! Taking a message or one of its files out of the queue, and Undo.

use super::super::queue_calls::{QueueRemoved, QueueRow, UNDO_WINDOW, queue_rows};
use super::*;
use conduit_daemon::protocol::error;

/// A queue of messages `ids`, each with one file in `status`.
fn queued(ids: &[&str], status: &str) -> QueueState {
    let drafts = ids.iter().map(|id| {
        json!({"id": id, "text": format!("Message {id}"),
            "attachments": [{"key": format!("{id}-file"), "name": "tides.pdf", "status": status}]})
    });
    QueueState {
        drafts: serde_json::from_value(drafts.collect()).unwrap(),
        ..empty_queue("c1".into())
    }
}

/// The chat with `queue` as its queue.
fn opened(daemon: &FakeDaemon, queue: QueueState, cx: &mut TestAppContext) -> Entity<ChatStore> {
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
    daemon.returns::<methods::QueueGet>(queue);
    let (store, _) = open(daemon, "c1", cx);
    cx.run_until_parked();
    store
}

/// What is queued, and what Undo is offered for with where it stood.
fn shown(store: &Entity<ChatStore>, cx: &TestAppContext) -> (Vec<String>, Vec<(String, usize)>) {
    store.read_with(cx, |s, _| {
        let rows = queue_rows(&s.queue, s.queue_card.undo_offered(&s.queue));
        let removed = rows.iter().enumerate().filter_map(|(at, row)| match row {
            QueueRow::Removed(draft) => Some((draft.id.clone(), at)),
            QueueRow::Queued(_) => None,
        });
        (
            s.queue.drafts.iter().map(|d| d.id.clone()).collect(),
            removed.collect(),
        )
    })
}

fn words(ids: &[&str]) -> Vec<String> {
    ids.iter().map(ToString::to_string).collect()
}

fn remove(store: &Entity<ChatStore>, id: &str, cx: &mut TestAppContext) -> Option<QueueRemoved> {
    let task = store.update(cx, |s, cx| s.queue_remove(id, cx));
    cx.run_until_parked();
    cx.foreground_executor().block_test(task)
}

/// Undo asks for the message back while the daemon still has it: five seconds
/// from when Remove was asked for, however long its answer took.
#[gpui_kit::test]
fn a_removed_message_can_be_put_back_until_its_time_is_up(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, queued(&["d1", "d2"], "ready"), cx);
    daemon.returns::<methods::QueueRemove>(queued(&["d1"], "ready"));
    assert_eq!(remove(&store, "d2", cx), Some(QueueRemoved { undo: true }));
    assert_eq!(shown(&store, cx), (words(&["d1"]), vec![("d2".into(), 1)]));

    daemon.returns::<methods::QueueRestore>(queued(&["d1", "d2"], "ready"));
    store.update(cx, |s, cx| s.queue_restore("d2", cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx), (words(&["d1", "d2"]), vec![]));
    let asked = daemon.calls::<methods::QueueRestore>();
    assert_eq!(asked, [json!({"chatId": "c1", "draftId": "d2"})]);

    let held = daemon.hold::<methods::QueueRemove>();
    let task = store.update(cx, |s, cx| s.queue_remove("d2", cx));
    cx.executor().advance_clock(UNDO_WINDOW / 2);
    held.release();
    cx.run_until_parked();
    drop(task);
    assert_eq!(shown(&store, cx).1, vec![("d2".into(), 1)]);
    cx.executor().advance_clock(UNDO_WINDOW / 2);
    cx.run_until_parked();
    assert_eq!(shown(&store, cx), (words(&["d1"]), vec![]));
    store.update(cx, |s, cx| s.queue_restore("d2", cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::QueueRestore>().len(), 1);
}

/// The daemon tells of its queue before it answers Undo. The Undo is over all
/// the same: it is not there again once the message has been sent.
#[gpui_kit::test]
fn an_undo_heard_of_before_its_answer_is_over(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, queued(&["d1"], "ready"), cx);
    let (none, back) = (queued(&[], "ready"), queued(&["d1"], "ready"));
    daemon.returns::<methods::QueueRemove>(none.clone());
    remove(&store, "d1", cx);
    daemon.returns::<methods::QueueRestore>(back.clone());
    let held = daemon.hold::<methods::QueueRestore>();
    store.update(cx, |s, cx| s.queue_restore("d1", cx));
    store.update(cx, |s, cx| s.on_event(&Event::QueueChanged(back), cx));
    held.release();
    cx.run_until_parked();
    store.update(cx, |s, cx| s.on_event(&Event::QueueChanged(none), cx));
    assert_eq!(shown(&store, cx), (vec![], vec![]));
}

/// An upload is never resumed: such a message goes for good, as the daemon
/// keeps none of it.
#[gpui_kit::test]
fn a_message_with_a_file_not_uploaded_offers_no_undo(cx: &mut TestAppContext) {
    for status in ["uploading", "failed"] {
        let daemon = FakeDaemon::new();
        let store = opened(&daemon, queued(&["d1"], status), cx);
        daemon.returns::<methods::QueueRemove>(queued(&[], status));
        assert_eq!(remove(&store, "d1", cx), Some(QueueRemoved { undo: false }));
        assert_eq!(shown(&store, cx), (vec![], vec![]), "{status}");
    }
}

/// Undo stands beside the message it stood behind when an earlier one is sent
/// meanwhile, and when one comes back.
#[gpui_kit::test]
fn undo_stays_beside_its_neighbours(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, queued(&["d1", "d2", "d3", "d4"], "ready"), cx);
    daemon.returns::<methods::QueueRemove>(queued(&["d1", "d2", "d4"], "ready"));
    remove(&store, "d3", cx);
    daemon.returns::<methods::QueueRemove>(queued(&["d2", "d4"], "ready"));
    remove(&store, "d1", cx);
    let undo = |ids: &[(&str, usize)]| -> Vec<(String, usize)> {
        ids.iter().map(|(id, at)| (id.to_string(), *at)).collect()
    };
    for (left, offered) in [
        (&["d2", "d4"][..], undo(&[("d1", 0), ("d3", 2)])),
        (&["d4"], undo(&[("d1", 0), ("d3", 1)])),
        (&["d1", "d2", "d4"], undo(&[("d3", 2)])),
    ] {
        let queue = queued(left, "ready");
        store.update(cx, |s, cx| s.on_event(&Event::QueueChanged(queue), cx));
        assert_eq!(shown(&store, cx).1, offered, "left: {left:?}");
    }
}

/// A message of files alone goes with its last one, as Remove has it: with Undo
/// where that had finished uploading.
#[gpui_kit::test]
fn the_last_file_of_a_message_without_words_takes_it_along(cx: &mut TestAppContext) {
    for (status, undo) in [("ready", true), ("failed", false)] {
        let daemon = FakeDaemon::new();
        let mut queue = queued(&["d1"], status);
        queue.drafts[0].text = " ".into();
        let store = opened(&daemon, queue, cx);
        daemon.returns::<methods::QueueRemove>(queued(&[], status));
        let task = store.update(cx, |s, cx| s.queue_remove_file("d1", "d1-file", cx));
        cx.run_until_parked();
        let said = cx.foreground_executor().block_test(task);
        assert_eq!(said, Some(QueueRemoved { undo }), "{status}");
        assert_eq!(shown(&store, cx).1.len(), usize::from(undo), "{status}");
        assert!(daemon.calls::<methods::QueueRemoveFile>().is_empty());
    }
}

/// Refused, the message is still queued and nothing says it is out. Undo goes
/// when the daemon says it cannot put the message back, and stays when it was
/// not asked.
#[gpui_kit::test]
fn a_refusal_leaves_what_is_so(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, queued(&["d1"], "ready"), cx);
    daemon.once::<methods::QueueRemove>(Err(error("resource.conflict", "being sent")));
    assert_eq!(remove(&store, "d1", cx), None);
    assert_eq!(shown(&store, cx), (words(&["d1"]), vec![]));

    daemon.returns::<methods::QueueRemove>(queued(&[], "ready"));
    remove(&store, "d1", cx);
    for (code, still) in [("rpc.timeout", true), ("resource.conflict", false)] {
        daemon.once::<methods::QueueRestore>(Err(error(code, "no")));
        store.update(cx, |s, cx| s.queue_restore("d1", cx));
        cx.run_until_parked();
        assert_eq!(!shown(&store, cx).1.is_empty(), still, "{code}");
    }
}

/// One file goes by its key, and a message with a change on its way takes no
/// second one.
#[gpui_kit::test]
fn one_file_is_taken_out_once(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, queued(&["d1"], "ready"), cx);
    let mut without = queued(&["d1"], "ready");
    without.drafts[0].attachments.clear();
    daemon.returns::<methods::QueueRemoveFile>(without.clone());
    let held = daemon.hold::<methods::QueueRemoveFile>();
    for _ in 0..2 {
        let task = store.update(cx, |s, cx| s.queue_remove_file("d1", "d1-file", cx));
        cx.run_until_parked();
        assert_eq!(cx.foreground_executor().block_test(task), None);
    }
    assert_eq!(remove(&store, "d1", cx), None);
    held.release();
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::QueueRemoveFile>(),
        [json!({"chatId": "c1", "draftId": "d1", "key": "d1-file"})]
    );
    assert!(daemon.calls::<methods::QueueRemove>().is_empty());
    store.read_with(cx, |s, _| {
        assert_eq!(s.queue, without);
        assert!(s.queue_card.busy.is_empty());
    });
}

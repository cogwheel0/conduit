//! A comparison whose first column ends before the others.

use super::*;

fn told(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> Rc<RefCell<Vec<String>>> {
    let told: Rc<RefCell<Vec<String>>> = Rc::default();
    let heard = told.clone();
    cx.update(|cx| {
        cx.subscribe(store, move |_, e: &ChatStoreEvent, _| {
            if let ChatStoreEvent::AnswerFinished { message_id, .. } = e {
                heard.borrow_mut().push(message_id.clone());
            }
        })
        .detach()
    });
    told
}

/// Its Stop goes, the others keep theirs, and the columns stay up though
/// the stored copy has the finished answer already.
#[gpui_kit::test]
fn the_first_column_ends_while_the_other_streams(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        vec![
            message("u1", "user", "hi"),
            message("a1", "assistant", "High water at six"),
        ],
    ));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told(&store, cx);
    store.update(cx, |s, cx| {
        s.awaiting = true;
        s.on_event(&turn_started("a1", &["b1"]), cx);
        s.awaiting = false;
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        let row = s.item(Row::Live).expect("the columns stay");
        let columns: Vec<_> = row
            .columns
            .iter()
            .map(|c| (c.answer_id.as_str(), c.streaming))
            .collect();
        assert_eq!(columns, [("a1", false), ("b1", true)]);
        assert!(s.is_streaming(), "the chat still answers");
    });
    store.update(cx, |s, cx| s.on_event(&completed_turn("b1"), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(!s.is_streaming());
        assert!(s.live.is_none(), "the stored copy takes over");
    });
    assert_eq!(*told.borrow(), ["a1", "b1"]);
}

/// A chat opened while the others run hears the first column's end again.
#[gpui_kit::test]
fn a_first_column_that_ended_before_the_chat_opened_is_not_told(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told(&store, cx);
    store.update(cx, |s, cx| {
        let mut started = turn_started("a1", &["b1"]);
        if let Event::TurnStarted(e) = &mut started {
            e.over = vec!["a1".into()];
        }
        s.on_event(&started, cx);
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    assert!(told.borrow().is_empty(), "{:?}", told.borrow());
}

/// A window that watched the chat as another started the comparison waits for
/// its first answer, as for any: Auto-Copy and Auto-Playback go by it.
#[gpui_kit::test]
fn a_window_that_watched_is_told_of_the_first_column(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told(&store, cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &["b1"]), cx);
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    assert_eq!(*told.borrow(), ["a1"]);
}

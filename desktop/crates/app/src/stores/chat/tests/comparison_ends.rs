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

/// The others' ends missed while the connection was gone: the first column
/// goes once its own is heard, and no column waits for ever.
#[gpui_kit::test]
fn a_reconnect_that_missed_the_other_ends_lets_the_columns_go(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        vec![
            message("u1", "user", "hi"),
            message("a1", "assistant", "Tide"),
        ],
    ));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &["b1"]), cx);
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.is_streaming()));
    // Still running: its start, replayed, has the other written again.
    store.update(cx, |s, cx| {
        s.on_reconnected(cx);
        s.on_event(&turn_started("a1", &["b1"]), cx);
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.is_streaming()));
    // Over meanwhile: only the first one's end is replayed.
    store.update(cx, |s, cx| {
        s.on_reconnected(cx);
        s.on_event(&completed_turn("a1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(!s.is_streaming());
        assert!(s.live.is_none(), "the stored copy takes over");
    });
}

/// The words a failed column ended with, though fewer had come here.
#[gpui_kit::test]
fn a_failed_column_shows_all_it_had_written(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &["b1", "d1"]), cx);
        for id in ["a1", "b1"] {
            s.on_event(&wrote(id, "Tide"), cx);
            let mut failed = turn_failed(id, "out of reach");
            if let Event::TurnFailed(e) = &mut failed {
                e.partial_text = "Tide at six".into();
            }
            s.on_event(&failed, cx);
        }
        assert_eq!(
            s.live.as_ref().expect("the first column").text,
            "Tide at six"
        );
        assert_eq!(s.companions[0].text, "Tide at six");
    });
}

fn wrote(id: &str, text: &str) -> Event {
    Event::TurnDelta(TurnDelta {
        chat_id: "c1".into(),
        message_id: id.into(),
        text: text.into(),
        reasoning: None,
        append: None,
    })
}

/// The columns shown while one of them is written anew, and their words.
fn written_beside(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> Vec<(String, String)> {
    store.read_with(cx, |s, _| {
        let columns = s.item(Row::Live).expect("the answer's row").columns;
        (columns.into_iter())
            .map(|c| (c.answer_id, c.text))
            .collect()
    })
}

/// A copy fetched while the answer is written ends with it already, and has
/// the one it replaces among its versions: the other column stays beside it.
#[gpui_kit::test]
fn a_column_written_anew_keeps_the_others_once_the_stored_chat_has_it(cx: &mut TestAppContext) {
    let comparison = |second: &[&str]| -> Vec<conduit_protocol::ComparisonSlotDto> {
        serde_json::from_value(json!([
            {"index": 0, "answerIds": ["a0"]}, {"index": 1, "answerIds": second},
        ]))
        .unwrap()
    };
    let stored = |id: &str, text: &str, second: &[&str], versions: Vec<ChatMessageVersionDto>| {
        let mut answer = message(id, "assistant", text);
        answer.comparison = comparison(second);
        answer.sibling_ids = ["a0", "b0", "b1"].map(String::from).to_vec();
        answer.versions = versions;
        chat("c1", vec![message("u1", "user", "q"), answer])
    };
    let daemon = FakeDaemon::new();
    let first = column_version("a0", 0, "m");
    daemon.returns::<methods::ChatsGet>(stored("b0", "b0 text", &["b0"], vec![first.clone()]));
    let _held = daemon.hold::<methods::TurnsRegenerate>();
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.regenerate("b0", None, cx);
        s.on_event(&turn_started("b1", &[]), cx);
        s.on_event(&wrote("b1", "New words"), cx);
        s.on_event(
            &Event::TurnBlocks(TurnBlocks {
                open_web_ui_links: None,
                artifacts: vec![],
                chat_id: "c1".into(),
                message_id: "b1".into(),
                blocks: vec![text_block("New words")],
                tasks: None,
                change: None,
            }),
            cx,
        );
    });
    let both = [("a0", "a0 text"), ("b1", "New words")].map(|(a, b)| (a.into(), b.into()));
    assert_eq!(written_beside(&store, cx), both, "over the old answer");

    let old = column_version("b0", 1, "n");
    daemon.returns::<methods::ChatsGet>(stored("b1", "", &["b0", "b1"], vec![first, old]));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(written_beside(&store, cx), both, "once it is stored");
}

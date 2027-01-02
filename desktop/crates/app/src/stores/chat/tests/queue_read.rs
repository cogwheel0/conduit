//! What a gap in the events, a restart or a failed question leaves of an
//! answer and its Stop.

use super::*;

fn facts(answering: bool, stop: bool) -> QueueState {
    QueueState {
        answering,
        stop,
        ..empty_queue("c1".into())
    }
}

/// "hi" and its answer `a1`.
fn answered(text: &str, streaming: bool) -> Vec<ChatMessageDto> {
    let mut answer = message("a1", "assistant", text);
    answer.streaming = streaming;
    vec![message("u1", "user", "hi"), answer]
}

/// The daemon's chat and queue are these from now on.
fn now(daemon: &FakeDaemon, messages: Vec<ChatMessageDto>, queue: QueueState) {
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.returns::<methods::QueueGet>(queue);
}

fn hears(store: &Entity<ChatStore>, event: Event, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.on_event(&event, cx));
    cx.run_until_parked();
}

fn chat_changed() -> Event {
    Event::ChatsChanged(ChatsChanged {
        chat_id: Some("c1".into()),
    })
}

fn gap(store: &Entity<ChatStore>, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.on_gap(cx));
    cx.run_until_parked();
}

fn offers_stop(s: &ChatStore) -> bool {
    s.is_streaming() && !s.answer_waits()
}

/// `a1` running here, its start heard.
fn running(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ChatStore> {
    now(daemon, answered("", true), facts(true, true));
    let (store, _) = open(daemon, "c1", cx);
    hears(&store, turn_started("a1", &[]), cx);
    store
}

/// Each leaves the chat as the daemon has it, whatever was missed (#2000).
#[gpui_kit::test]
fn what_was_missed_is_read_again(cx: &mut TestAppContext) {
    type Row = (&'static str, fn(&FakeDaemon, &mut TestAppContext) -> bool);
    let rows: [Row; 11] = [
        ("a continuation that added nothing", |daemon, cx| {
            now(
                daemon,
                answered("The kettle is on.", false),
                facts(false, false),
            );
            daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
                chat_id: "c1".into(),
                user_message_id: "u1".into(),
                assistant_message_id: "a1".into(),
            });
            let (store, _) = open(daemon, "c1", cx);
            store.update(cx, |s, cx| s.continue_response("a1", cx));
            cx.run_until_parked();
            hears(&store, turn_started("a1", &[]), cx);
            gap(&store, cx);
            store.read_with(cx, |s, _| !s.is_streaming() && s.live.is_none())
        }),
        ("a first copy that is behind", |daemon, cx| {
            let store = running(daemon, cx);
            daemon.returns::<methods::QueueGet>(facts(false, false));
            gap(&store, cx);
            now(daemon, answered("Done.", false), facts(false, false));
            hears(&store, chat_changed(), cx);
            store.read_with(cx, |s, _| !s.is_streaming() && s.live.is_none())
        }),
        ("a comparison's second answer", |daemon, cx| {
            let compared = |second: &str| {
                let mut messages = answered("Tide", false);
                messages[1].versions = vec![column_version("b1", 1, "n")];
                messages[1].versions[0].content = second.into();
                messages
            };
            now(daemon, compared(""), facts(true, true));
            let (store, _) = open(daemon, "c1", cx);
            hears(&store, turn_started("a1", &["b1"]), cx);
            hears(&store, completed_turn("a1"), cx);
            let first_ended = store.read_with(cx, |s, _| {
                s.live.as_ref().is_some_and(|l| !l.streaming()) && s.is_streaming()
            });
            now(daemon, compared("High water"), facts(false, false));
            gap(&store, cx);
            first_ended && store.read_with(cx, |s, _| !s.is_streaming() && s.live.is_none())
        }),
        ("a reply a restart left, stopped here", |daemon, cx| {
            let store = running(daemon, cx);
            gap(&store, cx);
            let offered = store.read_with(cx, |s, _| offers_stop(s));
            now(daemon, answered("Done.", false), facts(false, false));
            hears(&store, chat_changed(), cx);
            offered && store.read_with(cx, |s, _| !s.is_streaming())
        }),
        (
            "a waiting answer that goes out under its id",
            |daemon, cx| {
                let mut waiting = answered("", true);
                waiting[1].queued = Some(QueuedCompletionDto::default());
                now(daemon, waiting, facts(true, false));
                let (store, _) = open(daemon, "c1", cx);
                let waited = store.read_with(cx, |s, _| s.answer_waits());
                now(daemon, answered("", true), facts(true, true));
                hears(&store, chat_changed(), cx);
                waited && store.read_with(cx, |s, _| offers_stop(s))
            },
        ),
        (
            "the first of two waiting answers that goes out",
            |daemon, cx| {
                let two = |first_waits: bool| {
                    let mut messages = answered("", !first_waits);
                    messages[1].queued = first_waits.then(QueuedCompletionDto::default);
                    let mut second = message("a2", "assistant", "");
                    second.queued = Some(QueuedCompletionDto::default());
                    messages.extend([message("u2", "user", "and?"), second]);
                    messages
                };
                now(daemon, two(true), facts(false, false));
                let (store, _) = open(daemon, "c1", cx);
                let waited = store.read_with(cx, |s, _| !s.is_streaming());
                now(daemon, two(false), facts(true, true));
                hears(&store, chat_changed(), cx);
                waited && store.read_with(cx, |s, _| offers_stop(s))
            },
        ),
        ("a question that failed", |daemon, cx| {
            now(daemon, answered("", true), facts(true, false));
            for _ in 0..2 {
                daemon.once::<methods::QueueGet>(Err(conduit_daemon::protocol::error(
                    "rpc.timeout",
                    "busy",
                )));
            }
            let (store, _) = open(daemon, "c1", cx);
            let unknown = store.read_with(cx, |s, _| offers_stop(s));
            for _ in 0..2 {
                cx.executor().advance_clock(BEHIND_RETRY);
                cx.run_until_parked();
            }
            unknown && store.read_with(cx, |s, _| s.answer_waits())
        }),
        (
            "a question that failed after the daemon told",
            |daemon, cx| {
                let mut waiting = answered("", true);
                waiting[1].queued = Some(QueuedCompletionDto::default());
                now(daemon, waiting, facts(true, false));
                let (store, _) = open(daemon, "c1", cx);
                daemon.once::<methods::QueueGet>(Err(conduit_daemon::protocol::error(
                    "rpc.timeout",
                    "busy",
                )));
                let held = daemon.hold::<methods::QueueGet>();
                gap(&store, cx);
                hears(&store, Event::QueueChanged(facts(true, true)), cx);
                held.release();
                cx.run_until_parked();
                store.read_with(cx, |s, _| offers_stop(s))
            },
        ),
        (
            "a question that failed while only the daemon's word stands",
            |daemon, cx| {
                now(daemon, answered("Done.", false), facts(false, false));
                let (store, _) = open(daemon, "c1", cx);
                hears(&store, Event::QueueChanged(facts(true, true)), cx);
                daemon.on::<methods::QueueGet>(|_| {
                    Err(conduit_daemon::protocol::error("rpc.timeout", "busy"))
                });
                store.update(cx, |s, cx| s.refresh_queue(cx));
                cx.run_until_parked();
                let kept = store.read_with(cx, |s, _| s.told_of() && s.stoppable());
                hears(&store, Event::QueueChanged(facts(false, false)), cx);
                kept && store.read_with(cx, |s, _| !s.stoppable())
            },
        ),
        (
            "a message written while only the daemon's word stands",
            |daemon, cx| {
                now(daemon, answered("Done.", false), facts(false, false));
                let (store, _) = open(daemon, "c1", cx);
                let before = store.read_with(cx, |s, _| s.queue_offered());
                let mut told = facts(true, true);
                told.offer = true;
                hears(&store, Event::QueueChanged(told), cx);
                !before && store.read_with(cx, |s, _| s.queue_offered())
            },
        ),
        ("the hand-over to the message that waits", |daemon, cx| {
            let store = running(daemon, cx);
            daemon.returns::<methods::ChatsGet>(queued_answer());
            daemon.returns::<methods::QueueGet>(facts(true, false));
            gap(&store, cx);
            store.read_with(cx, |s, _| s.live.is_none() && s.answer_queued())
        }),
    ];
    let wrong: Vec<_> = (rows.iter())
        .filter(|(_, right)| !right(&FakeDaemon::new(), cx))
        .map(|(name, _)| *name)
        .collect();
    assert!(wrong.is_empty(), "not as the daemon has it: {wrong:#?}");
}

/// Another person's reply, begun after this account's, is the one the
/// daemon says is not to stop: the one running here goes on.
#[gpui_kit::test]
fn an_answer_still_running_after_a_gap_goes_on(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let mut messages = answered("", true);
    messages.push(message("u2", "user", "And the tide?"));
    messages.push(message("a2", "assistant", ""));
    messages[3].streaming = true;
    now(&daemon, messages, facts(true, false));
    gap(&store, cx);
    store.read_with(cx, |s, _| {
        assert!(s.live.as_ref().is_some_and(LiveTurn::streaming));
        assert!(offers_stop(s));
    });
}

/// Continue Response keeps the answer's id: a question asked while the turn
/// before it ran says nothing of the one that goes on.
#[gpui_kit::test]
fn an_answer_continued_while_the_daemon_was_asked_goes_on(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    // Stored as finished already, so its end changes nothing to ask about.
    now(&daemon, answered("Tide", false), facts(true, true));
    hears(&store, chat_changed(), cx);
    daemon.returns::<methods::QueueGet>(facts(false, false));
    let held = daemon.hold::<methods::QueueGet>();
    gap(&store, cx);
    hears(&store, completed_turn("a1"), cx);
    daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    store.update(cx, |s, cx| s.continue_response("a1", cx));
    cx.run_until_parked();
    hears(&store, turn_started("a1", &[]), cx);
    held.release();
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(s.live.as_ref().is_some_and(LiveTurn::streaming));
    });
}

/// Nothing missed: Stop comes with the answer, stays and goes once, and the
/// daemon is asked twice at most, however many words come.
#[gpui_kit::test]
fn an_answer_heard_to_its_end_shows_one_steady_stop(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, answered("Before.", false), facts(false, false));
    let (store, _) = open(&daemon, "c1", cx);
    let asked = daemon.calls::<methods::QueueGet>().len();
    let seen: Rc<RefCell<Vec<bool>>> = Rc::default();
    let shown = seen.clone();
    let _watch = cx.update(|cx| {
        cx.observe(&store, move |s, cx| {
            shown.borrow_mut().push(offers_stop(s.read(cx)))
        })
    });
    let with_next = |text: &str, streaming: bool| {
        let mut messages = answered("Before.", false);
        messages.push(message("u2", "user", "And now?"));
        messages.push(message("a2", "assistant", text));
        messages[3].streaming = streaming;
        messages
    };
    hears(&store, turn_started("a2", &[]), cx);
    // Told again as the chat is read for its question, which changes nothing.
    assert_eq!(seen.borrow().first(), Some(&true), "at once");
    now(&daemon, with_next("", true), facts(true, true));
    for n in 0..60 {
        let delta = Event::TurnDelta(TurnDelta {
            chat_id: "c1".into(),
            message_id: "a2".into(),
            text: "Tide ".repeat(n),
            append: None,
            reasoning: None,
        });
        hears(&store, delta, cx);
        if n % 20 == 0 {
            hears(&store, chat_changed(), cx);
        }
    }
    now(&daemon, with_next("Tide", false), facts(false, false));
    hears(&store, completed_turn("a2"), cx);
    let mut steps = seen.borrow().clone();
    steps.dedup();
    assert_eq!(steps, [true, false]);
    assert!(daemon.calls::<methods::QueueGet>().len() - asked <= 2);
}

/// With the newest of two waiting answers cancelled, its question is the
/// last message: the answer before it still waits, or is being written.
#[gpui_kit::test]
fn an_answer_before_a_question_left_alone_still_counts(cx: &mut TestAppContext) {
    for written in [false, true] {
        let mut stored = queued_answer();
        let messages = &mut stored.chat.as_mut().unwrap().messages;
        messages.push(message("u10", "user", "one more"));
        messages[3].streaming = written;
        if written {
            messages[3].queued = None;
        }
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored);
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.can_branch());
            assert_eq!((s.is_streaming(), s.answer_queued()), (written, !written));
        });
    }
}

/// The daemon refuses to switch the chat to another version while a message
/// waits: choosing one shows it here, and asks for nothing.
#[gpui_kit::test]
fn an_older_version_is_only_shown_while_an_answer_waits(cx: &mut TestAppContext) {
    for waits in [true, false] {
        let mut stored = queued_answer();
        let detail = stored.chat.as_mut().unwrap();
        detail.abilities.branch = true;
        detail.messages[1].versions = vec![column_version("a0", 0, "m")];
        if !waits {
            detail.messages.truncate(2);
        }
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored);
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        store.update(cx, |s, cx| s.choose_version("a1", "a0", cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsSetCurrent>().is_empty(),
            waits,
            "waits: {waits}"
        );
    }
}

/// A message queued just as the window asks: the answer from before it, which
/// comes after the news, does not hide it.
#[gpui_kit::test]
fn an_older_answer_does_not_hide_a_message_queued_meanwhile(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let held = daemon.hold::<methods::QueueGet>();
    gap(&store, cx);
    let queued = QueueState {
        drafts: vec![serde_json::from_value(json!({"id": "d1", "text": "And the tide?"})).unwrap()],
        ..facts(true, true)
    };
    daemon.returns::<methods::QueueGet>(queued.clone());
    hears(&store, Event::QueueChanged(queued), cx);
    held.release();
    cx.run_until_parked();
    let shown = |cx: &mut TestAppContext| store.read_with(cx, |s, _| s.queue.drafts.len());
    assert_eq!(shown(cx), 1);
    let asked = daemon.calls::<methods::QueueGet>().len();
    cx.executor().advance_clock(BEHIND_RETRY);
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::QueueGet>().len(), asked + 1);
    assert_eq!(shown(cx), 1);
}

/// However often the question fails, it is asked until it is answered, and
/// then no more.
#[gpui_kit::test]
fn a_question_that_keeps_failing_is_asked_again_later(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    for _ in 0..5 {
        daemon
            .once::<methods::QueueGet>(Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    }
    // The chat's own read fails too: nothing else asks.
    daemon.on::<methods::ChatsGet>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    gap(&store, cx);
    for _ in 0..2 {
        cx.executor().advance_clock(BEHIND_RETRY);
        cx.run_until_parked();
    }
    assert!(store.read_with(cx, |s, _| offers_stop(s)));
    now(&daemon, answered("Done.", false), facts(false, false));
    for _ in 0..3 {
        cx.executor().advance_clock(super::super::queue_read::LATER);
        cx.run_until_parked();
    }
    assert!(!store.read_with(cx, |s, _| s.is_streaming()));
    let asked = daemon.calls::<methods::QueueGet>().len();
    cx.executor().advance_clock(super::super::queue_read::LATER);
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::QueueGet>().len(), asked);
}

/// The question goes with the chat: closed, nothing asks any more.
#[gpui_kit::test]
fn a_closed_chat_is_not_asked_about(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::QueueGet>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    daemon.returns::<methods::ChatsGet>(chat("c1", answered("Done.", false)));
    let (store, _) = open(&daemon, "c1", cx);
    let later = |cx: &mut TestAppContext| {
        cx.executor().advance_clock(super::super::queue_read::LATER);
        cx.run_until_parked();
        daemon.calls::<methods::QueueGet>().len()
    };
    let (first, second) = (later(cx), later(cx));
    assert!(second > first, "still asking");
    cx.update(|_| drop(store));
    assert_eq!(later(cx), second);
}

/// An answer whose end was missed is told as if it had been heard, with its
/// stored words, or its failure: once, in every column.
#[gpui_kit::test]
fn an_end_learned_by_asking_is_told_once(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, answered("", true), facts(true, true));
    let (store, _) = open(&daemon, "c1", cx);
    let failures = told_failures(&store, cx);
    let finished: Rc<RefCell<Vec<(String, String)>>> = Rc::default();
    let heard = finished.clone();
    let _watch = cx.update(|cx| {
        cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
            if let ChatStoreEvent::AnswerFinished { message_id, text } = e {
                heard.borrow_mut().push((message_id.clone(), text.clone()));
            }
        })
    });
    store.update(cx, |s, _| s.awaiting = true);
    hears(&store, turn_started("a1", &["b1", "d1"]), cx);
    store.update(cx, |s, _| s.awaiting = false);
    let compared = |streaming: bool| {
        let mut messages = answered("High water at six", streaming);
        let mut second = column_version("b1", 1, "n");
        second.content = "At seven".into();
        second.streaming = streaming;
        let mut third = column_version("d1", 2, "o");
        third.content = String::new();
        third.error_code = Some("server.error".into());
        let mut error = empty_block(MessageBlockKind::Error);
        error.error = Some("Synthetic model failure".into());
        third.blocks = vec![error];
        messages[1].versions = vec![second, third];
        messages
    };
    // Stored whole, yet still running here: its own end is on its way.
    now(&daemon, compared(false), facts(true, true));
    hears(&store, chat_changed(), cx);
    assert!(finished.borrow().is_empty() && failures.borrow().is_empty());
    now(&daemon, compared(false), facts(false, false));
    gap(&store, cx);
    gap(&store, cx);
    // The ends come after all, late.
    hears(&store, completed_turn("a1"), cx);
    hears(&store, completed_turn("b1"), cx);
    hears(&store, turn_failed("d1", "Synthetic model failure"), cx);
    let told = |id: &str, text: &str| (id.to_string(), text.to_string());
    assert_eq!(
        *finished.borrow(),
        [told("a1", "High water at six"), told("b1", "At seven")]
    );
    assert_eq!(*failures.borrow(), ["Synthetic model failure"]);
}

/// Every `AnswerFinished` of `store`.
fn told_finished(
    store: &Entity<ChatStore>,
    cx: &mut TestAppContext,
) -> Rc<RefCell<Vec<(String, String)>>> {
    let finished: Rc<RefCell<Vec<(String, String)>>> = Rc::default();
    let heard = finished.clone();
    cx.update(|cx| {
        cx.subscribe(store, move |_, e: &ChatStoreEvent, _| {
            if let ChatStoreEvent::AnswerFinished { message_id, text } = e {
                heard.borrow_mut().push((message_id.clone(), text.clone()));
            }
        })
        .detach()
    });
    finished
}

/// Auto-Copy of an answer whose end was missed: its overlay is gone, and its
/// words are those its stored copy draws, without its thinking.
#[gpui_kit::test]
fn a_missed_answers_words_are_its_stored_ones(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let finished = told_finished(&store, cx);
    let thought = "<details type=\"reasoning\">\n&gt; Which?\n</details>\nHigh water at six";
    let mut messages = answered(thought, false);
    messages[1].blocks = vec![
        empty_block(MessageBlockKind::Reasoning),
        text_block("High water at six"),
    ];
    now(&daemon, messages, facts(false, false));
    gap(&store, cx);
    assert_eq!(
        *finished.borrow(),
        [("a1".to_string(), thought.to_string())]
    );
    store.read_with(cx, |s, _| {
        assert!(s.live.is_none());
        assert_eq!(s.finished_words("a1", thought), "High water at six");
    });
}

/// Auto-Copy of an answer with a plugin's drawing leaves out its source.
#[gpui_kit::test]
fn a_finished_answers_words_are_without_a_drawings_source(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let drawn = "High water\n\n@@@VIZ-START\n<svg>\n@@@VIZ-END\n\nat six";
    let mut messages = answered(drawn, false);
    messages[1].blocks = vec![
        text_block("High water"),
        empty_block(MessageBlockKind::PluginDrawing),
        text_block("at six"),
    ];
    now(&daemon, messages, facts(false, false));
    gap(&store, cx);
    store.read_with(cx, |s, _| {
        assert_eq!(s.finished_words("a1", drawn), "High water\n\nat six");
    });
}

/// A retry keeps its answer's id, and the failed attempt as a version under
/// it: only the retry's own end is told.
#[gpui_kit::test]
fn a_missed_retry_does_not_tell_the_attempt_before_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let (finished, failures) = (told_finished(&store, cx), told_failures(&store, cx));
    let mut messages = answered("High water at six", false);
    let mut before = column_version("a1", 0, "m");
    before.error_code = Some("server.error".into());
    messages[1].versions = vec![before];
    now(&daemon, messages, facts(false, false));
    gap(&store, cx);
    assert_eq!(
        *finished.borrow(),
        [("a1".to_string(), "High water at six".to_string())]
    );
    assert!(failures.borrow().is_empty(), "{:?}", failures.borrow());
}

/// A stored copy with less than was heard here is not told as the answer,
/// in no column, however long it stays so. The end itself, late, is.
#[gpui_kit::test]
fn a_stored_copy_that_is_not_whole_tells_no_end(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, answered("", true), facts(true, true));
    let (store, _) = open(&daemon, "c1", cx);
    let finished = told_finished(&store, cx);
    store.update(cx, |s, _| s.awaiting = true);
    hears(&store, turn_started("a1", &["b1"]), cx);
    store.update(cx, |s, _| s.awaiting = false);
    for id in ["a1", "b1"] {
        let delta = TurnDelta {
            chat_id: "c1".into(),
            message_id: id.into(),
            text: "High water at six".into(),
            append: None,
            reasoning: None,
        };
        hears(&store, Event::TurnDelta(delta), cx);
    }
    let mut messages = answered("High", false);
    messages[1].versions = vec![column_version("b1", 1, "n")];
    messages[1].versions[0].content = "High".into();
    now(&daemon, messages, facts(false, false));
    gap(&store, cx);
    for _ in 0..=BEHIND_TRIES {
        cx.executor().advance_clock(BEHIND_RETRY);
        cx.run_until_parked();
    }
    assert!(!store.read_with(cx, |s, _| s.is_streaming()));
    assert!(finished.borrow().is_empty(), "{:?}", finished.borrow());
    hears(&store, completed_turn("a1"), cx);
    assert_eq!(finished.borrow().len(), 1);
}

/// The question is of what runs when it is asked, not when the first of its
/// tries was. The words from before the continuation are not told as its end.
#[gpui_kit::test]
fn a_continuation_started_between_two_tries_is_ended_too(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, answered("Tide", false), facts(false, false));
    let (store, _) = open(&daemon, "c1", cx);
    let finished = told_finished(&store, cx);
    daemon.once::<methods::QueueGet>(Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    gap(&store, cx);
    hears(&store, turn_started("a1", &[]), cx);
    assert!(store.read_with(cx, |s, _| s.is_streaming()));
    cx.executor().advance_clock(BEHIND_RETRY);
    cx.run_until_parked();
    assert!(!store.read_with(cx, |s, _| s.is_streaming()));
    assert!(finished.borrow().is_empty(), "{:?}", finished.borrow());
}

/// While the daemon does not answer, news of the chat neither asks at once
/// nor starts the tries over.
#[gpui_kit::test]
fn a_reload_does_not_ask_again_before_its_time(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    daemon.on::<methods::QueueGet>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    gap(&store, cx);
    let asked = || daemon.calls::<methods::QueueGet>().len();
    let before = asked();
    for _ in 0..5 {
        hears(&store, chat_changed(), cx);
    }
    assert_eq!(asked(), before);
}

/// The daemon's word that nothing runs is enough for Stop to go, though the
/// chat can't be read.
#[gpui_kit::test]
fn stop_goes_though_the_chat_cannot_be_read(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    hears(&store, chat_changed(), cx);
    daemon.on::<methods::ChatsGet>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "busy")));
    daemon.returns::<methods::QueueGet>(facts(false, false));
    gap(&store, cx);
    assert!(!store.read_with(cx, |s, _| s.is_streaming()));
}

/// The same word on the queue as before, but the first on this reply: the
/// views hear of it, though the queue itself is as it was.
#[gpui_kit::test]
fn the_word_that_nothing_runs_reaches_the_views(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, answered("", true), facts(false, false));
    let held = daemon.hold::<methods::QueueGet>();
    let (store, _) = open(&daemon, "c1", cx);
    assert!(store.read_with(cx, |s, _| offers_stop(s)));
    let shown = Rc::new(std::cell::Cell::new(true));
    let seen = shown.clone();
    let _watch = cx.update(|cx| cx.observe(&store, move |s, cx| seen.set(offers_stop(s.read(cx)))));
    held.release();
    cx.run_until_parked();
    assert!(!shown.get());
}

/// "Tide" `times` over under the id `a1`: the last is the answer, the others its
/// versions. Or all of them are versions, of the answer `b1` that came after.
fn tides(times: usize, replaced: bool) -> Vec<ChatMessageDto> {
    let mut messages = answered("Tide", false);
    if replaced {
        messages[1] = message("b1", "assistant", "Ebb");
    }
    messages[1].versions = (usize::from(!replaced)..times)
        .map(|_| {
            let mut version = column_version("a1", 0, "m");
            version.content = "Tide".into();
            version
        })
        .collect();
    messages
}

/// An answer in the words of the one before it is told, too, where its end was
/// missed: once its own stored copy is here, not on the one before's. Asked for
/// here or only heard of, and also where another answer has taken its place since.
#[gpui_kit::test]
fn a_missed_end_in_the_same_words_is_told(cx: &mut TestAppContext) {
    // Of a turn only heard of, and once another answer is there, the window takes the
    // first copy that comes.
    let cases = [
        (true, false, vec![(1, 0), (2, 1)]),
        (true, true, vec![(1, 0)]),
        (true, true, vec![(2, 1)]),
        (false, false, vec![(1, 0)]),
        (false, false, vec![(2, 1)]),
        (false, true, vec![(1, 0)]),
        (false, true, vec![(2, 1)]),
    ];
    for (asked, replaced, copies) in cases {
        let daemon = FakeDaemon::new();
        now(&daemon, tides(1, false), facts(false, false));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let finished = told_finished(&store, cx);
        if asked {
            store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        }
        hears(&store, turn_started("a1", &[]), cx);
        for (stored, told) in copies {
            now(&daemon, tides(stored, replaced), facts(false, false));
            gap(&store, cx);
            let case = format!("asked {asked}, replaced {replaced}, {stored} stored");
            assert_eq!(finished.borrow().len(), told, "{case}");
        }
        let end = ("a1".to_string(), "Tide".to_string());
        assert!(finished.borrow().iter().all(|told| *told == end));
    }
}

/// Asked for twice, the first in the old words and its end heard, but no copy of it
/// stored yet: that copy is not the second's, whose end was missed.
#[gpui_kit::test]
fn the_copy_of_the_answer_before_tells_no_missed_end(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    now(&daemon, tides(1, false), facts(false, false));
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    let finished = told_finished(&store, cx);
    for ends in [true, false] {
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        hears(&store, turn_started("a1", &[]), cx);
        if ends {
            let delta = TurnDelta {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                text: "Tide".into(),
                append: None,
                reasoning: None,
            };
            hears(&store, Event::TurnDelta(delta), cx);
            hears(&store, completed_turn("a1"), cx);
        }
    }
    assert_eq!(finished.borrow().len(), 1);
    for (stored, told) in [(1, 1), (2, 1), (3, 2)] {
        now(&daemon, tides(stored, false), facts(false, false));
        gap(&store, cx);
        assert_eq!(finished.borrow().len(), told, "{stored} stored");
    }
}

/// An answer that waited in the outbox and fails before a word is told, its
/// end missed: the empty row it waited in was no attempt. After an attempt
/// that failed as empty, the same row may still be that one, and is not.
#[gpui_kit::test]
fn a_queued_answer_that_fails_before_a_word_is_told(cx: &mut TestAppContext) {
    let failed = || {
        let mut messages = answered("", false);
        messages[1].error_code = Some("server.error".into());
        messages
    };
    let waiting = |queued: bool| {
        let mut messages = answered("", false);
        messages[1].queued = queued.then(QueuedCompletionDto::default);
        messages
    };
    for (stored, told) in [(waiting(true), 1), (waiting(false), 1), (failed(), 0)] {
        cx.update(|cx| cx.set_global(ToldFailures::default()));
        let daemon = FakeDaemon::new();
        now(&daemon, stored, facts(false, false));
        let (store, _) = open(&daemon, "c1", cx);
        let failures = told_failures(&store, cx);
        hears(&store, turn_started("a1", &[]), cx);
        now(&daemon, failed(), facts(false, false));
        gap(&store, cx);
        assert_eq!(failures.borrow().len(), told);
    }
}

/// An answer stored as over with neither words nor an error is no end to
/// tell: it is waited for until its words are there.
#[gpui_kit::test]
fn an_empty_stored_answer_is_waited_for(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let finished = told_finished(&store, cx);
    now(&daemon, answered("", false), facts(false, false));
    gap(&store, cx);
    assert!(finished.borrow().is_empty(), "{:?}", finished.borrow());
    now(&daemon, answered("Tide", false), facts(false, false));
    hears(&store, chat_changed(), cx);
    assert_eq!(*finished.borrow(), [("a1".to_string(), "Tide".to_string())]);
}

/// After a reconnect a running turn's start is told again: the answer stored
/// by then is that turn's own, not one from before it.
#[gpui_kit::test]
fn a_start_told_again_does_not_hide_the_missed_end(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = running(&daemon, cx);
    let finished = told_finished(&store, cx);
    now(&daemon, answered("Tide", false), facts(true, true));
    hears(&store, chat_changed(), cx);
    hears(&store, turn_started("a1", &[]), cx);
    assert!(finished.borrow().is_empty(), "{:?}", finished.borrow());
    now(&daemon, answered("Tide", false), facts(false, false));
    gap(&store, cx);
    assert_eq!(*finished.borrow(), [("a1".to_string(), "Tide".to_string())]);
}

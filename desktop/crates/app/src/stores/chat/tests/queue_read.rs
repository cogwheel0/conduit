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
    let rows: [Row; 8] = [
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
    assert_eq!(*seen.borrow(), [true], "at once");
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

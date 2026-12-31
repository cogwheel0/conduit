//! A finished answer while the server still has the copy it saved as it was written.

use super::*;

/// With a thought before its words, too: the half copy has that as one not over, so its
/// text is no beginning of the answer's.
#[gpui_kit::test]
fn a_finished_answer_with_a_thought_stays_whole(cx: &mut TestAppContext) {
    const WORDS: &str = "The moon pulls the sea.\n\nThe sea follows, twice a day.";
    let answer = |words: &str, done: bool| {
        let thought = MessageBlockDto {
            body: Some("Orbits first.".into()),
            done: Some(done),
            ..empty_block(MessageBlockKind::Reasoning)
        };
        let text =
            format!("<details type=\"reasoning\" done=\"{done}\">Orbits first.</details>\n{words}");
        (text, vec![thought, text_block(words)])
    };
    let stored = |words: &str, done: bool| {
        let (text, blocks) = answer(words, done);
        let answer = ChatMessageDto {
            blocks,
            ..message("a1", "assistant", &text)
        };
        chat("c1", vec![message("u1", "user", "Why tides?"), answer])
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(stored("", false));
    let (store, _) = open(&daemon, "c1", cx);
    let (text, whole) = answer(WORDS, true);
    daemon.returns::<methods::ChatsGet>(stored("The moon pulls", false));
    store.update(cx, |s, cx| {
        s.on_event(&blocks("c1", "a1", whole), cx);
        let ended = TurnCompleted {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            text,
            reasoning: None,
            usage: None,
        };
        s.on_event(&Event::TurnCompleted(ended), cx);
    });
    let shown = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let item = s.item(*s.rows().last().unwrap()).unwrap();
            item.blocks.last().unwrap().markdown.clone().unwrap()
        })
    };
    cx.run_until_parked();
    assert_eq!(shown(cx), WORDS, "while the server has half of it");
    daemon.returns::<methods::ChatsGet>(stored(WORDS, true));
    cx.executor().advance_clock(BEHIND_RETRY);
    cx.run_until_parked();
    assert_eq!(shown(cx), WORDS);
    store.read_with(cx, |s, _| {
        assert!(s.live.is_none(), "the stored copy is taken")
    });
}

/// The next turn begins before a read brings the answer that has just ended, as with a
/// message that waited: the answer stays as it is, whatever the copies say on the way.
#[gpui_kit::test]
fn a_finished_answer_stays_as_the_next_turn_begins(cx: &mut TestAppContext) {
    let writing = |id: &str, words: &str| {
        let mut answer = message(id, "assistant", words);
        answer.streaming = true;
        answer
    };
    let question = |id: &str| message(id, "user", "High water?");
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![question("u1"), writing("a1", "")]));
    let (store, _) = open(&daemon, "c1", cx);
    let tells = |event: Event, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| s.on_event(&event, cx));
    };
    let first = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let item = s.rows().iter().filter_map(|row| s.item(*row));
            let item = item.into_iter().find(|item| item.key == "a1");
            item.map(|item| (item.text, item.blocks.len(), item.streaming))
        })
    };
    let whole = Some(("At six.".to_string(), 1, false));
    tells(turn_started("a1", &[]), cx);
    tells(blocks("c1", "a1", vec![text_block("At six.")]), cx);
    let read = daemon.hold::<methods::ChatsGet>();
    let ended = conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a1".into(),
        text: "At six.".into(),
        reasoning: None,
        usage: None,
    };
    tells(Event::TurnCompleted(ended), cx);
    assert_eq!(first(cx), whole, "ended");

    tells(turn_started("a2", &[]), cx);
    assert_eq!(first(cx), whole, "the next one begins");
    assert_eq!(keys(&store, cx), ["u1", "a1", "a2"]);

    // Asked for before the server had any of it.
    read.release();
    cx.run_until_parked();
    assert_eq!(first(cx), whole, "an empty copy");

    // Saved while it was written.
    let mut behind = writing("a1", "At");
    behind.blocks = vec![text_block("At")];
    let turns = vec![question("u1"), behind, question("u2"), writing("a2", "")];
    daemon.returns::<methods::ChatsGet>(chat("c1", turns));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(first(cx), whole, "a copy behind it");
    // What is read aloud is the stored one.
    let ready =
        |cx: &mut TestAppContext| store.read_with(cx, |s, _| s.answer_readiness("a1", "At six."));
    assert_eq!(ready(cx), AnswerReadiness::Waiting);
    assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2"]);

    let mut stored = message("a1", "assistant", "At six. Or so.");
    stored.blocks = vec![text_block("At six. Or so.")];
    let turns = vec![question("u1"), stored, question("u2"), writing("a2", "")];
    daemon.returns::<methods::ChatsGet>(chat("c1", turns));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    let now = first(cx).map(|(text, ..)| text);
    assert_eq!(now.as_deref(), Some("At six. Or so."), "stored");
    assert_eq!(ready(cx), AnswerReadiness::Ready);
}

/// The same where no copy has the turn at all yet: the question, which is on its way, and
/// the answer that ended stand there, in order, until one has them.
#[gpui_kit::test]
fn a_finished_answer_stays_where_no_copy_has_its_turn(cx: &mut TestAppContext) {
    let stored = |turns: usize| {
        let messages = (0..turns).flat_map(|n| {
            [
                message(&format!("u{n}"), "user", "High water?"),
                message(&format!("a{n}"), "assistant", "At six."),
            ]
        });
        chat("c1", messages.collect())
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(stored(1));
    daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    let shown = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let items = s.rows().iter().filter_map(|row| s.item(*row));
            items.map(|item| item.text).collect::<Vec<_>>()
        })
    };
    let named = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let items = s.rows().iter().filter_map(|row| s.item(*row));
            items.map(|item| item.model_name).nth(3).flatten()
        })
    };
    let turn = TurnOptions::default().into_turn("And after?".into(), None, false);
    store.update(cx, |s, cx| {
        s.send(turn, PendingMessage::new("And after?"), cx).detach();
    });
    cx.run_until_parked();
    let read = daemon.hold::<methods::ChatsGet>();
    store.update(cx, |s, cx| {
        let mut began = turn_started("a1", &[]);
        if let Event::TurnStarted(e) = &mut began {
            e.display_names = [("a1".to_string(), "Tern".to_string())].into();
        }
        s.on_event(&began, cx);
        s.on_event(&blocks("c1", "a1", vec![text_block("At noon.")]), cx);
        s.on_event(
            &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                text: "At noon.".into(),
                reasoning: None,
                usage: None,
            }),
            cx,
        );
    });
    let turn = ["High water?", "At six.", "And after?", "At noon."];
    assert_eq!(shown(cx), turn, "ended");
    store.update(cx, |s, cx| s.on_event(&turn_started("a2", &[]), cx));
    let next = [turn.as_slice(), &[""]].concat();
    assert_eq!(shown(cx), next, "the next one begins");
    assert_eq!(named(cx).as_deref(), Some("Tern"));
    read.release();
    cx.run_until_parked();
    assert_eq!(shown(cx), next, "a copy without the turn");

    let mut whole = stored(2);
    let messages = &mut whole.chat.as_mut().unwrap().messages;
    (messages[2].content, messages[3].content) = ("And after?".into(), "At noon.".into());
    daemon.returns::<methods::ChatsGet>(whole);
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(shown(cx), next, "stored");
    assert!(store.read_with(cx, |s, _| s.finished.is_none()));
}

/// Or where a copy has the answer that it was written anew for.
#[gpui_kit::test]
fn a_finished_answer_stays_in_the_place_of_the_one_before(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let turns = vec![
        message("u1", "user", "High water?"),
        message("a1", "assistant", "At six."),
    ];
    daemon.returns::<methods::ChatsGet>(chat("c1", turns));
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a2".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    let _read = daemon.hold::<methods::ChatsGet>();
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a2", &[]), cx);
        s.on_event(
            &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a2".into(),
                text: "At noon.".into(),
                reasoning: None,
                usage: None,
            }),
            cx,
        );
        s.on_event(&turn_started("a3", &[]), cx);
    });
    let shown = store.read_with(cx, |s, _| {
        let items = s.rows().iter().filter_map(|row| s.item(*row));
        items.map(|item| item.text).collect::<Vec<_>>()
    });
    assert_eq!(shown, ["High water?", "At noon.", ""]);
}

/// The chat before the turn that no copy has yet.
fn before() -> Vec<ChatMessageDto> {
    vec![
        message("u0", "user", "High water?"),
        message("a0", "assistant", "At six."),
    ]
}

/// Its first turn, `a1`, has ended, and `a2` is written: the copies have neither.
fn two_turns_unsaved(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ChatStore>) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", before()));
    daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    let turn = TurnOptions::default().into_turn("And after?".into(), None, false);
    store.update(cx, |s, cx| {
        s.send(turn, PendingMessage::new("And after?"), cx).detach();
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(
            &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                text: "At noon.".into(),
                reasoning: None,
                usage: None,
            }),
            cx,
        );
        s.on_event(&turn_started("a2", &[]), cx);
    });
    (daemon, store)
}

/// What stands there after one more read.
fn read(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> Vec<String> {
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    keys(store, cx)
}

/// Reads that are late, however many, take no message that was sent off the page. A copy
/// that has the next turn without it says that it is gone.
#[gpui_kit::test]
fn a_turn_that_no_copy_has_stays_however_often_it_is_read(cx: &mut TestAppContext) {
    let (daemon, store) = two_turns_unsaved(cx);
    for n in 0..BEHIND_TRIES + 3 {
        assert_eq!(read(&store, cx), ["u0", "a0", "u1", "a1", "a2"], "read {n}");
    }
    let next = [
        message("u2", "user", "And then?"),
        message("a2", "assistant", ""),
    ];
    daemon.returns::<methods::ChatsGet>(chat("c1", [before(), next.into()].concat()));
    assert_eq!(read(&store, cx), ["u0", "a0", "u2", "a2"]);
}

/// Copies that have the answer and are behind it say nothing about one without the turn.
#[gpui_kit::test]
fn a_copy_without_the_turn_after_those_behind_it_is_late(cx: &mut TestAppContext) {
    let (daemon, store) = two_turns_unsaved(cx);
    let mut behind = message("a1", "assistant", "At");
    behind.streaming = true;
    let turn = [message("u1", "user", "And after?"), behind];
    daemon.returns::<methods::ChatsGet>(chat("c1", [before(), turn.into()].concat()));
    for n in 0..BEHIND_TRIES {
        assert_eq!(read(&store, cx), ["u0", "a0", "u1", "a1", "a2"], "read {n}");
    }
    daemon.returns::<methods::ChatsGet>(chat("c1", before()));
    assert_eq!(read(&store, cx), ["u0", "a0", "u1", "a1", "a2"]);
}

/// Hermes took the turn back: it doesn't come again.
#[gpui_kit::test]
fn a_turn_that_was_taken_back_stays_away(cx: &mut TestAppContext) {
    let (daemon, store) = two_turns_unsaved(cx);
    let mut unread = RpcError::new(conduit_protocol::ErrorCode::ServerError);
    unread.args.insert("reason".into(), "staleNotRead".into());
    daemon.once::<methods::ChatsGet>(Err(unread));
    assert_eq!(read(&store, cx), ["a2"]);
    assert_eq!(read(&store, cx), ["u0", "a0", "a2"]);
}

/// What stands in for an answer written anew is a new answer: nothing that belonged to the
/// one before is left on it, and that one is a version of it, in its column where models are
/// compared. It is as the answer was while it had the overlay.
#[gpui_kit::test]
fn what_stands_in_for_an_answer_written_anew_is_a_new_one(cx: &mut TestAppContext) {
    let source = |label: &str| serde_json::json!({"label": label, "url": "https://tide.example/"});
    for (new_id, compared) in [("a2", false), ("a1", false), ("a2", true)] {
        let daemon = FakeDaemon::new();
        let mut old = message("a1", "assistant", "At six.");
        old.sources = serde_json::from_value(serde_json::json!([source("Old table")])).unwrap();
        old.usage = serde_json::from_value(serde_json::json!({"generationTokens": 7})).unwrap();
        old.rating = Some(1);
        old.merged = Some("At six, all say.".into());
        old.error_code = Some("net.serverError".into());
        old.parent_id = Some("u1".into());
        if compared {
            let other = serde_json::json!([{"id": "b1", "content": "At seven.", "timestampMs": 1}]);
            old.versions = serde_json::from_value(other).unwrap();
            old.sibling_ids = vec!["a1".into(), "b1".into()];
            let slots = serde_json::json!([
                {"index": 0, "answerIds": ["a1"]}, {"index": 1, "answerIds": ["b1"]}
            ]);
            old.comparison = serde_json::from_value(slots).unwrap();
        }
        let turns = vec![message("u1", "user", "High water?"), old];
        daemon.returns::<methods::ChatsGet>(chat("c1", turns));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: new_id.into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        let mut sources = empty_block(MessageBlockKind::Sources);
        sources.sources =
            Some(serde_json::from_value(serde_json::json!([source("New table")])).unwrap());
        store.update(cx, |s, cx| {
            s.on_event(&turn_started(new_id, &[]), cx);
            let words = vec![text_block("At noon."), sources];
            s.on_event(&blocks("c1", new_id, words), cx);
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: new_id.into(),
                    text: "At noon.".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        let shown = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let item = s.item(s.rows()[1]).expect("the answer");
                let columns: Vec<_> = (item.columns.iter())
                    .map(|c| (c.answer_id.clone(), c.text.clone()))
                    .collect();
                let labels: Vec<_> = item.sources.iter().map(|s| s.label.clone()).collect();
                (
                    item.text,
                    item.version,
                    labels,
                    columns,
                    item.usage,
                    item.rating,
                )
            })
        };
        let written = shown(cx);
        assert_eq!(written.0, "At noon.", "the premise");
        assert_eq!(
            written.1,
            Some((2 + usize::from(compared), 2 + usize::from(compared)))
        );
        store.update(cx, |s, cx| s.on_event(&turn_started("a3", &[]), cx));
        let mut stands = shown(cx);
        if compared {
            // Its columns have the pages.
            assert_eq!(stands.1.take(), None);
            stands.1 = written.1;
        }
        assert_eq!(stands, written, "{new_id} {compared}");
        store.read_with(cx, |s, _| {
            let m = &s.messages()[1];
            assert_eq!((&m.error_code, &m.merged), (&None, &None));
            assert_eq!(m.parent_id.as_deref(), Some("u1"));
        });
    }
}

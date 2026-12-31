//! What stands above the first rows: Load Older Messages, and the line with the
//! time.

use super::*;
use crate::stores::chat::PendingMessage;
use crate::views::chat::time_line::time_above;

/// Load Older Messages, pinned to the transcript's top, sits below a
/// header floating over the list (and the Find bar under it): 8 below
/// the inset they take, not 8 from the list's top edge under them.
#[gpui_kit::test]
fn load_older_sits_below_the_floating_header(cx: &mut TestAppContext) {
    let mut messages = vec![];
    for i in 0..225 {
        messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
        messages.push(answer(&format!("a{i}"), 1, &[]));
    }
    let (store, transcript, cx, _daemon) = open_with(messages, cx);
    assert!(store.read_with(cx, |s, _| s.has_older()), "no older page");
    for inset in [48., 88.] {
        transcript.update(cx, |t, cx| t.set_top_inset(inset, cx));
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(0.),
        });
        // At the top, as a scroll there would mark it (the button shows
        // only then).
        transcript.update(cx, |t, cx| {
            t.at_top = true;
            cx.notify();
        });
        draw(&transcript, cx);
        draw(&transcript, cx);
        let button = cx
            .debug_bounds("load-older")
            .expect("Load Older Messages is shown at the top");
        assert!(
            f32::from(button.top()) >= inset + 8. - 0.5,
            "under a {inset} pt inset, Load Older Messages at {:?}",
            button.top()
        );
    }
}

/// An older page that says a day starts with the first message there was puts
/// a line above it, and the words on screen stay where they are; so do they
/// when a later read has it no more.
#[gpui_kit::test]
fn the_words_stay_where_they_are_when_a_line_comes_or_goes(cx: &mut TestAppContext) {
    let day = chrono::Local::now().timestamp_millis() - 3 * 86_400_000;
    let turns = |from: usize, to: usize, lines: &[&str]| {
        let mut turns = vec![];
        for i in from..to {
            turns.push(message(&format!("u{i}"), "user", "Which glaze?"));
            turns.push(answer(&format!("a{i}"), 1, &[]));
        }
        for m in &mut turns {
            m.time_line_ms = lines.contains(&m.id.as_str()).then_some(day);
        }
        turns
    };
    let (store, transcript, cx, daemon) = open_with(vec![], cx);
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    let words = |cx: &mut VisualTestContext| {
        draw(&transcript, cx);
        let ix = store.read_with(cx, |s, _| {
            let key = |row: &Row| s.row_key(*row) == "a5";
            s.rows().iter().position(key).expect("a5 is a row")
        });
        painted(&list, ix).expect("a5 is on screen").0
    };
    let read = |messages, has_older, cx: &mut VisualTestContext| {
        let mut chat = chat_result(messages);
        chat.chat.as_mut().unwrap().has_older = has_older;
        daemon.returns::<methods::ChatsGet>(chat);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
    };
    // At the first message's start, and a little into it.
    for offset in [0., 12.] {
        read(turns(5, 20, &[]), true, cx);
        draw(&transcript, cx);
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(offset),
        });
        let before = words(cx);
        assert!(cx.debug_bounds("time-line").is_none());

        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            // The first row there was comes again, with its line.
            messages: [turns(0, 5, &["u0"]), turns(5, 6, &["u5"])].concat(),
            has_older: false,
            reset: false,
        }));
        store.update(cx, |s, cx| s.load_older(cx));
        cx.run_until_parked();
        // Read again before a frame is drawn.
        read(turns(0, 20, &["u0", "u5"]), false, cx);
        let after = words(cx);
        assert!((after - before).abs() < 0.5, "comes: {before}, {after}");

        read(turns(0, 20, &["u0"]), false, cx);
        let after = words(cx);
        assert!((after - before).abs() < 0.5, "goes: {before}, {after}");
    }

    // It is drawn above the words of its message.
    list.scroll_to(ListOffset::default());
    draw(&transcript, cx);
    let line = cx.debug_bounds("time-line").expect("a line");
    let (top, bottom) = painted(&list, 0).expect("the first row");
    assert!(line.size.height > px(10.));
    assert!(f32::from(line.top()) >= top - 0.5 && f32::from(line.bottom()) < bottom);
}

/// A time that is no date here has no line, so none is made room for.
#[gpui_kit::test]
fn a_time_that_cannot_be_written_has_no_line(cx: &mut TestAppContext) {
    for (at, expected) in [(1_790_000_000_000, true), (8_300_000_000_000_000, false)] {
        let mut question = message("u1", "user", "Which glaze?");
        question.time_line_ms = Some(at);
        let (store, transcript, cx, _daemon) = open_with(vec![question], cx);
        draw(&transcript, cx);
        assert_eq!(cx.debug_bounds("time-line").is_some(), expected);
        let above = store.read_with(cx, |s, _| time_above(s, s.rows()[0]));
        assert_eq!(above.is_some(), expected);
    }
}

/// A question on its way has the line its stored copy will have, so nothing
/// moves when that comes: the only one of a chat, edited; the first of a new
/// chat; the first of a day, or after a pause, in an old one. One sent soon
/// after the last has none.
#[gpui_kit::test]
fn a_question_on_its_way_has_its_line(cx: &mut TestAppContext) {
    const HOUR: i64 = 3_600_000;
    let turn = |n: u32, at: i64, line: bool| {
        let mut question = message(&format!("u{n}"), "user", "Which glaze?");
        let mut answer = answer(&format!("a{n}"), 1, &[]);
        (question.timestamp_ms, answer.timestamp_ms) = (at, at);
        question.time_line_ms = line.then_some(at);
        [question, answer]
    };
    let accepted = || conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u2".into(),
        assistant_message_id: "a2".into(),
    };
    // When the chat's one turn was, if it has one, whether that is edited,
    // and whether the question then sent has a line.
    for (name, before, edited, expected) in [
        ("the only one, edited", Some(HOUR / 60), true, true),
        ("the first of a new chat", None, false, true),
        ("the first of a day", Some(30 * HOUR), false, true),
        ("after a pause", Some(2 * HOUR), false, true),
        ("soon after the last", Some(0), false, false),
    ] {
        let sent = chrono::Local::now().timestamp_millis();
        let before = before.map(|ago| turn(1, sent - ago, true).to_vec());
        let before = before.unwrap_or_default();
        let (store, transcript, cx, daemon) = open_with(before.clone(), cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        daemon.returns::<methods::TurnsEdit>(accepted());
        daemon.returns::<methods::TurnsSend>(accepted());
        store.update(cx, |s, cx| {
            let pending = PendingMessage::new("Which glaze?");
            if edited {
                s.edit("u1", "Which glaze?".into(), cx);
            } else if before.is_empty() {
                s.started(pending, &accepted(), false, cx);
            } else {
                let options = crate::stores::chat::TurnOptions::default();
                let turn = options.into_turn("Which glaze?".into(), None, false);
                // Written an hour ago, as when something is asked before it
                // goes: its line has the time it went.
                let pending = PendingMessage {
                    sent_ms: sent - HOUR,
                    ..pending
                };
                s.send(turn, pending, cx).detach();
            }
        });
        // The question's row and the time above it.
        let shown = |row: &dyn Fn(&ChatStore) -> Option<usize>, cx: &mut VisualTestContext| {
            draw(&transcript, cx);
            let (ix, time) = store.read_with(cx, |s, _| {
                let ix = row(s).expect("the question is a row");
                (ix, time_above(s, s.rows()[ix]))
            });
            let above = painted(&list, 0).filter(|_| ix > 0);
            (painted(&list, ix).expect("it is on screen"), above, time)
        };
        let on_its_way = shown(&|s| s.rows().iter().position(|r| *r == Row::Pending), cx);
        let time = on_its_way.2;
        assert_eq!(time.is_some(), expected, "{name}");
        // Its own time, not that of the one it replaces.
        assert!(time.is_none_or(|ms| ms >= sent), "{name}: {time:?}");

        let kept = if edited { vec![] } else { before };
        let stored = turn(2, time.unwrap_or(sent), expected).to_vec();
        daemon.returns::<methods::ChatsGet>(chat_result([kept, stored].concat()));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        let row = |s: &ChatStore| s.rows().iter().position(|r| s.row_key(*r) == "u2");
        assert_eq!(shown(&row, cx), on_its_way, "{name}");
    }
}

/// An answer written anew more than an hour after its question has its line from the press
/// on, as its stored copy will: nothing moves as it ends. One that goes on where it stopped
/// keeps the line it has.
#[gpui_kit::test]
fn an_answer_written_anew_has_its_line_from_the_press_on(cx: &mut TestAppContext) {
    const HOUR: i64 = 3_600_000;
    let now_ms = || chrono::Local::now().timestamp_millis();
    for (name, ago, new_id, goes_on, expected) in [
        ("after a pause", 2 * HOUR, "a2", false, true),
        ("after a pause, under its id", 2 * HOUR, "a1", false, true),
        ("the next day", 30 * HOUR, "a2", false, true),
        ("soon after", HOUR / 60, "a2", false, false),
        ("no times from the server", now_ms(), "a2", false, false),
        ("it goes on", 2 * HOUR, "a1", true, false),
    ] {
        let now = now_ms();
        let turn = |id: &str, at: i64, line: bool, text: &str| {
            let mut question = message("u1", "user", "Which glaze?");
            question.timestamp_ms = now - ago;
            question.time_line_ms = Some(now - ago).filter(|at| *at > HOUR);
            let mut answer = answer(id, 1, &[]);
            answer.content = text.into();
            answer.blocks = vec![MessageBlockDto {
                markdown: Some(text.into()),
                ..empty_block(MessageBlockKind::Text)
            }];
            answer.timestamp_ms = at;
            answer.time_line_ms = line.then_some(at);
            vec![question, answer]
        };
        let old = turn("a1", now - ago, false, "Celadon.");
        let (store, transcript, cx, daemon) = open_with(old, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let accepted = conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: new_id.into(),
        };
        daemon.returns::<methods::TurnsRegenerate>(accepted.clone());
        daemon.returns::<methods::TurnsContinue>(accepted);
        // Whether the answer has a line, and where it ends.
        let shown = |cx: &mut VisualTestContext| {
            (0..40).for_each(|_| frame(&transcript, 16, cx));
            let time = store.read_with(cx, |s, _| time_above(s, s.rows()[1]));
            assert!(time.is_none_or(|ms| ms >= now), "{name}: {time:?}");
            (time.is_some(), painted(&list, 1).expect("the answer"))
        };
        store.update(cx, |s, cx| match goes_on {
            true => s.continue_response("a1", cx),
            false => s.regenerate("a1", None, cx),
        });
        assert_eq!(shown(cx).0, expected, "{name}, pressed");
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started(new_id), cx));
        assert_eq!(shown(cx).0, expected, "{name}, begun");
        let text = "Tenmoku, two coats.";
        let block = MessageBlockDto {
            markdown: Some(text.into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let blocks = blocks_event(new_id, vec![block]);
        store.update(cx, |s, cx| s.on_event(&blocks, cx));
        let written = shown(cx);
        assert_eq!(written.0, expected, "{name}, written");

        let no_times = now - ago <= HOUR;
        let at = if goes_on || no_times {
            now - ago
        } else {
            now + 1000
        };
        let mut stored = turn(new_id, at, expected, text);
        if new_id == "a1" && !goes_on {
            let version = serde_json::json!({"id": "a1-old", "content": "Celadon.", "timestampMs": now - ago});
            stored[1].versions = serde_json::from_value(serde_json::json!([version])).unwrap();
        }
        daemon.returns::<methods::ChatsGet>(chat_result(stored));
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: new_id.into(),
            text: text.into(),
            reasoning: None,
            usage: None,
        });
        store.update(cx, |s, cx| s.on_event(&ended, cx));
        let stored = shown(cx);
        assert_eq!(stored.0, expected, "{name}, stored");
        assert_eq!(stored.1.0, written.1.0, "{name}: it begins where it did");
    }
}

/// A stored message without a time comes with that of the read, and without a line. An answer
/// written anew after it goes by the messages that have one, as the core does.
#[gpui_kit::test]
fn a_message_without_a_time_is_passed_over(cx: &mut TestAppContext) {
    let now = chrono::Local::now().timestamp_millis();
    let day = 24 * 3_600_000;
    let at = |mut m: ChatMessageDto, ms: i64, line: bool| {
        (m.timestamp_ms, m.time_line_ms) = (ms, line.then_some(ms));
        m
    };
    let question = || at(message("u1", "user", "Which glaze?"), now, false);
    let before = |ago: i64| {
        vec![
            at(message("u0", "user", "Which clay?"), now - ago, true),
            at(answer("a0", 1, &[]), now - ago, false),
        ]
    };
    for (name, earlier, expected) in [
        ("none has one", vec![], true),
        ("those before it do", before(2 * day), true),
        ("they are of just now", before(60_000), false),
    ] {
        let copy = |last: ChatMessageDto| [earlier.clone(), vec![question(), last]].concat();
        let old = at(answer("a1", 1, &[]), now, false);
        let (store, transcript, cx, daemon) = open_with(copy(old), cx);
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let has_line = |cx: &mut VisualTestContext| {
            (0..5).for_each(|_| frame(&transcript, 16, cx));
            store.read_with(cx, |s, _| {
                let last = *s.rows().last().expect("a row");
                time_above(s, last).is_some()
            })
        };
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        assert_eq!(has_line(cx), expected, "{name}, pressed");
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started("a2"), cx));
        assert_eq!(has_line(cx), expected, "{name}, begun");
    }
}

/// Regenerate, and once more before the first of the new answers is stored: the line stays,
/// and the answer is there once.
#[gpui_kit::test]
fn an_answer_written_anew_twice_keeps_its_line(cx: &mut TestAppContext) {
    let now = chrono::Local::now().timestamp_millis();
    let ago = 2 * 3_600_000;
    let mut question = message("u1", "user", "Which glaze?");
    (question.timestamp_ms, question.time_line_ms) = (now - ago, Some(now - ago));
    let mut old = answer("a1", 1, &[]);
    old.timestamp_ms = now - ago;
    // The daemon has no other copy yet.
    let (store, transcript, cx, daemon) = open_with(vec![question, old], cx);
    let shown = |cx: &mut VisualTestContext| {
        (0..3).for_each(|_| frame(&transcript, 16, cx));
        store.read_with(cx, |s, _| {
            let last = *s.rows().last().expect("a row");
            (s.rows().len(), time_above(s, last).is_some())
        })
    };
    for (nth, (from, to)) in [("a1", "a2"), ("a2", "a3")].into_iter().enumerate() {
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: to.into(),
        });
        store.update(cx, |s, cx| s.regenerate(from, None, cx));
        assert_eq!(shown(cx), (2, true), "{nth}, pressed");
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started(to), cx));
        stream_answer(&store, to, 2, cx);
        assert_eq!(shown(cx), (2, true), "{nth}, written");
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: to.into(),
            text: "Tenmoku.".into(),
            reasoning: None,
            usage: None,
        });
        store.update(cx, |s, cx| s.on_event(&ended, cx));
        assert_eq!(shown(cx), (2, true), "{nth}, ended");
    }
}

/// The same where the copy lists the first answer beside the one that has it among its
/// versions: the answer stands under its question.
#[gpui_kit::test]
fn an_answer_written_anew_twice_stands_under_its_question(cx: &mut TestAppContext) {
    let mut second = answer("a2", 1, &[]);
    second.versions = serde_json::from_value(serde_json::json!([
        {"id": "a1", "content": "Celadon.", "timestampMs": 1}
    ]))
    .expect("a version");
    let first = answer("a1", 1, &[]);
    let question = message("u1", "user", "Which glaze?");
    let (store, transcript, cx, daemon) = open_with(vec![question.clone(), first.clone()], cx);
    let runs = |from: &str, to: &str, cx: &mut VisualTestContext| {
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: to.into(),
        });
        store.update(cx, |s, cx| s.regenerate(from, None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started(to), cx));
        stream_answer(&store, to, 2, cx);
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: to.into(),
            text: "Tenmoku.".into(),
            reasoning: None,
            usage: None,
        });
        store.update(cx, |s, cx| s.on_event(&ended, cx));
        frame(&transcript, 16, cx);
    };
    daemon.returns::<methods::ChatsGet>(chat_result(vec![first, question, second]));
    runs("a1", "a2", cx);
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    runs("a2", "a3", cx);
    runs("a3", "a4", cx);
    let rows = store.read_with(cx, |s, _| {
        let rows = s.rows().iter();
        rows.map(|row| s.message_of(*row).unwrap_or_default())
            .collect::<Vec<_>>()
    });
    assert_eq!(rows, ["u1", "a4"]);
}

/// The answer written anew has ended, and the next turn begins before a read brings it: its
/// line stays.
#[gpui_kit::test]
fn an_answer_written_anew_keeps_its_line_as_the_next_turn_begins(cx: &mut TestAppContext) {
    // Direct keeps the id of the answer.
    for new_id in ["a2", "a1"] {
        let now = chrono::Local::now().timestamp_millis();
        let ago = now - 26 * 3_600_000;
        let mut question = message("u1", "user", "Which glaze?");
        (question.timestamp_ms, question.time_line_ms) = (ago, Some(ago));
        let mut old = answer("a1", 1, &[]);
        old.timestamp_ms = ago;
        let (store, transcript, cx, daemon) = open_with(vec![question, old], cx);
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: new_id.into(),
        });
        let lines = |cx: &mut VisualTestContext| {
            (0..5).for_each(|_| frame(&transcript, 16, cx));
            store.read_with(cx, |s, _| {
                let line = |row: &Row| time_above(s, *row).map(|ms| ms >= now);
                s.rows().iter().map(line).collect::<Vec<_>>()
            })
        };
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started(new_id), cx));
        stream_answer(&store, new_id, 2, cx);
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: new_id.into(),
            text: "Tenmoku.".into(),
            reasoning: None,
            usage: None,
        });
        store.update(cx, |s, cx| s.on_event(&ended, cx));
        assert_eq!(lines(cx), [Some(false), Some(true)], "the premise");
        store.update(cx, |s, cx| s.on_event(&started("a3"), cx));
        assert_eq!(lines(cx), [Some(false), Some(true), None]);
    }
}

/// Hermes is asked its question again for an answer written anew: the time is above the
/// question from the press on, not between the two.
#[gpui_kit::test]
fn a_question_that_hermes_is_asked_again_has_the_line(cx: &mut TestAppContext) {
    let now = chrono::Local::now().timestamp_millis();
    let at = |mut m: ChatMessageDto, ms: i64, line: bool| {
        (m.timestamp_ms, m.time_line_ms) = (ms, line.then_some(ms));
        m
    };
    let long_ago = now - 26 * 3_600_000;
    let turns = vec![
        at(message("u0", "user", "Which clay?"), long_ago, true),
        at(answer("a0", 1, &[]), long_ago, false),
        at(
            message("u1", "user", "Which glaze?"),
            long_ago + 60_000,
            false,
        ),
        at(answer("a1", 1, &[]), long_ago + 60_000, false),
    ];
    // Hermes, and Direct, keep the id of the answer.
    for (hermes, new_id) in [(true, "a1"), (true, "a2"), (false, "a2")] {
        let (store, transcript, cx, daemon) = open_with(turns.clone(), cx);
        let mut copy = chat_result(turns.clone());
        copy.chat.as_mut().unwrap().hermes =
            hermes.then(|| serde_json::from_value(serde_json::json!({"sessionId": "s1"})).unwrap());
        daemon.returns::<methods::ChatsGet>(copy);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: new_id.into(),
        });
        let lines = |cx: &mut VisualTestContext| {
            (0..5).for_each(|_| frame(&transcript, 16, cx));
            store.read_with(cx, |s, _| {
                let line = |row: &Row| time_above(s, *row).map(|ms| ms >= now);
                s.rows().iter().map(line).collect::<Vec<_>>()
            })
        };
        let old = Some(false);
        let expected = match hermes {
            true => [old, None, Some(true), None],
            false => [old, None, None, Some(true)],
        };
        assert_eq!(lines(cx), [old, None, None, None], "the premise");
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        assert_eq!(lines(cx), expected, "{hermes} {new_id}, pressed");
        store.update(cx, |s, cx| s.on_event(&started(new_id), cx));
        stream_answer(&store, new_id, 2, cx);
        assert_eq!(lines(cx), expected, "{hermes} {new_id}, written");
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: new_id.into(),
            text: "Tenmoku.".into(),
            reasoning: None,
            usage: None,
        });
        store.update(cx, |s, cx| s.on_event(&ended, cx));
        store.update(cx, |s, cx| s.on_event(&started("a3"), cx));
        let next = [expected.as_slice(), &[None]].concat();
        assert_eq!(lines(cx), next, "{hermes} {new_id}, the next turn begins");
    }
}

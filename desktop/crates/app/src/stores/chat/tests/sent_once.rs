//! A message sent stands in the transcript once, whichever comes first: the
//! stored copy that has it, or the send's own answer, which names it.

use super::*;

fn accepted(n: u32) -> SendTurnAccepted {
    SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: format!("u{n}"),
        assistant_message_id: format!("a{n}"),
    }
}

/// The chat as stored with `turns` questions, all with the same words. The
/// answer to the last is empty yet, as the server makes it.
fn stored(turns: u32) -> ChatResult {
    let messages = (1..=turns).flat_map(|n| {
        let answer = if n == turns && n > 1 { "" } else { "At six" };
        let mut answer = message(&format!("a{n}"), "assistant", answer);
        answer.streaming = n == turns && n > 1;
        [message(&format!("u{n}"), "user", "High water?"), answer]
    });
    chat("c1", messages.collect())
}

/// The stored copy with `turns` questions is read, as a change of it is told.
fn arrives(daemon: &FakeDaemon, store: &Entity<ChatStore>, turns: u32, cx: &mut TestAppContext) {
    daemon.returns::<methods::ChatsGet>(stored(turns));
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::ChatsChanged(ChatsChanged {
                chat_id: Some("c1".into()),
            }),
            cx,
        )
    });
    cx.run_until_parked();
}

fn send(store: &Entity<ChatStore>, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| {
        let turn = TurnOptions::default().into_turn("High water?".into(), None, false);
        s.send(turn, PendingMessage::new("High water?"), cx)
            .detach();
    });
    cx.run_until_parked();
}

/// The same words sent again are a question of their own; it stands there once
/// at every step, in either order.
#[gpui_kit::test]
fn a_question_sent_stands_there_once(cx: &mut TestAppContext) {
    for stored_first in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.returns::<methods::TurnsSend>(accepted(2));
        let (store, _) = open(&daemon, "c1", cx);
        let answer = daemon.hold::<methods::TurnsSend>();
        send(&store, cx);
        assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "waiting"]);
        if stored_first {
            arrives(&daemon, &store, 2, cx);
            assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "waiting"]);
            // Its answer begins: the row it is written in, once.
            store.update(cx, |s, cx| {
                s.on_event(&blocks("c1", "a2", vec![text_block("At")]), cx)
            });
            assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "a2"]);
            answer.release();
            cx.run_until_parked();
        } else {
            answer.release();
            cx.run_until_parked();
            assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "a2"]);
            arrives(&daemon, &store, 2, cx);
        }
        assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2"], "{stored_first}");
    }
}

/// An edited question, too.
#[gpui_kit::test]
fn a_question_edited_stands_there_once(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let before = ["High water?", "At six", "High water?", "At six"];
    let before = before.into_iter().zip(["u1", "a1", "u2", "a2"]);
    let role = |id: &str| {
        if id.starts_with('u') {
            "user"
        } else {
            "assistant"
        }
    };
    let before = before.map(|(words, id)| message(id, role(id), words));
    daemon.returns::<methods::ChatsGet>(chat("c1", before.collect()));
    daemon.returns::<methods::TurnsEdit>(accepted(3));
    let (store, _) = open(&daemon, "c1", cx);
    let answer = daemon.hold::<methods::TurnsEdit>();
    store.update(cx, |s, cx| s.edit("u2", "Low water?".into(), cx));
    cx.run_until_parked();
    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        vec![
            message("u1", "user", "High water?"),
            message("a1", "assistant", "At six"),
            message("u3", "user", "Low water?"),
            message("a3", "assistant", ""),
        ],
    ));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "waiting"]);
    answer.release();
    cx.run_until_parked();
    assert_eq!(keys(&store, cx), ["u1", "a1", "u3", "a3"]);
}

/// Hermes keeps the question's id: the copy from before the edit, which has it too, is not
/// the edited one. What was there doesn't come back, whatever is read on the way.
#[gpui_kit::test]
fn a_question_edited_under_its_id_stands_there_once(cx: &mut TestAppContext) {
    // Sent again as it is where it got no answer.
    for (words, answered) in [("Low water?", true), ("High water?", false)] {
        let daemon = FakeDaemon::new();
        let mut before = vec![
            message("u1", "user", "High water?"),
            message("a1", "assistant", "At six"),
            message("u2", "user", "High water?"),
        ];
        if answered {
            before.push(message("a2", "assistant", "At six"));
        }
        daemon.returns::<methods::ChatsGet>(chat("c1", before));
        daemon.returns::<methods::TurnsEdit>(SendTurnAccepted {
            user_message_id: "u2".into(),
            ..accepted(3)
        });
        let (store, _) = open(&daemon, "c1", cx);
        let texts = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let items = s.rows().iter().filter_map(|row| s.item(*row));
                items.map(|item| item.text).collect::<Vec<_>>()
            })
        };
        // Asked for before the edit.
        let read = daemon.hold::<methods::ChatsGet>();
        store.update(cx, |s, cx| s.fetch(cx));
        store.update(cx, |s, cx| s.edit("u2", words.into(), cx));
        cx.run_until_parked();
        let shown = ["High water?", "At six", words, ""];
        assert_eq!(texts(cx), shown, "accepted");
        store.update(cx, |s, cx| s.on_event(&turn_started("a3", &[]), cx));
        assert_eq!(texts(cx), shown, "its answer begins");
        read.release();
        cx.run_until_parked();
        assert_eq!(texts(cx), shown, "a copy from before");

        let mut writes = message("a3", "assistant", "");
        writes.streaming = true;
        let now = vec![
            message("u1", "user", "High water?"),
            message("a1", "assistant", "At six"),
            message("u2", "user", words),
            writes,
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", now));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(texts(cx), shown, "stored");
        assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a3"]);
    }
}

/// The only question of a chat, edited: nothing that was there stays, so
/// nothing stored tells what is new.
#[gpui_kit::test]
fn the_only_question_edited_stands_there_once(cx: &mut TestAppContext) {
    for stored_first in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.returns::<methods::TurnsEdit>(accepted(2));
        let (store, _) = open(&daemon, "c1", cx);
        let answer = daemon.hold::<methods::TurnsEdit>();
        store.update(cx, |s, cx| s.edit("u1", "Low water?".into(), cx));
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), ["pending", "waiting"]);
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u2", "user", "Low water?"),
                message("a2", "assistant", ""),
            ],
        ));
        if stored_first {
            store.update(cx, |s, cx| s.fetch(cx));
            cx.run_until_parked();
            assert_eq!(keys(&store, cx), ["pending", "waiting"]);
        }
        answer.release();
        cx.run_until_parked();
        if !stored_first {
            assert_eq!(keys(&store, cx), ["pending", "a2"]);
            store.update(cx, |s, cx| s.fetch(cx));
            cx.run_until_parked();
        }
        assert_eq!(keys(&store, cx), ["u2", "a2"], "{stored_first}");
    }
}

/// The first question loaded, edited, and the page above it read before the
/// edit's answer: the page shows, and the new question, which can come with
/// it, still stands there once.
#[gpui_kit::test]
fn older_messages_show_above_the_first_question_edited(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let last = stored(3).chat.unwrap().messages[2..4].to_vec();
    let mut chat_with_older = chat("c1", last.clone());
    chat_with_older.chat.as_mut().unwrap().has_older = true;
    daemon.returns::<methods::ChatsGet>(chat_with_older);
    daemon.returns::<methods::TurnsEdit>(accepted(3));
    let (store, _) = open(&daemon, "c1", cx);
    let answer = daemon.hold::<methods::TurnsEdit>();
    store.update(cx, |s, cx| s.edit("u2", "Low water?".into(), cx));
    cx.run_until_parked();
    assert_eq!(keys(&store, cx), ["pending", "waiting"]);

    let older = stored(3).chat.unwrap().messages[..2].to_vec();
    // Whole seconds, from a server whose clock is behind.
    let mut new = message("u3", "user", "Low water?");
    new.timestamp_ms = chrono::Local::now().timestamp() * 1000 - 60_000;
    // One without a time has that of the read.
    let mut older = older;
    older[0].timestamp_ms = chrono::Local::now().timestamp_millis() + 60_000;
    for (first_there_was, has_older) in [(last[0].clone(), true), (new.clone(), false)] {
        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            messages: [older.clone(), vec![first_there_was]].concat(),
            has_older,
            reset: false,
        }));
        store.update(cx, |s, cx| s.load_older(cx));
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "waiting"]);
    }

    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        [older, vec![new, message("a3", "assistant", "")]].concat(),
    ));
    answer.release();
    cx.run_until_parked();
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(keys(&store, cx), ["u1", "a1", "u3", "a3"]);
}

/// The last question of the page above is an older one where its words are not
/// the new one's: also where they begin with them, and where the new one has
/// none but its files.
#[gpui_kit::test]
fn an_older_question_with_more_words_shows_above_the_one_edited(cx: &mut TestAppContext) {
    for (edited, above) in [("Why?", "Why? The gate was shut."), ("", "Which gate?")] {
        let daemon = FakeDaemon::new();
        let mut last = chat("c1", stored(3).chat.unwrap().messages[2..4].to_vec());
        last.chat.as_mut().unwrap().has_older = true;
        daemon.returns::<methods::ChatsGet>(last);
        daemon.returns::<methods::TurnsEdit>(accepted(3));
        daemon.returns::<methods::ChatsLoadOlder>(conduit_protocol::ChatOlderResult {
            messages: vec![
                message("u1", "user", above),
                message("a1", "assistant", "At six."),
            ],
            has_older: false,
            reset: false,
        });
        let (store, _) = open(&daemon, "c1", cx);
        let _answer = daemon.hold::<methods::TurnsEdit>();
        store.update(cx, |s, cx| {
            s.edit("u2", "Low water?".into(), cx);
            s.pending.as_mut().unwrap().text = edited.into();
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_older(cx));
        cx.run_until_parked();
        assert_eq!(
            keys(&store, cx),
            ["u1", "a1", "pending", "waiting"],
            "{edited:?}"
        );
    }
}

/// Older messages read meanwhile are no news of the send, and what a chat has
/// is all shown while nothing says which of it was there.
#[gpui_kit::test]
fn only_what_came_after_the_send_waits_for_its_answer(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon
        .returns::<methods::ChatsGet>(chat("c1", stored(3).chat.unwrap().messages[2..4].to_vec()));
    daemon.returns::<methods::TurnsSend>(accepted(3));
    let (store, _) = open(&daemon, "c1", cx);
    let _answer = daemon.hold::<methods::TurnsSend>();
    send(&store, cx);
    arrives(&daemon, &store, 3, cx);
    assert_eq!(
        keys(&store, cx),
        ["u1", "a1", "u2", "a2", "pending", "waiting"]
    );

    // Sent before the chat was read.
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(stored(1));
    daemon.returns::<methods::TurnsSend>(accepted(2));
    let _answer = daemon.hold::<methods::TurnsSend>();
    let reading = daemon.hold::<methods::ChatsGet>();
    let (store, _) = open(&daemon, "c1", cx);
    send(&store, cx);
    reading.release();
    cx.run_until_parked();
    assert_eq!(keys(&store, cx), ["u1", "a1", "pending", "waiting"]);

    // A chat that had none.
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
    daemon.returns::<methods::TurnsSend>(accepted(1));
    let _answer = daemon.hold::<methods::TurnsSend>();
    let (store, _) = open(&daemon, "c1", cx);
    send(&store, cx);
    arrives(&daemon, &store, 1, cx);
    assert_eq!(keys(&store, cx), ["pending", "waiting"]);
}

/// Two sent before either is answered: each stands there once it is known,
/// and the first one's answer leaves the second's question alone.
#[gpui_kit::test]
fn two_sent_quickly_are_two_questions(cx: &mut TestAppContext) {
    for second_fails in [false, true] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.once::<methods::TurnsSend>(Ok(accepted(2)));
        daemon.once::<methods::TurnsSend>(match second_fails {
            true => Err(conduit_daemon::protocol::error("conflict", "generating")),
            false => Ok(accepted(3)),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let answers = daemon.hold::<methods::TurnsSend>();
        send(&store, cx);
        send(&store, cx);
        answers.release_one();
        cx.run_until_parked();
        arrives(&daemon, &store, 2, cx);
        assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2", "pending"]);
        if second_fails {
            answers.release();
            cx.run_until_parked();
            assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2"]);
            continue;
        }
        arrives(&daemon, &store, 3, cx);
        let shown = keys(&store, cx);
        assert_eq!(shown[..5], ["u1", "a1", "u2", "a2", "pending"]);
        answers.release();
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2", "u3", "a3"]);
    }
}

/// A send that fails takes its question back; one that was stored all the same
/// is shown as it is stored.
#[gpui_kit::test]
fn a_send_that_fails_leaves_what_is_stored(cx: &mut TestAppContext) {
    for stored_all_the_same in [false, true] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.once::<methods::TurnsSend>(Err(conduit_daemon::protocol::error(
            "rpc.timeout",
            "slow",
        )));
        let (store, _) = open(&daemon, "c1", cx);
        let answer = daemon.hold::<methods::TurnsSend>();
        send(&store, cx);
        if stored_all_the_same {
            arrives(&daemon, &store, 2, cx);
        }
        answer.release();
        cx.run_until_parked();
        let left: &[&str] = match stored_all_the_same {
            true => &["u1", "a1", "u2", "a2"],
            false => &["u1", "a1"],
        };
        assert_eq!(keys(&store, cx), left);
    }
}

/// The answer above a question just sent is over: it keeps its action row, and
/// the room of it, so nothing moves when the stored question takes over.
#[gpui_kit::test]
fn the_answer_above_a_question_just_sent_is_over(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(stored(1));
    daemon.returns::<methods::TurnsSend>(accepted(2));
    let (store, _) = open(&daemon, "c1", cx);
    let running = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| s.item(Row::Stored(1)).unwrap().turn_running)
    };
    let answer = daemon.hold::<methods::TurnsSend>();
    send(&store, cx);
    assert!(!running(cx));
    answer.release();
    cx.run_until_parked();
    assert!(!running(cx));
    arrives(&daemon, &store, 2, cx);
    assert!(!running(cx));
}

/// Stopped before its request went out, a question stands there without an
/// answer: the stored copy has none, and the answer that ended with nothing
/// goes. One that ended with words stays until the stored copy has it.
#[gpui_kit::test]
fn a_question_stopped_unsent_stands_there_alone(cx: &mut TestAppContext) {
    for (words, left) in [
        ("", vec!["u1", "a1", "u2"]),
        ("At noon", vec!["u1", "a1", "u2", "a2"]),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.returns::<methods::TurnsSend>(accepted(2));
        let (store, _) = open(&daemon, "c1", cx);
        send(&store, cx);
        let mut alone = stored(2);
        alone.chat.as_mut().unwrap().messages.pop();
        daemon.returns::<methods::ChatsGet>(alone);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    text: words.into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), left);
        store.read_with(cx, |s, _| {
            assert_eq!(s.question_unanswered("u2"), words.is_empty());
            assert!(!s.question_unanswered("u1"));
        });
    }
}

/// The daemon can end an answer in the step that starts it, and replies to
/// Regenerate only then: that reply brings back no answer that is over. The new
/// one stands in the old one's row.
#[gpui_kit::test]
fn a_regenerated_answer_that_is_over_stays_so_at_the_late_reply(cx: &mut TestAppContext) {
    for (words, left) in [("", vec!["u1"]), ("At noon", vec!["u1", "a1"])] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            user_message_id: "u1".into(),
            ..accepted(2)
        });
        let (store, _) = open(&daemon, "c1", cx);
        let reply = daemon.hold::<methods::TurnsRegenerate>();
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        let mut settled = vec![message("u1", "user", "High water?")];
        if !words.is_empty() {
            settled.push(message("a2", "assistant", words));
        }
        daemon.returns::<methods::ChatsGet>(chat("c1", settled));
        for event in [
            Event::TurnStarted(TurnStarted {
                chat_id: "c1".into(),
                message_id: "a2".into(),
                model: "m".into(),
                companion_ids: vec![],
                over: vec![],
                display_names: Default::default(),
                queued_here: false,
            }),
            Event::TurnCompleted(TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a2".into(),
                text: words.into(),
                reasoning: None,
                usage: None,
            }),
        ] {
            store.update(cx, |s, cx| s.on_event(&event, cx));
        }
        cx.run_until_parked();
        assert!(!store.read_with(cx, |s, _| s.is_streaming()));
        reply.release();
        cx.run_until_parked();
        assert!(!store.read_with(cx, |s, _| s.is_streaming()));
        assert_eq!(keys(&store, cx), left);
    }
}

/// The picture of a message just sent stands for its stored copy, whichever comes
/// first: also beside a small one, which is stored in the message itself.
#[gpui_kit::test]
fn a_sent_picture_stands_for_its_stored_copy(cx: &mut TestAppContext) {
    use crate::stores::held_pictures;
    use conduit_protocol::{ChatFileDto, ChatPictureDto};
    let file = |picture: Option<ChatPictureDto>| ChatFileDto {
        id: None,
        name: "heron.png".into(),
        image: true,
        content_type: None,
        data_url: picture
            .is_none()
            .then(|| "data:image/png;base64,AA==".into()),
        in_chat: picture,
        library_kind: None,
        terminal: None,
    };
    for stored_first in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(stored(1));
        daemon.returns::<methods::TurnsSend>(accepted(2));
        let (store, _) = open(&daemon, "c1", cx);
        let mut answer = Some(daemon.hold::<methods::TurnsSend>());
        let both = [Arc::new(vec![1u8; 2]), Arc::new(vec![7u8; 90])];
        let [small, held] = both.each_ref().map(held_pictures::named);
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("High water?".into(), None, false);
            let pending = PendingMessage {
                files: vec![file(Some(small)), file(Some(held.clone()))],
                held: both.to_vec(),
                ..PendingMessage::new("High water?")
            };
            s.send(turn, pending, cx).detach();
        });
        cx.run_until_parked();
        let mut now = stored(2);
        let copy = ChatPictureDto {
            name: "90-0a".into(),
            size: 90,
        };
        now.chat.as_mut().unwrap().messages[2].files = vec![file(None), file(Some(copy))];
        daemon.returns::<methods::ChatsGet>(now);
        if !stored_first && let Some(answer) = answer.take() {
            answer.release();
            cx.run_until_parked();
        }
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        if let Some(answer) = answer.take() {
            answer.release();
            cx.run_until_parked();
        }
        assert_eq!(keys(&store, cx), ["u1", "a1", "u2", "a2"]);
        let stands = store.read_with(cx, |s, _| s.stand_in("90-0a"));
        assert_eq!(stands, held_pictures::file(&held.name), "{stored_first}");
        // The same one in another chat, whichever account has that.
        let (other, _) = open(&daemon, "c2", cx);
        assert_eq!(other.read_with(cx, |s, _| s.stand_in("90-0a")), None);
    }
}

/// [`stored`] with two turns that are over.
fn both_over() -> ChatResult {
    let mut both = stored(2);
    let last = both.chat.as_mut().unwrap().messages.last_mut().unwrap();
    (last.content, last.streaming) = ("At seven".into(), false);
    both
}

/// `u2`'s edit to `to` is taken as `id`, and answered by `a3` with `words`.
fn edited_and_answered(
    daemon: &FakeDaemon,
    store: &Entity<ChatStore>,
    (id, to, words): (&str, &str, &str),
    cx: &mut TestAppContext,
) {
    daemon.returns::<methods::TurnsEdit>(SendTurnAccepted {
        user_message_id: id.into(),
        ..accepted(3)
    });
    store.update(cx, |s, cx| s.edit("u2", to.into(), cx));
    cx.run_until_parked();
    let ended = TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a3".into(),
        text: words.into(),
        reasoning: None,
        usage: None,
    };
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a3", &[]), cx);
        s.on_event(&blocks("c1", "a3", vec![text_block(words)]), cx);
        s.on_event(&Event::TurnCompleted(ended), cx);
    });
}

fn texts(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> Vec<String> {
    store.read_with(cx, |s, _| {
        let items = s.rows().iter().filter_map(|row| s.item(*row));
        items.map(|item| item.text).collect()
    })
}

/// The next turn, of Hermes's queue or another window, begins before a copy has the edited
/// question: that and its answer stand there, and what was there doesn't come back.
#[gpui_kit::test]
fn an_edited_question_keeps_its_answer_as_the_next_turn_begins(cx: &mut TestAppContext) {
    // Under its id, as at Hermes, with other words or the same ones; or under a new one.
    for (id, to) in [
        ("u2", "Low water?"),
        ("u2", "High water?"),
        ("u3", "Low water?"),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(both_over());
        let (store, _) = open(&daemon, "c1", cx);
        let read = daemon.hold::<methods::ChatsGet>();
        edited_and_answered(&daemon, &store, (id, to, "At noon."), cx);
        let turn = ["High water?", "At six", to, "At noon."];
        assert_eq!(texts(&store, cx), turn, "{id} {to}: ended");
        store.update(cx, |s, cx| s.on_event(&turn_started("a4", &[]), cx));
        let next = [turn.as_slice(), &[""]].concat();
        assert_eq!(texts(&store, cx), next, "{id} {to}: the next one begins");
        read.release();
        cx.run_until_parked();
        assert_eq!(texts(&store, cx), next, "{id} {to}: a copy from before");

        let now = vec![
            message("u1", "user", "High water?"),
            message("a1", "assistant", "At six"),
            message(id, "user", to),
            message("a3", "assistant", "At noon."),
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", now));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(texts(&store, cx), next, "{id} {to}: stored");
        assert_eq!(keys(&store, cx), ["u1", "a1", id, "a3", "a4"]);
        store.read_with(cx, |s, _| {
            assert!(s.pending.is_none() && s.finished.is_none())
        });
    }
}

/// A question sent again as it is, whose answer ends without a word: the copy that has the
/// question alone has it, also with the next turn after it.
#[gpui_kit::test]
fn a_question_sent_again_that_got_no_answer_is_stored(cx: &mut TestAppContext) {
    for next in [false, true] {
        let mut now = vec![
            message("u1", "user", "High water?"),
            message("a1", "assistant", "At six"),
            message("u2", "user", "High water?"),
        ];
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", now.clone()));
        let (store, _) = open(&daemon, "c1", cx);
        edited_and_answered(&daemon, &store, ("u2", "High water?", ""), cx);
        let mut left = vec!["u1", "a1", "u2"];
        if next {
            store.update(cx, |s, cx| s.on_event(&turn_started("a4", &[]), cx));
            now.push(message("u4", "user", "And then?"));
            now.push(message("a4", "assistant", ""));
            left.extend(["u4", "a4"]);
            daemon.returns::<methods::ChatsGet>(chat("c1", now));
            store.update(cx, |s, cx| s.fetch(cx));
        }
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), left);
        store.read_with(cx, |s, _| assert!(s.pending.is_none(), "it waits: {next}"));
    }
}

/// Hermes took the edited question back, with its answer that had ended: it goes, and
/// doesn't come again. One whose answer is still written stays.
#[gpui_kit::test]
fn an_edited_question_taken_back_stays_away(cx: &mut TestAppContext) {
    for ended in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(both_over());
        let (store, _) = open(&daemon, "c1", cx);
        match ended {
            true => edited_and_answered(&daemon, &store, ("u2", "Low water?", "At noon."), cx),
            false => {
                daemon.returns::<methods::TurnsEdit>(SendTurnAccepted {
                    user_message_id: "u2".into(),
                    ..accepted(3)
                });
                store.update(cx, |s, cx| s.edit("u2", "Low water?".into(), cx));
                cx.run_until_parked();
                store.update(cx, |s, cx| s.on_event(&turn_started("a3", &[]), cx));
            }
        }
        cx.run_until_parked();
        let mut unread = RpcError::new(conduit_protocol::ErrorCode::ServerError);
        unread.args.insert("reason".into(), "staleNotRead".into());
        daemon.once::<methods::ChatsGet>(Err(unread));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(stored(1));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        let left = ["High water?", "At six"];
        match ended {
            true => assert_eq!(texts(&store, cx), left),
            false => assert_eq!(texts(&store, cx), [&left[..], &["Low water?", ""]].concat()),
        }
    }
}

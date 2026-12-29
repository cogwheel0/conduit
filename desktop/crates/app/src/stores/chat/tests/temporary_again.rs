//! A temporary chat's answers are asked for again, and the first ones stay to
//! step back to.

use super::*;

fn temporary(answer: ChatMessageDto) -> ChatResult {
    let mut kept = chat("c1", vec![message("u1", "user", "Low?"), answer]);
    kept.chat.as_mut().unwrap().temporary = true;
    kept
}

/// Opened from the daemon's copy, as one shown again is. The arrows only change
/// what is shown: there is no branch to move the chat to.
#[gpui_kit::test]
fn an_answer_is_asked_for_again_and_the_first_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(temporary(message("a1", "assistant", "At six.")));
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| {
        assert!(s.can_run_again() && !s.can_branch());
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a1"));
    });
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    let asked = daemon.calls::<methods::TurnsRegenerate>();
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0]["messageId"], "a1");

    let mut again = message("a1", "assistant", "At seven.");
    again.versions = vec![ChatMessageVersionDto {
        id: "a1-first".into(),
        content: "At six.".into(),
        blocks: vec![text_block("At six.")],
        ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
    }];
    daemon.returns::<methods::ChatsGet>(temporary(again));
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        let end = TurnFinished {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            ok: true,
            code: None,
            queued: false,
            held: false,
            stopped_empty: false,
        };
        s.on_event(&Event::TurnFinished(end), cx);
        s.fetch(cx);
    });
    cx.run_until_parked();
    let shown = |s: &ChatStore| {
        let item = s.item(*s.rows().last().unwrap()).unwrap();
        (item.version, item.text)
    };
    store.read_with(cx, |s, _| {
        assert_eq!(shown(s), (Some((2, 2)), "At seven.".to_string()));
    });
    let step = store.update(cx, |s, cx| s.step_version("a1", -1, cx));
    assert!(step.is_some_and(|step| !step.branch));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(shown(s), (Some((1, 2)), "At six.".to_string()));
    });
    assert!(daemon.calls::<methods::ChatsSetCurrent>().is_empty());
}

/// Answered again by the account's server, the first answer keeps an id of its
/// own and is sent beside the new one, hidden: one row, with both to step
/// through.
#[gpui_kit::test]
fn an_answer_under_a_new_id_takes_the_firsts_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let first = ChatMessageDto {
        hidden: true,
        ..message("a1", "assistant", "At six.")
    };
    let mut again = message("a2", "assistant", "At seven.");
    again.versions = vec![ChatMessageVersionDto {
        id: "a1".into(),
        content: "At six.".into(),
        ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
    }];
    let mut kept = chat("c1", vec![message("u1", "user", "Low?"), first, again]);
    kept.chat.as_mut().unwrap().temporary = true;
    daemon.returns::<methods::ChatsGet>(kept);
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| {
        assert_eq!(s.rows(), &[Row::Stored(0), Row::Stored(2)]);
        assert_eq!(s.item(Row::Stored(2)).unwrap().version, Some((2, 2)));
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a2"));
    });
}

fn not_agreed() -> conduit_daemon::RpcError {
    let mut refused = conduit_daemon::protocol::error("rpc.conflict", "not agreed to");
    for (key, value) in [("reason", "earlierMessagesNotSent"), ("agreement", "yes")] {
        refused.args.insert(key.into(), value.into());
    }
    refused
}

/// Three answers in one row, two of them under one id, as after a Direct model
/// answered twice and then the account's. A question that comes back from asking
/// again leaves the one shown, and all else of it, as it was.
#[gpui_kit::test]
fn answers_with_one_id_are_stepped_through_and_a_question_changes_nothing(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let version = |said: &str| ChatMessageVersionDto {
        id: "a1".into(),
        content: said.into(),
        blocks: vec![text_block(said)],
        ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
    };
    let first = ChatMessageDto {
        hidden: true,
        ..message("a1", "assistant", "At seven.")
    };
    let mut again = message("a2", "assistant", "At eight.");
    again.versions = vec![version("At six."), version("At seven.")];
    let mut kept = chat("c1", vec![message("u1", "user", "Low?"), first, again]);
    kept.chat.as_mut().unwrap().temporary = true;
    daemon.returns::<methods::ChatsGet>(kept);
    daemon.on::<methods::TurnsRegenerate>(|_| Err(not_agreed()));
    let (store, _) = open(&daemon, "c1", cx);
    let asks = Rc::new(std::cell::Cell::new(0));
    let heard = asks.clone();
    cx.update(|cx| {
        cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
            if matches!(e, ChatStoreEvent::AsksEarlier { .. }) {
                heard.set(heard.get() + 1);
            }
        })
        .detach()
    });
    let shown = |s: &ChatStore| {
        let item = s.item(*s.rows().last().unwrap()).unwrap();
        (item.version, item.text)
    };
    let mut seen = vec![store.read_with(cx, |s, _| shown(s))];
    for _ in 0..2 {
        store.update(cx, |s, cx| s.step_version("a2", -1, cx));
        seen.push(store.read_with(cx, |s, _| shown(s)));
    }
    let said = |n, words: &str| (Some((n, 3)), words.to_string());
    assert_eq!(
        seen,
        [
            said(3, "At eight."),
            said(2, "At seven."),
            said(1, "At six.")
        ]
    );

    // The list behind the count has all three, too, and shows each by its place.
    store.update(cx, |s, cx| {
        let texts = s.version_texts("a2").unwrap();
        assert_eq!(texts, ["At six.", "At seven.", "At eight."]);
        for (at, words) in texts.iter().enumerate().rev() {
            s.choose_version_at("a2", at, cx);
            assert_eq!(shown(s), said(at + 1, words));
        }
    });

    let kept_of = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| {
            (
                shown(s),
                s.artifacts_told.clone(),
                s.artifacts_baseline.clone(),
                cx.default_global::<ToldFailures>()
                    .first_telling("c1", "a2"),
            )
        })
    };
    // Told once, so that a new attempt would be told anew.
    kept_of(&store, cx);
    let before = kept_of(&store, cx);
    store.update(cx, |s, cx| s.regenerate("a2", None, cx));
    cx.run_until_parked();
    assert_eq!(asks.get(), 1);
    assert_eq!(kept_of(&store, cx), before);

    // So does any other refusal, which is told.
    daemon.on::<methods::TurnsRegenerate>(|_| {
        Err(conduit_daemon::protocol::error("server.error", "not now"))
    });
    store.update(cx, |s, cx| s.regenerate("a2", None, cx));
    cx.run_until_parked();
    assert_eq!(kept_of(&store, cx), before);
}

/// `a1`, which kept its id each time it was written again, after `before`.
fn kept_id(says: &str, before: &[&str]) -> ChatMessageDto {
    let mut answer = message("a1", "assistant", says);
    answer.versions = (before.iter())
        .map(|said| ChatMessageVersionDto {
            id: "a1".into(),
            content: said.to_string(),
            ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
        })
        .collect();
    answer
}

/// Asks for `a1` again, which says `says` now and ends.
fn answered_again(store: &Entity<ChatStore>, says: &str, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(
            &Event::TurnDelta(conduit_protocol::TurnDelta {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                text: says.into(),
                reasoning: None,
                append: None,
            }),
            cx,
        );
        s.on_event(
            &Event::TurnFinished(TurnFinished {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                ok: true,
                code: None,
                queued: false,
                held: false,
                stopped_empty: false,
            }),
            cx,
        );
    });
    cx.run_until_parked();
}

/// An answer that keeps its id settles once its own stored copy is here, also where
/// it says the same as the one before, and not on an older copy. The count is right
/// all along.
#[gpui_kit::test]
fn an_answer_that_says_the_same_settles_on_its_own_copy(cx: &mut TestAppContext) {
    const ALL: [&str; 4] = ["At five.", "At six.", "At six.", "At six."];
    for in_temporary in [true, false] {
        for (all, asked) in [
            // Once; twice before a copy came; and with other words.
            (&ALL[..3], 1),
            (&ALL[..], 2),
            (&["At five.", "At six.", "At seven."][..], 1),
            (&["At five.", "At six.", "At seven.", "At six."][..], 2),
        ] {
            let copy = |n: usize| {
                let kept = kept_id(all[n - 1], &all[..n - 1]);
                if in_temporary {
                    temporary(kept)
                } else {
                    chat("c1", vec![message("u1", "user", "Low?"), kept])
                }
            };
            let (total, had) = (all.len(), all.len() - asked);
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(copy(had));
            daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
                chat_id: "c1".into(),
                user_message_id: "u1".into(),
                assistant_message_id: "a1".into(),
            });
            let (store, _) = open(&daemon, "c1", cx);
            for says in &all[had..] {
                answered_again(&store, says, cx);
            }
            for n in had..=total {
                daemon.returns::<methods::ChatsGet>(copy(n));
                store.update(cx, |s, cx| s.fetch(cx));
                cx.run_until_parked();
                store.read_with(cx, |s, _| {
                    let case = format!("{all:?}, copy {n}, temporary {in_temporary}");
                    let item = s.item(*s.rows().last().unwrap()).unwrap();
                    assert_eq!(item.text, all[total - 1], "{case}");
                    assert_eq!(item.version, Some((total, total)), "{case}");
                    assert_eq!(s.live.is_none(), n == total, "{case}");
                    assert_eq!(item.stored, n == total, "{case}");
                });
            }
        }
    }
}

/// Asked again before the stored copy of the answer that just ended is here, a
/// question leaves that answer's words on screen; once the copy is here, they are
/// its. An older version under the same id is not that copy.
#[gpui_kit::test]
fn a_question_leaves_the_answer_that_just_ended(cx: &mut TestAppContext) {
    for copy_comes in [false, true] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(temporary(kept_id("At six.", &["At five."])));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        answered_again(&store, "At seven.", cx);
        let shown = |s: &ChatStore| s.item(*s.rows().last().unwrap()).unwrap().text;
        assert_eq!(store.read_with(cx, |s, _| shown(s)), "At seven.");
        assert!(store.read_with(cx, |s, _| s.live.is_some()));

        daemon.on::<methods::TurnsRegenerate>(|_| Err(not_agreed()));
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        if copy_comes {
            daemon.returns::<methods::ChatsGet>(temporary(kept_id(
                "At seven.",
                &["At five.", "At six."],
            )));
            store.update(cx, |s, cx| s.fetch(cx));
        }
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(shown(s), "At seven.");
            assert_eq!(s.rows().len(), 2);
            assert!(!s.is_streaming());
            assert_eq!(s.live.is_some(), !copy_comes);
        });
    }
}

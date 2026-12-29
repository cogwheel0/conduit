//! Answers read aloud as they finish.

use super::*;

/// Auto-Playback Response on, and `chat-a` open holding `messages`;
/// the open chat's store.
fn auto_playback(
    cx: &mut TestAppContext,
    messages: serde_json::Value,
) -> (
    FakeDaemon,
    Stores,
    Entity<ChatPane>,
    &mut VisualTestContext,
    Entity<crate::stores::chat::ChatStore>,
) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::SpeechGet>(reading(0, None));
    playback_switch(true, &daemon, &stores, vcx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::ChatsGet>(chat_a(messages));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    (daemon, stores, pane, vcx, store)
}

fn playback_switch(on: bool, daemon: &FakeDaemon, stores: &Stores, vcx: &mut VisualTestContext) {
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        response_auto_playback: on,
        ..Default::default()
    });
    stores.interface.update(vcx, |s, cx| s.refresh(cx));
    vcx.run_until_parked();
}

/// The daemon's reading is now `state`, as a window that asks sees.
fn speech_is(
    state: conduit_protocol::SpeechState,
    daemon: &FakeDaemon,
    stores: &Stores,
    vcx: &mut VisualTestContext,
) {
    daemon.returns::<methods::SpeechGet>(state);
    stores.speech.update(vcx, |s, cx| s.refresh(cx));
    vcx.run_until_parked();
}

/// The answers read aloud so far, by id.
fn read_aloud(daemon: &FakeDaemon) -> Vec<String> {
    daemon
        .calls::<methods::SpeechToggle>()
        .iter()
        .map(|c| c["messageId"].as_str().unwrap().to_string())
        .collect()
}

/// This window's turn for `id` (with the comparison's `companions`)
/// starts and `id` completes with `text`.
fn turn_ends(
    store: &Entity<crate::stores::chat::ChatStore>,
    id: &str,
    companions: &[&str],
    text: &str,
    vcx: &mut VisualTestContext,
) {
    store.update(vcx, |s, cx| {
        s.on_event(&turn_started("chat-a", id, companions), cx);
    });
    completes(store, id, text, vcx);
}

/// An answer that finishes while another is still being started is
/// read after it, not instead of it: a second start would replace
/// the first before it is heard.
#[gpui_kit::test]
fn an_answer_waits_for_the_reading_being_started(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([
            asked("u1", 1),
            answered("a1", "Broad beans.", 2),
            asked("u2", 3),
            answered("a2", "Then runners.", 4)
        ]),
    );
    daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
    let starting = daemon.hold::<methods::SpeechToggle>();
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    turn_ends(&store, "a2", &[], "Then runners.", vcx);
    assert_eq!(read_aloud(&daemon), ["a1"]);
    starting.release();
    vcx.run_until_parked();
    assert_eq!(read_aloud(&daemon), ["a1"], "read over the first");
    // The answer that finished while one was read is read after it.
    daemon.returns::<methods::SpeechToggle>(reading(2, Some("a2")));
    speech_is(reading(1, None), &daemon, &stores, vcx);
    assert_eq!(read_aloud(&daemon), ["a1", "a2"]);
}

/// An answer deleted while it waited is not read, and does not hold
/// up the answers after it.
#[gpui_kit::test]
fn a_deleted_answer_does_not_hold_up_the_next(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
    );
    speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    // a1 goes; a2 is asked and answered.
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        asked("u2", 3),
        answered("a2", "Then runners.", 4)
    ])));
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    turn_ends(&store, "a2", &[], "Then runners.", vcx);
    daemon.returns::<methods::SpeechToggle>(reading(2, Some("a2")));
    speech_is(reading(1, None), &daemon, &stores, vcx);
    assert_eq!(read_aloud(&daemon), ["a2"]);
}

/// A comparison's other answer is stored as a version of the first:
/// it is read from there, and the answers after it still are.
#[gpui_kit::test]
fn a_comparisons_other_answer_is_read_from_its_version(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
    );
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
        }))
        .unwrap(),
    );
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans next?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        asked("u1", 1), answered("a1", "Broad beans.", 2),
        asked("u2", 3),
        {"id": "a2", "role": "assistant", "content": "Runners.", "timestampMs": 4,
            "model": "k", "versions": [
                {"id": "b2", "content": "French beans.", "timestampMs": 4, "model": "k"}
            ]}
    ])));
    // Each reading answers at once and has ended by the next.
    daemon.returns::<methods::SpeechToggle>(reading(0, None));
    turn_ends(&store, "a2", &["b2"], "Runners.", vcx);
    completes(&store, "b2", "French beans.", vcx);
    assert_eq!(read_aloud(&daemon), ["a2", "b2"]);
}

/// A comparison's first answer is read once it is done and stored,
/// while the other is still being written; one stored short waits.
#[gpui_kit::test]
fn a_comparisons_first_answer_is_read_before_the_other_is_done(cx: &mut TestAppContext) {
    let (daemon, _stores, _pane, vcx, store) =
        auto_playback(cx, serde_json::json!([asked("u1", 1)]));
    let stored = |text: &str| {
        let mut first = answered("a1", text, 2);
        first["versions"] = serde_json::json!([
            {"id": "b1", "content": "French", "timestampMs": 2, "model": "k",
                "streaming": true}
        ]);
        chat_a(serde_json::json!([asked("u1", 1), first]))
    };
    daemon.returns::<methods::SpeechToggle>(reading(0, None));
    daemon.returns::<methods::ChatsGet>(stored("Broad"));
    turn_ends(&store, "a1", &["b1"], "Broad beans.", vcx);
    assert!(read_aloud(&daemon).is_empty(), "read in part");
    daemon.returns::<methods::ChatsGet>(stored("Broad beans."));
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(read_aloud(&daemon), ["a1"]);
    assert!(store.read_with(vcx, |s, _| s.is_streaming()));
}

/// An answer waits for its turn as Read Aloud is switched off: it is not read
/// once that comes, nor later.
#[gpui_kit::test]
fn an_answer_waiting_is_not_read_once_the_account_may_not(cx: &mut TestAppContext) {
    let messages = serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]);
    let (daemon, stores, pane, vcx, store) = auto_playback(cx, messages.clone());
    speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    assert_eq!(pane.read_with(vcx, |p, _| p.playback.waiting.len()), 1);
    let mut chat = chat_a(messages);
    chat.chat.as_mut().unwrap().abilities.read_aloud = false;
    daemon.returns::<methods::ChatsGet>(chat);
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    speech_is(reading(1, None), &daemon, &stores, vcx);
    assert!(read_aloud(&daemon).is_empty());
    assert!(pane.read_with(vcx, |p, _| p.playback.waiting.is_empty()));
}

/// Where the account may not have answers read aloud, or run again,
/// the Chat menu offers neither, and Auto-Playback reads nothing.
#[gpui_kit::test]
fn what_the_account_may_not_do_is_in_no_menu_and_not_played(cx: &mut TestAppContext) {
    let messages = serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]);
    let (daemon, _stores, pane, vcx, store) = auto_playback(cx, messages.clone());
    let offers = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            (p.can_read_aloud(cx), p.can_regenerate_last(cx))
        })
    };
    assert_eq!(offers(vcx), (true, true));
    let mut chat = chat_a(messages);
    if let Some(d) = chat.chat.as_mut() {
        d.abilities.read_aloud = false;
        d.abilities.regenerate = false;
    }
    daemon.returns::<methods::ChatsGet>(chat);
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(offers(vcx), (false, false));
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    assert!(read_aloud(&daemon).is_empty());
}

/// Turning Auto-Playback off drops the answers waiting to be read.
#[gpui_kit::test]
fn turning_auto_playback_off_drops_what_waits(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
    );
    speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    playback_switch(false, &daemon, &stores, vcx);
    daemon.returns::<methods::SpeechToggle>(reading(2, Some("a1")));
    speech_is(reading(1, None), &daemon, &stores, vcx);
    assert!(read_aloud(&daemon).is_empty(), "{:?}", read_aloud(&daemon));
}

/// An answer whose stored copy stays short of what it finished with
/// is not read: read aloud reads the stored copy, and would say only
/// the beginning.
#[gpui_kit::test]
fn an_answer_stored_short_is_not_read_in_part(cx: &mut TestAppContext) {
    let (daemon, _stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
    );
    daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
    turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
    // The stored copy is fetched again a few times, and stays short.
    for _ in 0..20 {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(1));
        vcx.run_until_parked();
    }
    assert!(
        store.read_with(vcx, |s, _| s.live.is_none()),
        "the overlay is still shown"
    );
    assert!(read_aloud(&daemon).is_empty(), "{:?}", read_aloud(&daemon));
}

/// What Auto-Copy acted on in a chat is let go once no window has
/// the chat open: told again after that, an answer is copied again.
#[gpui_kit::test]
fn a_chat_no_window_shows_lets_go_of_what_was_acted_on(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        response_auto_copy: true,
        ..Default::default()
    });
    stores.interface.update(vcx, |s, cx| s.refresh(cx));
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        asked("u1", 1),
        answered("a1", "Broad beans.", 2)
    ])));
    let open = |vcx: &mut VisualTestContext, id: &str| {
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
        _pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone())
    };
    let store = open(vcx, "chat-a");
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Something else".into()));
    drop(store);

    open(vcx, "chat-b");
    let store = open(vcx, "chat-a");
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    assert_eq!(
        vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
        Some("Broad beans.")
    );
}

/// What Auto-Copy acted on follows a chat saved under a new id: told
/// again under that id, an answer is not acted on twice, and it is
/// let go under that id once no window has it open.
#[gpui_kit::test]
fn a_saved_chats_acted_answers_follow_it_to_its_new_id(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        response_auto_copy: true,
        ..Default::default()
    });
    stores.interface.update(vcx, |s, cx| s.refresh(cx));
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([asked("u1", 1)])));
    let open = |vcx: &mut VisualTestContext, id: &str| {
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
        pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone())
    };
    let finishes = |store: &Entity<crate::stores::chat::ChatStore>,
                    chat: &str,
                    vcx: &mut VisualTestContext| {
        store.update(vcx, |s, cx| {
            for event in [
                turn_started(chat, "a1", &[]),
                conduit_protocol::Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: chat.into(),
                    message_id: "a1".into(),
                    text: "Broad beans.".into(),
                    reasoning: None,
                    usage: None,
                }),
            ] {
                s.on_event(&event, cx);
            }
        });
        vcx.run_until_parked();
    };
    let clipboard = |vcx: &mut VisualTestContext| vcx.read_from_clipboard().and_then(|c| c.text());
    let sentinel = |vcx: &mut VisualTestContext| {
        vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Something else".into()))
    };
    let store = open(vcx, "chat-a");
    finishes(&store, "chat-a", vcx);
    assert_eq!(clipboard(vcx).as_deref(), Some("Broad beans."));
    sentinel(vcx);
    store.update(vcx, |s, cx| s.remap("chat-a", "chat-b", cx));
    finishes(&store, "chat-b", vcx);
    assert_eq!(
        clipboard(vcx).as_deref(),
        Some("Something else"),
        "acted on again under the new id"
    );
    drop(store);

    open(vcx, "chat-c");
    let store = open(vcx, "chat-b");
    finishes(&store, "chat-b", vcx);
    assert_eq!(clipboard(vcx).as_deref(), Some("Broad beans."));
}

/// An answer waiting for Auto-Playback in a chat left and opened
/// again is not queued a second time when its finish is told again.
#[gpui_kit::test]
fn an_answer_waiting_is_not_queued_twice_after_its_chat_is_reopened(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
    );
    speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    drop(store);
    stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    turn_ends(&store, "a1", &[], "Broad beans.", vcx);
    // Each reading answers at once and has ended by the next.
    daemon.returns::<methods::SpeechToggle>(reading(0, None));
    speech_is(reading(1, None), &daemon, &stores, vcx);
    assert_eq!(read_aloud(&daemon), ["a1"]);
}

/// A branch switch refused while a finished answer's read is out
/// leaves that read counting: the answer is still read once it
/// answers, after the next turn has started.
#[gpui_kit::test]
fn a_refused_branch_switch_keeps_a_finished_answers_read(cx: &mut TestAppContext) {
    let (daemon, _stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
    );
    daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        asked("u1", 1),
        answered("a1", "Broad beans go in first.", 2),
        asked("u2", 3)
    ])));
    let read = daemon.hold::<methods::ChatsGet>();
    turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
    daemon.once::<methods::ChatsSetCurrent>(Err(conduit_protocol::RpcError::internal(
        "the branch is gone",
    )));
    store.update(vcx, |s, cx| s.set_current("u1", None, cx).detach());
    vcx.run_until_parked();
    store.update(vcx, |s, cx| {
        s.on_event(&turn_started("chat-a", "a2", &[]), cx);
    });
    vcx.run_until_parked();
    read.release();
    vcx.run_until_parked();
    assert_eq!(read_aloud(&daemon), ["a1"]);
}

/// A comparison's other answer waits for the read after its end
/// too, when the next turn starts first.
#[gpui_kit::test]
fn a_comparisons_other_answer_waits_for_its_read_past_the_next_turn(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
    );
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
        }))
        .unwrap(),
    );
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans next?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let stored = |b2: &str| {
        chat_a(serde_json::json!([
            asked("u1", 1), answered("a1", "Broad beans.", 2),
            asked("u2", 3),
            {"id": "a2", "role": "assistant", "content": "Runners.", "timestampMs": 4,
                "model": "k", "versions": [
                    {"id": "b2", "content": b2, "timestampMs": 4, "model": "k"}
                ]}
        ]))
    };
    daemon.returns::<methods::ChatsGet>(stored("French"));
    daemon.returns::<methods::SpeechToggle>(reading(0, None));
    turn_ends(&store, "a2", &["b2"], "Runners.", vcx);
    // The read after b2's end finds all of it, but answers only once
    // the next turn has started.
    daemon.returns::<methods::ChatsGet>(stored("French beans, then peas."));
    let read = daemon.hold::<methods::ChatsGet>();
    completes(&store, "b2", "French beans, then peas.", vcx);
    store.update(vcx, |s, cx| {
        s.on_event(&turn_started("chat-a", "a3", &[]), cx);
    });
    vcx.run_until_parked();
    read.release();
    vcx.run_until_parked();
    assert_eq!(read_aloud(&daemon), ["a2", "b2"]);
}

/// An answer that finished waits for the read that follows its end,
/// even when the next turn starts first and takes its overlay: the
/// stored copy until then is the one saved mid-stream.
#[gpui_kit::test]
fn a_finished_answer_waits_for_its_read_past_the_next_turn(cx: &mut TestAppContext) {
    let (daemon, _stores, _pane, vcx, store) = auto_playback(
        cx,
        serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
    );
    daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
    // The read after a1's end finds all of it, but answers only
    // once a2 has started.
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        asked("u1", 1),
        answered("a1", "Broad beans go in first.", 2),
        asked("u2", 3)
    ])));
    let read = daemon.hold::<methods::ChatsGet>();
    turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
    store.update(vcx, |s, cx| {
        s.on_event(&turn_started("chat-a", "a2", &[]), cx);
    });
    vcx.run_until_parked();
    read.release();
    vcx.run_until_parked();
    assert_eq!(read_aloud(&daemon), ["a1"]);
}

/// Auto-Copy leaves out what an answer thought before its words; one with
/// none of that is copied as written, not as drawn.
#[gpui_kit::test]
fn auto_copy_leaves_the_thinking_out(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        response_auto_copy: true,
        ..Default::default()
    });
    stores.interface.update(vcx, |s, cx| s.refresh(cx));
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([asked("u1", 1)])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let block = |kind| crate::stores::chat::empty_block(kind);
    let thinking = block(conduit_protocol::MessageBlockKind::Reasoning);
    let section = conduit_protocol::MessageBlockDto {
        summary: Some("Tools".into()),
        body: Some("A rake, drawn.".into()),
        ..block(conduit_protocol::MessageBlockKind::Details)
    };
    let peas = conduit_protocol::MessageBlockDto {
        markdown: Some("Peas, drawn.".into()),
        ..block(conduit_protocol::MessageBlockKind::Text)
    };
    let thought = "<details type=\"reasoning\">\n&gt; Which?\n</details>\n";
    let tools = "<details>\n<summary>Tools</summary>\nA rake.\n</details>\nPeas for $5.";
    for (id, text, blocks, copied) in [
        (
            "a1",
            "Seeds cost $5.".to_string(),
            vec![peas.clone()],
            "Seeds cost $5.",
        ),
        (
            "a2",
            format!("{thought}Peas."),
            vec![thinking.clone(), peas.clone()],
            "Peas, drawn.",
        ),
        (
            "a3",
            tools.to_string(),
            vec![section.clone(), peas.clone()],
            tools,
        ),
        (
            "a4",
            format!("{thought}{tools}"),
            vec![thinking, section, peas],
            "<details>\n<summary>Tools</summary>\n\nA rake, drawn.\n</details>\n\nPeas, drawn.",
        ),
    ] {
        store.update(vcx, |s, cx| {
            s.on_event(&turn_started("chat-a", id, &[]), cx);
            s.on_event(
                &conduit_protocol::Event::TurnBlocks(conduit_protocol::TurnBlocks {
                    open_web_ui_links: None,
                    artifacts: vec![],
                    chat_id: "chat-a".into(),
                    message_id: id.into(),
                    blocks,
                    tasks: None,
                    change: None,
                }),
                cx,
            );
        });
        completes(&store, id, &text, vcx);
        assert_eq!(
            vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
            Some(copied)
        );
    }
}

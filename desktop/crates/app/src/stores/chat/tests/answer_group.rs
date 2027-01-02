//! One action row per answer: what the rows draw, and what the chat's
//! commands act on, as the daemon places an answer of several messages.

use super::*;

fn owning(mut m: ChatMessageDto, parts: &[&str]) -> ChatMessageDto {
    m.answer_parts = Some(parts.iter().map(|p| p.to_string()).collect());
    m
}

fn starting_at(mut m: ChatMessageDto, first: &str) -> ChatMessageDto {
    m.regenerate_from = Some(first.into());
    m
}

/// A Hermes turn of three messages after an earlier answer, as the daemon
/// sends it: each answer's row is its last part's.
fn chat_with_a_turn_of_three() -> Vec<ChatMessageDto> {
    vec![
        message("q0", "user", "Is the harbour open?"),
        owning(message("a0", "assistant", "It is."), &["a0"]),
        message("q1", "user", "Plot the tide."),
        message("a1", "assistant", "Reading the gauge."),
        starting_at(message("a2", "assistant", "High water at noon."), "a1"),
        starting_at(
            owning(
                message("a3", "assistant", "Low water at six."),
                &["a1", "a2", "a3"],
            ),
            "a1",
        ),
    ]
}

fn item(store: &Entity<ChatStore>, row: usize, cx: &mut TestAppContext) -> RowItem {
    store.read_with(cx, |s, _| s.item(Row::Stored(row)).unwrap())
}

const WHOLE: &str = "Reading the gauge.\n\nHigh water at noon.\n\nLow water at six.";

#[gpui_kit::test]
fn an_answer_of_several_messages_has_one_row_on_its_last_part(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    assert_eq!(item(&store, 1, cx).group, AnswerGroup::Alone);
    for part in [3, 4] {
        assert_eq!(
            item(&store, part, cx).group,
            AnswerGroup::Part { owner: "a3".into() }
        );
    }
    assert_eq!(
        item(&store, 5, cx).group,
        AnswerGroup::Owner {
            ids: vec!["a1".into(), "a2".into(), "a3".into()],
            markdown: WHOLE.into(),
        }
    );
    // The questions are no answer's.
    assert_eq!(item(&store, 2, cx).group, AnswerGroup::Alone);
}

#[gpui_kit::test]
fn the_pointer_over_any_part_shows_the_answers_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    store.update(cx, |s, cx| s.hover_answer("a1", "a3", true, cx));
    assert!(item(&store, 5, cx).group_hovered);
    assert!(!item(&store, 1, cx).group_hovered);
    // Straight on to the next part, its enter before the last one's leave:
    // the row stays.
    store.update(cx, |s, cx| s.hover_answer("a2", "a3", true, cx));
    store.update(cx, |s, cx| s.hover_answer("a1", "a3", false, cx));
    assert!(item(&store, 5, cx).group_hovered);
    store.update(cx, |s, cx| s.hover_answer("a2", "a3", false, cx));
    assert!(!item(&store, 5, cx).group_hovered);
}

#[gpui_kit::test]
fn while_the_turn_runs_its_answers_have_no_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    // Its third part still streaming: the turn has not ended.
    messages.last_mut().unwrap().streaming = true;
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    let (store, _) = open(&daemon, "c1", cx);

    for part in [3, 4, 5] {
        assert!(item(&store, part, cx).turn_running, "part {part}");
    }
    assert!(!item(&store, 1, cx).turn_running);
}

#[gpui_kit::test]
fn a_message_the_server_wrote_does_not_end_the_running_turn(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    // Between two parts, one the server wrote that no row reads.
    let mut written = message("x1", "user", "[ASYNC SUBAGENT COMPLETE - deleg_9]");
    written.server_written = Some(conduit_protocol::ServerWrittenKind::Subagent);
    messages.insert(4, written);
    messages.last_mut().unwrap().streaming = true;
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    let (store, _) = open(&daemon, "c1", cx);

    assert!(item(&store, 3, cx).turn_running, "the part above it");
}

#[gpui_kit::test]
fn copy_last_answer_and_regenerate_take_the_whole_newest_answer(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    store.read_with(cx, |s, _| {
        assert_eq!(s.last_reply().as_deref(), Some(WHOLE));
        // Regenerate names the first part: the whole turn is answered again.
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a1"));
        // Read Aloud names the part that owns the row: every part is read.
        assert_eq!(s.last_answer_id().as_deref(), Some("a3"));
    });
}

/// With a report the server wrote in the newest answer, only the reply to it is
/// written again, as the daemon says: by Chat > Regenerate and by the row's own
/// commands.
#[gpui_kit::test]
fn regenerate_keeps_a_report_inside_the_answer(cx: &mut TestAppContext) {
    use crate::views::chat::actions::{RowCommand, RowContext, run};
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    messages[5].regenerate_from = None;
    let mut report = message("s1", "user", "Gauge read.");
    report.server_written = Some(conduit_protocol::ServerWrittenKind::Subagent);
    messages.insert(5, report);
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.on::<methods::TurnsRegenerate>(|_| {
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Conflict,
        ))
    });
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| {
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a3"));
    });
    let parts = item(&store, 6, cx).group.parts().to_vec();
    assert_eq!(parts, ["a1", "a2", "a3"]);
    let vcx = cx.add_empty_window();
    for command in [
        RowCommand::Regenerate(None),
        RowCommand::Regenerate(Some("other".into())),
        RowCommand::RetryWithoutEffort,
    ] {
        let ctx = RowContext {
            store: store.downgrade(),
            pane: None,
            quick_ask: None,
            key: "a3".into(),
            target: "a3".into(),
            parts: parts.clone(),
            mergeable: Vec::new(),
            position: Default::default(),
        };
        vcx.update(|window, cx| run(ctx, command, window, cx));
        vcx.run_until_parked();
    }
    let asked = daemon.calls::<methods::TurnsRegenerate>();
    let ids: Vec<_> = asked.iter().map(|a| a["messageId"].as_str()).collect();
    assert_eq!(ids, [Some("a3"); 3]);
}

/// The actions the daemon lists for an answer (`answer.footerActions`),
/// none of them possible right now.
fn listed(ids: &[&str]) -> conduit_protocol::AnswerPresentationDto {
    let actions: Vec<_> = ids
        .iter()
        .map(|id| serde_json::json!({"id": id, "enabled": false, "showsStop": false}))
        .collect();
    serde_json::from_value(serde_json::json!({"canRegenerate": false, "footerActions": actions}))
        .unwrap()
}

/// The core says whether an answer may be run again: by its action, also
/// where that is off for the moment. A copy without actions goes by its error.
#[gpui_kit::test]
fn an_answer_is_run_again_only_where_the_core_lists_it(cx: &mut TestAppContext) {
    for (name, actions, error, again) in [
        ("listed", Some(listed(&["copy", "retry"])), None, Some("a1")),
        ("not listed", Some(listed(&["copy"])), None, None),
        (
            "no actions",
            None,
            Some("failure.serverProblem"),
            Some("a1"),
        ),
        ("may have run", None, Some("failure.hermesUnsure"), None),
    ] {
        let daemon = FakeDaemon::new();
        let mut messages = chat_with_a_turn_of_three();
        let newest = messages.last_mut().unwrap();
        newest.answer = actions;
        if let Some(kind) = error {
            let mut error = empty_block(MessageBlockKind::Error);
            error.r#type = Some(kind.into());
            newest.blocks.push(error);
        }
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        let (store, _) = open(&daemon, "c1", cx);

        assert_eq!(item(&store, 5, cx).runs_again, again.is_some(), "{name}");
        store.read_with(cx, |s, _| {
            assert_eq!(s.last_answer_to_regenerate().as_deref(), again, "{name}");
        });
    }
}

/// Until the copy with a failed answer is fetched, only the live row has it:
/// Regenerate goes by that one, never by the answer before it.
#[gpui_kit::test]
fn a_failed_answer_not_fetched_yet_is_the_one_regenerate_names(cx: &mut TestAppContext) {
    for (kind, again) in [
        ("failure.hermesUnsure", None),
        ("failure.serverProblem", Some("a2")),
    ] {
        let daemon = FakeDaemon::new();
        let before = vec![
            message("u1", "user", "Is the harbour open?"),
            message("a1", "assistant", "It is."),
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", before));
        let (store, _) = open(&daemon, "c1", cx);
        let _fetch = daemon.hold::<methods::ChatsGet>();
        store.update(cx, |s, cx| s.on_event(&turn_started("a2", &[]), cx));
        store.read_with(cx, |s, _| {
            assert_eq!(s.last_answer_to_regenerate(), None, "still answering");
        });
        store.update(cx, |s, cx| {
            let Event::TurnFailed(mut failed) = turn_failed("a2", "") else {
                unreachable!()
            };
            failed.args.insert("type".into(), kind.into());
            s.on_event(&Event::TurnFailed(failed), cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.last_answer_to_regenerate().as_deref(), again, "{kind}");
            assert_eq!(s.item(Row::Live).unwrap().runs_again, again.is_some());
        });
    }
}

/// `turn.failed` was lost and only `turn.finished` ends the answer: why it
/// failed is not known, so it is not run again until its stored copy says.
#[gpui_kit::test]
fn an_answer_that_ended_unheard_waits_for_its_stored_copy(cx: &mut TestAppContext) {
    for (kind, again) in [
        ("failure.hermesUnsure", None),
        ("failure.serverProblem", Some("a2")),
    ] {
        let daemon = FakeDaemon::new();
        let before = vec![
            message("u1", "user", "Is the harbour open?"),
            message("a1", "assistant", "It is."),
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", before.clone()));
        let (store, _) = open(&daemon, "c1", cx);
        let mut failed = message("a2", "assistant", "");
        failed.error_code = Some("server.error".into());
        let mut error = empty_block(MessageBlockKind::Error);
        error.r#type = Some(kind.into());
        failed.blocks.push(error);
        let asked = message("u2", "user", "Plot the tide.");
        let stored = before.into_iter().chain([asked, failed]).collect();
        daemon.returns::<methods::ChatsGet>(chat("c1", stored));
        let fetch = daemon.hold::<methods::ChatsGet>();
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(
                &Event::TurnFinished(TurnFinished {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    ok: false,
                    code: Some("server.error".into()),
                    queued: false,
                    held: false,
                    stopped_empty: false,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.item(Row::Live).unwrap().runs_again, "{kind}: unheard");
            assert_eq!(s.last_answer_to_regenerate(), None, "{kind}: unheard");
        });
        fetch.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.last_answer_to_regenerate().as_deref(), again, "{kind}");
        });
    }
}

#[gpui_kit::test]
fn an_answer_alone_is_copied_and_regenerated_as_before(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    messages.truncate(2);
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    let (store, _) = open(&daemon, "c1", cx);

    store.read_with(cx, |s, _| {
        assert_eq!(s.last_reply().as_deref(), Some("It is."));
        assert_eq!(s.last_answer_id().as_deref(), Some("a0"));
    });
}

/// Continue Response on the last part: the live words stand in for that
/// part's, and Copy Last Answer still gives every part.
#[gpui_kit::test]
fn copying_while_the_last_part_is_continued_keeps_the_other_parts(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a3", &[]), cx);
        s.on_event(
            &Event::TurnDelta(TurnDelta {
                chat_id: "c1".into(),
                message_id: "a3".into(),
                text: "Low water at six, and rising.".into(),
                reasoning: None,
                append: None,
            }),
            cx,
        );
        let drawn = text_block("Low water at six, and rising.");
        s.on_event(&blocks("c1", "a3", vec![drawn]), cx);
    });
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.last_reply().as_deref(),
            Some("Reading the gauge.\n\nHigh water at noon.\n\nLow water at six, and rising.")
        );
    });
}

fn delta(id: &str, text: &str) -> Event {
    Event::TurnDelta(TurnDelta {
        chat_id: "c1".into(),
        message_id: id.into(),
        text: text.into(),
        reasoning: None,
        append: None,
    })
}

/// The live row Continue Response writes on in its answer's owning part is
/// still that answer's row: it acts on every part (Copy, Regenerate from
/// the first), the live words in the owner's place.
#[gpui_kit::test]
fn a_continued_owners_live_row_keeps_its_answers_parts(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a3", &[]), cx);
        s.on_event(&delta("a3", "Low water at six, and rising."), cx);
        let drawn = text_block("Low water at six, and rising.");
        s.on_event(&blocks("c1", "a3", vec![drawn]), cx);
    });
    let live = store.read_with(cx, |s, _| s.item(Row::Live).unwrap());
    let AnswerGroup::Owner { ids, markdown } = live.group else {
        panic!("not its answer's owner");
    };
    assert_eq!(ids, ["a1", "a2", "a3"]);
    assert_eq!(
        markdown,
        "Reading the gauge.\n\nHigh water at noon.\n\nLow water at six, and rising."
    );
}

/// Copy with Thinking is offered where the core lists it, or where the
/// earlier version shown holds thinking, and the core is asked for the whole
/// answer, or for that version.
#[gpui_kit::test]
fn an_answer_is_copied_with_its_thinking_whole_or_as_shown(cx: &mut TestAppContext) {
    let thinking = |body: &str| MessageBlockDto {
        body: Some(body.into()),
        ..empty_block(MessageBlockKind::Reasoning)
    };
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    // The thinking is the first part's; the core lists it on the last.
    messages[3].blocks.insert(0, thinking("Which gauge?"));
    messages[5].answer = Some(listed(&["copy", "copy-with-thinking"]));
    // Not listed: nothing in it can be read once cleaned.
    messages[1]
        .blocks
        .insert(0, thinking("[unused]: https://example.test"));
    messages[1].answer = Some(listed(&["copy"]));
    messages[1].versions = serde_json::from_value(json!([
        {"id": "a0-first", "content": "Closed.", "timestampMs": 1},
        {"id": "a0", "content": "Shut.", "timestampMs": 2},
    ]))
    .unwrap();
    // The first's provider keeps its thinking to itself; the second is one of
    // a Direct answer, which keeps the answer's own id.
    messages[1].versions[0].blocks = vec![thinking(" ")];
    messages[1].versions[1].blocks = vec![thinking("Is it?")];
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.returns::<methods::MessagesCopyText>(conduit_protocol::MessageCopyText {
        text: "> **Thinking**".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    assert!(!item(&store, 1, cx).thinking);
    for (version, holds) in [(0, false), (1, true)] {
        store.update(cx, |s, cx| s.show_version("a0", version, cx));
        assert_eq!(item(&store, 1, cx).thinking, holds);
    }
    store.update(cx, |s, _| s.versions.clear());
    let whole = item(&store, 5, cx);
    assert!(whole.thinking);

    let first = item(&store, 1, cx).key;
    store.update(cx, |s, cx| {
        s.answer_copy("a3", whole.group.parts(), true, cx).detach();
        s.answer_copy(&first, &[], true, cx).detach();
        s.versions.insert(first.clone(), 0);
        s.answer_copy(&first, &[], true, cx).detach();
    });
    cx.run_until_parked();
    let asked: Vec<_> = (daemon.calls::<methods::MessagesCopyText>().iter())
        .map(|p| (p["messageIds"].clone(), p["version"].as_i64()))
        .collect();
    assert_eq!(
        asked,
        [
            (json!(["a1", "a2", "a3"]), None),
            (json!([first]), None),
            (json!([first]), Some(0)),
        ]
    );
    assert!(
        (daemon.calls::<methods::MessagesCopyText>().iter())
            .all(|p| p["withThinking"] == json!(true))
    );
}

/// A regenerate that writes its new answer under the first part's own id,
/// as Hermes does, is an answer of its own while it streams: Copy Last
/// Answer gives its words alone, not joined with the parts it replaces.
/// So in the window that asked, and in one that only hears the turn.
#[gpui_kit::test]
fn copying_while_an_answer_is_regenerated_under_its_first_part_gives_the_new_words(
    cx: &mut TestAppContext,
) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "q1".into(),
        assistant_message_id: "a1".into(),
    });
    let (asking, _) = open(&daemon, "c1", cx);
    let (hearing, _) = open(&daemon, "c1", cx);
    asking.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    for store in [&asking, &hearing] {
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&delta("a1", "The gauge reads high water at one."), cx);
            let drawn = text_block("The gauge reads high water at one.");
            s.on_event(&blocks("c1", "a1", vec![drawn]), cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.last_reply().as_deref(),
                Some("The gauge reads high water at one.")
            );
            assert_eq!(s.item(Row::Live).unwrap().group, AnswerGroup::Alone);
        });
    }
}

/// A part's first line keeps its indentation when the parts are joined (an
/// indented first line is a code block); only blank edge lines and trailing
/// spaces go.
#[gpui_kit::test]
fn joined_parts_keep_their_first_lines_indentation(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    let code = "\n    let tide = 6;\n    let gauge = 2;  \n";
    messages[3].content = code.into();
    messages[3].blocks = vec![text_block(code)];
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.on::<methods::MessagesAnswerText>(move |params| {
        let text = match params["messageId"].as_str() {
            Some("a1") => Some(code),
            _ => None,
        };
        Ok(json!({"text": text}))
    });
    let (store, _) = open(&daemon, "c1", cx);
    const CODE: &str = "    let tide = 6;\n    let gauge = 2;";
    let AnswerGroup::Owner { markdown, .. } = item(&store, 5, cx).group else {
        panic!("not an answer's owner");
    };
    let whole = format!("{CODE}\n\nHigh water at noon.\n\nLow water at six.");
    assert_eq!(markdown, whole);

    let parts: Vec<String> = ["a1", "a2", "a3"].map(String::from).to_vec();
    let copied = Rc::new(RefCell::new(None));
    let weak = store.downgrade();
    cx.update(|cx| {
        let copied = copied.clone();
        crate::views::chat::actions::with_stored_text(
            &weak,
            "a3",
            &parts,
            "drawn words".into(),
            cx,
            move |text, _| *copied.borrow_mut() = Some(text),
        );
    });
    cx.run_until_parked();
    assert_eq!(copied.borrow().as_deref(), Some(whole.as_str()));
}

/// A whole answer copied as Markdown, or shared, is every part's words as
/// stored (no escaping, no citation links), joined; a part with none stored
/// gives its text blocks' Markdown.
#[gpui_kit::test]
fn a_whole_answer_as_markdown_is_every_parts_stored_words(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    messages[3].blocks = vec![text_block("About \\$5 at the shop [1](conduit-cite:1).")];
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.on::<methods::MessagesAnswerText>(|params| {
        let text = match params["messageId"].as_str() {
            Some("a1") => Some("About $5 at the shop [1]."),
            Some("a3") => Some("Low water at six."),
            _ => None,
        };
        Ok(json!({"text": text}))
    });
    let (store, _) = open(&daemon, "c1", cx);
    let parts: Vec<String> = ["a1", "a2", "a3"].map(String::from).to_vec();
    let copied = Rc::new(RefCell::new(None));
    let weak = store.downgrade();
    cx.update(|cx| {
        let copied = copied.clone();
        crate::views::chat::actions::with_stored_text(
            &weak,
            "a3",
            &parts,
            "drawn words".into(),
            cx,
            move |text, _| *copied.borrow_mut() = Some(text),
        );
    });
    cx.run_until_parked();
    assert_eq!(
        copied.borrow().as_deref(),
        Some("About $5 at the shop [1].\n\nHigh water at noon.\n\nLow water at six.")
    );
}

/// Words split around tool calls have no one stored text: they are copied as
/// the core gives them, never as drawn (spaced, escaped, citations linked).
#[gpui_kit::test]
fn an_answer_split_around_tool_calls_is_copied_as_written(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    daemon.on::<methods::MessagesCopyText>(|params| {
        assert_eq!(params["messageIds"], json!(["a3"]));
        Ok(json!({"text": "The log of the pier\n[10:30]: $5"}))
    });
    let (store, _) = open(&daemon, "c1", cx);
    let read = |cx: &mut TestAppContext| {
        let read = store.update(cx, |s, cx| s.stored_answer_text("a3", cx));
        let read = cx.spawn(async move |_| read.await);
        cx.run_until_parked();
        futures::FutureExt::now_or_never(read).flatten()
    };
    // Another backend's answer has no text to edit: that is refused.
    for none in [Ok(json!({"text": null})), Err("unavailable")] {
        daemon.on::<methods::MessagesAnswerText>(move |_| {
            none.clone()
                .map_err(|code| conduit_daemon::protocol::error(code, "no such text"))
        });
        let words = read(cx);
        assert_eq!(words.as_deref(), Some("The log of the pier\n[10:30]: $5"));
    }
}

/// The source of a plugin's drawing is for Edit alone: what Share, Copy as
/// Markdown and Save as Note take is the core's copy.
#[gpui_kit::test]
fn an_answer_with_a_drawing_is_copied_without_its_source(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    let last = messages.iter_mut().find(|m| m.id == "a3").unwrap();
    last.blocks = vec![
        text_block("Low water"),
        empty_block(MessageBlockKind::PluginDrawing),
        text_block("at six."),
    ];
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    daemon.on::<methods::MessagesAnswerText>(|_| {
        Ok(json!({"text": "Low water\n\n@@@VIZ-START\n<svg>\n@@@VIZ-END\n\nat six."}))
    });
    daemon.on::<methods::MessagesCopyText>(|params| {
        assert_eq!(params["messageIds"], json!(["a3"]));
        Ok(json!({"text": "Low water\n\nat six."}))
    });
    let (store, _) = open(&daemon, "c1", cx);
    let read = store.update(cx, |s, cx| s.stored_answer_text("a3", cx));
    let read = cx.spawn(async move |_| read.await);
    cx.run_until_parked();
    let words = futures::FutureExt::now_or_never(read).flatten();
    assert_eq!(words.as_deref(), Some("Low water\n\nat six."));
}

/// A whole answer copied as Markdown while Continue Response writes its
/// last part: a part whose stored words can't be read gives its Markdown as
/// drawn, the live words' for that part, not the stored copy's older ones.
#[gpui_kit::test]
fn a_continued_answers_markdown_falls_back_to_the_live_words(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    daemon.on::<methods::MessagesAnswerText>(|_| {
        Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::INVALID_PARAMS,
            "no",
        ))
    });
    // The core's copy, from before.
    daemon.on::<methods::MessagesCopyText>(|params| {
        let text = match params["messageIds"][0].as_str() {
            Some("a3") => "Low water at six.",
            Some("a1") => "Reading the gauge.",
            _ => "",
        };
        Ok(json!({"text": text}))
    });
    let (store, _) = open(&daemon, "c1", cx);
    let rising = "Low water at six, and **rising**.";
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a3", &[]), cx);
        s.on_event(&delta("a3", "Low water at six, and rising."), cx);
        s.on_event(&blocks("c1", "a3", vec![text_block(rising)]), cx);
    });
    let parts: Vec<String> = ["a1", "a2", "a3"].map(String::from).to_vec();
    let copied = Rc::new(RefCell::new(None));
    let weak = store.downgrade();
    cx.update(|cx| {
        let copied = copied.clone();
        crate::views::chat::actions::with_stored_text(
            &weak,
            "a3",
            &parts,
            "drawn words".into(),
            cx,
            move |text, _| *copied.borrow_mut() = Some(text),
        );
    });
    cx.run_until_parked();
    assert_eq!(
        copied.borrow().as_deref(),
        Some(format!("Reading the gauge.\n\nHigh water at noon.\n\n{rising}").as_str())
    );
}

/// A row the pointer is over whose place in its answer changes (the answer
/// grows, so the row becomes an earlier part, or another answer's) moves its
/// hover: off the row it left, on to the one it is now part of.
#[test]
fn a_hovered_row_that_changes_answer_moves_its_hover() {
    let part = |owner: &str| AnswerGroup::Part {
        owner: owner.into(),
    };
    let owner = AnswerGroup::Owner {
        ids: vec![],
        markdown: String::new(),
    };
    // Alone, then the answer grows past it: on, for its new owner.
    assert_eq!(
        hover_moves(("a1", &AnswerGroup::Alone), ("a1", &part("a2"))),
        vec![("a1".to_string(), "a2".to_string(), true)]
    );
    // From one owner to another.
    assert_eq!(
        hover_moves(("a1", &part("a2")), ("a1", &part("a3"))),
        vec![
            ("a1".to_string(), "a2".to_string(), false),
            ("a1".to_string(), "a3".to_string(), true)
        ]
    );
    // A part that becomes its answer's owner: off.
    assert_eq!(
        hover_moves(("a2", &part("a3")), ("a2", &owner)),
        vec![("a2".to_string(), "a3".to_string(), false)]
    );
    // Nothing changed: nothing moves.
    assert!(hover_moves(("a1", &part("a2")), ("a1", &part("a2"))).is_empty());
}

/// An older page that sends an answer's owner again with every part, as the
/// daemon does when the page brings earlier parts: the held owner takes it,
/// in place, and its row acts on them all.
#[gpui_kit::test]
fn an_older_page_moves_a_held_owners_row_over_every_part(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut initial = chat(
        "local:hermes_s1",
        vec![
            message("a3", "assistant", "Low water at six."),
            owning(message("a4", "assistant", "Slack water."), &["a3", "a4"]),
        ],
    );
    initial.chat.as_mut().unwrap().has_older = true;
    daemon.returns::<methods::ChatsGet>(initial);
    daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
        messages: vec![
            message("q1", "user", "Plot the tide."),
            message("a1", "assistant", "Reading the gauge."),
            message("a2", "assistant", "High water at noon."),
            owning(
                message("a4", "assistant", "Slack water."),
                &["a1", "a2", "a3", "a4"],
            ),
        ],
        has_older: true,
        reset: false,
    }));
    let (store, _) = open(&daemon, "local:hermes_s1", cx);
    store.update(cx, |s, cx| s.load_older(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        let ids: Vec<&str> = s.messages().iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, ["q1", "a1", "a2", "a3", "a4"]);
    });
    assert_eq!(item(&store, 4, cx).group.parts(), ["a1", "a2", "a3", "a4"]);
    assert_eq!(
        item(&store, 3, cx).group,
        AnswerGroup::Part { owner: "a4".into() }
    );
}

/// While an answer of several messages is written again, by Retry in its error
/// or by Regenerate, the messages it replaces are not drawn below the new one:
/// back if the request is refused, gone once the new answer is stored. Those
/// before where it starts from stay.
#[gpui_kit::test]
fn the_parts_an_answer_replaces_go_while_it_is_written(cx: &mut TestAppContext) {
    let whole = ["q0", "a0", "q1", "a1", "a2", "a3"];
    for (under, live, during) in [
        (None, "a1", vec!["q0", "a0", "q1", "live"]),
        (Some("a1"), "a2", vec!["q0", "a0", "q1", "a1", "s1", "live"]),
    ] {
        for refused in [true, false] {
            let daemon = FakeDaemon::new();
            let mut messages = chat_with_a_turn_of_three();
            let mut before = whole.to_vec();
            if let Some(under) = under {
                let at = messages.iter().position(|m| m.id == under).unwrap() + 1;
                let mut report = message("s1", "user", "Gauge read.");
                report.server_written = Some(conduit_protocol::ServerWrittenKind::Subagent);
                messages.insert(at, report);
                before.insert(at, "s1");
                messages[at + 1].regenerate_from = None;
                messages[at + 2].regenerate_from = Some("a2".into());
            }
            daemon.returns::<methods::ChatsGet>(chat("c1", messages.clone()));
            daemon.on::<methods::TurnsRegenerate>(move |_| {
                if refused {
                    return Err(conduit_daemon::RpcError::new(
                        conduit_protocol::ErrorCode::Conflict,
                    ));
                }
                Ok(serde_json::json!({
                    "chatId": "c1", "userMessageId": "q1", "assistantMessageId": "b1",
                }))
            });
            let asked = daemon.hold::<methods::TurnsRegenerate>();
            let (store, _) = open(&daemon, "c1", cx);
            let drawn = |cx: &mut TestAppContext| {
                store.read_with(cx, |s, _| {
                    let id = |row: &Row| match row {
                        Row::Stored(i) => s.messages()[*i].id.clone(),
                        _ => "live".to_string(),
                    };
                    s.rows().iter().map(id).collect::<Vec<_>>()
                })
            };
            assert_eq!(drawn(cx), before);

            store.update(cx, |s, cx| s.regenerate_whole("a3", None, cx));
            assert_eq!(drawn(cx), during, "as it is asked");
            asked.release();
            cx.run_until_parked();
            if refused {
                assert_eq!(drawn(cx), before, "refused");
                continue;
            }
            store.update(cx, |s, cx| {
                s.on_event(&turn_started("b1", &[]), cx);
                s.on_event(&blocks("c1", "b1", vec![text_block("Anew")]), cx);
            });
            assert_eq!(drawn(cx), during, "as it is written");
            let at = messages.iter().position(|m| m.id == live).unwrap();
            messages.truncate(at);
            messages.push(message("b1", "assistant", "Anew"));
            daemon.returns::<methods::ChatsGet>(chat("c1", messages));
            store.update(cx, |s, cx| {
                s.on_event(
                    &Event::TurnFinished(TurnFinished {
                        chat_id: "c1".into(),
                        message_id: "b1".into(),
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
            let mut after = during.clone();
            *after.last_mut().unwrap() = "b1";
            assert_eq!(drawn(cx), after, "once it is stored");
        }
    }
}

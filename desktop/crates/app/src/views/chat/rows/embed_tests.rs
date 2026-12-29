//! The embeds' rows (moved whole from `rows.rs`).

use std::rc::Rc;

use conduit_protocol::{EmbedDto, EmbedKind, MessageBlockDto, MessageBlockKind};
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::chat::{ChatStore, Subscribe, empty_block};
use crate::stores::rpc::fake::FakeDaemon;

fn page(source: &str) -> EmbedDto {
    EmbedDto {
        kind: EmbedKind::Html,
        source: Some(source.into()),
        ..serde_json::from_value(serde_json::json!({"kind": "html"})).unwrap()
    }
}

fn embeds(sources: &[&str]) -> Vec<MessageBlockDto> {
    vec![MessageBlockDto {
        embeds: Some(sources.iter().map(|s| page(s)).collect()),
        ..empty_block(MessageBlockKind::Embeds)
    }]
}

/// A comparison shown as tabs: a column behind another tab keeps what
/// it released, and the row does not count as writing because of it.
#[gpui_kit::test]
fn a_column_behind_another_tab_holds_no_words_back(cx: &mut TestAppContext) {
    cx.update(crate::views::test_globals);
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = std::rc::Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let column = |id: &str, current: bool| crate::stores::chat::CompareColumn {
        answer_id: id.into(),
        model: Some("m".into()),
        current,
        ..Default::default()
    };
    let item = RowItem {
        key: "a1".into(),
        role: crate::stores::chat::Role::Assistant,
        columns: vec![column("a1", true), column("b1", false)],
        ..Default::default()
    };
    let mut flags = RowFlags::default();
    flags.interface.multi_model_tabs = true;
    let vcx = cx.add_empty_window();
    let row = vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item.clone(), flags)));
    vcx.update(|_, cx| {
        row.update(cx, |r, cx| {
            let layout = r.compare_layout(&item);
            r.columns(&item, layout, None, cx);
        })
    });
    let hidden = row.read_with(vcx, |r, _| r.compare[1].1.clone());
    hidden.update(vcx, |r, _| {
        r.paces.insert(
            0,
            super::super::pace::Pace::new("Still writing", 1, Instant::now()),
        );
    });
    vcx.update(|_, cx| {
        row.update(cx, |r, cx| {
            let layout = r.compare_layout(&item);
            r.columns(&item, layout, None, cx);
        })
    });
    assert!(row.read_with(vcx, |r, cx| r.text_out(cx)));
    // What it had released stays released for when its tab comes back.
    assert!(
        hidden.read_with(vcx, |r, _| r.paces.contains_key(&0)),
        "the hidden column lost its released words"
    );
}

/// Copy as Markdown copies the answer's words as stored, not as drawn
/// (escaped, its citations linked); an answer with none stored, or with
/// a stored form that holds no text, copies what it shows.
#[gpui_kit::test]
fn copy_as_markdown_copies_the_stored_words(cx: &mut TestAppContext) {
    cx.update(register_actions);
    let daemon = FakeDaemon::new();
    daemon.on::<conduit_protocol::methods::MessagesAnswerText>(|params| {
        let text = match params["messageId"].as_str() {
            Some("a1") => Some("About $5 at the shop [1]."),
            Some("a3") => Some(" \n"),
            _ => None,
        };
        Ok(serde_json::json!({ "text": text }))
    });
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let vcx = cx.add_empty_window();
    let shown = "About \\$5 at the shop [1](conduit-cite:1).";
    let copied = |target: &str, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.update(|window, cx| {
            window.dispatch_action(
                Box::new(CopyAnswerMarkdown {
                    markdown: shown.into(),
                    stored: Some((store.downgrade(), target.into())),
                    parts: vec![],
                    with_thinking: false,
                    pane: None,
                    quick_ask: None,
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()))
    };

    assert_eq!(
        copied("a1", vcx).as_deref(),
        Some("About $5 at the shop [1].")
    );
    assert_eq!(copied("a2", vcx).as_deref(), Some(shown));
    assert_eq!(copied("a3", vcx).as_deref(), Some(shown));

    // A copy begun while an earlier one's words are read is the one kept.
    let held = daemon.hold_one::<conduit_protocol::methods::MessagesAnswerText>(0);
    vcx.update(|window, cx| {
        for (markdown, stored) in [
            ("older", Some((store.downgrade(), "a1".to_string()))),
            ("newer", None),
        ] {
            window.dispatch_action(
                Box::new(CopyAnswerMarkdown {
                    markdown: markdown.into(),
                    stored,
                    parts: vec![],
                    with_thinking: false,
                    pane: None,
                    quick_ask: None,
                }),
                cx,
            );
        }
    });
    vcx.run_until_parked();
    drop(held);
    vcx.run_until_parked();
    let now = vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()));
    assert_eq!(now.as_deref(), Some("newer"));
}

/// Copy with Thinking puts the core's words on the clipboard; refused, it says
/// so and leaves the clipboard as it was.
#[gpui_kit::test]
fn an_answer_is_copied_with_its_thinking_or_says_why_not(cx: &mut TestAppContext) {
    use crate::stores::chat::{ChatAction, ChatStoreEvent};

    cx.update(register_actions);
    let daemon = FakeDaemon::new();
    let words = "> **Thinking**\n>\n> Which gauge?\n\nLow water at six.";
    daemon.on::<conduit_protocol::methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": "c1", "title": "Tides", "updatedAtMs": 1, "pinned": false,
                "archived": false, "tags": [], "shared": false, "readOnly": false},
            "messages": [{"id": "a1", "role": "assistant", "content": "Low water at six.",
                "timestampMs": 1}],
            "readOnly": false
        }}))
    });
    daemon.once::<conduit_protocol::methods::MessagesCopyText>(Ok(
        conduit_protocol::MessageCopyText { text: words.into() },
    ));
    daemon.once::<conduit_protocol::methods::MessagesCopyText>(Err(
        conduit_daemon::protocol::error("internal", "refused"),
    ));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let refused = Rc::new(std::cell::RefCell::new(vec![]));
    let seen = refused.clone();
    cx.update(|cx| {
        cx.subscribe(&store, move |_, event, _| {
            if let ChatStoreEvent::Failed { action, .. } = event
                && *action == ChatAction::Copy
            {
                seen.borrow_mut().push(*action);
            }
        })
        .detach()
    });
    let vcx = cx.add_empty_window();
    for failures in [0, 1] {
        vcx.update(|window, cx| {
            window.dispatch_action(
                Box::new(CopyAnswerMarkdown {
                    markdown: String::new(),
                    stored: Some((store.downgrade(), "a1".into())),
                    parts: vec![],
                    with_thinking: true,
                    pane: None,
                    quick_ask: None,
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        let copied = vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()));
        assert_eq!(copied.as_deref(), Some(words));
        assert_eq!(*refused.borrow(), vec![ChatAction::Copy; failures]);
    }
}

/// Edit again (↑ in the empty message box, or the Edit button) while
/// the message is being edited keeps what was typed.
#[gpui_kit::test]
fn editing_a_message_again_keeps_what_was_typed(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        cx.set_global(crate::l10n::L10n::new("en"));
    });
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = std::rc::Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let item = RowItem {
        key: "u1".into(),
        role: crate::stores::chat::Role::User,
        text: "Which glaze?".into(),
        stored: true,
        ..Default::default()
    };
    let flags = RowFlags {
        can_branch: true,
        can_run_again: true,
        ..Default::default()
    };
    let vcx = cx.add_empty_window();
    let row = vcx.update(|_, cx| cx.new(|_| UserRow::new(host, item, flags)));
    let text = |vcx: &mut gpui_kit::VisualTestContext| {
        row.read_with(vcx, |r, cx| {
            r.editor.as_ref().map(|e| e.read(cx).value().to_string())
        })
    };

    vcx.update(|window, cx| row.update(cx, |r, cx| r.start_editing(window, cx)));
    vcx.update(|window, cx| {
        row.update(cx, |r, cx| {
            if let Some(e) = &r.editor {
                e.update(cx, |s, cx| s.set_value("Which clay?", window, cx));
            }
        })
    });
    vcx.update(|window, cx| row.update(cx, |r, cx| r.start_editing(window, cx)));

    assert_eq!(
        text(vcx).as_deref(),
        Some("Which clay?"),
        "editing again threw the edit away"
    );

    // Another message does not open while this one's edit is held.
    let other = RowItem {
        key: "u2".into(),
        role: crate::stores::chat::Role::User,
        text: "And the kiln?".into(),
        stored: true,
        ..Default::default()
    };
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let flags = RowFlags {
        can_branch: true,
        can_run_again: true,
        ..Default::default()
    };
    let second = vcx.update(|_, cx| cx.new(|_| UserRow::new(host, other, flags)));
    vcx.update(|window, cx| second.update(cx, |r, cx| r.start_editing(window, cx)));
    assert!(
        second.read_with(vcx, |r, _| r.editor.is_none()),
        "two messages took one edit"
    );
    assert_eq!(text(vcx).as_deref(), Some("Which clay?"));
}

/// An answer with no text is named by what its row shows, block by
/// block, never by the markup it is stored with.
#[gpui_kit::test]
fn an_answer_with_no_text_is_named_by_what_it_shows(cx: &mut TestAppContext) {
    use super::super::blocks::{reasoning_title, status_line, tool_display_name};
    use super::super::error_words::error_text;
    use crate::l10n::L10n;
    cx.update(|cx| {
        gpui_kit::init(cx);
        conduit_components::theme::install(
            conduit_components::theme::ConduitTheme::new(
                "conduit",
                false,
                conduit_components::theme::DesignPrefs::default(),
                gpui_kit::black(),
            ),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
        cx.set_global(L10n::new("en"));
    });
    let l10n = L10n::new("en");
    let block = |kind: MessageBlockKind, extra: serde_json::Value| {
        let mut json = serde_json::to_value(empty_block(kind)).unwrap();
        if let (Some(b), Some(e)) = (json.as_object_mut(), extra.as_object()) {
            b.extend(e.clone());
        }
        serde_json::from_value::<MessageBlockDto>(json).unwrap()
    };
    let call = |status: Option<&str>| {
        block(
            MessageBlockKind::ToolCalls,
            serde_json::json!({"calls": [{
                "id": "call_tide",
                "name": "lookup_tide",
                "arguments": "{\"harbour\": \"Port Wren\"}",
                "done": true,
                "status": status,
                "isError": status == Some("failed"),
            }]}),
        )
    };
    let reasoning = block(
        MessageBlockKind::Reasoning,
        serde_json::json!({"done": true, "durationSeconds": 3}),
    );
    let status = block(
        MessageBlockKind::Status,
        serde_json::json!({"statuses": [{"description": "Searching the web"}]}),
    );
    let error = block(
        MessageBlockKind::Error,
        serde_json::json!({"error": "The model is resting."}),
    );
    let tide = tool_display_name("lookup_tide");
    let used = l10n.desktop_tool_used(&tide);
    let cases: Vec<(&str, Vec<MessageBlockDto>, String)> = vec![
        ("a tool call", vec![call(None)], used.clone()),
        (
            "a stopped tool call",
            vec![call(Some("incomplete"))],
            l10n.desktop_tool_incomplete(&tide),
        ),
        (
            "a denied tool call",
            vec![call(Some("rejected"))],
            l10n.desktop_tool_denied(&tide),
        ),
        (
            "a failed tool call",
            vec![call(Some("failed"))],
            l10n.desktop_tool_failed(&tide),
        ),
        (
            "reasoning, then a tool call",
            vec![reasoning.clone(), call(None)],
            format!("{}. {used}", reasoning_title(&reasoning, &l10n)),
        ),
        (
            "a code run",
            vec![block(
                MessageBlockKind::CodeExecution,
                serde_json::json!({"name": "tide.py", "done": true}),
            )],
            l10n.desktop_ran_code(),
        ),
        (
            "a details section",
            vec![block(
                MessageBlockKind::Details,
                serde_json::json!({"summary": "Tide table"}),
            )],
            "Tide table".into(),
        ),
        (
            "a status line",
            vec![status.clone()],
            status_line(&status, &l10n).unwrap(),
        ),
        ("an error", vec![error.clone()], error_text(&error, &l10n)),
        (
            "a Hermes error",
            vec![block(
                MessageBlockKind::Error,
                serde_json::json!({
                    "error": "HTTP 429",
                    "hermesError": {"kind": "contextOverflow", "blocking": true},
                }),
            )],
            super::super::hermes_blocks::error_title("contextOverflow", &l10n),
        ),
        (
            "an alert",
            vec![block(
                MessageBlockKind::Alert,
                serde_json::json!({"type": "warning", "markdown": ""}),
            )],
            l10n.alert_warning(),
        ),
        (
            "changed files",
            vec![block(
                MessageBlockKind::ChangedFiles,
                serde_json::json!({"changedFiles": [
                    {"path": "a.txt", "added": 1, "removed": 0, "lines": []},
                    {"path": "b.txt", "added": 0, "removed": 2, "lines": []},
                ]}),
            )],
            l10n.hermes_changed_files(2),
        ),
        (
            "a file",
            vec![block(
                MessageBlockKind::Files,
                serde_json::json!({"files": [{"name": "tides.csv", "image": false}]}),
            )],
            "tides.csv".into(),
        ),
        // Nothing the answer's body shows has words of its own here.
        ("embeds alone", embeds(&["<p>a</p>"]), String::new()),
        (
            "sources alone",
            vec![empty_block(MessageBlockKind::Sources)],
            String::new(),
        ),
    ];
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    for (what, blocks, said) in cases {
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let item = RowItem {
            key: "a1".into(),
            text: "<details type=\"tool_calls\" done=\"true\" name=\"lookup_tide\">".into(),
            blocks,
            ..Default::default()
        };
        let row = cx.new(|_| AssistantRow::new(host, item, RowFlags::default()));
        let spoken = row.read_with(cx, |r, cx| r.spoken(cx));
        assert_eq!(spoken, said, "{what}");
    }
    // No blocks, no words (an empty stopped answer): nothing to say.
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let empty = cx.new(|_| AssistantRow::new(host, RowItem::default(), RowFlags::default()));
    assert_eq!(empty.read_with(cx, |r, cx| r.spoken(cx)), "");
}

#[test]
fn embed_keys_follow_the_blocks_that_draw_them() {
    let mut blocks = vec![empty_block(MessageBlockKind::Text)];
    blocks.extend(embeds(&["<p>a</p>", "<p>b</p>"]));
    let ids = super::super::blocks::embed_ids(&blocks);
    assert_eq!(ids.len(), 2);
    // An answer's files arrive above what is there: its page stays.
    blocks.insert(0, empty_block(MessageBlockKind::Files));
    assert_eq!(super::super::blocks::embed_ids(&blocks), ids);
}

#[gpui_kit::test]
fn a_panel_stays_open_when_the_answers_files_arrive_above_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let thought = |body: &str| MessageBlockDto {
        body: Some(body.into()),
        ..empty_block(MessageBlockKind::Reasoning)
    };
    let mut blocks = vec![
        thought("first"),
        empty_block(MessageBlockKind::Text),
        thought("second"),
    ];
    let open_ones = |row: &AssistantRow, blocks: &[MessageBlockDto]| -> Vec<bool> {
        let numbers = super::super::blocks::block_numbers(blocks);
        let of = blocks.iter().zip(numbers);
        of.filter(|(b, _)| b.kind == MessageBlockKind::Reasoning)
            .map(|(_, (i, _))| row.is_open(&format!("x{i}")))
            .collect()
    };
    let row = cx.new(|_| AssistantRow::new(host, RowItem::default(), RowFlags::default()));
    let (second, _) = super::super::blocks::block_numbers(&blocks)[2];
    row.update(cx, |r, cx| r.toggle(&format!("x{second}"), cx));
    assert_eq!(
        row.read_with(cx, |r, _| open_ones(r, &blocks)),
        [false, true]
    );

    blocks.insert(0, empty_block(MessageBlockKind::Files));
    assert_eq!(
        row.read_with(cx, |r, _| open_ones(r, &blocks)),
        [false, true]
    );
}

/// The key the row gives the one embed of `blocks`.
fn only_embed(blocks: &[MessageBlockDto]) -> String {
    let ids = super::super::blocks::embed_ids(blocks);
    assert_eq!(ids.len(), 1);
    ids.into_iter().next().unwrap()
}

#[gpui_kit::test]
fn an_embed_the_answer_no_longer_has_lets_go_of_its_view(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let item = RowItem {
        key: "a1".into(),
        blocks: embeds(&["<p>a</p>"]),
        ..Default::default()
    };
    let row = cx.new(|_| AssistantRow::new(host, item.clone(), RowFlags::default()));
    row.update(cx, |r, cx| {
        let embed = page("<p>a</p>");
        let key = only_embed(&item.blocks);
        r.embed_view(&key, &embed, false, cx);
        // Drawn again with more words, it stays.
        let more = RowItem {
            text: "more".into(),
            ..item.clone()
        };
        r.set(more, RowFlags::default(), cx);
        assert_eq!(r.embeds.len(), 1);
        // Another version of the answer, without the embed.
        r.set(
            RowItem {
                blocks: vec![empty_block(MessageBlockKind::Text)],
                ..item
            },
            RowFlags::default(),
            cx,
        );
        assert!(r.embeds.is_empty(), "the old page kept running");
    });
}

#[gpui_kit::test]
fn another_version_with_the_same_embed_starts_with_it_closed(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let item = |version, text: &str| RowItem {
        key: "a1".into(),
        text: text.into(),
        blocks: embeds(&["<p>a</p>"]),
        version,
        stored: true,
        ..Default::default()
    };
    let row = cx.new(|_| AssistantRow::new(host, item(None, "one"), RowFlags::default()));
    row.update(cx, |r, cx| {
        let embed = page("<p>a</p>");
        let key = only_embed(&item(None, "").blocks);
        let first = r.embed_view(&key, &embed, false, cx);
        // More of its words, then a version beside it: the same answer.
        for (version, text) in [(None, "one two"), (Some((1, 2)), "one two")] {
            r.set(item(version, text), RowFlags::default(), cx);
            assert_eq!(r.embed_view(&key, &embed, false, cx), first);
        }
        r.set(item(Some((2, 2)), "other"), RowFlags::default(), cx);
        assert_ne!(r.embed_view(&key, &embed, false, cx), first);
        // The first one written again counts as the second of two at once,
        // while it is still shown.
        r.set(item(Some((1, 2)), "one two"), RowFlags::default(), cx);
        let back = r.embed_view(&key, &embed, false, cx);
        let again = RowItem {
            stored: false,
            streaming: true,
            stale: true,
            ..item(Some((2, 2)), "one two")
        };
        r.set(again, RowFlags::default(), cx);
        assert_eq!(r.embed_view(&key, &embed, false, cx), back);
    });
}

#[gpui_kit::test]
fn a_regenerated_answer_and_the_one_it_replaces_keep_their_own_embeds(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let old = RowItem {
        key: "a1".into(),
        blocks: embeds(&["<p>old</p>"]),
        ..Default::default()
    };
    let row = cx.new(|_| AssistantRow::new(host, old.clone(), RowFlags::default()));
    row.update(cx, |r, cx| {
        let key = only_embed(&old.blocks);
        let first = r.embed_view(&key, &page("<p>old</p>"), false, cx);
        // Regenerate: stale, then its first words with an embed of the
        // same key.
        r.set(
            RowItem {
                stale: true,
                ..old.clone()
            },
            RowFlags::default(),
            cx,
        );
        r.set(
            RowItem {
                blocks: embeds(&["<p>new</p>"]),
                ..old.clone()
            },
            RowFlags::default(),
            cx,
        );
        let second = r.embed_view(&key, &page("<p>new</p>"), false, cx);
        assert_ne!(
            first.entity_id(),
            second.entity_id(),
            "both answers share one page"
        );
        assert_eq!(first.read(cx).embed().source.as_deref(), Some("<p>old</p>"));
        assert_eq!(
            second.read(cx).embed().source.as_deref(),
            Some("<p>new</p>")
        );
    });
}

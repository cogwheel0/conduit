//! The core's shared gate cases for a row (moved whole from `rows.rs`).

use gpui_kit::TestAppContext;

use super::*;
use crate::shared_cases::{bool_at, cases, cases_at, same, str_at, strings_at, verdict};
use crate::stores::chat::empty_block;

/// The gates hold for a row: a question is edited by the chat, an answer run
/// again by the chat and by what the daemon lists for it, which it takes from
/// the core's rule (`answer_presentations.dart`).
#[test]
fn the_core_shared_gate_cases() {
    let results = cases_at("transcript/message_gates.json", "gates")
        .iter()
        .map(|case| {
            let f = case.take(&[
                "libreChatChat",
                "terminalAgentChat",
                "answerModel",
                "expected",
            ]);
            // The core reads the answer's model.
            let _ = str_at(f, "answerModel");
            let flags = RowFlags {
                can_branch: true,
                can_run_again: true,
                agent_chat: bool_at(f, "terminalAgentChat", false),
                ..Default::default()
            };
            let want = f["expected"].as_object().unwrap();
            let item = RowItem {
                runs_again: bool_at(want, "regenerate", false),
                ..Default::default()
            };
            (
                case.name.clone(),
                same(
                    (
                        flags.can_edit(),
                        crate::views::chat::actions::runs_again(&flags, &item),
                    ),
                    (
                        bool_at(want, "editable", false),
                        bool_at(want, "regenerate", false),
                    ),
                ),
            )
        })
        .collect();
    verdict("transcript/message_gates.json (gates)", results, &[]);
}

/// An answer that is not run again offers no way to: not Regenerate, another
/// model, or Retry Without Reasoning Effort.
#[test]
fn an_answer_that_is_not_run_again_offers_none_of_the_ways() {
    let l10n = crate::l10n::L10n::new("en");
    let flags = RowFlags {
        can_branch: true,
        can_run_again: true,
        ..Default::default()
    };
    for runs_again in [true, false] {
        let item = RowItem {
            role: MessageRole::Assistant,
            retry_without_effort: true,
            runs_again,
            ..Default::default()
        };
        let offer = AnswerActions::of(&item, &flags, true, &l10n);
        assert_eq!(
            (
                offer.available.contains(&MessageAction::Regenerate),
                offer.available.contains(&MessageAction::RetryWithoutEffort),
                offer.regenerate_with,
            ),
            (runs_again, runs_again, runs_again)
        );
    }
}

/// A column of a finished comparison that failed is run again, the current one
/// from its error and another from the row under it too, unless its turn may
/// have done its work.
#[gpui_kit::test]
fn a_failed_column_is_run_again_unless_it_may_have_run(cx: &mut TestAppContext) {
    use crate::stores::chat::{ChatStore, CompareColumn, empty_block};
    cx.update(crate::views::test_globals);
    let daemon = crate::stores::rpc::fake::FakeDaemon::new();
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    let vcx = cx.add_empty_window();
    for (kind, again) in [
        ("failure.serverProblem", true),
        ("failure.hermesUnsure", false),
    ] {
        for failed in ["a1", "b1"] {
            let column = |id: &str| {
                let mut error = empty_block(MessageBlockKind::Error);
                error.r#type = Some(kind.into());
                CompareColumn {
                    answer_id: id.into(),
                    current: id == "a1",
                    blocks: if id == failed { vec![error] } else { vec![] },
                    ..Default::default()
                }
            };
            let item = RowItem {
                key: "a1".into(),
                role: MessageRole::Assistant,
                stored: true,
                columns: vec![column("a1"), column("b1")],
                // The message itself is the current column.
                runs_again: failed != "a1" || again,
                ..Default::default()
            };
            let mut flags = RowFlags {
                can_branch: true,
                can_run_again: true,
                ..Default::default()
            };
            flags.abilities.branch = true;
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let row = vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item.clone(), flags)));
            vcx.update(|_, cx| {
                row.update(cx, |r, cx| {
                    let layout = r.compare_layout(&item);
                    r.columns(&item, layout, None, cx);
                })
            });
            let columns = row.read_with(vcx, |r, _| r.compare.clone());
            for (id, view) in columns {
                let expected = id != failed || again;
                view.read_with(vcx, |c, _| {
                    let of = c.column_of.as_ref().unwrap();
                    assert_eq!(
                        (
                            crate::views::chat::actions::runs_again(&c.flags, c.item()),
                            ColumnOffer::of(&c.flags, c.item(), of).retries,
                        ),
                        (expected, expected && id == "b1"),
                        "{kind} in {failed}: {id}"
                    );
                });
            }
        }
    }
}

/// Retry in a column's error runs that column's answer: another than the
/// current one is not in the branch shown, so the chat moves to it first.
#[gpui_kit::test]
fn retry_in_another_columns_error_moves_the_chat_there_first(cx: &mut TestAppContext) {
    use conduit_protocol::methods;

    use crate::stores::chat::{ChatStore, CompareColumn, empty_block};
    cx.update(crate::views::test_globals);
    let mut flags = RowFlags {
        can_branch: true,
        can_run_again: true,
        ..Default::default()
    };
    flags.abilities.branch = true;
    for (at, id, moves) in [(0, "a1", false), (1, "b1", true)] {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        daemon.on::<methods::ChatsSetCurrent>(|_| Ok(serde_json::json!({})));
        let moving = daemon.hold::<methods::ChatsSetCurrent>();
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        let column = |id: &str| CompareColumn {
            answer_id: id.into(),
            current: id == "a1",
            blocks: vec![empty_block(MessageBlockKind::Error)],
            ..Default::default()
        };
        let item = RowItem {
            key: "a1".into(),
            role: MessageRole::Assistant,
            stored: true,
            runs_again: true,
            columns: vec![column("a1"), column("b1")],
            ..Default::default()
        };
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let vcx = cx.add_empty_window();
        let row =
            vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item.clone(), flags.clone())));
        vcx.update(|_, cx| {
            row.update(cx, |r, cx| {
                let layout = r.compare_layout(&item);
                r.columns(&item, layout, None, cx);
            })
        });
        let failed = row.read_with(vcx, |r, _| r.compare[at].1.clone());
        let retry = failed.read_with(vcx, |c, _| c.run_again().expect("Retry"));
        vcx.update(|window, cx| retry(window, cx));
        vcx.run_until_parked();

        let asked = || {
            let ids = |calls: Vec<serde_json::Value>| -> Vec<String> {
                let id = |c: &serde_json::Value| c["messageId"].as_str().unwrap().to_string();
                calls.iter().map(id).collect()
            };
            (
                ids(daemon.calls::<methods::ChatsSetCurrent>()),
                ids(daemon.calls::<methods::TurnsRegenerate>()),
            )
        };
        let one = vec![id.to_string()];
        if moves {
            assert_eq!(asked(), (one.clone(), vec![]), "before the chat moved");
            moving.release();
            vcx.run_until_parked();
            assert_eq!(asked(), (one.clone(), one));
        } else {
            assert_eq!(asked(), (vec![], one));
        }
    }
}

/// The suggestions a row offers, as the core's `assistantFollowUpsView` has
/// it. The daemon trims them and sends three at most, as here. The desktop
/// makes room for them (`shown`) only where it offers some.
#[test]
fn the_core_shared_follow_up_cases() {
    let results = cases("transcript/follow_ups.json")
        .iter()
        .map(|case| {
            let f = case.take(&["input", "expected"]);
            let input = f["input"].as_object().unwrap();
            let mut block = empty_block(MessageBlockKind::FollowUps);
            block.follow_ups = Some(
                strings_at(input, "followUps")
                    .iter()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .take(3)
                    .collect(),
            );
            let item = RowItem {
                last_answer: bool_at(input, "rowShowsFollowUps", false),
                streaming: !bool_at(input, "responseCompleted", false),
                blocks: vec![block],
                ..Default::default()
            };
            let flags = RowFlags {
                can_follow_up: !bool_at(input, "readOnly", false),
                ..Default::default()
            };
            let offered = offered_by(&item, &flags)
                .filter(|_| offers_follow_ups(&item, bool_at(input, "footerShown", false)))
                .map(|offered| match offered {
                    Offered::Suggestions(items) => items,
                    Offered::Answers(_) => panic!("nothing is asked"),
                });
            let expected = f["expected"].as_object().unwrap();
            let room = same(offered.is_some(), bool_at(expected, "shown", false));
            let want = strings_at(expected, "offered");
            assert_eq!(offered.unwrap_or_default(), want, "{:?}", case.name);
            (case.name.clone(), room)
        })
        .collect();
    verdict("transcript/follow_ups.json", results, FOLLOW_UP_DIFFERENCES);
}

/// Cases on which the desktop differs from the core, on purpose.
const FOLLOW_UP_DIFFERENCES: &[(&str, &str)] = &[
    (
        "kept odd case: a read-only chat makes room for suggestions but offers none",
        "the desktop leaves no empty room",
    ),
    (
        "kept odd case: only blank suggestions make room but offer none",
        "the desktop leaves no empty room",
    ),
];

/// When a running answer says that it waits, as the core's
/// `assistantShowsThinkingLabel` has it. The answer comes as the daemon sends
/// it: a hidden status line not at all.
#[test]
fn the_core_shared_thinking_label_cases() {
    let results = cases("transcript/thinking_label.json")
        .iter()
        .map(|case| {
            let f = case.take(&["message", "hasStreamedContent", "expected"]);
            let message = f["message"].as_object().unwrap();
            let count = |field: &str| message.get(field).and_then(|n| n.as_u64()).unwrap_or(0);
            let streamed = bool_at(f, "hasStreamedContent", false);
            let mut text = empty_block(MessageBlockKind::Text);
            text.markdown = Some(if streamed {
                "Sure,".into()
            } else {
                str_at(message, "content").unwrap().to_string()
            });
            let mut blocks = vec![text];
            let lines = message.get("statusHistory").and_then(|s| s.as_array());
            let visible = |l: &serde_json::Value| l["hidden"].as_bool() != Some(true);
            if lines.is_some_and(|l| l.iter().any(visible)) {
                let mut status = empty_block(MessageBlockKind::Status);
                status.summary = Some("Reading the tide table".into());
                blocks.push(status);
            }
            if count("fileCount") > 0 {
                let mut files = empty_block(MessageBlockKind::Files);
                files.files = Some(vec![
                    serde_json::from_value(serde_json::json!({"name": "Tides.png"})).unwrap(),
                ]);
                blocks.push(files);
            }
            if count("codeExecutionCount") > 0 {
                blocks.push(empty_block(MessageBlockKind::CodeInterpreter));
            }
            (
                case.name.clone(),
                same(
                    nothing_to_show(&blocks, |_| None),
                    bool_at(f, "expected", false),
                ),
            )
        })
        .collect();
    verdict("transcript/thinking_label.json", results, &[]);
}

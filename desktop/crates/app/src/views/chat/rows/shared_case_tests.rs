//! The core's shared gate cases for a row (moved whole from `rows.rs`).

use gpui_kit::TestAppContext;

use super::*;
use crate::shared_cases::{bool_at, cases_at, same, str_at, verdict};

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

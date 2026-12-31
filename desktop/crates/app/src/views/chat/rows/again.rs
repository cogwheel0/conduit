//! Retry in the error of an answer that failed.

use std::rc::Rc;

use conduit_protocol::MessageBlockDto;
use gpui_kit::App;

use super::{AssistantRow, ColumnOf, ColumnOffer, RowFlags, column_row};
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::RowItem;
use crate::views::chat::error_words::error_text;
use crate::views::chat::hermes_blocks::Run;
use crate::views::chat::transcript::Transcript;

impl AssistantRow {
    /// What Retry in this row's error does, if the answer may be run again now.
    /// An answer in another column than the current one is not in the branch
    /// the chat shows: as Regenerate under that column, it moves the chat there
    /// first.
    pub(in crate::views::chat) fn run_again(&self) -> Option<Run> {
        if !offers_retry(&self.flags, &self.item, self.column_of.as_ref()) || self.item.streaming {
            return None;
        }
        let (store, answer) = (self.host.store.clone(), self.item.key.clone());
        let column = self.column_of.as_ref().map(|of| of.message.clone());
        Some(Rc::new(move |_, cx| {
            let _ = store.update(cx, |s, cx| match &column {
                // Of the message itself, this runs it again where it is.
                Some(message) => s.regenerate_column(&answer, message, cx),
                None => s.regenerate_whole(&answer, None, cx),
            });
        }))
    }

    /// What the error `block` says of the server's `http` address.
    pub(in crate::views::chat) fn https_words(
        &self,
        block: &MessageBlockDto,
        cx: &App,
    ) -> Option<HttpsWords> {
        (!self.item.streaming)
            .then(|| https_words(block, &self.flags, &self.item, self.column_of.as_ref(), cx))
            .flatten()
    }
}

/// Whether the error of `item`, a row or the comparison column `of`, has Retry.
fn offers_retry(flags: &RowFlags, item: &RowItem, of: Option<&ColumnOf>) -> bool {
    match of.filter(|of| !of.current) {
        Some(of) => ColumnOffer::of(flags, item, of).retries,
        None => crate::views::chat::actions::runs_again(flags, item),
    }
}

/// What an answer that failed for its server's `http` address says.
#[derive(Clone, Debug, PartialEq)]
pub(in crate::views::chat) struct HttpsWords {
    pub text: String,
    /// Use https stands beside it, in place of Retry.
    pub offered: bool,
}

/// Where this account can follow up, Use https is offered as long as the `http`
/// address is in use. Once the `https` one is, nothing sends the person to
/// Settings any more: Retry stands there, or without one, as in a coding agent's
/// chat, the message is to be sent again. `item`, `flags` and `of` are those the
/// answer is drawn with.
fn https_words(
    block: &MessageBlockDto,
    flags: &RowFlags,
    item: &RowItem,
    of: Option<&ColumnOf>,
    cx: &App,
) -> Option<HttpsWords> {
    if block.r#type.as_deref() != Some("failure.httpsOnly") {
        return None;
    }
    let l10n = cx.l10n();
    let writes = flags.can_follow_up;
    let offered = writes && super::queued::https_can_help(cx);
    if !offered && !super::queued::https_in_use(cx) {
        return None;
    }
    let text = match (offers_retry(flags, item, of) || !writes, offered) {
        (true, _) => l10n.queued_needs_https(),
        (false, true) => l10n.desktop_https_then_send_again(),
        (false, false) => l10n.desktop_https_now_send_again(),
    };
    Some(HttpsWords { text, offered })
}

/// What screen readers hear of an answer that just failed with `error`: what its
/// row in `transcript`, or its column there, says.
pub fn failed_words(error: &MessageBlockDto, transcript: &Transcript, cx: &App) -> String {
    let flags = transcript.flags(cx);
    let store = transcript.store.read(cx);
    (store.rows().iter().rev())
        .filter_map(|row| store.item(*row))
        .find_map(|item| {
            if item.columns.len() < 2 {
                return (item.blocks.contains(error))
                    .then(|| https_words(error, &flags, &item, None, cx));
            }
            let col = item.columns.iter().find(|c| c.blocks.contains(error))?;
            let (row, flags, of) = column_row(&item, col, &flags);
            Some(https_words(error, &flags, &row, Some(&of), cx))
        })
        .flatten()
        .map_or_else(|| error_text(error, cx.l10n()), |words| words.text)
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{Event, SendTurnAccepted, TurnFailed, methods};
    use gpui_kit::{AppContext as _, Entity, TestAppContext, VisualTestContext};

    use super::super::{RowHost, RowSink, queued};
    use super::*;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::chat::{ChatStore, PendingMessage, Row};
    use crate::stores::rpc::fake::FakeDaemon;

    /// An answer of several messages is run again whole, from its first one,
    /// whichever of them failed and however the error offers it. A report the
    /// server wrote in between stays: only the reply to it is run again.
    #[gpui_kit::test]
    fn retry_in_any_part_runs_the_whole_answer_again(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        for (failed, action, model, report_under, from) in [
            ("a3", None, None, None, "a1"),
            ("a2", None, None, None, "a1"),
            ("a3", Some("retry"), None, None, "a1"),
            ("a3", Some("switchModel"), Some("other"), None, "a1"),
            ("a3", None, None, Some("a2"), "a3"),
            ("a3", None, None, Some("a1"), "a2"),
            ("a2", None, None, Some("a2"), "a1"),
        ] {
            let daemon = FakeDaemon::new();
            let error = serde_json::json!({
                "kind": "error",
                "type": "failure.serverProblem",
                "hermesError": action.map(|a| serde_json::json!({
                    "kind": "server",
                    "actions": [a],
                    "switchTo": {"modelId": "other", "label": "Other"},
                })),
            });
            let part = |id: &str| {
                let mut part = serde_json::json!({
                    "id": id, "role": "assistant", "content": "", "timestampMs": 2,
                    "blocks": if id == failed { vec![error.clone()] } else { vec![] },
                });
                if id == failed && id != from {
                    part["regenerateFrom"] = from.into();
                }
                if id == "a3" {
                    part["answerParts"] = serde_json::json!(["a1", "a2", "a3"]);
                }
                part
            };
            daemon.on::<methods::ChatsGet>({
                let mut messages = vec![serde_json::json!(
                    {"id": "u1", "role": "user", "content": "Plot the tide.", "timestampMs": 1}
                )];
                for id in ["a1", "a2", "a3"] {
                    messages.push(part(id));
                    if report_under == Some(id) {
                        messages.push(serde_json::json!({
                            "id": "s1", "role": "user", "content": "", "timestampMs": 2,
                            "serverWritten": "subagent",
                        }));
                    }
                }
                move |_| {
                    Ok(serde_json::json!({"chat": {
                        "summary": {"id": "c1", "title": "Tide", "updatedAtMs": 1,
                            "pinned": false, "archived": false, "tags": [], "shared": false,
                            "readOnly": false},
                        "messages": messages,
                        "readOnly": false
                    }}))
                }
            });
            let rpc = daemon.rpc();
            let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
            let vcx = cx.add_empty_window();
            vcx.run_until_parked();
            let item = store.read_with(vcx, |s, _| {
                let at = s.messages().iter().position(|m| m.id == failed);
                s.item(Row::Stored(at.unwrap())).unwrap()
            });
            let flags = RowFlags {
                can_branch: true,
                can_run_again: true,
                ..Default::default()
            };
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let hermes = item.blocks[0].hermes_error.clone();
            let row = vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item, flags)));
            let run = row.read_with(vcx, |r, cx| match hermes {
                Some(error) => {
                    r.hermes_error_action(&error, failed, cx.l10n(), cx)
                        .unwrap()
                        .1
                }
                None => r.run_again().unwrap(),
            });
            vcx.update(|window, cx| run(window, cx));
            vcx.run_until_parked();
            let asked = daemon.calls::<methods::TurnsRegenerate>();
            assert_eq!(asked.len(), 1);
            assert_eq!(
                asked[0]["messageId"], from,
                "{failed} {action:?} {report_under:?}"
            );
            assert_eq!(asked[0]["model"].as_str(), model);
        }
    }

    /// A chat of an account at `url`, whose one answer failed with `failure`: its
    /// `own`, a `temporary` one, or one it can only `read`. In a comparison, the
    /// answer the chat goes on from (`column`) or the `other column`'s.
    fn failed(
        cx: &mut TestAppContext,
        url: &'static str,
        failure: &'static str,
        chat: &'static str,
    ) -> (FakeDaemon, Stores, Entity<ChatStore>, tempfile::TempDir) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsGet>(move |_| {
            let error = serde_json::json!([{"kind": "error", "type": failure}]);
            let mut answer = serde_json::json!(
                {"id": "a1", "role": "assistant", "content": "", "timestampMs": 2});
            if chat != "other column" {
                answer["blocks"] = error.clone();
            }
            if chat.ends_with("column") {
                answer["comparison"] = serde_json::json!([
                    {"index": 0, "answerIds": ["a1"], "model": "m"},
                    {"index": 1, "answerIds": ["b1"], "model": "n"}]);
                answer["versions"] = serde_json::json!([
                    {"id": "b1", "content": "", "timestampMs": 2, "model": "n", "slot": 1,
                     "blocks": if chat == "column" { serde_json::json!([]) } else { error }}]);
            }
            Ok(serde_json::json!({"chat": {
                "summary": {"id": "c1", "title": "Tide", "updatedAtMs": 1},
                "readOnly": chat == "read",
                "messages": [
                    {"id": "u1", "role": "user", "content": "Low?", "timestampMs": 1},
                    answer,
                ],
            }}))
        });
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx);
            crate::install_state_for_test(stores.clone(), cx);
            stores
        });
        let mut on = account("a", "Avery", true, true);
        on.connection.url = url.into();
        stores
            .accounts
            .update(cx, |a, cx| a.adopt(list(vec![on]), cx));
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        // As the pane does with the chat a message has just started, whose
        // answer then fails.
        store.update(cx, |s, cx| {
            let accepted = SendTurnAccepted {
                chat_id: "c1".into(),
                user_message_id: "u1".into(),
                assistant_message_id: "a1".into(),
            };
            let temporary = chat == "temporary";
            s.started(PendingMessage::new("Low?"), &accepted, temporary, cx);
            s.on_event(
                &Event::TurnFailed(TurnFailed {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    code: "connection.offline".into(),
                    args: [("type".to_string(), failure.to_string())].into(),
                    partial_text: String::new(),
                }),
                cx,
            );
        });
        cx.run_until_parked();
        (daemon, stores, store, temp)
    }

    /// Use https stands where the server's `http` address is why, only while that
    /// is in use, and not in a chat that is only read. What it says depends on
    /// whether the answer can be asked for again there. Once the `https` address is
    /// in use, nothing names Settings. Screen readers hear what is shown.
    #[gpui_kit::test]
    fn an_answer_that_failed_for_http_offers_https(cx: &mut TestAppContext) {
        let l10n = crate::l10n::L10n::new("en");
        let says = |text: String, offered| Some(HttpsWords { text, offered });
        let moves = says(l10n.queued_needs_https(), true);
        let sends = says(l10n.desktop_https_then_send_again(), true);
        let moved = says(l10n.queued_needs_https(), false);
        let sends_now = says(l10n.desktop_https_now_send_again(), false);
        for (url, failure, chat, offered) in [
            (
                "http://chat.example",
                "failure.httpsOnly",
                "own",
                moves.clone(),
            ),
            (
                "http://chat.example",
                "failure.httpsOnly",
                "temporary",
                moves.clone(),
            ),
            ("http://chat.example", "failure.httpsOnly", "agent", sends),
            ("http://chat.example", "failure.httpsOnly", "read", None),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "own",
                moved.clone(),
            ),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "temporary",
                moved.clone(),
            ),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "agent",
                sends_now,
            ),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "read",
                moved.clone(),
            ),
            ("http://chat.example", "failure.httpsOnly", "column", None),
            (
                "http://chat.example",
                "failure.httpsOnly",
                "other column",
                None,
            ),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "column",
                moved.clone(),
            ),
            (
                "https://chat.example",
                "failure.httpsOnly",
                "other column",
                moved,
            ),
            ("http://chat.example", "failure.unreachable", "own", None),
        ] {
            let (_daemon, _stores, store, _temp) = failed(cx, url, failure, chat);
            let vcx = cx.add_empty_window();
            let item = store.read_with(vcx, |s, _| {
                assert!(!s.is_streaming(), "{chat}");
                s.item(*s.rows().last().unwrap()).unwrap()
            });
            let at = usize::from(chat == "other column");
            let block = match item.columns.get(at) {
                Some(col) => col.blocks[0].clone(),
                None => item.blocks[0].clone(),
            };
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            // The flags every row of the window has.
            let transcript =
                vcx.update(|_, cx| cx.new(|cx| Transcript::new(store.clone(), host.clone(), cx)));
            let mut flags = transcript.read_with(vcx, |t, cx| t.flags(cx));
            flags.agent_chat = chat == "agent";
            if !flags.agent_chat {
                let heard = transcript.read_with(vcx, |t, cx| failed_words(&block, t, cx));
                let shown = offered.as_ref().map(|words| words.text.clone());
                assert_eq!(
                    heard,
                    shown.unwrap_or_else(|| error_text(&block, &l10n)),
                    "{url} {failure} {chat}"
                );
            }
            let drawn = item.clone();
            let mut row = vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item, flags)));
            if chat.ends_with("column") {
                row = row.update(vcx, |r, cx| {
                    let _ = r.columns(&drawn, (false, 0), None, cx);
                    r.compare[at].1.clone()
                });
            }
            row.read_with(vcx, |r, cx| {
                assert_eq!(r.https_words(&block, cx), offered, "{url} {failure} {chat}");
                if !chat.ends_with("column") {
                    let again = ["own", "temporary"].contains(&chat);
                    assert_eq!(r.run_again().is_some(), again, "{chat}");
                }
            });
        }
    }

    /// Pressed, Use https is busy until the accounts say that the address is
    /// another, however long that takes: it can't be pressed for the old one again.
    /// Then the row offers and says what is so now. Where the accounts couldn't be
    /// read, it can be pressed again, which asks for them anew.
    #[gpui_kit::test]
    fn a_failed_answer_follows_the_address(cx: &mut TestAppContext) {
        let l10n = crate::l10n::L10n::new("en");
        for chat in ["own", "temporary"] {
            let (daemon, stores, store, _temp) =
                failed(cx, "http://chat.example", "failure.httpsOnly", chat);
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let (shown, weak) = (store.clone(), store.downgrade());
            let (_, vcx) = cx.add_window_view(move |_, cx| Transcript::new(shown, host, cx));
            crate::views::test_nodes(vcx);
            // As it was drawn last: nothing here draws it.
            let has = |vcx: &mut VisualTestContext, role: &str, label: &str| {
                let tree = vcx.update(|window, _| window.debug_a11y_tree_json());
                let tree: serde_json::Value = serde_json::from_str(&tree.unwrap()).unwrap();
                tree["nodes"]
                    .as_object()
                    .unwrap()
                    .values()
                    .any(|n| n["aria"]["role"] == role && n["aria"]["label"] == label)
            };
            let (use_https, retry) = (l10n.server_https_offer_accept(), l10n.retry());
            assert!(has(vcx, "Button", &use_https), "{chat}");

            daemon.returns::<methods::ServersUseHttps>(
                serde_json::from_value(serde_json::json!({"outcome": "done"})).unwrap(),
            );
            let mut on = account("a", "Avery", true, true);
            on.connection.url = "https://chat.example".into();
            daemon.returns::<methods::AccountsList>(list(vec![on]));
            let held = daemon.hold::<methods::AccountsList>();
            daemon.once::<methods::AccountsList>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "slow",
            )));
            vcx.update(|window, cx| queued::start(&weak, window, cx));
            vcx.run_until_parked();
            assert!(vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");
            held.release();
            vcx.run_until_parked();
            assert!(!vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");

            // Another account in use ends the wait, too, at an `http` address of its
            // own as well.
            let held = daemon.hold::<methods::AccountsList>();
            vcx.update(|window, cx| queued::start(&weak, window, cx));
            vcx.run_until_parked();
            assert!(vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");
            let use_account = |id: &str, name: &str, vcx: &mut VisualTestContext| {
                let mut on = account(id, name, true, true);
                on.connection.url = "http://chat.example".into();
                (stores.accounts).update(vcx, |a, cx| a.adopt(list(vec![on]), cx));
                vcx.run_until_parked();
            };
            use_account("b", "Blake", vcx);
            assert!(!vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");
            held.release();
            vcx.run_until_parked();
            use_account("a", "Avery", vcx);

            let held = daemon.hold::<methods::AccountsList>();
            vcx.update(|window, cx| queued::start(&weak, window, cx));
            vcx.run_until_parked();
            assert!(has(vcx, "Button", &use_https), "{chat}");
            assert!(vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");

            held.release();
            vcx.run_until_parked();
            assert!(!has(vcx, "Button", &use_https), "{chat}");
            assert!(has(vcx, "Button", &retry), "{chat}");
            assert!(has(vcx, "Alert", &l10n.queued_needs_https()), "{chat}");
            assert!(!vcx.update(|_, cx| queued::moving(&weak, cx)), "{chat}");
        }
    }
}

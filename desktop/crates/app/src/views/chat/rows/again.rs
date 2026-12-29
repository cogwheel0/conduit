//! Retry in the error of an answer that failed.

use std::rc::Rc;

use conduit_protocol::MessageBlockDto;
use gpui_kit::App;

use super::{AssistantRow, ColumnOffer};
use crate::views::chat::hermes_blocks::Run;

impl AssistantRow {
    /// What Retry in this row's error does, if the answer may be run again now.
    /// An answer in another column than the current one is not in the branch
    /// the chat shows: as Regenerate under that column, it moves the chat there
    /// first.
    pub(in crate::views::chat) fn run_again(&self) -> Option<Run> {
        let other = self.column_of.as_ref().filter(|of| !of.current);
        let offered = match other {
            Some(of) => ColumnOffer::of(&self.flags, &self.item, of).retries,
            None => crate::views::chat::actions::runs_again(&self.flags, &self.item),
        };
        if !offered || self.item.streaming {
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

    /// Whether the error `block` offers Use https: its server's `http` address is
    /// why, that is in use still, and the answer can be asked for again after it.
    pub(in crate::views::chat) fn uses_https(&self, block: &MessageBlockDto, cx: &App) -> bool {
        block.r#type.as_deref() == Some("failure.httpsOnly")
            && self.run_again().is_some()
            && super::queued::https_can_help(cx)
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::super::{RowFlags, RowHost, RowSink};
    use super::*;
    use crate::l10n::ActiveL10n as _;
    use crate::stores::chat::{ChatStore, Row};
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

    /// Use https stands where the server's `http` address is why, only while that
    /// is in use, and where the answer may be asked for again.
    #[gpui_kit::test]
    fn an_answer_that_failed_for_http_offers_https(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};
        for (url, failure, again, offered) in [
            ("http://chat.example", "failure.httpsOnly", true, true),
            ("https://chat.example", "failure.httpsOnly", true, false),
            ("http://chat.example", "failure.unreachable", true, false),
            ("http://chat.example", "failure.httpsOnly", false, false),
        ] {
            let daemon = FakeDaemon::new();
            daemon.on::<methods::ChatsGet>(move |_| {
                Ok(serde_json::json!({"chat": {
                    "summary": {"id": "c1", "title": "Tide", "updatedAtMs": 1},
                    "messages": [
                        {"id": "u1", "role": "user", "content": "Low?", "timestampMs": 1},
                        {"id": "a1", "role": "assistant", "content": "", "timestampMs": 2,
                         "blocks": [{"kind": "error", "type": failure}]},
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
            let vcx = cx.add_empty_window();
            vcx.run_until_parked();
            let item = store.read_with(vcx, |s, _| s.item(Row::Stored(1)).unwrap());
            let block = item.blocks[0].clone();
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let flags = RowFlags {
                can_branch: again,
                ..Default::default()
            };
            let row = vcx.update(|_, cx| cx.new(|_| AssistantRow::new(host, item, flags)));
            row.read_with(vcx, |r, cx| {
                assert_eq!(r.uses_https(&block, cx), offered, "{url} {failure} {again}")
            });
        }
    }
}

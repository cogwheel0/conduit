//! An account that may only have temporary chats
//! (`Capabilities.temporaryChatsOnly`).

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::views::chat::composer::PlusRow;

mod while_saved;

fn rule(on: bool, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            temporary_chats_only: on,
            ..Default::default()
        });
        cx.notify();
    });
    vcx.run_until_parked();
}

fn is_temporary(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, cx| {
        let shown = p.composer.read(cx).temporary;
        if p.chat.is_none() {
            let kept = p.composer_store.read(cx).is_temporary();
            assert_eq!(shown, kept, "the switch shows what the chat is");
        }
        shown
    })
}

fn new_chat(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
}

fn drafts(daemon: &FakeDaemon) {
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": ""})));
    daemon.on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"]})));
}

fn offers_compare(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> bool {
    pane.update_in(vcx, |p, window, cx| {
        let compare = cx.l10n().chat_compare_models_action();
        p.composer
            .read(cx)
            .plus_rows(window, cx)
            .iter()
            .any(|r| matches!(r, PlusRow::Item { label, .. } if label.contains(&compare)))
    })
}

fn attached(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
    let mut names = attachment_names(pane, vcx);
    pane.read_with(vcx, |p, cx| {
        let knowledge = &p.composer_store.read(cx).knowledge;
        names.extend(knowledge.iter().map(|k| k.name.clone()));
    });
    names
}

/// The rule can come while a new chat is written in: it is temporary from
/// then on, whatever its switch is asked, keeps what was written and attached,
/// offers no Compare, and goes out temporary. Once the rule ends, its switch
/// is the user's, and all of it is free again once they turn it off.
#[gpui_kit::test]
fn its_new_chat_is_temporary_and_stays_so(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "compareModels": true,
            "comparedAnswer": true,
            "context": true,
            "attachmentRoute": {"destination": "openWebUi"},
        }))
    });
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
    });
    new_chat(&stores, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("Which beans first?", window, cx));
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("beds.md")], cx);
            s.knowledge = vec![
                serde_json::from_value(serde_json::json!({"id": "k1", "name": "Garden"})).unwrap(),
            ];
        });
    });
    wait_past_saves(vcx);
    assert!(!is_temporary(&pane, vcx));
    assert!(offers_compare(&pane, vcx));

    rule(true, &stores, vcx);
    assert!(is_temporary(&pane, vcx));
    assert_eq!(text_of(&pane, vcx), "Which beans first?");
    assert_eq!(attached(&pane, vcx), ["beds.md", "Garden"]);
    assert_eq!(
        saves(&daemon).last().map(String::as_str),
        Some("Which beans first?")
    );
    assert!(!offers_compare(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(is_temporary(&pane, vcx), "the switch turned it off");

    // Begun under it, it is not saved for the rule's end alone.
    rule(false, &stores, vcx);
    assert!(is_temporary(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(!is_temporary(&pane, vcx));
    assert_eq!(text_of(&pane, vcx), "Which beans first?");
    assert_eq!(attached(&pane, vcx), ["beds.md", "Garden"]);

    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(is_temporary(&pane, vcx), "the next new chat is not");
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans first?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["temporary"], true);
    assert_eq!(sent[0]["fileIds"], serde_json::json!(["file-beds.md"]));
    assert_eq!(sent[0]["knowledge"][0]["id"], "k1");
}

/// A Hermes agent's chats are not that server's, and Hermes keeps each.
#[gpui_kit::test]
fn a_hermes_agents_new_chat_stays_free(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(serde_json::json!({
            "models": [{"id": "hermes:agent:a", "name": "Agent"}],
            "selectedId": "hermes:agent:a",
        }))
    });
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(!is_temporary(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(!is_temporary(&pane, vcx));
}

/// Save Chat is offered for a temporary chat only where the server would keep
/// it; a stored chat goes on as it is.
#[gpui_kit::test]
fn its_temporary_chat_cannot_be_saved(cx: &mut TestAppContext) {
    for (only, temporary, saveable) in [
        (false, true, true),
        (true, true, false),
        (true, false, false),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let mut chat = chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
        ]));
        if let Some(d) = chat.chat.as_mut() {
            d.temporary = temporary;
        }
        daemon.returns::<methods::ChatsGet>(chat);
        rule(only, &stores, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        assert_eq!(
            pane.read_with(vcx, |p, cx| p.can_save_temporary(cx)),
            saveable,
            "only temporary: {only}, this one temporary: {temporary}"
        );
        assert!(!is_temporary(&pane, vcx));
    }
}

/// The saved chat opens where the temporary one still shows; a chat opened
/// while the server made it stays.
#[gpui_kit::test]
fn a_saved_chat_opens_only_where_it_still_shows(cx: &mut TestAppContext) {
    for (opened, shown) in [(None, "server-1"), (Some("chat-b"), "chat-b")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let mut chat = chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
        ]));
        if let Some(d) = chat.chat.as_mut() {
            d.temporary = true;
        }
        daemon.returns::<methods::ChatsGet>(chat);
        daemon.on::<methods::ChatsSaveTemporary>(|_| Ok(serde_json::json!({"chatId": "server-1"})));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let made = daemon.hold_one::<methods::ChatsSaveTemporary>(0);
        pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
        vcx.run_until_parked();
        if let Some(id) = opened {
            stores.navigation.update(vcx, |n, cx| n.open(id, cx));
            vcx.run_until_parked();
        }
        made.release();
        vcx.run_until_parked();
        let selected = stores
            .navigation
            .read_with(vcx, |n, _| n.selected_chat().map(str::to_string));
        assert_eq!(selected.as_deref(), Some(shown));
    }
}

/// Save Chat changes nothing in the box, however the temporary chat was begun
/// and whichever says so first, the event or the answer. Its words are stored
/// in the saved chat from then on, and never were before.
#[gpui_kit::test]
fn a_saved_chat_keeps_its_box(cx: &mut TestAppContext) {
    for begun in ["asked", "switched", "reopened"] {
        for event_first in [true, false] {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": ""})));
            daemon.on::<methods::DraftsSave>(|p| {
                let stored = p["chatId"] == "server-1";
                Ok(serde_json::json!({"text": p["text"], "stored": stored}))
            });
            daemon.on::<methods::ChatsGet>(|p| {
                let mut chat = chat_a(serde_json::json!([
                    {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                    {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
                ]));
                let detail = chat.chat.as_mut().unwrap();
                detail.summary.id = p["id"].as_str().unwrap().to_string();
                detail.temporary = p["id"] == "local:t1";
                Ok(serde_json::to_value(chat).unwrap())
            });
            daemon.on::<methods::TurnsSend>(|_| {
                Ok(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "u1", "assistantMessageId": "a1"
                }))
            });
            daemon.on::<methods::ChatsSaveTemporary>(|_| {
                Ok(serde_json::json!({"chatId": "server-1"}))
            });
            if begun == "reopened" {
                stores
                    .navigation
                    .update(vcx, |n, cx| n.open("local:t1", cx));
            } else {
                stores
                    .navigation
                    .update(vcx, |n, cx| n.new_chat(begun == "asked", cx));
                vcx.run_until_parked();
                if begun == "switched" {
                    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
                    vcx.run_until_parked();
                }
                pane.update_in(vcx, |p, window, cx| {
                    p.send_text("Which beans first?".into(), vec![], window, cx)
                });
            }
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("And the north bed?", window, cx));
                p.composer_store.update(cx, |s, cx| {
                    s.adopt_attachments(vec![uploaded("beds.md")], cx);
                    s.knowledge = vec![
                        serde_json::from_value(serde_json::json!({"id": "k1", "name": "Garden"}))
                            .unwrap(),
                    ];
                    s.context = vec![
                        serde_json::from_value(serde_json::json!({
                            "id": "p1", "kind": "web", "name": "Sowing calendar",
                            "url": "https://garden.example.test/calendar",
                            "content": "Sow in May.",
                        }))
                        .unwrap(),
                    ];
                });
            });
            wait_past_saves(vcx);

            let case = format!("{begun}, event first: {event_first}");
            let made = daemon.hold_one::<methods::ChatsSaveTemporary>(0);
            pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
            vcx.run_until_parked();
            let remap = |vcx: &mut VisualTestContext| {
                vcx.update(|_, cx| stores.on_route_remap("local:t1".into(), "server-1".into(), cx));
                vcx.run_until_parked();
            };
            if event_first {
                remap(vcx);
            }
            made.release();
            vcx.run_until_parked();
            if !event_first {
                remap(vcx);
            }

            let stored = |daemon: &FakeDaemon| -> Vec<String> {
                daemon
                    .calls::<methods::DraftsSave>()
                    .iter()
                    .filter(|c| c["chatId"] == "server-1")
                    .map(|c| c["text"].as_str().unwrap().to_string())
                    .collect()
            };
            assert_eq!(text_of(&pane, vcx), "And the north bed?", "{case}");
            assert_eq!(attached(&pane, vcx), ["beds.md", "Garden"], "{case}");
            let pages = pane.read_with(vcx, |p, cx| {
                let context = &p.composer_store.read(cx).context;
                context.iter().map(|c| c.name.clone()).collect::<Vec<_>>()
            });
            assert_eq!(pages, ["Sowing calendar"], "{case}");
            // With the save, not once the typing has paused.
            assert_eq!(stored(&daemon), ["And the north bed?"], "{case}");
            wait_past_saves(vcx);
            assert_eq!(stored(&daemon), ["And the north bed?"], "{case}");
            assert!(!is_temporary(&pane, vcx), "{case}");

            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("And the south bed?", window, cx));
            });
            wait_past_saves(vcx);
            assert_eq!(
                stored(&daemon),
                ["And the north bed?", "And the south bed?"],
                "{case}"
            );

            // The next temporary chat is its own: empty, and stored nowhere.
            let before = saves(&daemon).len();
            stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "", "{case}");
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("Only between us", window, cx));
            });
            wait_past_saves(vcx);
            assert_eq!(saves(&daemon).len(), before, "{case}");
        }
    }
}

/// A temporary chat's box is that chat's from its first message: it shows the
/// chat's model, not the one the next temporary chat would start with, and
/// a file added for that model is sent as it is once the chat is saved,
/// on its way at the save or not.
#[gpui_kit::test]
fn a_temporary_chats_box_asks_for_its_own_model(cx: &mut TestAppContext) {
    use crate::stores::composer::UploadTo;
    use conduit_protocol::UploadedFile;
    for begun in ["asked", "switched", "reopened"] {
        for on_its_way in [false, true] {
            let case = format!("{begun}, on its way: {on_its_way}");
            let (daemon, stores, pane, vcx) = bench(cx);
            drafts(&daemon);
            daemon.on::<methods::ModelsList>(|p| {
                let new_chat = p["chatId"].is_null();
                Ok(serde_json::json!({
                    "models": [
                        {"id": "k", "name": "Kestrel"},
                        {"id": "direct:p1:tern", "name": "Tern"},
                    ],
                    "selectedId": if new_chat { "direct:p1:tern" } else { "k" },
                }))
            });
            daemon.on::<methods::ModelsSelect>(|p| {
                Ok(serde_json::json!({
                    "models": [{"id": p["id"], "name": "Picked"}], "selectedId": p["id"],
                }))
            });
            daemon.on::<methods::ComposerOptions>(|p| {
                let direct = p["modelId"] == "direct:p1:tern";
                let to = if direct { "device" } else { "openWebUi" };
                Ok(serde_json::json!({"attachmentRoute": {"destination": to}}))
            });
            daemon.on::<methods::ChatsGet>(|p| {
                let mut chat = chat_a(serde_json::json!([
                    {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                    {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
                ]));
                let detail = chat.chat.as_mut().unwrap();
                detail.summary.id = p["id"].as_str().unwrap().to_string();
                detail.temporary = p["id"] == "local:t1";
                Ok(serde_json::to_value(chat).unwrap())
            });
            daemon.on::<methods::TurnsSend>(|_| {
                Ok(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "u1", "assistantMessageId": "a1"
                }))
            });
            daemon.on::<methods::ChatsSaveTemporary>(|_| {
                Ok(serde_json::json!({"chatId": "server-1"}))
            });
            let went = Arc::new(Mutex::new(Vec::new()));
            let (arrive, arrived) = futures::channel::oneshot::channel::<()>();
            let arrived = Mutex::new(on_its_way.then_some(arrived));
            pane.update(vcx, |p, cx| {
                let went = went.clone();
                p.composer_store.update(cx, |s, _| {
                    s.upload_with_for_test(Arc::new(move |req| {
                        went.lock().unwrap().push(req.to);
                        let arrived = arrived.lock().unwrap().take();
                        Box::pin(async move {
                            if let Some(arrived) = arrived {
                                let _ = arrived.await;
                            }
                            Ok(UploadedFile {
                                id: "file-beds".into(),
                                name: "beds.txt".into(),
                                size: 1,
                                content_type: None,
                            })
                        })
                    }))
                });
            });

            if begun == "reopened" {
                stores
                    .navigation
                    .update(vcx, |n, cx| n.open("local:t1", cx));
            } else {
                stores
                    .navigation
                    .update(vcx, |n, cx| n.new_chat(begun == "asked", cx));
                vcx.run_until_parked();
                if begun == "switched" {
                    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
                    vcx.run_until_parked();
                }
                pane.update_in(vcx, |p, window, cx| {
                    p.send_text("Which beans first?".into(), vec![], window, cx)
                });
            }
            vcx.run_until_parked();
            let shown = |vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| {
                    let model = p.composer_store.read(cx).selected_model();
                    model.map(|m| m.id.clone())
                })
            };
            assert_eq!(shown(vcx).as_deref(), Some("k"), "{case}");

            let file = crate::temp_dir_kept_for_test().join("beds.txt");
            std::fs::write(&file, b"North bed: runner beans").unwrap();
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |s, cx| s.add_paths(&[file], cx))
            });
            wait_past_saves(vcx);
            pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
            vcx.run_until_parked();
            vcx.update(|_, cx| stores.on_route_remap("local:t1".into(), "server-1".into(), cx));
            vcx.run_until_parked();
            let _ = arrive.send(());
            wait_past_saves(vcx);
            assert_eq!(*went.lock().unwrap(), [UploadTo::OpenWebUi], "{case}");
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("And the north bed?".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::TurnsSend>();
            let last = sent.last().expect("a message");
            assert_eq!(last["chatId"], "server-1", "{case}");
            assert_eq!(last["model"], "k", "{case}");
            assert_eq!(last["fileIds"][0], "file-beds", "{case}: {last}");
        }
    }
}

/// A pick while the chat is still temporary is that chat's; the next temporary
/// chat's is its own again.
#[gpui_kit::test]
fn a_pick_in_a_temporary_chat_is_that_chats(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "local:t1", "userMessageId": "u1", "assistantMessageId": "a1"
        }))
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans first?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let pick = |vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |s, cx| s.select_model("k", cx))
        });
        vcx.run_until_parked();
        let picks = daemon.calls::<methods::ModelsSelect>();
        picks.last().expect("a pick")["chatId"].clone()
    };
    assert_eq!(pick(vcx), "local:t1");
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    assert!(pick(vcx).is_null(), "the next chat's pick went to the last");
}

/// The two kinds of new chat, each with its own pick, as the daemon keeps
/// them. A window that asks without end is refused.
fn picks_per_kind(daemon: &FakeDaemon, stored: &str, temporary: &str) -> Arc<AtomicUsize> {
    let picks = Arc::new(Mutex::new([stored.to_string(), temporary.to_string()]));
    let asked = Arc::new(AtomicUsize::new(0));
    let list = |picks: &[String; 2], temporary: bool, revision: usize| {
        serde_json::json!({
            "models": [
                {"id": "k", "name": "Kestrel"},
                {"id": "hermes:agent:a", "name": "Agent"},
            ],
            "selectedId": picks[usize::from(temporary)],
            "revision": revision,
        })
    };
    let count = {
        let asked = asked.clone();
        move || match asked.fetch_add(1, Ordering::SeqCst) {
            n if n < 60 => Ok(n),
            _ => Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::Timeout,
            )),
        }
    };
    daemon.on::<methods::ModelsList>({
        let (picks, count) = (picks.clone(), count.clone());
        move |q| {
            count()?;
            let temporary = q["temporary"] == true;
            Ok(list(&picks.lock().unwrap(), temporary, 0))
        }
    });
    daemon.on::<methods::ModelsSelect>(move |p| {
        let n = count()?;
        let temporary = p["temporary"] == true;
        let mut picks = picks.lock().unwrap();
        picks[usize::from(temporary)] = p["id"].as_str().unwrap().to_string();
        Ok(list(&picks, temporary, n + 1))
    });
    asked
}

/// A pick that ends the rule, or brings it back, goes along to the other kind
/// of new chat, whose own pick would undo it.
#[gpui_kit::test]
fn a_pick_settles_whichever_the_other_kind_of_chat_had(cx: &mut TestAppContext) {
    let agent = "hermes:agent:a";
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    let asked = picks_per_kind(&daemon, "k", "k");
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(is_temporary(&pane, vcx));
    for (model, temporary) in [(agent, false), ("k", true), (agent, false)] {
        let before = asked.load(Ordering::SeqCst);
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.select_model(model, cx))
        });
        vcx.run_until_parked();
        let calls = asked.load(Ordering::SeqCst) - before;
        assert!(calls < 10, "{model}: {calls} requests");
        assert_eq!(is_temporary(&pane, vcx), temporary, "{model}");
        pane.read_with(vcx, |p, cx| {
            let shown = p.composer_store.read(cx).selected_model().unwrap();
            assert_eq!(shown.id, model);
        });
    }
}

/// The two kinds hold different picks as a new chat opens, or as the rule
/// comes: it settles too.
#[gpui_kit::test]
fn a_new_chat_settles_whatever_the_two_kinds_have_picked(cx: &mut TestAppContext) {
    let agent = "hermes:agent:a";
    for (stored, temporary) in [("k", agent), (agent, "k")] {
        for opened_under_it in [true, false] {
            let (daemon, stores, pane, vcx) = bench(cx);
            drafts(&daemon);
            let asked = picks_per_kind(&daemon, stored, temporary);
            rule(opened_under_it, &stores, vcx);
            new_chat(&stores, vcx);
            rule(true, &stores, vcx);
            let calls = asked.load(Ordering::SeqCst);
            assert!(calls < 20, "{stored}, {temporary}: {calls} requests");
            let hermes = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).is_hermes());
            assert_eq!(is_temporary(&pane, vcx), !hermes);
        }
    }
}

/// The model that should go along is refused: nothing is asked again and
/// again, and only a Hermes agent's new chat is not temporary.
#[gpui_kit::test]
fn a_new_chat_settles_though_its_pick_is_refused(cx: &mut TestAppContext) {
    for (stored, temporary) in [("k", "hermes:agent:a"), ("hermes:agent:a", "k")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        let asked = picks_per_kind(&daemon, stored, temporary);
        daemon.on::<methods::ModelsSelect>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::InvalidParams,
            ))
        });
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        let calls = asked.load(Ordering::SeqCst);
        assert!(calls < 20, "{stored}, {temporary}: {calls} requests");
        let hermes = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).is_hermes());
        assert_eq!(is_temporary(&pane, vcx), !hermes);
    }
}

/// An `@` model answers the next message instead of the one picked: with a
/// Hermes agent named, the new chat is that agent's, and with another model
/// named over a picked agent it is the server's.
#[gpui_kit::test]
fn an_at_model_decides_whose_new_chat_it_is(cx: &mut TestAppContext) {
    let agent = "hermes:agent:a";
    for (picked, named) in [("k", agent), (agent, "k")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        let asked = picks_per_kind(&daemon, picked, picked);
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "c9", "userMessageId": "m1", "assistantMessageId": "a1"
            }))
        });
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        assert_eq!(is_temporary(&pane, vcx), picked == "k");
        pane.update_in(vcx, |p, window, cx| {
            p.composer
                .update(cx, |c, cx| c.set_text("Which beans first?", window, cx))
        });
        let name = |model: Option<&str>, vcx: &mut VisualTestContext| {
            let model = model.map(|id| {
                serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap()
            });
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.set_mention(model, cx))
            });
            vcx.run_until_parked();
        };
        name(Some(named), vcx);
        assert_eq!(is_temporary(&pane, vcx), named == "k", "{named} named");
        assert_eq!(text_of(&pane, vcx), "Which beans first?");
        name(None, vcx);
        assert_eq!(is_temporary(&pane, vcx), picked == "k", "none named");
        name(Some(named), vcx);
        assert!(asked.load(Ordering::SeqCst) < 40);

        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Which beans first?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["model"], named);
        assert_eq!(sent[0]["temporary"], named == "k");
    }
}

/// A new chat in folder `f1`, whose own model is `own` (none: ""), typed in,
/// with a mention.
fn typed_in_a_folder(
    own: &'static str,
    daemon: &FakeDaemon,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) {
    daemon.on::<methods::FoldersDraftModel>(move |_| {
        let ids: Vec<&str> = [own].into_iter().filter(|id| !id.is_empty()).collect();
        Ok(serde_json::json!({"modelIds": ids}))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
    vcx.run_until_parked();
    let mention = conduit_protocol::ComposerMentionDto {
        start: 4,
        end: 10,
        id: "skill-1".into(),
        label: "Sowing".into(),
        id_type: "S".into(),
        kind: conduit_protocol::MentionKind::Skill,
    };
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.restore_with("Use $sowing", &[mention], window, cx)
        })
    });
    vcx.run_until_parked();
}

/// The words typed stay in the box with their mention as the chat changes its
/// kind, and each new chat ends as the kind its model says.
#[gpui_kit::test]
fn words_in_a_folders_new_chat_stay_as_it_changes(cx: &mut TestAppContext) {
    let agent = "hermes:agent:a";
    for own in ["", "k", agent] {
        for (stored, temporary) in [("k", "k"), ("k", agent), (agent, "k"), (agent, agent)] {
            let case = format!("own {own:?}, picks {stored} and {temporary}");
            let (daemon, stores, pane, vcx) = bench(cx);
            drafts(&daemon);
            let asked = picks_per_kind(&daemon, stored, temporary);
            rule(true, &stores, vcx);
            typed_in_a_folder(own, &daemon, &stores, &pane, vcx);
            let settled = |vcx: &mut VisualTestContext| {
                let mentions = pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx));
                assert_eq!(text_of(&pane, vcx), "Use $sowing", "{case}");
                assert_eq!(mentions.len(), 1, "{case}");
                let hermes = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).is_hermes());
                assert_eq!(is_temporary(&pane, vcx), !hermes, "{case}");
                hermes
            };
            settled(vcx);

            for model in [agent, "k", agent] {
                pane.update(vcx, |p, cx| {
                    p.composer_store
                        .update(cx, |c, cx| c.select_model(model, cx))
                });
                vcx.run_until_parked();
                assert_eq!(settled(vcx), model == agent, "{case}: {model}");
            }
            let calls = asked.load(Ordering::SeqCst);
            assert!(calls < 40, "{case}: {calls} requests");
        }
    }
}

/// The rule comes while a pick is on its way, and the message goes out before
/// the new chat could follow it: it goes by the rule all the same, and a Hermes
/// agent's stays its own.
#[gpui_kit::test]
fn a_message_sent_before_the_pick_is_answered_keeps_the_rule(cx: &mut TestAppContext) {
    for (model, temporary) in [("k", true), ("hermes:agent:a", false)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        picks_per_kind(&daemon, "k", "k");
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "c9", "userMessageId": "m1", "assistantMessageId": "a1"
            }))
        });
        new_chat(&stores, vcx);
        let pick = daemon.hold::<methods::ModelsSelect>();
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.select_model(model, cx))
        });
        vcx.run_until_parked();
        rule(true, &stores, vcx);
        assert!(!is_temporary(&pane, vcx), "the pick is not answered yet");
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Which beans first?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["model"], model);
        assert_eq!(sent[0]["temporary"], temporary, "{model}");
        pick.release();
        vcx.run_until_parked();
    }
}

/// New Chat's stored draft, as the daemon keeps it.
fn stored_draft(daemon: &FakeDaemon, text: &str) -> Arc<Mutex<String>> {
    let kept = Arc::new(Mutex::new(text.to_string()));
    daemon.on::<methods::DraftsSave>({
        let kept = kept.clone();
        move |p| {
            if p["chatId"].is_null() {
                *kept.lock().unwrap() = p["text"].as_str().unwrap().to_string();
            }
            Ok(serde_json::json!({"text": p["text"]}))
        }
    });
    daemon.on::<methods::DraftsGet>({
        let kept = kept.clone();
        move |p| match p["chatId"].is_null() {
            true => Ok(serde_json::json!({"text": *kept.lock().unwrap()})),
            false => Ok(serde_json::json!({"text": ""})),
        }
    });
    kept
}

fn type_in(text: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(text);
    wait_past_saves(vcx);
}

/// New Chat's stored draft is shown while the rule makes it temporary, and
/// stays stored as it was: the page says that nothing typed there is kept.
#[gpui_kit::test]
fn nothing_typed_while_the_rule_holds_is_stored(cx: &mut TestAppContext) {
    for opened_under_it in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = stored_draft(&daemon, "An older draft");
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
            }))
        });
        rule(opened_under_it, &stores, vcx);
        new_chat(&stores, vcx);
        rule(true, &stores, vcx);
        assert!(is_temporary(&pane, vcx));
        type_in(", and more", &pane, vcx);
        assert_eq!(text_of(&pane, vcx), "An older draft, and more");
        assert_eq!(*kept.lock().unwrap(), "An older draft");
        new_chat(&stores, vcx);
        assert_eq!(text_of(&pane, vcx), "An older draft");

        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.offline = false;
                c.submit(window, cx)
            })
        });
        wait_past_saves(vcx);
        assert_eq!(daemon.calls::<methods::TurnsSend>()[0]["temporary"], true);
        assert_eq!(*kept.lock().unwrap(), "", "its words were sent");
        assert!(saves(&daemon).iter().all(|text| !text.contains("more")));
    }
}

/// Once the rule goes, what is in the box is stored, with no key pressed.
#[gpui_kit::test]
fn the_box_is_stored_once_the_user_turns_the_switch_off(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    picks_per_kind(&daemon, "k", "k");
    let kept = stored_draft(&daemon, "An older draft");
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    type_in(", and more", &pane, vcx);
    assert_eq!(*kept.lock().unwrap(), "An older draft");
    rule(false, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(*kept.lock().unwrap(), "An older draft");
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "An older draft, and more");
    assert_eq!(*kept.lock().unwrap(), "An older draft, and more");
}

/// The switch leaves the words in the box both ways. While it is on, none of
/// them are stored, also not those that were: they are once it is off, unless
/// New Chat is asked for instead. A draft that was never shown stays.
#[gpui_kit::test]
fn the_switch_keeps_the_words_in_the_box(cx: &mut TestAppContext) {
    for opened_temporary in [false, true] {
        for off in [true, false] {
            let (daemon, stores, pane, vcx) = bench(cx);
            picks_per_kind(&daemon, "k", "k");
            let kept = stored_draft(&daemon, "An older draft");
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat(opened_temporary, cx));
            vcx.run_until_parked();
            let mut words = "An older draft".to_string();
            if opened_temporary {
                assert_eq!(text_of(&pane, vcx), "");
                words += "\n\n";
            } else {
                pane.update(vcx, |p, cx| p.toggle_temporary(cx));
                vcx.run_until_parked();
                assert_eq!(text_of(&pane, vcx), "An older draft");
            }
            assert!(is_temporary(&pane, vcx));
            let left = if opened_temporary {
                "An older draft"
            } else {
                ""
            };
            assert_eq!(*kept.lock().unwrap(), left);
            type_in("and more", &pane, vcx);
            assert_eq!(*kept.lock().unwrap(), left);
            words += "and more";
            if !off {
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                words = left.into();
            } else {
                pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            }
            wait_past_saves(vcx);
            assert!(!is_temporary(&pane, vcx));
            assert_eq!(text_of(&pane, vcx), words);
            assert_eq!(*kept.lock().unwrap(), words);
        }
    }
}

/// The switch is moved right after a word was typed: that one is not stored
/// behind it.
#[gpui_kit::test]
fn what_was_just_typed_is_not_stored_after_the_switch(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    picks_per_kind(&daemon, "k", "k");
    let kept = stored_draft(&daemon, "An older draft");
    new_chat(&stores, vcx);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(", and more");
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    wait_past_saves(vcx);
    assert!(is_temporary(&pane, vcx));
    assert_eq!(text_of(&pane, vcx), "An older draft, and more");
    assert_eq!(*kept.lock().unwrap(), "");
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    wait_past_saves(vcx);
    assert_eq!(*kept.lock().unwrap(), "An older draft, and more");
}

/// The rule goes while Notes covers the new chat.
#[gpui_kit::test]
fn a_new_chat_follows_the_rule_behind_notes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    picks_per_kind(&daemon, "k", "k");
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(is_temporary(&pane, vcx));
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(crate::stores::navigation::AreaItem::AllNotes, cx)
    });
    vcx.run_until_parked();
    rule(false, &stores, vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert!(!is_temporary(&pane, vcx));
}

/// A message to a Hermes agent just picked says nothing of the rule, which does
/// not hold for it.
#[gpui_kit::test]
fn a_message_to_an_agent_just_picked_is_not_temporary(cx: &mut TestAppContext) {
    for by_hand in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        picks_per_kind(&daemon, "k", "k");
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "c9", "userMessageId": "m1", "assistantMessageId": "a1"
            }))
        });
        new_chat(&stores, vcx);
        if by_hand {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
        }
        rule(true, &stores, vcx);
        assert!(is_temporary(&pane, vcx));
        let pick = daemon.hold::<methods::ModelsSelect>();
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.select_model("hermes:agent:a", cx))
        });
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Which beans first?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent[0]["model"], "hermes:agent:a");
        assert_eq!(sent[0]["temporary"], by_hand, "the user's own choice");
        pick.release();
        vcx.run_until_parked();
    }
}

/// The model shown is remembered for the kind the chat becomes, at every
/// change: New Chat opens with it.
#[gpui_kit::test]
fn the_model_shown_is_remembered_at_every_change(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    // "elm" is offered for an ordinary chat alone.
    let picks = Arc::new(Mutex::new(["elm".to_string(), "k".to_string()]));
    let list = |picks: &[String; 2], temporary: bool| {
        let mut models = vec![serde_json::json!({"id": "k", "name": "Kestrel"})];
        if !temporary {
            models.push(serde_json::json!({"id": "elm", "name": "Elm"}));
        }
        serde_json::json!({"models": models, "selectedId": picks[usize::from(temporary)]})
    };
    daemon.on::<methods::ModelsList>({
        let picks = picks.clone();
        move |q| Ok(list(&picks.lock().unwrap(), q["temporary"] == true))
    });
    daemon.on::<methods::ModelsSelect>(move |p| {
        let temporary = p["temporary"] == true;
        let mut picks = picks.lock().unwrap();
        if temporary && p["id"] == "elm" {
            return Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::InvalidParams,
            ));
        }
        picks[usize::from(temporary)] = p["id"].as_str().unwrap().to_string();
        Ok(list(&picks, temporary))
    });
    let shown = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let model = p.composer_store.read(cx).selected_model();
            model.unwrap().id.clone()
        })
    };
    new_chat(&stores, vcx);
    assert_eq!(shown(vcx), "elm");
    rule(true, &stores, vcx);
    assert_eq!(shown(vcx), "k");
    rule(false, &stores, vcx);
    assert_eq!(shown(vcx), "k");
    new_chat(&stores, vcx);
    assert_eq!(shown(vcx), "k");
}

/// The switch goes where it is moved though its model list does not answer, and
/// stays there. Only the account's rule puts it back.
#[gpui_kit::test]
fn the_switch_goes_off_without_a_model_list(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = stored_draft(&daemon, "");
    daemon.on::<methods::ModelsList>(|_| {
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Timeout,
        ))
    });
    new_chat(&stores, vcx);
    for on in [true, false] {
        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        vcx.run_until_parked();
        assert_eq!(is_temporary(&pane, vcx), on);
    }
    type_in("Which beans first?", &pane, vcx);
    assert_eq!(*kept.lock().unwrap(), "Which beans first?");

    rule(true, &stores, vcx);
    assert!(is_temporary(&pane, vcx));
}

/// A message refused in a temporary new chat takes nothing with it: the stored
/// draft stays until its words are sent, or deleted.
#[gpui_kit::test]
fn a_refused_message_leaves_the_stored_draft(cx: &mut TestAppContext) {
    for sent in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = stored_draft(&daemon, "An older draft");
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            ))
        });
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        type_in(", and more", &pane, vcx);
        submit(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), "An older draft, and more");
        assert_eq!(*kept.lock().unwrap(), "An older draft");

        if sent {
            daemon.on::<methods::TurnsSend>(|_| {
                Ok(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
            });
            submit(&pane, vcx);
        } else {
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| {
                    c.set_text("", window, cx);
                    c.text_changed(cx);
                })
            });
            wait_past_saves(vcx);
        }
        assert_eq!(*kept.lock().unwrap(), "");
    }
}

/// What is stored for the new chat in each folder ("": in none).
type Drafts = Arc<Mutex<std::collections::HashMap<String, String>>>;

const BEANS: &str = "Which beans first?";
const PEAS: &str = "And peas in May?";

fn drafts_by_folder(daemon: &FakeDaemon) -> Drafts {
    let kept = Drafts::default();
    kept.lock().unwrap().insert("".into(), BEANS.into());
    kept.lock().unwrap().insert("f1".into(), PEAS.into());
    keep(daemon, &kept);
    kept
}

fn keep(daemon: &FakeDaemon, kept: &Drafts) {
    let place = |p: &serde_json::Value| {
        let chat = p["chatId"].as_str();
        chat.or(p["folderId"].as_str()).unwrap_or("").to_string()
    };
    let stored = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let text = p["text"].as_str().unwrap().to_string();
        stored.lock().unwrap().insert(place(p), text);
        Ok(serde_json::json!({"text": p["text"]}))
    });
    let stored = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let text = stored.lock().unwrap().get(&place(p)).cloned();
        Ok(serde_json::json!({"text": text.unwrap_or_default()}))
    });
}

fn at(kept: &Drafts, folder: &str) -> String {
    kept.lock().unwrap()[folder].clone()
}

fn submit(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.submit(window, cx)
        })
    });
    wait_past_saves(vcx);
}

/// The next message is `accepted`, or refused.
fn answers(accepted: bool, daemon: &FakeDaemon) {
    daemon.on::<methods::TurnsSend>(move |_| match accepted {
        true => Ok(serde_json::json!({
            "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
        })),
        false => Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::ServerError,
        )),
    });
}

fn new_chat_in(folder: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    new_chat(stores, vcx);
    if !folder.is_empty() {
        let folder = folder.to_string();
        let navigation = &stores.navigation;
        navigation.update(vcx, |n, cx| n.new_chat_in_folder(folder, cx));
        vcx.run_until_parked();
    }
}

/// Two messages from two folders' new chats are on their way: neither's words
/// are shown there meanwhile, and each decides over its own draft, whichever
/// ends first.
#[gpui_kit::test]
fn each_message_on_its_way_decides_over_its_own_draft(cx: &mut TestAppContext) {
    for (accepted, newest_first) in [
        ([true, true], false),
        ([true, false], false),
        ([false, true], true),
        ([false, false], true),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = drafts_by_folder(&daemon);
        rule(true, &stores, vcx);
        let sends = daemon.hold::<methods::TurnsSend>();
        for (folder, accepted) in ["", "f1"].into_iter().zip(accepted) {
            new_chat_in(folder, &stores, vcx);
            answers(accepted, &daemon);
            submit(&pane, vcx);
        }
        for folder in ["", "f1"] {
            new_chat_in(folder, &stores, vcx);
            assert_eq!(text_of(&pane, vcx), "");
        }
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        match newest_first {
            true => sends.release_newest(),
            false => sends.release_one(),
        }
        wait_past_saves(vcx);
        sends.release();
        wait_past_saves(vcx);
        for (folder, words, accepted) in [("", BEANS, accepted[0]), ("f1", PEAS, accepted[1])] {
            let left = if accepted { "" } else { words };
            assert_eq!(at(&kept, folder), left);
            new_chat_in(folder, &stores, vcx);
            assert_eq!(text_of(&pane, vcx), left);
        }
    }
}

/// What else is sent while the first message (or note) is on its way decides
/// nothing over that one's draft, but for joining it when neither went.
#[gpui_kit::test]
fn a_second_message_decides_nothing_over_the_firsts_draft(cx: &mut TestAppContext) {
    for (accepted, as_note) in [(true, false), (false, false), (true, true), (false, true)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = drafts_by_folder(&daemon);
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        answers(accepted, &daemon);
        daemon.returns::<methods::QueueAdd>(crate::stores::chat::empty_queue("c1".into()));
        daemon.on::<methods::NotesSave>(move |_| match accepted {
            true => Ok(serde_json::json!({
                "summary": {"id": "n1", "title": "Beans", "updatedAtMs": 1}
            })),
            false => Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            )),
        });
        let notes = daemon.hold::<methods::NotesSave>();
        let sends = daemon.hold::<methods::TurnsSend>();
        if as_note {
            pane.update_in(vcx, |p, window, cx| {
                p.save_as_note(BEANS.into(), window, cx)
            });
            // Only the note's end is asked about.
            answers(true, &daemon);
        } else {
            submit(&pane, vcx);
        }
        type_in("And carrots", &pane, vcx);
        submit(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), "");
        new_chat(&stores, vcx);
        assert_eq!(text_of(&pane, vcx), "");
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        sends.release();
        wait_past_saves(vcx);
        notes.release();
        wait_past_saves(vcx);
        let left = match (accepted, as_note) {
            (true, _) => String::new(),
            (false, true) => BEANS.to_string(),
            (false, false) => format!("{BEANS}\n\nAnd carrots"),
        };
        assert_eq!(at(&kept, ""), left);
    }
}

/// A save of the draft that failed before, made again as New Chat opens, brings
/// none of the words on their way back.
#[gpui_kit::test]
fn a_draft_owed_goes_with_its_message(cx: &mut TestAppContext) {
    for accepted in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = drafts_by_folder(&daemon);
        kept.lock().unwrap().insert("".into(), String::new());
        new_chat(&stores, vcx);
        daemon.on::<methods::DraftsSave>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::Timeout,
            ))
        });
        type_in(BEANS, &pane, vcx);
        rule(true, &stores, vcx);
        answers(accepted, &daemon);
        let sends = daemon.hold::<methods::TurnsSend>();
        submit(&pane, vcx);
        keep(&daemon, &kept);
        new_chat(&stores, vcx);
        assert_eq!(text_of(&pane, vcx), "");
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        sends.release();
        wait_past_saves(vcx);
        new_chat(&stores, vcx);
        let left = if accepted { "" } else { BEANS };
        assert_eq!(text_of(&pane, vcx), left);
        assert_eq!(at(&kept, ""), left);
    }
}

/// New Chat is open again as the message is refused: its draft is back in the
/// box, before what was typed there since. A newer draft stored by then stays.
#[gpui_kit::test]
fn a_refused_messages_draft_is_back_where_it_is_open(cx: &mut TestAppContext) {
    for (typed, temporary, shown, stored) in [
        ("", true, BEANS.to_string(), BEANS),
        (PEAS, true, format!("{BEANS}\n\n{PEAS}"), BEANS),
        (PEAS, false, PEAS.to_string(), PEAS),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = drafts_by_folder(&daemon);
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        answers(false, &daemon);
        let sends = daemon.hold::<methods::TurnsSend>();
        submit(&pane, vcx);
        rule(temporary, &stores, vcx);
        new_chat(&stores, vcx);
        assert_eq!(text_of(&pane, vcx), "");
        if !typed.is_empty() {
            type_in(typed, &pane, vcx);
        }
        sends.release();
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), shown);
        assert_eq!(at(&kept, ""), stored);
    }
}

/// Shared text has the box as the message is refused: once that is gone, the
/// message's words are back, and its stored draft goes with them.
#[gpui_kit::test]
fn a_refused_messages_draft_is_back_behind_shared_text(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    picks_per_kind(&daemon, "k", "k");
    let kept = drafts_by_folder(&daemon);
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    answers(false, &daemon);
    let sends = daemon.hold::<methods::TurnsSend>();
    submit(&pane, vcx);
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(false, None, cx));
    let content = crate::views::chat_pane::NewChatContent {
        text: Some("Shared note".into()),
        ..Default::default()
    };
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    }));
    wait_past_saves(vcx);
    sends.release();
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Shared note");
    for (shown, stored) in [(BEANS, BEANS), ("", "")] {
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_keystrokes("secondary-a backspace");
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), shown);
        assert_eq!(at(&kept, ""), stored);
    }
}

/// The connection is gone, and with it the message: its draft is stored once
/// the daemon is back.
#[gpui_kit::test]
fn a_draft_is_back_though_the_daemon_was_away(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    picks_per_kind(&daemon, "k", "k");
    let kept = drafts_by_folder(&daemon);
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    answers(false, &daemon);
    let sends = daemon.hold::<methods::TurnsSend>();
    submit(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    let away = |_: &serde_json::Value| {
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Timeout,
        ))
    };
    daemon.on::<methods::DraftsSave>(away);
    daemon.on::<methods::DraftsGet>(away);
    sends.release();
    wait_past_saves(vcx);
    keep(&daemon, &kept);
    new_chat(&stores, vcx);
    assert_eq!(text_of(&pane, vcx), BEANS);
    assert_eq!(at(&kept, ""), BEANS);
}

/// Typed while a temporary chat's first message was on its way, and refused as
/// its second: the words are back in the box, and were never stored.
#[gpui_kit::test]
fn a_refused_follow_up_in_a_temporary_chat_is_not_stored(cx: &mut TestAppContext) {
    let kept = {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = drafts_by_folder(&daemon);
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        answers(true, &daemon);
        let sends = daemon.hold::<methods::TurnsSend>();
        submit(&pane, vcx);
        type_in(PEAS, &pane, vcx);
        daemon.on::<methods::ChatsGet>(|_| {
            Ok(serde_json::json!({"chat": {
                "summary": {"id": "local:t1", "title": "Beans", "updatedAtMs": 1},
                "messages": [
                    {"id": "m1", "role": "user", "content": BEANS, "timestampMs": 1},
                    {"id": "a1", "role": "assistant", "content": "Broad", "timestampMs": 2,
                        "model": "k"}
                ],
                "readOnly": false
            }}))
        });
        sends.release();
        wait_past_saves(vcx);
        // The first answer ends: the next message is sent, not queued.
        let chat = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        chat.update(vcx, |s, cx| {
            s.on_event(
                &conduit_protocol::Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "local:t1".into(),
                    message_id: "a1".into(),
                    text: "Broad".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), PEAS);
        let sent = daemon.calls::<methods::TurnsSend>().len();
        answers(false, &daemon);
        submit(&pane, vcx);
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), sent + 1);
        assert_eq!(text_of(&pane, vcx), PEAS);
        for save in daemon.calls::<methods::DraftsSave>() {
            assert_eq!(save["text"], "", "stored: {save}");
        }
        kept
    };
    // The app is opened again.
    let (daemon, stores, pane, vcx) = bench(cx);
    keep(&daemon, &kept);
    stores
        .navigation
        .update(vcx, |n, cx| n.open("local:t1", cx));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
}

/// Once the rule ends, only an untouched new chat becomes an ordinary one. What
/// was begun as temporary stays so until the user turns the switch off.
#[gpui_kit::test]
fn only_an_empty_new_chat_becomes_ordinary_as_the_rule_ends(cx: &mut TestAppContext) {
    for held in ["nothing", "words", "a file", "a page"] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        picks_per_kind(&daemon, "k", "k");
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        match held {
            "words" => type_in("Which beans first?", &pane, vcx),
            "a file" => pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |s, cx| {
                    s.adopt_attachments(vec![uploaded("beds.md")], cx)
                })
            }),
            "a page" => pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |s, cx| {
                    s.knowledge = vec![
                        serde_json::from_value(serde_json::json!({"id": "k1", "name": "Garden"}))
                            .unwrap(),
                    ];
                    cx.notify();
                })
            }),
            _ => {}
        }
        vcx.run_until_parked();
        rule(false, &stores, vcx);
        let begun = held != "nothing";
        assert_eq!(is_temporary(&pane, vcx), begun, "{held}");
        // Theirs from now on.
        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        vcx.run_until_parked();
        assert_eq!(is_temporary(&pane, vcx), !begun, "{held}, by hand");
    }
}

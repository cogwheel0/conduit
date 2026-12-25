//! An account that may only have temporary chats
//! (`Capabilities.temporaryChatsOnly`).

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::views::chat::composer::PlusRow;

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
    pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary)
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
/// offers no Compare,
/// and goes out temporary. Without the rule all of it is free again.
#[gpui_kit::test]
fn its_new_chat_is_temporary_and_stays_so(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "compareModels": true,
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
    assert_eq!(saves(&daemon).last().map(String::as_str), Some(""));
    assert!(!offers_compare(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(is_temporary(&pane, vcx), "the switch turned it off");

    rule(false, &stores, vcx);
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

/// A Hermes agent's chats are not that server's.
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
    assert!(is_temporary(&pane, vcx));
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

/// Back to a kept new chat, its stored draft is read first: a mention chosen
/// before goes along with its words, and still counts as one.
#[gpui_kit::test]
fn a_mention_goes_along_while_the_stored_draft_is_read(cx: &mut TestAppContext) {
    for draft in ["", "An older draft"] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        daemon.on::<methods::DraftsGet>(move |_| Ok(serde_json::json!({"text": draft})));
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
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
                c.restore_with("Use $sowing", std::slice::from_ref(&mention), window, cx)
            })
        });
        vcx.run_until_parked();
        let before = pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx));
        assert_eq!(before.len(), 1);
        let typed = text_of(&pane, vcx);

        let read = daemon.hold::<methods::DraftsGet>();
        rule(false, &stores, vcx);
        assert!(!is_temporary(&pane, vcx));
        assert_eq!(text_of(&pane, vcx), typed, "the draft is still read");
        read.release();
        vcx.run_until_parked();
        let text = text_of(&pane, vcx);
        assert!(text.contains("Use ") && text.contains(draft), "{text}");
        let after = pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx));
        let ids = |m: &[conduit_protocol::ComposerMentionDto]| -> Vec<String> {
            m.iter().map(|m| m.id.clone()).collect()
        };
        assert_eq!(ids(&after), ids(&before), "{text}");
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

/// The words typed stay in the box with their mention, whichever of the
/// daemon's answers comes first as the chat changes its kind, and each new
/// chat ends as the kind its model says.
#[gpui_kit::test]
fn words_in_a_folders_new_chat_outlast_every_order_of_answers(cx: &mut TestAppContext) {
    let agent = "hermes:agent:a";
    for own in ["", "k", agent] {
        for draft_last in [true, false] {
            for (stored, temporary) in [("k", "k"), ("k", agent), (agent, "k"), (agent, agent)] {
                let case = format!("own {own:?}, picks {stored} and {temporary}, {draft_last}");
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
                    let read = daemon.hold::<methods::DraftsGet>();
                    let list = daemon.hold::<methods::ModelsList>();
                    pane.update(vcx, |p, cx| {
                        p.composer_store
                            .update(cx, |c, cx| c.select_model(model, cx))
                    });
                    vcx.run_until_parked();
                    let (first, last) = if draft_last {
                        (list, read)
                    } else {
                        (read, list)
                    };
                    first.release();
                    vcx.run_until_parked();
                    last.release();
                    vcx.run_until_parked();
                    assert_eq!(settled(vcx), model == agent, "{case}: {model}");
                }
                let calls = asked.load(Ordering::SeqCst);
                assert!(calls < 40, "{case}: {calls} requests");
            }
        }
    }
}

/// The rule goes and comes back before the stored draft is read: the words
/// typed are there throughout, once, with their mention.
#[gpui_kit::test]
fn words_outlast_a_rule_that_goes_and_comes_back(cx: &mut TestAppContext) {
    for draft in ["", "An older draft"] {
        for back_before_the_read in [true, false] {
            let (daemon, stores, pane, vcx) = bench(cx);
            drafts(&daemon);
            daemon.on::<methods::DraftsGet>(move |_| Ok(serde_json::json!({"text": draft})));
            rule(true, &stores, vcx);
            typed_in_a_folder("", &daemon, &stores, &pane, vcx);
            let read = daemon.hold::<methods::DraftsGet>();
            rule(false, &stores, vcx);
            if back_before_the_read {
                rule(true, &stores, vcx);
                read.release();
                vcx.run_until_parked();
            } else {
                read.release();
                vcx.run_until_parked();
                rule(true, &stores, vcx);
            }
            assert!(is_temporary(&pane, vcx));
            let text = text_of(&pane, vcx);
            assert_eq!(text.matches("Use $sowing").count(), 1, "{text}");
            assert!(text.starts_with(draft), "{text}");
            let mentions = pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx));
            assert_eq!(mentions.len(), 1, "{text}");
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

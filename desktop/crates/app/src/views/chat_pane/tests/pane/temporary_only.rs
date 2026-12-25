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
    assert_eq!(
        saves(&daemon).last().map(String::as_str),
        Some("Which beans first?")
    );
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
fn the_box_is_stored_once_the_rule_goes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    picks_per_kind(&daemon, "k", "k");
    let kept = stored_draft(&daemon, "An older draft");
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    type_in(", and more", &pane, vcx);
    assert_eq!(*kept.lock().unwrap(), "An older draft");
    rule(false, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "An older draft, and more");
    assert_eq!(*kept.lock().unwrap(), "An older draft, and more");
}

/// The switch leaves the words in the box both ways. Those typed while it is on
/// are stored once it is off, unless New Chat is asked for instead.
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
            type_in("and more", &pane, vcx);
            assert_eq!(*kept.lock().unwrap(), "An older draft");
            words += "and more";
            if !off {
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                words = "An older draft".into();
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
        let submit = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| {
                    c.offline = false;
                    c.submit(window, cx)
                })
            });
            wait_past_saves(vcx);
        };
        submit(vcx);
        assert_eq!(text_of(&pane, vcx), "An older draft, and more");
        assert_eq!(*kept.lock().unwrap(), "An older draft");

        if sent {
            daemon.on::<methods::TurnsSend>(|_| {
                Ok(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
            });
            submit(vcx);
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

/// The user goes elsewhere while the message is on its way: New Chat does not
/// show its words meanwhile, and the stored draft goes by how the send ends.
#[gpui_kit::test]
fn a_message_that_ends_elsewhere_decides_over_its_draft(cx: &mut TestAppContext) {
    for (accepted, stored) in [(true, ""), (false, "An older draft")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        picks_per_kind(&daemon, "k", "k");
        let kept = stored_draft(&daemon, "An older draft");
        daemon.on::<methods::TurnsSend>(move |_| match accepted {
            true => Ok(serde_json::json!({
                "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
            })),
            false => Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            )),
        });
        rule(true, &stores, vcx);
        new_chat(&stores, vcx);
        let held = daemon.hold::<methods::TurnsSend>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.offline = false;
                c.submit(window, cx)
            })
        });
        new_chat(&stores, vcx);
        assert_eq!(text_of(&pane, vcx), "");
        assert_eq!(*kept.lock().unwrap(), "An older draft");
        held.release();
        wait_past_saves(vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        wait_past_saves(vcx);
        assert_eq!(*kept.lock().unwrap(), stored);
    }
}

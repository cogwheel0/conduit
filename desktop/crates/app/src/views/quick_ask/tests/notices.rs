//! The footer's notice about a file goes with that file's chip alone.

use super::*;

/// Review (4880887179): another file leaving keeps the notice about this
/// one, which goes when this one does.
#[gpui_kit::test]
fn a_files_notice_goes_with_its_own_chip_only(cx: &mut TestAppContext) {
    let (_daemon, _stores, view, vcx, _temp) = bench(cx);
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |_, cx| {
        cx.emit(ComposerEvent::DirectFileRefused {
            id: 2,
            name: "scan.png".into(),
            reason: "imagesTooLarge".into(),
            limit: None,
        })
    });
    let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.notice.clone());
    assert!(shown(vcx).is_some());
    store.update(vcx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 1 }));
    assert!(shown(vcx).is_some(), "gone with another file");
    store.update(vcx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 2 }));
    assert_eq!(shown(vcx), None, "stayed after its file went");
}

/// Review (4886584149): Open in Conduit held back for context the model
/// takes none of says so, and that notice goes once the context does.
#[gpui_kit::test]
fn a_context_notice_from_open_in_conduit_goes_with_the_context(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    // The model takes no context.
    daemon.on::<methods::ComposerOptions>(|_| Ok(serde_json::json!({ "context": false })));
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |s, cx| s.refresh_options(cx));
    vcx.run_until_parked();
    store.update(vcx, |s, cx| {
        s.add_knowledge(
            conduit_protocol::KnowledgeSummary {
                id: "kb-tides".into(),
                name: "Tide notes".into(),
                description: None,
            },
            cx,
        )
    });
    view.update_in(vcx, |v, window, cx| {
        v.composer
            .update(cx, |c, cx| c.set_text("Read this", window, cx));
        v.notice = None;
        v.open_in_conduit(window, cx);
    });
    let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.notice.clone());
    assert!(shown(vcx).is_some(), "said nothing");
    store.update(vcx, |s, cx| s.remove_knowledge("kb-tides", cx));
    assert_eq!(shown(vcx), None, "stayed after the context went");
}

#[gpui_kit::test]
fn a_new_tool_sign_in_takes_the_last_ones_notice_away(cx: &mut TestAppContext) {
    let (_daemon, _stores, view, vcx, _temp) = bench(cx);
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |_, cx| cx.emit(ComposerEvent::ToolSignInFailed(None)));
    let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.notice.clone());
    assert!(shown(vcx).is_some());
    store.update(vcx, |s, cx| {
        s.options.tools = vec![conduit_protocol::ToolSummary {
            id: "server:mcp:ferry".into(),
            name: "Ferry desk".into(),
            description: None,
            device: false,
            needs_sign_in: true,
            signed_in: false,
        }];
        s.toggle_tool("server:mcp:ferry", cx);
    });
    assert_eq!(shown(vcx), None);
}

/// Regenerate stopped by a file says why, as in the main window.
#[gpui_kit::test]
fn a_regenerate_a_file_stopped_says_why(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "chat-q", "userMessageId": "u1", "assistantMessageId": "a1"
        }))
    });
    view.update_in(vcx, |v, window, cx| {
        v.send_text("First".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let mut refused = conduit_daemon::protocol::error("invalidParams", "refused");
    for (k, v) in [("reason", "fileRefused"), ("refusal", "notRegenerated")] {
        refused.args.insert(k.into(), v.into());
    }
    view.update(vcx, |v, cx| {
        let store = v
            .chat
            .as_ref()
            .expect("the send opened its chat")
            .store
            .clone();
        store.update(cx, |s, cx| {
            s.failed(crate::stores::chat::ChatAction::Regenerate, &refused, cx)
        });
    });
    vcx.run_until_parked();
    let (said, want) = view.read_with(vcx, |v, cx| {
        (v.notice.clone(), cx.l10n().file_refusal_not_regenerated())
    });
    assert_eq!(said, Some(want));
}

/// The empty page promises to save the answer only where it is saved.
#[gpui_kit::test]
fn an_answer_is_saved_unless_the_account_has_temporary_chats_alone(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    for (only, model, saved) in [
        (false, "k", true),
        (true, "k", false),
        (true, "hermes:agent:default", true),
    ] {
        daemon.on::<methods::ModelsList>(move |_| {
            Ok(serde_json::json!({
                "models": [{"id": model, "name": "Kestrel"}],
                "selectedId": model,
            }))
        });
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                temporary_chats_only: only,
                ..Default::default()
            });
            cx.notify();
        });
        view.update(vcx, |v, cx| {
            v.composer_store.update(cx, |s, cx| s.refresh_models(cx))
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            let next = v.composer_store.read(cx).next_model();
            assert_eq!(next.map(|m| m.id.as_str()), Some(model));
            assert_eq!(v.answer_saved(cx), saved, "{model}, only temporary: {only}");
        });
    }
}

/// The background service answers.
pub(super) fn connect(stores: &Stores, vcx: &mut VisualTestContext) {
    use conduit_daemon::rpc::{ConnectionState, Handshake};

    stores.connection.update(vcx, |c, cx| {
        c.rpc = ConnectionState::Connected(Handshake {
            protocol_version: "1.0.0".into(),
            daemon_version: "0.1.0".into(),
            session_id: "s".into(),
            platform: "macos".into(),
            needs_onboarding: Some(false),
            response: None,
            raw: serde_json::json!({}),
        });
        cx.notify();
    });
    vcx.run_until_parked();
}

/// Where Hermes is comes, or changes, once the composer has settled: Send goes by it.
#[gpui_kit::test]
fn send_waits_by_where_the_agent_is_now(cx: &mut TestAppContext) {
    let (_daemon, stores, view, vcx, _temp) = bench(cx);
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    let agent = serde_json::json!({"id": "hermes:agent:fern", "name": "Fern"});
    store.update(vcx, |c, cx| {
        c.set_mention(serde_json::from_value(agent).ok(), cx)
    });
    connect(&stores, vcx);
    let offline =
        |vcx: &mut VisualTestContext| view.read_with(vcx, |v, cx| v.composer.read(cx).offline);
    assert!(!offline(vcx), "the premise: nothing else holds Send back");
    stores
        .connection
        .update(vcx, |c, cx| c.set_online(false, cx));
    vcx.run_until_parked();
    for (address, waits) in [
        (None, true),
        (Some("http://localhost:8642"), false),
        (Some("https://hermes.example"), true),
    ] {
        stores.session.update(vcx, |s, cx| {
            s.hermes = address.and_then(|address| {
                let hermes = serde_json::json!({"enabled": true, "usable": true,
                    "mode": "desktop", "baseUrl": address});
                serde_json::from_value(hermes).ok()
            });
            cx.notify();
        });
        vcx.run_until_parked();
        assert_eq!(offline(vcx), waits, "{address:?}");
    }
}

/// What a skill left out says goes once the model can use it again.
#[gpui_kit::test]
fn a_skills_notice_goes_with_the_model(cx: &mut TestAppContext) {
    let (_daemon, _stores, view, vcx, _temp) = bench(cx);
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    let skill: conduit_protocol::ComposerMentionDto = serde_json::from_value(serde_json::json!({
        "start": 0, "end": 12, "id": "tide-tables", "label": "Tide Tables", "kind": "skill",
    }))
    .unwrap();
    let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.notice.clone());
    store.update(vcx, |s, cx| s.say_skills_left_out(vec![skill], cx));
    assert!(shown(vcx).is_some_and(|said| said.contains("Tide Tables")));
    store.update(vcx, |s, cx| s.say_skills_left_out(vec![], cx));
    assert_eq!(shown(vcx), None, "stayed though the skill goes again");
}

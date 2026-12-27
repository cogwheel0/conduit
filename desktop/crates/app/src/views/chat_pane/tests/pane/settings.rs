//! A chat's settings in the pane: when they are offered, and which
//! chat a first send's settings land on.

use super::*;

#[gpui_kit::test]
fn the_settings_offer_is_asked_again_after_a_failure_and_per_account(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(
        serde_json::from_value(serde_json::json!({
            "models": [{"id": "m", "name": "M"}], "selectedId": "m"
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.once::<methods::ChatSettingsGet>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "reconnecting",
    )));
    daemon.returns::<methods::ChatSettingsGet>(
        serde_json::from_value(serde_json::json!({
            "entry": "editor",
            "systemPrompt": {"key": "system", "kind": "text"}
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ValvesTargets>(Default::default());
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    vcx.run_until_parked();
    assert_eq!(
        pane.read_with(vcx, |p, _| p.settings_offer.chat_settings),
        conduit_protocol::ChatSettingsEntry::None
    );
    // The composer changes again (a reconnect lists the models): the
    // failed question is asked again.
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |_, cx| cx.notify())
    });
    vcx.run_until_parked();
    assert_eq!(
        pane.read_with(vcx, |p, _| p.settings_offer.chat_settings),
        conduit_protocol::ChatSettingsEntry::Editor
    );
    let asked = daemon.calls::<methods::ChatSettingsGet>().len();
    // Another account with the same model id: asked again, for it.
    switch_account(&stores, vcx);
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::ChatSettingsGet>().len() > asked);
}

/// An open chat whose model is gone shows none, and keeps its settings.
#[gpui_kit::test]
fn a_chat_that_shows_no_model_offers_its_settings(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(
        serde_json::from_value(serde_json::json!({"models": [{"id": "m", "name": "M"}]})).unwrap(),
    );
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.returns::<methods::ChatSettingsGet>(
        serde_json::from_value(serde_json::json!({
            "entry": "editor",
            "systemPrompt": {"key": "system", "kind": "text"}
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ValvesTargets>(Default::default());
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer_store.read(cx).selected_model(), None);
        assert_eq!(
            p.settings_offer.chat_settings,
            conduit_protocol::ChatSettingsEntry::Editor
        );
    });
    let asked = daemon.calls::<methods::ChatSettingsGet>();
    let asked = asked.last().unwrap();
    assert_eq!(asked["chatId"], "c1");
    assert!(asked["modelId"].is_null());
}

/// An open chat offers its settings while its models are still read, and when
/// they can't be; a new chat waits for them.
#[gpui_kit::test]
fn an_open_chat_offers_its_settings_before_its_models_are_known(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon
        .on::<methods::ModelsList>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.returns::<methods::ChatSettingsGet>(
        serde_json::from_value(serde_json::json!({
            "entry": "editor",
            "systemPrompt": {"key": "system", "kind": "text"}
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ValvesTargets>(Default::default());
    // Whether a model is known, and what is offered.
    let offered = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let known = p.composer_store.read(cx).selected_model().is_some();
            (known, p.settings_offer.chat_settings)
        })
    };
    let listing = daemon.hold::<methods::ModelsList>();
    // No list was read yet, as after a start: the last one named a model.
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reset(cx))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let editor = (false, conduit_protocol::ChatSettingsEntry::Editor);
    assert_eq!(offered(vcx), editor, "while they are read");
    listing.release();
    vcx.run_until_parked();
    assert_eq!(offered(vcx), editor, "once they could not be");

    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    let none = (false, conduit_protocol::ChatSettingsEntry::None);
    assert_eq!(offered(vcx), none, "in a new chat");
}

#[gpui_kit::test]
fn a_first_send_made_after_moving_on_takes_its_settings_with_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
        .unwrap(),
    );
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.set_draft_params(serde_json::json!({"temperature": 0.3}), cx)
        });
        p.send_text("Plan the trip".into(), vec![], window, cx);
    });
    // The user goes to a temporary chat before the chat is made.
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    drop(held);
    vcx.run_until_parked();
    assert!(
        pane.read_with(vcx, |p, cx| p
            .composer_store
            .read(cx)
            .draft_params()
            .is_null()),
        "the next new chat takes the made one's settings"
    );
}

#[gpui_kit::test]
fn a_temporary_chats_settings_saved_after_it_was_made_reach_no_next_chat(cx: &mut TestAppContext) {
    use crate::views::chat_settings::ChatSettingsSheet;
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(
        serde_json::from_value(serde_json::json!({
            "models": [{"id": "m", "name": "M"}], "selectedId": "m"
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.returns::<methods::ValvesTargets>(Default::default());
    let state: conduit_protocol::ChatSettingsState = serde_json::from_value(serde_json::json!({
        "entry": "editor", "advanced": true,
        "canEditSystemPrompt": true, "canEditParameters": true,
        "systemPrompt": {"key": "system", "kind": "text", "mode": "inherit"},
        "parameters": [{"key": "temperature", "kind": "decimal", "mode": "custom",
                        "text": "0.3", "min": 0.0, "max": 2.0}],
        "saved": true, "params": {"top_k": 5}
    }))
    .unwrap();
    daemon.returns::<methods::ChatSettingsGet>(state.clone());
    daemon.returns::<methods::ChatSettingsCheck>(state.clone());
    daemon.returns::<methods::ChatSettingsSave>(state);
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
        .unwrap(),
    );
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.open_chat_settings(window, cx));
    vcx.run_until_parked();
    let sheet = vcx
        .update(|_, cx| crate::views::sheet::current::<ChatSettingsSheet>(cx))
        .expect("Chat Settings opens on a temporary new chat");
    vcx.update(|window, cx| sheet.update(cx, |s, cx| s.inherit("temperature", window, cx)));
    vcx.executor()
        .advance_clock(std::time::Duration::from_millis(200));
    vcx.run_until_parked();
    // Its first message goes and the temporary chat is made.
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Plan the trip".into(), vec![], window, cx)
    });
    drop(held);
    vcx.run_until_parked();
    // Saved now, then another temporary new chat.
    vcx.update(|window, cx| sheet.update(cx, |s, cx| s.save(window, cx)));
    vcx.run_until_parked();
    vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    assert!(
        pane.read_with(vcx, |p, cx| p
            .composer_store
            .read(cx)
            .draft_params()
            .is_null()),
        "the made chat's settings went out with the next new chat"
    );
}

#[gpui_kit::test]
fn chat_settings_saved_after_the_chat_was_made_land_on_no_other_draft(cx: &mut TestAppContext) {
    use crate::views::chat_settings::ChatSettingsSheet;
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(
        serde_json::from_value(serde_json::json!({
            "models": [{"id": "m", "name": "M"}], "selectedId": "m"
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.returns::<methods::ValvesTargets>(Default::default());
    let state: conduit_protocol::ChatSettingsState = serde_json::from_value(serde_json::json!({
        "entry": "editor", "advanced": true,
        "canEditSystemPrompt": true, "canEditParameters": true,
        "systemPrompt": {"key": "system", "kind": "text", "mode": "inherit"},
        "parameters": [{"key": "temperature", "kind": "decimal", "mode": "custom",
                        "text": "0.3", "min": 0.0, "max": 2.0}],
        "saved": true, "params": {"top_k": 5}
    }))
    .unwrap();
    daemon.returns::<methods::ChatSettingsGet>(state.clone());
    daemon.returns::<methods::ChatSettingsCheck>(state.clone());
    daemon.returns::<methods::ChatSettingsSave>(state);
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
        .unwrap(),
    );
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    vcx.run_until_parked();
    let open_sheet = |vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| p.open_chat_settings(window, cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| crate::views::sheet::current::<ChatSettingsSheet>(cx))
    };
    // Chat Settings on the new chat, with an edit to save.
    let sheet = open_sheet(vcx).expect("Chat Settings opens on a new chat");
    vcx.update(|window, cx| sheet.update(cx, |s, cx| s.inherit("temperature", window, cx)));
    vcx.executor()
        .advance_clock(std::time::Duration::from_millis(200));
    vcx.run_until_parked();
    // The first message goes and its chat is made and opened.
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Plan the trip".into(), vec![], window, cx)
    });
    drop(held);
    vcx.run_until_parked();
    // Saved now: the draft it was opened for is gone.
    vcx.update(|window, cx| sheet.update(cx, |s, cx| s.save(window, cx)));
    vcx.run_until_parked();
    vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert!(
        pane.read_with(vcx, |p, cx| p
            .composer_store
            .read(cx)
            .draft_params()
            .is_null()),
        "the settings went out with the next, unrelated new chat"
    );
    // While a first send is starting, Chat Settings does not open on
    // its draft.
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Pack the bags".into(), vec![], window, cx)
    });
    assert!(
        open_sheet(vcx).is_none(),
        "opened while the first send was starting"
    );
    drop(held);
    vcx.run_until_parked();
}

#[gpui_kit::test]
fn a_temporary_new_chat_in_a_folder_is_sent_to_the_folder(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(serde_json::json!({"folderId": "f1", "modelIds": ["trip-model"]}))
            .unwrap(),
    );
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
        models: vec![
            serde_json::from_value(serde_json::json!({"id": "base", "name": "Base"})).unwrap(),
            serde_json::from_value(serde_json::json!({"id": "trip-model", "name": "Trip Model"}))
                .unwrap(),
        ],
        selected_id: Some("base".into()),
        ..Default::default()
    });
    daemon.returns::<methods::TurnsSend>(
        serde_json::from_value(serde_json::json!({
            "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
        .unwrap(),
    );
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.prefs.temporary_by_default = true;
            c.refresh_models(cx);
        })
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
    vcx.run_until_parked();
    assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Plan the trip".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["temporary"], true);
    assert_eq!(
        sent[0]["folderId"], "f1",
        "the folder's prompt and knowledge were left out"
    );
    assert_eq!(sent[0]["model"], "trip-model", "not the folder's model");
}

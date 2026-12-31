//! A folder's saved comparison.

use super::*;

/// A new chat in a folder, with Advanced off. `found` is the answer to
/// `folders.draftModel`.
fn folder_chat(
    found: serde_json::Value,
    temporary: bool,
    cx: &mut TestAppContext,
) -> (
    Entity<ComposerStore>,
    impl Fn() -> Vec<ComposerEvent> + use<>,
) {
    let (_, store, seen) = folder_chat_on(found, temporary, cx);
    (store, seen)
}

fn folder_chat_on(
    found: serde_json::Value,
    temporary: bool,
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Entity<ComposerStore>,
    impl Fn() -> Vec<ComposerEvent> + use<>,
) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ModelsList>(ModelList {
        models: ["kestrel", "owl", "heron"].map(|id| model(id, id)).into(),
        selected_id: Some("kestrel".into()),
        ..Default::default()
    });
    daemon.on::<methods::ModelsSelect>(|p| {
        Ok(serde_json::to_value(ModelList {
            models: ["kestrel", "owl", "heron"].map(|id| model(id, id)).into(),
            selected_id: p["id"].as_str().map(str::to_string),
            ..Default::default()
        })
        .unwrap())
    });
    // As the core says of a pair saved before, with Advanced off.
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
        compare_models: false,
        compared_answer: true,
        ..Default::default()
    }));
    daemon.returns::<methods::DraftsGet>(Draft::default());
    daemon.returns::<methods::FoldersDraftModel>(serde_json::from_value(found).unwrap());
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None));
    let seen = events(&store, cx);
    store.update(cx, |s, cx| {
        s.switch_draft(folder(), "", cx);
        if temporary {
            s.set_temporary(true, cx);
        }
    });
    cx.run_until_parked();
    (daemon, store, move || seen.lock().unwrap().clone())
}

fn folder() -> Option<DraftKey> {
    Some(DraftKey {
        chat_id: None,
        folder_id: Some("f1".into()),
    })
}

/// Another chat is shown, then the folder's new chat again, with what its
/// message held: `found` is the folder's answer by now.
fn away_and_back(
    daemon: &FakeDaemon,
    store: &Entity<ComposerStore>,
    found: serde_json::Value,
    cx: &mut TestAppContext,
) {
    daemon.returns::<methods::FoldersDraftModel>(serde_json::from_value(found).unwrap());
    store.update(cx, |s, cx| {
        let held = s.take_draft(cx);
        let chat = DraftKey {
            chat_id: Some("c1".into()),
            folder_id: None,
        };
        s.switch_draft(Some(chat), "", cx);
        s.switch_draft(folder(), "", cx);
        s.put_draft(held, cx);
    });
    cx.run_until_parked();
}

fn both() -> serde_json::Value {
    json!({"folderId": "f1", "modelIds": ["owl", "kestrel"], "compare": true})
}

fn sent_to(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Vec<String> {
    store.update(cx, |s, _| s.turn_options(vec![]).compare_models)
}

/// Both models are shown and sent to though Compare Models is not offered; one
/// taken away stays away, and another model or chat ends the comparison.
#[gpui_kit::test]
fn a_folders_two_models_answer_without_advanced(cx: &mut TestAppContext) {
    let (store, seen) = folder_chat(both(), false, cx);
    store.read_with(cx, |s, _| {
        assert_eq!(s.selected_model().unwrap().id, "owl");
        assert!(!s.options.compare_models);
    });
    assert_eq!(sent_to(&store, cx), ["owl", "kestrel"]);
    assert!(!seen().contains(&ComposerEvent::FolderModelsLeftOut));

    store.update(cx, |s, cx| {
        s.remove_compare_with("kestrel", cx);
        s.refresh_models(cx);
    });
    cx.run_until_parked();
    assert_eq!(sent_to(&store, cx), Vec::<String>::new());

    for leave in [
        (|s, cx| s.select_model("kestrel", cx)) as fn(&mut ComposerStore, &mut Context<_>),
        |s, cx| {
            let chat = DraftKey {
                chat_id: Some("c1".into()),
                folder_id: None,
            };
            s.switch_draft(Some(chat), "", cx)
        },
    ] {
        let (store, _) = folder_chat(both(), false, cx);
        store.update(cx, leave);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.compare_with.is_empty()));
    }
}

/// A temporary chat compares none: the two are there once it is stored.
#[gpui_kit::test]
fn a_temporary_chat_in_the_folder_waits_with_the_second(cx: &mut TestAppContext) {
    let (store, _) = folder_chat(both(), true, cx);
    store.read_with(cx, |s, _| assert!(s.compare_with.is_empty()));
    store.update(cx, |s, cx| s.set_temporary(false, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&store, cx), ["owl", "kestrel"]);
}

/// Only one of the saved models can be used: the chat starts on it, and the
/// composer says why there is one.
#[gpui_kit::test]
fn a_folder_that_lost_a_model_says_so(cx: &mut TestAppContext) {
    let found = json!({"folderId": "f1", "modelIds": ["owl"], "comparisonFallback": true});
    let (store, seen) = folder_chat(found, false, cx);
    assert_eq!(sent_to(&store, cx), Vec::<String>::new());
    let l10n = crate::l10n::L10n::new("en");
    let said: Vec<String> = (seen().iter())
        .filter_map(|e| crate::views::chat::composer_notices::composer_notice(&l10n, e))
        .collect();
    assert_eq!(said, [l10n.folder_project_comparison_fallback_notice()]);
}

/// What waits with the words of a folder's new chat is what the person chose:
/// the folder's own second model is asked for anew each time, one the person
/// took away stays away, and theirs stays, but never beside itself.
#[gpui_kit::test]
fn only_what_the_person_chose_waits_with_the_words(cx: &mut TestAppContext) {
    let pair = |first: &str, second: &str| json!({"folderId": "f1", "modelIds": [first, second], "compare": true});
    let gone = || json!({"folderId": "f1"});
    type Did = fn(&mut ComposerStore, &mut Context<ComposerStore>);
    let nothing: Did = |_, _| {};
    let took_away: Did = |s, cx| s.remove_compare_with("kestrel", cx);
    let added: Did = |s, cx| s.toggle_compare_with(model("heron", "Heron"), cx);
    for (did, found, beside, sent) in [
        // Changed elsewhere since: it is asked anew.
        (
            nothing,
            pair("kestrel", "heron"),
            vec!["heron"],
            vec!["kestrel", "heron"],
        ),
        // Its models are gone: the account's own answers alone.
        (nothing, gone(), vec![], vec![]),
        (nothing, both(), vec!["kestrel"], vec!["owl", "kestrel"]),
        (took_away, both(), vec![], vec![]),
        (
            added,
            both(),
            vec!["kestrel", "heron"],
            vec!["owl", "kestrel", "heron"],
        ),
        (
            added,
            pair("kestrel", "owl"),
            vec!["heron"],
            vec!["kestrel", "heron"],
        ),
    ] {
        let (daemon, store, _) = folder_chat_on(both(), false, cx);
        daemon.on::<methods::ComposerOptions>(comparing());
        store.update(cx, did);
        // Left twice: what the person did stays with the words.
        away_and_back(&daemon, &store, both(), cx);
        away_and_back(&daemon, &store, found.clone(), cx);
        store.read_with(cx, |s, _| {
            let ids: Vec<_> = s.compare_with.iter().map(|m| m.id.as_str()).collect();
            assert_eq!(ids, beside, "{found}");
        });
        assert_eq!(sent_to(&store, cx), sent, "{found}");
    }
}

/// A first message that was refused is back with both models, or with the one
/// the person left.
#[gpui_kit::test]
fn a_refused_message_is_back_with_its_models(cx: &mut TestAppContext) {
    for take_away in [false, true] {
        let (_daemon, store, _) = folder_chat_on(both(), false, cx);
        let sent = store.update(cx, |s, cx| {
            if take_away {
                s.remove_compare_with("kestrel", cx);
            }
            let used = s.one_shot();
            let turn = s.take_turn(vec![], cx).unwrap();
            assert!(s.compare_with.is_empty());
            assert!(s.give_back(used, cx));
            turn.compare_models
        });
        assert_eq!(sent_to(&store, cx), sent);
        assert_eq!(sent.is_empty(), take_away);
    }
}

/// The folder's answer can come before the message does that waited there: what
/// the person had chosen for it is back all the same.
#[gpui_kit::test]
fn the_persons_choice_is_back_after_the_folders_answer(cx: &mut TestAppContext) {
    for (chosen, back) in [
        (vec!["kestrel", "heron"], vec!["owl", "kestrel", "heron"]),
        (vec!["heron"], vec!["owl", "heron"]),
        (vec![], vec![]),
    ] {
        let (_daemon, store, _) = folder_chat_on(both(), false, cx);
        let held = store.update(cx, |s, cx| {
            s.remove_compare_with("kestrel", cx);
            for id in &chosen {
                s.toggle_compare_with(model(id, id), cx);
            }
            let held = s.take_draft(cx);
            let chat = DraftKey {
                chat_id: Some("c1".into()),
                folder_id: None,
            };
            s.switch_draft(Some(chat), "", cx);
            s.switch_draft(folder(), "", cx);
            held
        });
        cx.run_until_parked();
        assert_eq!(sent_to(&store, cx), ["owl", "kestrel"]);
        store.update(cx, |s, cx| s.put_draft(held, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&store, cx), back, "{chosen:?}");
    }
}

/// One model saved twice answers twice, as on the web and the phones, until one is
/// taken away.
#[gpui_kit::test]
fn a_folder_that_names_one_model_twice_has_two_answers(cx: &mut TestAppContext) {
    let twice = json!({"folderId": "f1", "modelIds": ["owl", "owl"], "compare": true});
    let (store, _) = folder_chat(twice, false, cx);
    assert_eq!(sent_to(&store, cx), ["owl", "owl"]);
    store.update(cx, |s, cx| s.remove_compare_with("owl", cx));
    assert_eq!(sent_to(&store, cx), Vec::<String>::new());
}

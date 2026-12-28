//! A new chat where the account's new chats usually go (New Chats Go To): its
//! model, its temporary switch and whose folder it is.

use std::sync::{Arc, Mutex};

use serde_json::json;

use super::*;
use crate::stores::composer::ComposerStore;

/// Kestrel (picked for the account) and Owl; folder `boats` names Owl, and
/// `kites` no model.
fn folders_bench(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Stores, Entity<ChatPane>, &mut VisualTestContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::DraftsGet>(|_| Ok(json!({"text": ""})));
    daemon.on::<methods::DraftsSave>(|p| Ok(json!({"text": p["text"]})));
    let picked = Arc::new(Mutex::new("k".to_string()));
    let listed = |picked: &str| {
        json!({
            "models": [{"id": "k", "name": "Kestrel"}, {"id": "o", "name": "Owl"}],
            "selectedId": picked,
        })
    };
    let now = picked.clone();
    daemon.on::<methods::ModelsList>(move |_| Ok(listed(&now.lock().unwrap())));
    daemon.on::<methods::ModelsSelect>(move |p| {
        let id = p["id"].as_str().unwrap().to_string();
        *picked.lock().unwrap() = id.clone();
        Ok(listed(&id))
    });
    daemon.on::<methods::FoldersDraftModel>(|p| {
        let named = if p["folderId"] == "boats" {
            vec!["o"]
        } else {
            vec![]
        };
        Ok(json!({"folderId": p["folderId"], "modelIds": named}))
    });
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(json!({"chatId": "c9", "userMessageId": "m1", "assistantMessageId": "a1"}))
    });
    store_of(&pane, vcx).update(vcx, |c, cx| c.refresh_models(cx));
    vcx.run_until_parked();
    (daemon, stores, pane, vcx)
}

fn store_of(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Entity<ComposerStore> {
    pane.read_with(vcx, |p, _| p.composer_store.clone())
}

fn usually(folder: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    let folder = Some(folder.to_string()).filter(|f| !f.is_empty());
    stores
        .navigation
        .update(vcx, |n, cx| n.set_usual_folder(folder, cx));
    vcx.run_until_parked();
}

/// What the next message would name: its model and its folder.
fn next(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> (Option<String>, Option<String>) {
    store_of(pane, vcx).read_with(vcx, |c, _| {
        let options = c.turn_options(vec![]);
        (options.model, options.folder_id)
    })
}

fn goes(model: &str, folder: &str) -> (Option<String>, Option<String>) {
    let folder = Some(folder.to_string()).filter(|f| !f.is_empty());
    (Some(model.into()), folder)
}

#[gpui_kit::test]
fn the_folder_names_the_model_until_one_is_picked(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = folders_bench(cx);
    for (folder, model) in [("boats", "o"), ("kites", "k"), ("boats", "o"), ("", "k")] {
        usually(folder, &stores, vcx);
        assert_eq!(next(&pane, vcx), goes(model, folder));
    }
    usually("boats", &stores, vcx);
    store_of(&pane, vcx).update(vcx, |c, cx| c.select_model("k", cx));
    vcx.run_until_parked();
    for folder in ["boats", "kites", "boats"] {
        usually(folder, &stores, vcx);
        assert_eq!(next(&pane, vcx), goes("k", folder), "the pick was lost");
    }
    // The pick was that chat's.
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(next(&pane, vcx), goes("o", "boats"));
}

#[gpui_kit::test]
fn a_message_waits_for_the_folders_model(cx: &mut TestAppContext) {
    for fails in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        if fails {
            daemon.on::<methods::FoldersDraftModel>(|_| {
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
        }
        let lookup = daemon.hold::<methods::FoldersDraftModel>();
        usually("boats", &stores, vcx);
        let store = store_of(&pane, vcx);
        assert!(!store.read_with(vcx, |c, _| c.can_name_model()));
        lookup.release();
        vcx.run_until_parked();
        assert!(store.read_with(vcx, |c, _| c.can_name_model()));
        let model = if fails { "k" } else { "o" };
        assert_eq!(next(&pane, vcx), goes(model, "boats"));
    }
}

/// The model came from the folder, so it is never stored as the account's: not
/// once the chat is taken out of the folder either.
#[gpui_kit::test]
fn a_folders_model_stays_the_folders(cx: &mut TestAppContext) {
    for taken_out in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        if taken_out {
            pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
            vcx.run_until_parked();
        }
        let folder = if taken_out { "" } else { "boats" };
        assert_eq!(next(&pane, vcx), goes("o", folder));
        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        vcx.run_until_parked();
        assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
        assert_eq!(next(&pane, vcx), goes("o", folder));
        let stored = daemon.calls::<methods::ModelsSelect>();
        assert!(stored.is_empty(), "taken out {taken_out}: {stored:?}");
    }
}

/// Changing the folder changes nothing else of the new chat: Temporary stays as
/// it was switched by hand, and the words stay.
#[gpui_kit::test]
fn a_changed_folder_leaves_temporary_as_it_was(cx: &mut TestAppContext) {
    for by_default in [true, false] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        store_of(&pane, vcx).update(vcx, |c, _| c.prefs.temporary_by_default = by_default);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        let temporary = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary)
        };
        assert_eq!(temporary(vcx), by_default);
        pane.update_in(vcx, |p, window, cx| {
            p.composer
                .update(cx, |c, cx| c.set_text("Pack the kite", window, cx));
            p.toggle_temporary(cx);
        });
        vcx.run_until_parked();
        assert_eq!(temporary(vcx), !by_default);
        usually("boats", &stores, vcx);
        assert_eq!(temporary(vcx), !by_default, "the usual folder changed");
        pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
        vcx.run_until_parked();
        assert_eq!(temporary(vcx), !by_default, "taken out of it");
        assert_eq!(composer_text(&pane, vcx), "Pack the kite");
    }
}

/// The folder is the account's: another one's new chat never goes there, also
/// while its own settings are still on their way.
#[gpui_kit::test]
fn another_account_has_no_folder_of_the_last_one(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = folders_bench(cx);
    vcx.update(|_, cx| {
        crate::stores::chat_list::wire(&stores, cx);
        crate::stores::app_settings::wire(&stores, cx);
    });
    stores.accounts.update(vcx, |_, cx| cx.notify());
    stores.app_settings.update(vcx, |s, cx| {
        let mut settings = s.settings().clone();
        settings.new_chat_folder = Some("boats".into());
        s.adopt(settings, cx)
    });
    vcx.run_until_parked();
    assert_eq!(next(&pane, vcx).1.as_deref(), Some("boats"));

    let _settings = daemon.hold::<methods::SettingsGet>();
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
    // As an answered health check does.
    stores.app_settings.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    assert_eq!(next(&pane, vcx).1, None);
}

fn visit_another_chat(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
}

/// The model of a text from outside, and of the draft it lies over, is
/// remembered where somebody picked it. Else it is that of the folder new
/// chats go to by now.
#[gpui_kit::test]
fn a_text_from_outside_keeps_only_a_model_picked_for_it(cx: &mut TestAppContext) {
    for picked in [false, true] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        outside_text::share("Shared note", false, &pane, vcx);
        assert_eq!(next(&pane, vcx), goes("o", "boats"));
        if picked {
            store_of(&pane, vcx).update(vcx, |c, cx| c.select_model("k", cx));
            vcx.run_until_parked();
        }
        let or_picked = |model| if picked { "k" } else { model };
        for (folder, model) in [("kites", "k"), ("boats", "o"), ("", "k"), ("boats", "o")] {
            usually(folder, &stores, vcx);
            assert_eq!(next(&pane, vcx), goes(or_picked(model), folder));
        }
        visit_another_chat(&stores, vcx);
        assert_eq!(composer_text(&pane, vcx), "Shared note");
        assert_eq!(next(&pane, vcx), goes(or_picked("o"), "boats"));
        // Another folder while it is not shown.
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        usually("kites", &stores, vcx);
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        assert_eq!(next(&pane, vcx), goes("k", "kites"));
        // The draft below had none picked.
        usually("boats", &stores, vcx);
        outside_text::empty_by_hand(&pane, vcx);
        assert_eq!(composer_text(&pane, vcx), "");
        assert_eq!(next(&pane, vcx), goes("o", "boats"));
    }
}

/// Temporary changes the kind of the chat alone: a pick is a pick after it,
/// also once a text from outside has come and gone.
#[gpui_kit::test]
fn a_pick_outlives_temporary_and_a_text_from_outside(cx: &mut TestAppContext) {
    for switched in [false, true] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        store_of(&pane, vcx).update(vcx, |c, cx| c.select_model("k", cx));
        vcx.run_until_parked();
        if switched {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
        }
        outside_text::share("Shared note", false, &pane, vcx);
        outside_text::empty_by_hand(&pane, vcx);
        assert_eq!(next(&pane, vcx), goes("k", "boats"), "switched {switched}");
        usually("kites", &stores, vcx);
        usually("boats", &stores, vcx);
        assert_eq!(next(&pane, vcx), goes("k", "boats"), "switched {switched}");
    }
}

/// Taken out of its folder, the chat keeps the folder's model through
/// Temporary and a text from outside, until another chat was shown.
#[gpui_kit::test]
fn a_chat_taken_out_keeps_its_model_until_another_is_shown(cx: &mut TestAppContext) {
    for shared_first in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        if shared_first {
            outside_text::share("Shared note", false, &pane, vcx);
        }
        pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
        vcx.run_until_parked();
        for _ in 0..2 {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
            assert_eq!(next(&pane, vcx), goes("o", ""));
        }
        if !shared_first {
            outside_text::share("Shared note", false, &pane, vcx);
        }
        assert_eq!(next(&pane, vcx), goes("o", ""));
        outside_text::empty_by_hand(&pane, vcx);
        assert_eq!(next(&pane, vcx), goes("o", ""), "first {shared_first}");
        assert!(daemon.calls::<methods::ModelsSelect>().is_empty());

        usually("", &stores, vcx);
        visit_another_chat(&stores, vcx);
        assert_eq!(next(&pane, vcx), goes("k", ""));
    }
}

/// The draft below a text from outside: a model picked for the draft is back
/// with it, whatever was picked above. One it only kept from its folder is not,
/// once another chat was shown.
#[gpui_kit::test]
fn a_draft_put_aside_has_its_own_pick_back(cx: &mut TestAppContext) {
    for visited in [false, true] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        let pick = |model: &str, vcx: &mut VisualTestContext| {
            store_of(&pane, vcx).update(vcx, |c, cx| c.select_model(model, cx));
            vcx.run_until_parked();
        };
        pick("k", vcx);
        outside_text::share("Shared note", false, &pane, vcx);
        pick("o", vcx);
        if visited {
            visit_another_chat(&stores, vcx);
        }
        assert_eq!(next(&pane, vcx), goes("o", ""));
        outside_text::empty_by_hand(&pane, vcx);
        assert_eq!(next(&pane, vcx), goes("k", ""), "visited {visited}");
    }

    let (_daemon, stores, pane, vcx) = folders_bench(cx);
    usually("boats", &stores, vcx);
    outside_text::share("Shared note", false, &pane, vcx);
    pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
    vcx.run_until_parked();
    usually("", &stores, vcx);
    visit_another_chat(&stores, vcx);
    outside_text::empty_by_hand(&pane, vcx);
    assert_eq!(next(&pane, vcx), goes("k", ""));
}

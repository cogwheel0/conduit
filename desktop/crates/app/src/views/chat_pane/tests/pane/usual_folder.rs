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

/// Where the usual folder saved two models to compare, its new chat has both, as
/// one opened in the folder does. No Folder, or another usual folder, ends the
/// comparison; the second model taken away stays away with the words.
#[gpui_kit::test]
fn the_usual_folders_two_models_answer_together(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = folders_bench(cx);
    let _kept = super::outside_text::keep_drafts(&daemon);
    daemon.on::<methods::FoldersDraftModel>(|p| {
        let (saved, compare) = match p["folderId"].as_str().unwrap() {
            "boats" => (vec!["o", "k"], true),
            "skiffs" => (vec!["k", "o"], true),
            _ => (vec!["o"], false),
        };
        Ok(json!({"folderId": p["folderId"], "modelIds": saved, "compare": compare}))
    });
    let store = store_of(&pane, vcx);
    let compared = |vcx: &mut VisualTestContext| {
        store.read_with(vcx, |c, _| c.turn_options(vec![]).compare_models)
    };
    let alone = Vec::<String>::new();

    for (folder, answer) in [
        ("boats", vec!["o", "k"]),
        ("skiffs", vec!["k", "o"]),
        ("kites", vec![]),
        ("boats", vec!["o", "k"]),
    ] {
        usually(folder, &stores, vcx);
        assert_eq!(compared(vcx), answer, "{folder}");
    }
    pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
    vcx.run_until_parked();
    assert_eq!(compared(vcx), alone);
    assert_eq!(next(&pane, vcx), goes("o", ""), "on the model it had");
    put_in(Some("boats"), &pane, vcx);
    assert_eq!(compared(vcx), ["o", "k"], "put back");
    put_in(None, &pane, vcx);
    assert_eq!(compared(vcx), alone);

    visit_another_chat(&stores, vcx);
    assert_eq!(compared(vcx), ["o", "k"], "a new chat");
    store.update(vcx, |c, cx| c.remove_compare_with("k", cx));
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("Pack the kite", window, cx));
    });
    wait_past_saves(vcx);
    visit_another_chat(&stores, vcx);
    assert_eq!(composer_text(&pane, vcx), "Pack the kite");
    assert_eq!(compared(vcx), alone, "taken away, with the words");
    usually("skiffs", &stores, vcx);
    assert_eq!(compared(vcx), ["k", "o"], "another folder's");

    store.update(vcx, |c, cx| c.select_model("o", cx));
    vcx.run_until_parked();
    usually("boats", &stores, vcx);
    assert_eq!(compared(vcx), alone, "beside a model picked by hand");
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

/// A folder's model that went along as the chat turned temporary and back is
/// the folder's still: it ends as new chats go elsewhere, with the chat on
/// show, below a text from outside, or while another chat is shown.
#[gpui_kit::test]
fn a_model_that_went_along_ends_with_its_folder(cx: &mut TestAppContext) {
    for case in ["shown", "below", "away"] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        if case == "away" {
            outside_text::share("Shared note", false, &pane, vcx);
        }
        for _ in 0..2 {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
        }
        match case {
            "below" => outside_text::share("Shared note", false, &pane, vcx),
            "away" => stores.navigation.update(vcx, |n, cx| n.open("c1", cx)),
            _ => {}
        }
        usually("", &stores, vcx);
        match case {
            "below" => outside_text::empty_by_hand(&pane, vcx),
            "away" => stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx)),
            _ => {}
        }
        vcx.run_until_parked();
        assert_eq!(next(&pane, vcx), goes("k", ""), "{case}");
    }
}

/// A folder whose model this account is not offered shows the account's. Taken
/// out of it, the chat stays on that one, though the other is offered later.
#[gpui_kit::test]
fn a_folders_model_that_is_not_offered_is_not_kept(cx: &mut TestAppContext) {
    for shared in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        daemon.on::<methods::FoldersDraftModel>(|p| {
            Ok(json!({"folderId": p["folderId"], "modelIds": ["later"]}))
        });
        usually("boats", &stores, vcx);
        if shared {
            outside_text::share("Shared note", false, &pane, vcx);
        }
        pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
        vcx.run_until_parked();
        daemon.on::<methods::ModelsList>(|_| {
            Ok(json!({
                "models": [{"id": "k", "name": "Kestrel"}, {"id": "later", "name": "Lark"}],
                "selectedId": "k",
            }))
        });
        store_of(&pane, vcx).update(vcx, |c, cx| c.refresh_models(cx));
        vcx.run_until_parked();
        assert_eq!(next(&pane, vcx), goes("k", ""));
        if shared {
            outside_text::empty_by_hand(&pane, vcx);
            assert_eq!(next(&pane, vcx), goes("k", ""), "the draft below");
        }
    }
}

/// A call from the new chat goes where a message from it would. Asked for
/// before the folder's model is known, it waits for that, in that chat alone.
#[gpui_kit::test]
fn a_call_goes_to_the_folder_on_its_model(cx: &mut TestAppContext) {
    for left in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(json!({
                "attachmentRoute": {"destination": "openWebUi"}, "voiceCall": true,
            }))
        });
        let ready = |vcx: &mut VisualTestContext| {
            store_of(&pane, vcx).read_with(vcx, |c, _| c.call_ready())
        };
        let lookup = daemon.hold::<methods::FoldersDraftModel>();
        usually("boats", &stores, vcx);
        assert!(!ready(vcx));
        pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::CallsStart>().is_empty());
        if left {
            // Another new chat, whose folder is asked for its model too.
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("kites".into(), cx));
            vcx.run_until_parked();
        }
        lookup.release();
        vcx.run_until_parked();
        assert!(ready(vcx));
        let calls = daemon.calls::<methods::CallsStart>();
        assert_eq!(calls.len(), usize::from(!left), "{calls:?}");
        if let Some(call) = calls.first() {
            assert_eq!(call["model"], "o");
            assert_eq!(call["folderId"], "boats");
        }
    }
}

/// The folder named at the message box follows the sidebar's: renamed, only to
/// be read, or gone. With no folder left to choose there is no row, as where none
/// was ever chosen.
#[gpui_kit::test]
fn the_folder_named_follows_the_list(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = folders_bench(cx);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(json!({
            "attachmentRoute": {"destination": "openWebUi"}, "chatInFolder": true,
        }))
    });
    usually("boats", &stores, vcx);
    let drawn = std::rc::Rc::new(std::cell::Cell::new(0));
    let count = drawn.clone();
    let _watch = vcx.update(|_, cx| cx.observe(&pane, move |_, _| count.set(count.get() + 1)));
    // None: no row. Some(None): a row that says No Folder.
    let row = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            p.new_chat_folder(cx).map(|row| row.folder.map(|f| f.1))
        })
    };
    let folder =
        |name: &str, can_write: bool| json!([{"id": "boats", "name": name, "canWrite": can_write}]);
    for (folders, named) in [
        (folder("Boats", true), Some("Boats")),
        (folder("Ships", true), Some("Ships")),
        (folder("Ships", false), None),
        (folder("Ships", true), Some("Ships")),
        (json!([]), None),
    ] {
        let answer = folders.clone();
        daemon.on::<methods::ChatsList>(move |_| Ok(json!({"chats": [], "folders": answer})));
        let before = drawn.get();
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        assert!(drawn.get() > before, "{folders}: not drawn anew");
        assert_eq!(row(vcx), named.map(|name| Some(name.into())), "{folders}");
    }
    // Taken out of a folder that is there, the row stays, and says so.
    daemon.on::<methods::ChatsList>(move |_| {
        Ok(json!({"chats": [], "folders": [{"id": "boats", "name": "Boats"}]}))
    });
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
    vcx.run_until_parked();
    assert_eq!(row(vcx), Some(None));
}

/// The switch moved while a call waits for the folder's model: it is the same
/// new chat, and the call starts in it as it is by then.
#[gpui_kit::test]
fn a_call_that_waits_goes_with_the_temporary_switch(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = folders_bench(cx);
    let lookup = daemon.hold::<methods::FoldersDraftModel>();
    usually("boats", &stores, vcx);
    pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::CallsStart>().is_empty());
    lookup.release();
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::CallsStart>();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["model"], "o");
    assert_eq!(calls[0]["temporary"], true);
}

/// Taken out of its folder, the chat ends keeping that folder's model as new
/// chats go elsewhere, and as New Chat is pressed: nobody picked it.
#[gpui_kit::test]
fn a_chat_taken_out_ends_its_model_with_the_usual_folder(cx: &mut TestAppContext) {
    for (elsewhere, pressed) in [("kites", false), ("", false), ("", true)] {
        let (_daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        pane.update(vcx, |p, cx| p.file_new_chat_in(None, cx));
        vcx.run_until_parked();
        assert_eq!(next(&pane, vcx), goes("o", ""));
        usually(elsewhere, &stores, vcx);
        if pressed {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
        }
        assert_eq!(next(&pane, vcx), goes("k", ""), "{elsewhere:?} {pressed}");
    }
}

/// A call waits in the new chat it was asked for in, and is gone with it:
/// another account, what comes in from outside, and New Chat, temporary or not,
/// each show another one.
#[gpui_kit::test]
fn a_call_that_waits_is_gone_with_its_new_chat(cx: &mut TestAppContext) {
    let mut started = vec![];
    for shown in [
        "account",
        "account, before the rest hears",
        "handoff",
        "temporary",
        "new chat",
    ] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        // They have the navigation start over for another account.
        if shown != "account, before the rest hears" {
            vcx.update(|_, cx| {
                crate::stores::chat_list::wire(&stores, cx);
                crate::stores::app_settings::wire(&stores, cx);
            });
        }
        stores.accounts.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        if shown == "temporary" {
            store_of(&pane, vcx).update(vcx, |c, _| c.prefs.temporary_by_default = true);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
        }
        let lookup = daemon.hold::<methods::FoldersDraftModel>();
        usually("boats", &stores, vcx);
        pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::CallsStart>().is_empty(), "{shown}");
        match shown {
            "account" | "account, before the rest hears" => {
                stores.accounts.update(vcx, |a, cx| {
                    a.adopt(
                        list(vec![
                            account("a", "Avery", false, true),
                            account("b", "Blake", true, true),
                        ]),
                        cx,
                    );
                });
            }
            "handoff" => {
                pane.update_in(vcx, |p, window, cx| {
                    p.open_handoff(None, Some("Go on".into()), window, cx);
                });
            }
            _ => {
                let temporary = shown == "temporary";
                stores
                    .navigation
                    .update(vcx, |n, cx| n.new_chat(temporary, cx));
            }
        }
        vcx.run_until_parked();
        lookup.release();
        vcx.run_until_parked();
        if !daemon.calls::<methods::CallsStart>().is_empty() {
            started.push(shown);
        }
    }
    assert!(started.is_empty(), "started for another one: {started:?}");
}

fn put_in(folder: Option<&str>, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    let folder = folder.map(str::to_string);
    pane.update(vcx, |p, cx| p.file_new_chat_in(folder, cx));
    vcx.run_until_parked();
}

fn own_page(folder: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    let folder = folder.to_string();
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder(folder, cx));
    vcx.run_until_parked();
}

/// Put back into the folder whose page it is, a chat is on that one's model when
/// new chats go elsewhere.
#[gpui_kit::test]
fn a_chat_put_back_goes_by_its_folder(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = folders_bench(cx);
    own_page("boats", &stores, vcx);
    put_in(None, &pane, vcx);
    put_in(Some("boats"), &pane, vcx);
    assert_eq!(next(&pane, vcx), goes("o", "boats"));
    usually("kites", &stores, vcx);
    assert_eq!(next(&pane, vcx), goes("o", "boats"));
}

/// New Chat, pressed over a chat that was put into the usual folder on the model
/// it had, is on the folder's.
#[gpui_kit::test]
fn new_chat_goes_by_the_usual_folder_it_was_in_already(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = folders_bench(cx);
    usually("boats", &stores, vcx);
    own_page("kites", &stores, vcx);
    put_in(Some("boats"), &pane, vcx);
    assert_eq!(next(&pane, vcx), goes("k", "boats"), "on the model it had");
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(next(&pane, vcx), goes("o", "boats"));
}

/// What a first message says of the pick in its box: the model picked there,
/// whatever this message goes to, or that there is none. Where New Chat shows
/// the account's model it says nothing.
#[gpui_kit::test]
fn a_first_message_tells_the_pick_of_its_box(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = folders_bench(cx);
    let store = store_of(&pane, vcx);
    let told = |vcx: &mut VisualTestContext| {
        store.read_with(vcx, |c, _| {
            let turn = c.turn_options(vec![]);
            (turn.model, turn.picked)
        })
    };
    let says = |model: &str, picked: Option<&str>| (Some(model.into()), picked.map(Into::into));
    assert_eq!(told(vcx), says("k", None));
    usually("boats", &stores, vcx);
    assert_eq!(told(vcx), says("o", Some("")), "the folder's");

    store.update(vcx, |c, cx| c.select_model("k", cx));
    vcx.run_until_parked();
    assert_eq!(told(vcx), says("k", Some("k")));
    // `@` is for the one message.
    let owl = serde_json::from_value(json!({"id": "o", "name": "Owl"})).unwrap();
    store.update(vcx, |c, cx| c.set_mention(Some(owl), cx));
    assert_eq!(told(vcx), says("o", Some("k")));
    store.update(vcx, |c, cx| c.set_mention(None, cx));

    // Of a comparison, too: the chat goes on with the one picked.
    let owl = serde_json::from_value(json!({"id": "o", "name": "Owl"})).unwrap();
    store.update(vcx, |c, cx| c.toggle_compare_with(owl, cx));
    let compared = store.read_with(vcx, |c, _| c.turn_options(vec![]));
    assert_eq!(compared.compare_models, ["k", "o"]);
    assert_eq!(compared.picked.as_deref(), Some("k"));
    store.update(vcx, |c, cx| c.clear_compare(cx));

    // Another box's pick is the account's by now: this one keeps its own.
    let listed = |models: serde_json::Value| {
        daemon.on::<methods::ModelsList>(move |_| Ok(json!({"models": models, "selectedId": "o"})));
    };
    listed(json!([{"id": "k", "name": "Kestrel"}, {"id": "o", "name": "Owl"}]));
    store.update(vcx, |c, cx| c.refresh_models(cx));
    vcx.run_until_parked();
    assert_eq!(told(vcx), says("k", Some("k")));
    // It is gone.
    listed(json!([{"id": "o", "name": "Owl"}]));
    store.update(vcx, |c, cx| c.refresh_models(cx));
    vcx.run_until_parked();
    assert_eq!(told(vcx), says("o", Some("")));

    // A folder's own page is another box, also on the account's model.
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("kites".into(), cx));
    vcx.run_until_parked();
    assert_eq!(told(vcx), says("o", Some("")));
}

/// A pick the daemon refuses is none: what the chat had before is back.
#[gpui_kit::test]
fn a_refused_pick_gives_way_to_the_one_before(cx: &mut TestAppContext) {
    for first in [false, true] {
        let (daemon, stores, pane, vcx) = folders_bench(cx);
        usually("boats", &stores, vcx);
        let store = store_of(&pane, vcx);
        if first {
            store.update(vcx, |c, cx| c.select_model("k", cx));
            vcx.run_until_parked();
        }
        daemon.on::<methods::ModelsSelect>(|_| {
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        });
        let refused = if first { "o" } else { "k" };
        store.update(vcx, |c, cx| c.select_model(refused, cx));
        vcx.run_until_parked();
        let back = if first { "k" } else { "o" };
        assert_eq!(next(&pane, vcx), goes(back, "boats"), "first {first}");
    }
}

/// The Temporary switch was just moved, and the list for that kind of chat is on
/// its way: a call names the account's model that went along.
#[gpui_kit::test]
fn a_call_right_after_the_temporary_switch_names_the_model(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = folders_bench(cx);
    let lists = daemon.hold::<methods::ModelsList>();
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(!store_of(&pane, vcx).read_with(vcx, |c, _| c.list_answered()));
    pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::CallsStart>();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["model"], "k");
    lists.release();
}

/// New Chat pressed while an empty one shows already: taken out of its folder,
/// that chat keeps the folder's model as any other does.
#[gpui_kit::test]
fn new_chat_pressed_twice_is_put_elsewhere_on_its_model(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = folders_bench(cx);
    usually("boats", &stores, vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    put_in(None, &pane, vcx);
    assert_eq!(next(&pane, vcx), goes("o", ""));
    put_in(Some("boats"), &pane, vcx);
    assert_eq!(next(&pane, vcx), goes("o", "boats"));
}

/// Words for a picked model that is gone go to no other as they are sent: Send empties
/// the box first, and a refusal puts them back there.
#[gpui_kit::test]
fn words_for_a_model_that_is_gone_are_sent_to_no_other(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = folders_bench(cx);
    let store = store_of(&pane, vcx);
    store.update(vcx, |c, cx| c.select_model("k", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.set_text("When is it low?", window, cx);
        });
    });
    wait_past_saves(vcx);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(json!({"models": [{"id": "o", "name": "Owl"}], "selectedId": "o"}))
    });
    store.update(vcx, |c, cx| c.refresh_models(cx));
    vcx.run_until_parked();
    daemon.on::<methods::TurnsSend>(|p| {
        let mut gone = conduit_daemon::protocol::error("resource.notFound", "gone");
        let model = p["model"].as_str().unwrap_or_default().to_string();
        gone.args.insert("model".into(), model);
        Err(gone)
    });
    for sent in 1..=2 {
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.submit(window, cx))
        });
        wait_past_saves(vcx);
        let sends = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sends.len(), sent);
        assert_eq!(sends[sent - 1]["model"], "k", "the {sent}. time");
        assert_eq!(composer_text(&pane, vcx), "When is it low?");
        assert!(store.read_with(vcx, |c, _| c.selected_model().is_none()));
    }
}

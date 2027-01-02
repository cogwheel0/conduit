//! A folder without a model of its own: its new chats stay with the account.

use super::*;
use crate::stores::navigation::NewChatPlace;

const AGENT: &str = "hermes:agent:default";
/// Of a Direct connection that is kept in the account.
const KEPT: &str = "direct:owui_1:heron";

/// New Chat is on `selected`, picked last in some chat, with `default` as the Default
/// Model.
fn list(selected: &str, default: Option<&str>) -> ModelList {
    ModelList {
        models: ["kestrel", "owl", AGENT, KEPT]
            .map(|id| ModelSummary {
                other_service: [AGENT, KEPT].contains(&id),
                ..model(id, id)
            })
            .into(),
        selected_id: Some(selected.into()),
        default_id: default.map(str::to_string),
        revision: 1,
        ..Default::default()
    }
}

fn says(daemon: &FakeDaemon, ids: &[&str], from_account: bool) {
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(
            json!({"folderId": "f1", "modelIds": ids, "fromAccount": from_account}),
        )
        .unwrap(),
    );
}

fn folder_chat(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ComposerStore> {
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
    daemon.returns::<methods::DraftsGet>(Draft::default());
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None));
    store.update(cx, |s, cx| {
        s.switch_new_chat(Some("f1".into()), true, false, "", cx);
        s.file_new_chat(filed(Some("f1")), cx);
    });
    cx.run_until_parked();
    store
}

fn filed(folder: Option<&str>) -> NewChatPlace {
    NewChatPlace {
        // The same new chat each time: moved by hand, then.
        id: 1,
        folder: folder.map(str::to_string),
        ..Default::default()
    }
}

fn goes_to(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Option<String> {
    store.read_with(cx, |s, _| {
        s.can_name_model()
            .then(|| s.turn_options(vec![]).model.unwrap_or_default())
    })
}

/// Nobody knows a model of the account's, as while its models can't be read: the chat
/// has none, and waits, whatever was picked last elsewhere. As the Default Model it is
/// the person's choice.
#[gpui_kit::test]
fn no_model_known_is_none_and_not_another_services(cx: &mut TestAppContext) {
    for (last, default, goes) in [
        (AGENT, None, None),
        (KEPT, None, None),
        (AGENT, Some(AGENT), Some(AGENT)),
    ] {
        for fails in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ModelsList>(list(last, default));
            if fails {
                daemon.on::<methods::FoldersDraftModel>(|_| {
                    Err(conduit_daemon::protocol::error("net.serverError", "down"))
                });
            } else {
                says(&daemon, &[], true);
            }
            let store = folder_chat(&daemon, cx);
            assert_eq!(
                goes_to(&store, cx).as_deref(),
                goes,
                "{last}, fails: {fails}"
            );
            assert_eq!(
                store.read_with(cx, |s, _| s.lacks_model()),
                goes.is_none(),
                "fails: {fails}"
            );

            // It is there once the models are.
            says(&daemon, &["owl"], true);
            store.update(cx, |s, cx| s.models_changed(cx));
            cx.run_until_parked();
            assert_eq!(goes_to(&store, cx).as_deref(), Some("owl"));
        }
    }
}

/// The account's model is not the folder's own: it changes with the Default Model, and
/// says nothing once the chat is out of the folder. A folder's own stays.
#[gpui_kit::test]
fn the_accounts_model_is_not_kept_as_the_folders(cx: &mut TestAppContext) {
    for own in [false, true] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(list(AGENT, None));
        says(&daemon, &["kestrel"], !own);
        let store = folder_chat(&daemon, cx);
        assert_eq!(goes_to(&store, cx).as_deref(), Some("kestrel"));
        // New Chat's pick is no pick of this chat's.
        assert_eq!(
            store.read_with(cx, |s, _| s.picked_here()).as_deref(),
            Some("")
        );

        says(&daemon, &["owl"], !own);
        let asked = daemon.hold::<methods::FoldersDraftModel>();
        store.update(cx, |s, cx| s.models_changed(cx));
        cx.run_until_parked();
        // Until the answer it stays as it is, and can be sent.
        assert_eq!(goes_to(&store, cx).as_deref(), Some("kestrel"));
        drop(asked);
        cx.run_until_parked();
        let now = if own { "kestrel" } else { "owl" };
        assert_eq!(goes_to(&store, cx).as_deref(), Some(now), "own: {own}");

        // Taken out by hand: the folder's own goes along, the account's does not.
        store.update(cx, |s, cx| s.file_new_chat(filed(None), cx));
        cx.run_until_parked();
        let out = if own { "kestrel" } else { AGENT };
        assert_eq!(goes_to(&store, cx).as_deref(), Some(out), "own: {own}");
    }
}

/// New Chat, on a model of another service that was picked last elsewhere, is put into
/// a folder by hand: it goes by the folder then. One picked in this very chat stays.
#[gpui_kit::test]
fn a_chat_put_into_a_folder_goes_by_it(cx: &mut TestAppContext) {
    for picked in [false, true] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(list(AGENT, None));
        daemon.returns::<methods::ModelsSelect>(list(AGENT, None));
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        says(&daemon, &["owl"], true);
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, None));
        store.update(cx, |s, cx| {
            s.switch_new_chat(None, false, false, "", cx);
            s.file_new_chat(filed(None), cx);
        });
        cx.run_until_parked();
        assert_eq!(goes_to(&store, cx).as_deref(), Some(AGENT));
        if picked {
            store.update(cx, |s, cx| s.select_model(AGENT, cx));
            cx.run_until_parked();
        }
        store.update(cx, |s, cx| s.file_new_chat(filed(Some("f1")), cx));
        cx.run_until_parked();
        let goes = if picked { AGENT } else { "owl" };
        assert_eq!(
            goes_to(&store, cx).as_deref(),
            Some(goes),
            "picked: {picked}"
        );
    }
}

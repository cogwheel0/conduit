//! Quick Ask's chat goes where new chats usually go, on that folder's model.

use serde_json::json;

use super::*;

#[gpui_kit::test]
fn the_first_message_goes_to_the_usual_folder_on_its_model(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(json!({
            "models": [{"id": "k", "name": "Kestrel"}, {"id": "o", "name": "Owl"}],
            "selectedId": "k",
        }))
    });
    daemon.on::<methods::FoldersDraftModel>(|p| {
        Ok(json!({"folderId": p["folderId"], "modelIds": ["o"]}))
    });
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |s, cx| s.refresh_models(cx));
    vcx.run_until_parked();
    let lookup = daemon.hold::<methods::FoldersDraftModel>();
    stores
        .navigation
        .update(vcx, |n, cx| n.set_usual_folder(Some("boats".into()), cx));
    vcx.run_until_parked();
    let sends = |vcx: &mut VisualTestContext| store.read_with(vcx, |s, _| s.can_name_model());
    assert!(!sends(vcx), "sent before the folder's model is known");
    lookup.release();
    vcx.run_until_parked();
    assert!(sends(vcx));

    // Each new exchange, and no longer once new chats go elsewhere.
    for (folder, model) in [(Some("boats"), "o"), (Some("boats"), "o"), (None, "k")] {
        stores.navigation.update(vcx, |n, cx| {
            n.set_usual_folder(folder.map(str::to_string), cx)
        });
        view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.send_text("High water?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        let sent = sent.last().unwrap();
        assert_eq!(sent["folderId"].as_str(), folder);
        assert_eq!(sent["model"], model);
    }
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 3);
}

/// The window can be made long after the setting was read.
#[gpui_kit::test]
fn a_window_opened_later_knows_the_usual_folder(cx: &mut TestAppContext) {
    let (_daemon, stores, view, vcx, _temp) = bench(cx);
    stores
        .navigation
        .update(vcx, |n, cx| n.set_usual_folder(Some("boats".into()), cx));
    let settings = view.read_with(vcx, |v, _| v.settings.clone());
    let later =
        vcx.update(|window, cx| cx.new(|cx| QuickAskView::new(stores, settings, window, cx)));
    let folder = later.read_with(vcx, |v, cx| {
        v.composer_store.read(cx).turn_options(vec![]).folder_id
    });
    assert_eq!(folder.as_deref(), Some("boats"));
}

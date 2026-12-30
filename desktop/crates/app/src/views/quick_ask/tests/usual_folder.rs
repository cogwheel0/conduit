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
        // It compares none, whatever the folder saved.
        Ok(json!({"folderId": p["folderId"], "modelIds": ["o", "k"], "compare": true}))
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
        let compared = sent["compareModels"].as_array();
        assert!(compared.is_none_or(Vec::is_empty), "{sent}");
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

/// A call from Quick Ask goes where its message would.
#[gpui_kit::test]
fn a_call_goes_to_the_usual_folder_on_its_model(cx: &mut TestAppContext) {
    use crate::views::chat::composer::ChatComposerEvent;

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
    let asked = std::rc::Rc::new(std::cell::RefCell::new(vec![]));
    let heard = asked.clone();
    let _watch = vcx.update(|_, cx| {
        cx.subscribe(&view, move |_, event: &QuickAskEvent, _| {
            if let QuickAskEvent::StartCall(goes_to) = event {
                heard.borrow_mut().push(goes_to.clone());
            }
        })
    });
    let lookup = daemon.hold::<methods::FoldersDraftModel>();
    stores
        .navigation
        .update(vcx, |n, cx| n.set_usual_folder(Some("boats".into()), cx));
    let call = |vcx: &mut VisualTestContext| {
        view.update(vcx, |v, cx| {
            v.composer
                .update(cx, |_, cx| cx.emit(ChatComposerEvent::StartCall))
        });
        vcx.run_until_parked();
    };
    call(vcx);
    assert!(asked.borrow().is_empty(), "before the model is known");
    lookup.release();
    vcx.run_until_parked();
    call(vcx);
    let goes_to = CallGoesTo {
        folder_id: Some("boats".into()),
        model: Some("o".into()),
    };
    assert_eq!(*asked.borrow(), [goes_to]);
}

/// Quick Ask's message leaves New Chat's pick to wait: it says that none was
/// picked here, or which one was.
#[gpui_kit::test]
fn the_message_says_what_was_picked_here(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    let listed = || {
        Ok(json!({
            "models": [{"id": "k", "name": "Kestrel"}, {"id": "o", "name": "Owl"}],
            "selectedId": "k",
        }))
    };
    daemon.on::<methods::ModelsList>(move |_| listed());
    daemon.on::<methods::ModelsSelect>(move |_| listed());
    vcx.run_until_parked();
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |s, cx| s.refresh_models(cx));
    vcx.run_until_parked();
    for picked in ["", "o"] {
        view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
        if !picked.is_empty() {
            store.update(vcx, |s, cx| s.select_model(picked, cx));
        }
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.send_text("High water?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.last().unwrap()["picked"], picked);
    }
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2);
}

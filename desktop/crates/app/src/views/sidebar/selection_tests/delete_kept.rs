//! Delete… for a chat the account may not delete, and for a selection with one.

use super::*;

/// Such a chat's menu has no Delete…, ⌘⌫ on it asks nothing, and a selection
/// offers it only while every chat of it can be deleted.
#[gpui_kit::test]
fn a_chat_that_may_not_be_deleted_is_not_offered_it(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({"chats": [
            {"id": "gone", "title": "Tide tables", "updatedAtMs": now, "menu": {"delete": true}},
            {"id": "kept", "title": "Bread starter", "updatedAtMs": now - 1},
        ]}))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    // Found by a search, on no page of the list.
    stores.chat_list.update(vcx, |c, _| {
        c.results = serde_json::from_value(serde_json::json!({"complete": true, "hits": [
            {"chatId": "found", "title": "Kiln notes", "updatedAtMs": 0,
                "summary": {"id": "found", "title": "Kiln notes", "updatedAtMs": 0}},
            {"chatId": "older", "title": "Kiln log", "updatedAtMs": 0, "deletable": true},
            {"chatId": "older-kept", "title": "Kiln plan", "updatedAtMs": 0},
        ]}))
        .ok();
    });
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    let menu = |id: &str, vcx: &mut VisualTestContext| {
        view.read_with(vcx, |s, cx| {
            let chat = s.stores.chat_list.read(cx).find(id).cloned().unwrap();
            (s.menu_items(&chat, cx).iter()).any(|(_, c)| *c == ChatCommand::Delete)
        })
    };
    assert_eq!((menu("gone", vcx), menu("kept", vcx)), (true, false));

    // Every confirmation is answered yes: what is asked is deleted.
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    daemon.on::<methods::ChatsDelete>(|_| Ok(serde_json::json!({"chats": []})));
    view.update(vcx, |s, cx| s.pick_chat("gone", Pick::Only, cx));
    assert!(view.read_with(vcx, |s, cx| s.deletes_selected(cx)));
    view.update(vcx, |s, cx| s.pick_chat("kept", Pick::Toggle, cx));
    assert!(!view.read_with(vcx, |s, cx| s.deletes_selected(cx)));
    view.update_in(vcx, |s, window, cx| {
        s.run_on_selection(&ChatCommand::Delete, window, cx)
    });
    view.update(vcx, |s, cx| s.end_selection(cx));
    for id in ["kept", "found", "older-kept", "unknown", "gone", "older"] {
        view.update_in(vcx, |s, window, cx| {
            s.run(id, ChatCommand::Delete, window, cx)
        });
    }
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::ChatsBulk>().is_empty());
    assert_eq!(
        daemon.calls::<methods::ChatsDelete>(),
        [
            serde_json::json!({"id": "gone"}),
            serde_json::json!({"id": "older"})
        ]
    );
}

/// With the keyboard in the list, Chat › Delete… is there only where the row it
/// is on, or every chosen chat, can be deleted: a folder always can.
#[gpui_kit::test]
fn delete_is_in_the_chat_menu_only_for_what_can_be_deleted(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({"chats": [
            {"id": "gone", "title": "Tide tables", "updatedAtMs": now, "menu": {"delete": true}},
            {"id": "kept", "title": "Bread starter", "updatedAtMs": now - 1},
        ]}))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    let offered = |vcx: &mut VisualTestContext| {
        view.update_in(vcx, |s, window, cx| {
            window.focus(&s.list_focus, cx);
            cx.notify();
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| {
            window.draw(cx).clear(cx);
            window.is_action_available(&DeleteChat, cx)
        })
    };
    for (row, there) in [
        (Some(KeyRow::Chat("gone".into())), true),
        (Some(KeyRow::Chat("kept".into())), false),
        (Some(KeyRow::PinnedInFolder("kept".into())), false),
        (Some(KeyRow::Folder("f1".into())), true),
        (Some(KeyRow::Chat("local:hermes_s2".into())), true),
        (None, false),
    ] {
        view.update(vcx, |s, _| s.cursor = row.clone());
        assert_eq!(offered(vcx), there, "{row:?}");
    }
    view.update(vcx, |s, cx| s.pick_chat("gone", Pick::Only, cx));
    assert!(offered(vcx));
    view.update(vcx, |s, cx| s.pick_chat("kept", Pick::Toggle, cx));
    assert!(!offered(vcx));
}

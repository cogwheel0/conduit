//! Send in a new chat without a model: the message waits for the servers' answer
//! and goes with the model that comes, once.

use super::*;
use crate::l10n::ActiveL10n as _;

fn listed(selected: Option<&str>) -> conduit_protocol::ModelList {
    conduit_protocol::ModelList {
        models: selected
            .map(|id| serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap())
            .into_iter()
            .collect(),
        selected_id: selected.map(str::to_string),
        account_unread: selected.is_none(),
        ..Default::default()
    }
}

/// A new chat whose account's models could not be read.
fn without_a_model(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Stores, Entity<ChatPane>, &mut VisualTestContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(listed(None));
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    daemon.returns::<methods::TurnsSend>(conduit_protocol::SendTurnAccepted {
        chat_id: "chat-new".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    lists_change(&pane, vcx);
    pane.update(vcx, |p, cx| p.composer.update(cx, |c, _| c.offline = false));
    (daemon, stores, pane, vcx)
}

fn lists_change(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.models_changed(cx))
    });
    vcx.run_until_parked();
}

fn write(pane: &Entity<ChatPane>, text: &str, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text(text, window, cx))
    });
}

fn press_send(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.submit(window, cx))
    });
    vcx.run_until_parked();
}

fn told(stores: &Stores, vcx: &mut VisualTestContext) -> Vec<String> {
    stores.toasts.read_with(vcx, |t, _| {
        t.toasts.iter().map(|t| t.message.to_string()).collect()
    })
}

/// Refused, then back: the first press after that sends. Pressed twice while the
/// servers are asked, the message goes once, and a list that comes meanwhile
/// doesn't send it early.
#[gpui_kit::test]
fn the_first_press_sends_once_the_server_is_back(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    let sent = || daemon.calls::<methods::TurnsSend>();
    let before = daemon.calls::<methods::ModelsRefresh>().len();
    write(&pane, "Any herons?", vcx);
    press_send(&pane, vcx);
    let unread = vcx.update(|_, cx| cx.l10n().voice_call_models_unread());
    assert_eq!(told(&stores, vcx), [unread]);
    assert!(sent().is_empty());

    let held = daemon.hold::<methods::ModelsRefresh>();
    daemon.returns::<methods::ModelsList>(listed(Some("k")));
    press_send(&pane, vcx);
    press_send(&pane, vcx);
    lists_change(&pane, vcx);
    assert!(sent().is_empty());
    let sending = |vcx: &mut VisualTestContext| {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.debug_bounds("composer-sending").is_some()
    };
    assert!(sending(vcx), "nothing shows that the press was taken");
    let asked = daemon.calls::<methods::ModelsRefresh>();
    assert_eq!(asked.len(), before + 2);
    assert_eq!(
        *asked.last().unwrap(),
        serde_json::json!({"asked": true, "wait": true})
    );

    held.release();
    vcx.run_until_parked();
    lists_change(&pane, vcx);
    assert!(!sending(vcx));
    let sent = sent();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["text"], "Any herons?");
    assert_eq!(sent[0]["model"], "k");
    let left = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(left, "");
}

/// The very first read of the list failed, so the chat has none at all: that is
/// told in the same words, and one press sends once the server is back.
#[gpui_kit::test]
fn one_press_is_enough_without_any_list(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon
        .once::<methods::ModelsList>(Err(conduit_daemon::protocol::error("server.error", "down")));
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    vcx.run_until_parked();
    write(&pane, "Any herons?", vcx);
    daemon
        .once::<methods::ModelsList>(Err(conduit_daemon::protocol::error("server.error", "down")));
    press_send(&pane, vcx);
    let unread = vcx.update(|_, cx| cx.l10n().voice_call_models_unread());
    assert_eq!(told(&stores, vcx), [unread]);
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
    daemon.returns::<methods::ModelsList>(listed(Some("k")));
    press_send(&pane, vcx);
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["text"], "Any herons?");
}

/// A list that was read and is empty: there is nothing to try again for.
#[gpui_kit::test]
fn an_empty_list_says_that_there_are_none(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList::default());
    write(&pane, "Any herons?", vcx);
    press_send(&pane, vcx);
    let none = vcx.update(|_, cx| cx.l10n().no_models_available());
    assert_eq!(told(&stores, vcx), [none]);
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
}

/// What is no longer the message that was sent doesn't go by itself, and its
/// words stay where they were written.
#[gpui_kit::test]
fn a_message_changed_or_left_meanwhile_does_not_go(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    for left in [false, true] {
        daemon.returns::<methods::ModelsList>(listed(None));
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        lists_change(&pane, vcx);
        write(&pane, "Any herons?", vcx);
        let held = daemon.hold::<methods::ModelsRefresh>();
        press_send(&pane, vcx);
        assert!(
            daemon.calls::<methods::TurnsSend>().is_empty(),
            "sent at once, left: {left}"
        );
        if left {
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        } else {
            write(&pane, "Any herons? Or egrets", vcx);
        }
        vcx.run_until_parked();
        daemon.returns::<methods::ModelsList>(listed(Some("k")));
        held.release();
        vcx.run_until_parked();
        assert!(
            daemon.calls::<methods::TurnsSend>().is_empty(),
            "left: {left}"
        );
        if !left {
            let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
            assert_eq!(text, "Any herons? Or egrets");
        }
    }
}

/// A file waits for the same model, which says where it goes; the message takes
/// it along, in the folder it was written for.
#[gpui_kit::test]
fn a_file_and_the_folder_go_along(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(serde_json::json!({"folderId": "f1", "modelIds": []})).unwrap(),
    );
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
    vcx.run_until_parked();
    write(&pane, "Any herons?", vcx);
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.attachments.push(uploaded("tides.txt"));
            cx.notify()
        })
    });
    daemon.returns::<methods::ModelsList>(listed(Some("k")));
    press_send(&pane, vcx);
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["fileIds"], serde_json::json!(["file-tides.txt"]));
    assert_eq!(sent[0]["folderId"], "f1");
    assert_eq!(sent[0]["model"], "k");
}

/// The list that comes counts the picks made in its chat, which is no change of the
/// message: after a pick in an earlier new chat, and out of a chat with one.
#[gpui_kit::test]
fn a_list_with_other_picks_sends_the_message(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    let listed = |id: Option<&str>, revision| conduit_protocol::ModelList {
        revision,
        ..listed(id)
    };
    for (at, (was, comes, from_a_chat)) in [(0, 2, false), (3, 0, true), (3, 5, true)]
        .into_iter()
        .enumerate()
    {
        if from_a_chat {
            daemon.returns::<methods::ModelsList>(listed(Some("k"), was));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let down = || Err(conduit_daemon::protocol::error("server.error", "down"));
            daemon.on::<methods::ModelsList>(move |_| down());
        } else {
            daemon.returns::<methods::ModelsList>(listed(None, was));
        }
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        write(&pane, "Any herons?", vcx);
        let held = daemon.hold::<methods::ModelsRefresh>();
        press_send(&pane, vcx);
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), at);
        daemon.returns::<methods::ModelsList>(listed(Some("k"), comes));
        held.release();
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), at + 1, "{was} {comes} {from_a_chat}");
        assert_eq!(sent[at]["text"], "Any herons?");
    }
}

/// Send can't be pressed for a moment as the model comes: the message goes once it can.
#[gpui_kit::test]
fn a_held_message_outlasts_what_passes(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Passes {
        APanel,
        Offline,
        ANewDaemon,
        TheFoldersModel,
    }
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(serde_json::json!({"folderId": "f1", "modelIds": []})).unwrap(),
    );
    for (at, passes) in [
        Passes::APanel,
        Passes::Offline,
        Passes::ANewDaemon,
        Passes::TheFoldersModel,
    ]
    .into_iter()
    .enumerate()
    {
        let sent = || daemon.calls::<methods::TurnsSend>().len();
        daemon.returns::<methods::ModelsList>(listed(None));
        let folder = daemon.hold::<methods::FoldersDraftModel>();
        if passes == Passes::TheFoldersModel {
            // Its model is asked for since the chat was opened, and the list failed.
            daemon.on::<methods::ModelsList>(|_| {
                Err(conduit_daemon::protocol::error("server.error", "down"))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
        } else {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        }
        vcx.run_until_parked();
        write(&pane, "Any herons?", vcx);
        let held = daemon.hold::<methods::ModelsRefresh>();
        press_send(&pane, vcx);
        daemon.returns::<methods::ModelsList>(listed(Some("k")));
        let on = |on: bool, vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| match passes {
                Passes::APanel => p.composer.update(cx, |c, cx| match on {
                    true => c.open_web_page(window, cx),
                    false => c.close_panel(window, cx),
                }),
                Passes::Offline => p.composer.update(cx, |c, cx| {
                    c.offline = on;
                    cx.notify()
                }),
                Passes::ANewDaemon if on => p.composer_store.update(cx, |c, cx| c.reconnected(cx)),
                _ => {}
            });
            vcx.run_until_parked();
        };
        on(true, vcx);
        held.release();
        if passes != Passes::ANewDaemon {
            vcx.run_until_parked();
            assert_eq!(sent(), at, "{passes:?}, too soon");
        }
        on(false, vcx);
        folder.release();
        vcx.run_until_parked();
        assert_eq!(sent(), at + 1, "{passes:?}");
    }
}

/// Sent in a folder's new chat before the folder has said its model: that shows, and the
/// message goes once, with the folder's model or else the account's. Where there is
/// neither, the servers are asked for one as ever.
#[gpui_kit::test]
fn a_message_waits_for_its_folders_model(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    let both = || conduit_protocol::ModelList {
        models: ["k", "folders"]
            .map(|id| serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap())
            .into(),
        selected_id: Some("k".into()),
        ..Default::default()
    };
    let sent = || daemon.calls::<methods::TurnsSend>();
    for (at, (found, list, model)) in [
        (Some("folders"), both(), Some("folders")),
        (None, both(), Some("k")),
        (None, listed(None), None),
    ]
    .into_iter()
    .enumerate()
    {
        daemon.returns::<methods::ModelsList>(list);
        daemon.returns::<methods::FoldersDraftModel>(
            serde_json::from_value(
                serde_json::json!({"folderId": "f1", "modelIds": Vec::from_iter(found)}),
            )
            .unwrap(),
        );
        let folder = daemon.hold::<methods::FoldersDraftModel>();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        stores
            .navigation
            .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
        vcx.run_until_parked();
        write(&pane, "Any herons?", vcx);
        press_send(&pane, vcx);
        press_send(&pane, vcx);
        assert_eq!(sent().len(), at, "{found:?}, too soon");
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        assert!(
            vcx.debug_bounds("composer-sending").is_some(),
            "nothing shows that the press was taken"
        );
        let refreshed = daemon.calls::<methods::ModelsRefresh>().len();
        folder.release();
        vcx.run_until_parked();
        let Some(model) = model else {
            assert_eq!(sent().len(), at);
            assert!(daemon.calls::<methods::ModelsRefresh>().len() > refreshed);
            let unread = vcx.update(|_, cx| cx.l10n().voice_call_models_unread());
            assert!(told(&stores, vcx).contains(&unread));
            continue;
        };
        let sent = sent();
        assert_eq!(sent.len(), at + 1, "{found:?}");
        assert_eq!(sent[at]["model"], model);
        assert_eq!(sent[at]["folderId"], "f1");
    }
}

/// The folder says that it has no model while the list asked for is still out: that
/// one is waited for.
#[gpui_kit::test]
fn a_folder_without_a_model_waits_for_the_list(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(serde_json::json!({"folderId": "f1", "modelIds": []})).unwrap(),
    );
    let folder = daemon.hold::<methods::FoldersDraftModel>();
    daemon.on::<methods::ModelsList>(|_| {
        Err(conduit_daemon::protocol::error("server.error", "down"))
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
    vcx.run_until_parked();
    // No list at all.
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    vcx.run_until_parked();
    write(&pane, "Any herons?", vcx);
    daemon.returns::<methods::ModelsList>(listed(Some("k")));
    let list = daemon.hold::<methods::ModelsList>();
    let held = |vcx: &mut VisualTestContext| {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.debug_bounds("composer-sending").is_some()
    };
    press_send(&pane, vcx);
    assert!(held(vcx));
    folder.release();
    vcx.run_until_parked();
    assert!(held(vcx), "given up");
    assert!(daemon.calls::<methods::TurnsSend>().is_empty(), "too soon");
    list.release();
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["text"], "Any herons?");
}

/// Out of an open chat the list of the new one is asked for just after its folder's model:
/// whichever comes first, the message goes once both are there, once.
#[gpui_kit::test]
fn a_folders_message_waits_for_the_first_list_too(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    daemon.returns::<methods::ModelsList>(listed(Some("k")));
    for (at, (found, folder_first)) in [
        (None, true),
        (None, false),
        (Some("k"), true),
        (Some("k"), false),
    ]
    .into_iter()
    .enumerate()
    {
        let case = format!("{found:?}, folder first: {folder_first}");
        daemon.returns::<methods::FoldersDraftModel>(
            serde_json::from_value(
                serde_json::json!({"folderId": "f1", "modelIds": Vec::from_iter(found)}),
            )
            .unwrap(),
        );
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let folder = daemon.hold::<methods::FoldersDraftModel>();
        let list = daemon.hold::<methods::ModelsList>();
        stores
            .navigation
            .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
        vcx.run_until_parked();
        write(&pane, "Any herons?", vcx);
        press_send(&pane, vcx);
        match folder_first {
            true => folder.release(),
            false => list.release(),
        }
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsSend>().len(),
            at,
            "{case}, too soon"
        );
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        assert!(
            vcx.debug_bounds("composer-sending").is_some(),
            "{case}, given up"
        );
        match folder_first {
            true => list.release(),
            false => folder.release(),
        }
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), at + 1, "{case}");
        assert_eq!(sent[at]["text"], "Any herons?");
        assert_eq!(sent[at]["model"], "k");
    }
}

/// Another area opened while the message waits is leaving the chat, also where somebody
/// is back before the model comes: the words stay, and nothing is said of them.
#[gpui_kit::test]
fn a_message_left_for_another_area_does_not_go(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    for (back, comes) in [(false, true), (true, true), (false, false)] {
        daemon.returns::<methods::ModelsList>(listed(None));
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        lists_change(&pane, vcx);
        write(&pane, "Any herons?", vcx);
        let before = told(&stores, vcx);
        let held = daemon.hold::<methods::ModelsRefresh>();
        press_send(&pane, vcx);
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
        vcx.run_until_parked();
        if back {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
        }
        daemon.returns::<methods::ModelsList>(listed(comes.then_some("k")));
        held.release();
        vcx.run_until_parked();
        let what = format!("back: {back}, a model: {comes}");
        assert!(daemon.calls::<methods::TurnsSend>().is_empty(), "{what}");
        assert_eq!(told(&stores, vcx), before, "{what}");
        let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
        assert_eq!(text, "Any herons?", "{what}");
    }
}

/// Changed while the servers are asked and then left, no message is held any more: that
/// no model came isn't said over the other area either.
#[gpui_kit::test]
fn a_changed_message_that_is_left_says_nothing(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = without_a_model(cx);
    write(&pane, "Any herons?", vcx);
    let held = daemon.hold::<methods::ModelsRefresh>();
    press_send(&pane, vcx);
    write(&pane, "Any herons? Or egrets", vcx);
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(crate::stores::navigation::AreaItem::AllNotes, cx)
    });
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert!(told(&stores, vcx).is_empty(), "{:?}", told(&stores, vcx));
}

/// A list asked for while the servers are, and that fails or is the old one, is not the
/// one waited for, though it would come first.
#[gpui_kit::test]
fn a_list_asked_for_meanwhile_ends_no_wait(cx: &mut TestAppContext) {
    for fails in [true, false] {
        let (daemon, stores, pane, vcx) = without_a_model(cx);
        write(&pane, "Any herons?", vcx);
        let refresh = daemon.hold::<methods::ModelsRefresh>();
        press_send(&pane, vcx);
        let lists = daemon.hold::<methods::ModelsList>();
        if fails {
            daemon.on::<methods::ModelsList>(|_| {
                Err(conduit_daemon::protocol::error("server.error", "down"))
            });
        }
        let asked = daemon.calls::<methods::ModelsList>().len();
        lists_change(&pane, vcx);
        daemon.returns::<methods::ModelsList>(listed(Some("k")));
        refresh.release();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ModelsList>().len(), asked + 2);
        lists.release_one();
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsSend>().is_empty());
        assert!(told(&stores, vcx).is_empty(), "fails: {fails}");
        lists.release();
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), 1, "fails: {fails}");
        assert_eq!(sent[0]["text"], "Any herons?");
    }
}

//! What ends a name field.

use super::*;

/// Return on the name a chat has chooses it. A field left without a
/// change chooses nothing.
#[gpui_kit::test]
fn return_on_an_unchanged_name_saves_it_and_leaving_the_field_does_not(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let daemon = two_chats_and_a_folder();
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    for (leaves, saved) in [(false, 1), (true, 1)] {
        view.update_in(vcx, |s, window, cx| s.start_rename("chat-a", window, cx));
        vcx.run_until_parked();
        let field = view.read_with(vcx, |s, _| s.rename_input()).unwrap();
        if leaves {
            field.update(vcx, |_, cx| cx.emit(InputEvent::Blur));
            vcx.run_until_parked();
        } else {
            // A test's Return also types over what is selected: nothing, now.
            vcx.simulate_keystrokes("end enter");
        }
        view.read_with(vcx, |s, _| assert_eq!(s.name_target(), None));
        assert_eq!(daemon.calls::<methods::ChatsRename>().len(), saved);
    }
}

/// A title drawn without the markup it is stored with is renamed as it is
/// stored: a word added to it leaves the rest alone.
#[gpui_kit::test]
fn rename_offers_the_title_as_it_is_stored(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let daemon = two_chats_and_a_folder();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value::<conduit_protocol::ChatList>(serde_json::json!({
            "chats": [{"id": "chat-a", "title": "@Tide bell when?",
                "storedTitle": "<@M:tide|Tide bell> when?",
                "updatedAtMs": Local::now().timestamp_millis()}],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    view.update_in(vcx, |s, window, cx| s.start_rename("chat-a", window, cx));
    vcx.simulate_keystrokes("end");
    vcx.simulate_input(" Now");
    vcx.simulate_keystrokes("enter");
    assert_eq!(
        daemon.calls::<methods::ChatsRename>(),
        vec![serde_json::json!({"id": "chat-a", "title": "<@M:tide|Tide bell> when? Now"})]
    );
}

/// A folder's name that only the server knows is taken: that is said, once, and the
/// field is back with it, for a new folder as for a rename.
#[gpui_kit::test]
fn a_name_the_server_finds_taken_is_in_the_field_again(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    for new in [false, true] {
        let daemon = two_chats_and_a_folder();
        let taken = || {
            Err(conduit_daemon::protocol::error(
                "resource.conflict",
                "taken",
            ))
        };
        daemon.on::<methods::FoldersRename>(move |_| taken());
        daemon.on::<methods::FoldersCreate>(move |_| taken());
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            let target = match new {
                true => NameTarget::NewFolder { parent: None },
                false => NameTarget::Folder("recipes".into()),
            };
            s.edit_name(target, "Recipes".into(), window, cx);
            let field = s.rename_input().unwrap();
            field.update(cx, |f, cx| f.set_value("Garden", window, cx));
            s.commit_rename(window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::FoldersRename>().len()
                + daemon.calls::<methods::FoldersCreate>().len(),
            1
        );
        let field = view
            .read_with(vcx, |s, _| s.rename_input())
            .expect("the field again");
        assert_eq!(field.read_with(vcx, |f, _| f.value().to_string()), "Garden");
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, 0, "said a second time");
    }
}

/// Ordering: a name is taken, here or as the server says, another account signs in while
/// that is said, and it is closed. The name is in no field of the next account.
#[gpui_kit::test]
fn a_taken_name_is_not_offered_to_the_next_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::other;
    use conduit_protocol::methods;
    for (name, switched) in [("Recipes", true), ("Garden", true), ("Recipes", false)] {
        let daemon = two_chats_and_a_folder();
        daemon.on::<methods::FoldersCreate>(|_| {
            Err(conduit_daemon::protocol::error(
                "resource.conflict",
                "taken",
            ))
        });
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::HeldAnswers::default()));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.edit_name(
                NameTarget::NewFolder { parent: None },
                name.into(),
                window,
                cx,
            );
            s.commit_rename(window, cx);
        });
        vcx.run_until_parked();
        if switched {
            stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
            vcx.run_until_parked();
        }
        let said = vcx.update(|_, cx| {
            let held = cx.global_mut::<crate::shell::sheet::HeldAnswers>();
            held.0.pop().expect("the alert")
        });
        said.send(true).unwrap();
        vcx.run_until_parked();
        let field = view.read_with(vcx, |s, _| s.rename_input());
        assert_eq!(field.is_none(), switched, "{name}");
    }
}

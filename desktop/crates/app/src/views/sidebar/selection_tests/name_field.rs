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

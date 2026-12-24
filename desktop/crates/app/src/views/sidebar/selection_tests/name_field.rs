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
    for (leaves, saved) in [(true, 0), (false, 1)] {
        view.update_in(vcx, |s, window, cx| s.start_rename("chat-a", window, cx));
        vcx.run_until_parked();
        if leaves {
            let field = view.read_with(vcx, |s, _| s.rename_input()).unwrap();
            field.update(vcx, |_, cx| cx.emit(InputEvent::Blur));
            vcx.run_until_parked();
        } else {
            vcx.simulate_keystrokes("enter");
        }
        view.read_with(vcx, |s, _| assert_eq!(s.name_target(), None));
        assert_eq!(daemon.calls::<methods::ChatsRename>().len(), saved);
    }
}

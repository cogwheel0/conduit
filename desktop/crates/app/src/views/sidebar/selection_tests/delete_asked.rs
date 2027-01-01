//! Whose the question before a delete is.

use conduit_protocol::methods;

use super::*;
use crate::stores::accounts::tests::other;
use crate::views::sheet::bench::wrongly_asked;

/// The question before a chat, chosen chats or a folder is deleted closes as another
/// account takes charge, and deletes nothing there.
#[gpui_kit::test]
fn a_delete_is_asked_of_one_account(cx: &mut TestAppContext) {
    let mut wrong = vec![];
    for what in ["chat", "chats", "folder"] {
        for next in [None, Some(other())] {
            let daemon = two_chats_and_a_folder();
            let (stores, view, vcx) = bench_on(daemon.clone(), cx);
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            let sent = || {
                daemon.calls::<methods::ChatsDelete>().len()
                    + daemon.calls::<methods::ChatsBulk>().len()
                    + daemon.calls::<methods::FoldersDelete>().len()
            };
            let found = wrongly_asked(&stores, next, sent, vcx, |vcx| {
                view.update_in(vcx, |s, window, cx| match what {
                    "chat" => {
                        s.run("chat-a", ChatCommand::Delete, window, cx);
                    }
                    "chats" => {
                        s.pick_chat("chat-a", Pick::Only, cx);
                        s.pick_chat("chat-b", Pick::Toggle, cx);
                        s.run_on_selection(&ChatCommand::Delete, window, cx);
                    }
                    _ => {
                        s.confirm_delete_folder("recipes", window, cx);
                    }
                })
            });
            wrong.extend(found.map(|w| format!("{what}, {w}")));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

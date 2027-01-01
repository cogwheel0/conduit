//! Whose a question is that is asked while the accounts are read again.

use conduit_protocol::{AccountList, PrimaryAccount, methods};
use futures::FutureExt as _;

use super::*;
use crate::shell::sheet::{AutoAnswer, SheetSpec};
use crate::stores::accounts::tests::{other, two};
use crate::views::notes::{NoteCommand, run};

/// Asked while the accounts are read again, as after conduitd started anew, a question
/// stays up once the same account is known to be in charge, and its Yes counts. With
/// another in charge it is a No.
#[gpui_kit::test]
fn a_question_asked_while_the_accounts_are_read_is_its_accounts(cx: &mut gpui_kit::TestAppContext) {
    let libre_chat = |id: &str| AccountList {
        primary: PrimaryAccount::LibreChat,
        active_libre_chat_account_id: Some(id.into()),
        ..two()
    };
    for (what, before, after, counts) in [
        ("the same account", two(), two(), true),
        ("another account", two(), other(), false),
        ("LibreChat's", libre_chat("l"), libre_chat("l"), true),
        ("LibreChat's other", libre_chat("l"), libre_chat("m"), false),
    ] {
        let (_daemon, stores, vcx) = bench::bench(cx);
        vcx.update(|_, cx| cx.set_global(AutoAnswer(None)));
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(before, cx);
            a.reset(cx);
        });
        let spec = SheetSpec::new("Delete the note?", "It is gone then.", "Delete", "Cancel");
        let asked = vcx.update(|window, cx| ask_for_account(&stores, window, spec, cx));
        vcx.run_until_parked();
        assert!(vcx.has_pending_prompt(), "{what}: it wasn't asked");
        stores.accounts.update(vcx, |a, cx| a.adopt(after, cx));
        vcx.run_until_parked();
        vcx.simulate_prompt_answer("Delete");
        vcx.run_until_parked();
        assert_eq!(asked.now_or_never(), Some(counts), "{what}");
    }
}

/// So a note's Delete, confirmed once the accounts are there, is sent.
#[gpui_kit::test]
fn a_notes_delete_confirmed_after_the_accounts_were_read_is_sent(
    cx: &mut gpui_kit::TestAppContext,
) {
    let (daemon, stores, vcx) = bench::bench(cx);
    vcx.update(|_, cx| cx.set_global(AutoAnswer(None)));
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(two(), cx);
        a.reset(cx);
    });
    vcx.update(|window, cx| run(&stores, "n1", NoteCommand::Delete, window, cx));
    vcx.run_until_parked();
    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    vcx.run_until_parked();
    vcx.simulate_prompt_answer("Delete");
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::NotesDelete>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["accountId"], "a");
}

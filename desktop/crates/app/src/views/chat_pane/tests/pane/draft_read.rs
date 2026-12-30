//! The message box while its chat's draft is read, and when it can't be.

use std::sync::{Arc, Mutex};

use super::*;
use crate::ConnectionEvent;
use crate::stores::router::RouterEvent;

/// While its draft is read the composer takes no input: typing
/// changes nothing and Send is unavailable (a file already added
/// included). Once the read lands, the stored draft shows and the
/// field takes typing after it.
#[gpui_kit::test]
fn a_composer_takes_no_input_while_its_draft_is_read(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::DraftsGet>(|_| {
        Ok(serde_json::json!({"text": "Pea trellis plan", "stored": true}))
    });
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.focus_composer(window, cx);
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("notes.md")], cx)
        });
    });
    vcx.simulate_input("the beds");
    vcx.run_until_parked();
    assert_eq!(text_of(&pane, vcx), "", "typed into a draft not read yet");
    // Online (the bench has no connection): only the read holds Send.
    let sends = |pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, _, cx| {
            p.composer.update(cx, |c, _| c.offline = false);
            p.composer.read(cx).can_send(cx)
        })
    };
    assert!(!sends(&pane, vcx), "Send offered while the draft is read");
    read.release();
    vcx.run_until_parked();
    assert_eq!(text_of(&pane, vcx), "Pea trellis plan");
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(", north side");
    vcx.run_until_parked();
    assert_eq!(text_of(&pane, vcx), "Pea trellis plan, north side");
    assert!(sends(&pane, vcx), "Send still held once the draft was read");
}

/// The daemon starts again, and says only a moment later who is in charge: the
/// same account keeps what is in its box, also what could not be saved yet, and
/// that is saved then. Another account finds none of it.
#[gpui_kit::test]
fn a_restarted_daemon_leaves_the_box_to_its_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    for (next, left) in [("a", "Which beans first? And carrots"), ("b", "")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let told = |id: &str, vcx: &mut VisualTestContext| {
            let accounts = [("a", "Avery"), ("b", "Blake")];
            let accounts = accounts.map(|(at, name)| account(at, name, at == id, true));
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(list(accounts.to_vec()), cx));
            vcx.run_until_parked();
        };
        told("a", vcx);
        let kept = std::sync::Arc::new(std::sync::Mutex::new((true, String::new())));
        daemon.on::<methods::DraftsGet>({
            let kept = kept.clone();
            move |_| Ok(serde_json::json!({"text": kept.lock().unwrap().1, "stored": true}))
        });
        daemon.on::<methods::DraftsSave>({
            let kept = kept.clone();
            move |p| {
                let mut kept = kept.lock().unwrap();
                if !kept.0 {
                    return Err(conduit_daemon::RpcError::new(
                        conduit_protocol::ErrorCode::Timeout,
                    ));
                }
                kept.1 = p["text"].as_str().unwrap_or_default().to_string();
                Ok(serde_json::json!({"text": kept.1, "stored": true}))
            }
        });
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input("Which beans first?");
        wait_past_saves(vcx);
        assert_eq!(kept.lock().unwrap().1, "Which beans first?");

        // Nothing can be saved, nor is it known whose it is.
        kept.lock().unwrap().0 = false;
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        vcx.simulate_input(" And carrots");
        wait_past_saves(vcx);
        assert_eq!(
            text_of(&pane, vcx),
            "Which beans first? And carrots",
            "gone while the account was not known"
        );

        *kept.lock().unwrap() = match next {
            "a" => (true, "Which beans first?".into()),
            _ => (true, String::new()),
        };
        told(next, vcx);
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), left, "{next}");
        assert_eq!(kept.lock().unwrap().1, left, "{next}");
    }
}

/// The service that started again hears which chat is on screen: refused while it
/// does not know whose it is, once it does. One left meanwhile is read up to then.
#[gpui_kit::test]
fn a_restarted_daemon_hears_which_chat_is_on_screen(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let told = |vcx: &mut VisualTestContext| {
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        vcx.run_until_parked();
    };
    told(vcx);
    daemon.returns::<methods::ChatsSetShown>(conduit_protocol::OkResult { ok: true });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let shown = || daemon.calls::<methods::ChatsSetShown>();
    let c1 = serde_json::json!({"view": "main", "chatId": "c1"});
    assert_eq!(shown(), std::slice::from_ref(&c1));

    stores.accounts.update(vcx, |a, cx| a.reset(cx));
    daemon.once::<methods::ChatsSetShown>(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::SessionExpired,
    )));
    let request = stores
        .connection
        .read_with(vcx, |c, _| c.handshake_request());
    let session = ConnectionEvent::Connected {
        handshake: Box::new(crate::stores::session::tests::handshake(None)),
        request,
    };
    pane.update(vcx, |p, cx| p.on_connection(&session, cx));
    vcx.run_until_parked();
    assert_eq!(shown(), [c1.clone(), c1.clone()]);
    told(vcx);
    assert_eq!(shown(), [c1.clone(), c1.clone(), c1.clone()]);

    stores.accounts.update(vcx, |a, cx| a.reset(cx));
    let left = pane.update(vcx, |p, cx| p.chat_left(cx));
    assert_eq!(left.as_deref(), Some("c1"));
}

/// A prefill that arrives while the chat's saved draft is read waits
/// for it, then goes in at the caret, after the draft: the saved
/// draft is never written over, nor saved without it.
#[gpui_kit::test]
fn a_prefill_given_during_the_draft_read_goes_in_after_the_draft(cx: &mut TestAppContext) {
    for saved in ["Pea trellis plan ", ""] {
        let (daemon, stores, pane, vcx) = bench(cx);
        daemon.on::<methods::DraftsGet>(move |_| {
            Ok(serde_json::json!({"text": saved, "stored": true}))
        });
        daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
        let read = daemon.hold::<methods::DraftsGet>();
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            assert!(p.composer_store.read(cx).draft_reading());
            let ticket = p.composer_store.read(cx).ticket();
            p.take_given_text(ticket, "/plan ", window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(
            text_of(&pane, vcx),
            "",
            "the prefill went in before the draft"
        );
        read.release();
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), format!("{saved}/plan "));
        assert!(
            saves(&daemon).iter().all(|t| t.starts_with(saved)),
            "the prefill was saved over the draft: {:?}",
            saves(&daemon)
        );
    }
}

/// The chat's id moves while its draft is read: the read is this
/// composer's, so it lands on the chat under its new id, and nothing
/// is ever written under the old one.
#[gpui_kit::test]
fn a_draft_read_lands_on_its_chat_after_the_id_moved(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::DraftsGet>(|_| {
        Ok(serde_json::json!({"text": "Pea trellis plan", "stored": true}))
    });
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, _, cx| {
        p.composer_store
            .update(cx, |s, cx| s.rekey_chat("c1", "c9", cx))
    });
    read.release();
    vcx.run_until_parked();
    assert_eq!(text_of(&pane, vcx), "Pea trellis plan");
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(", north side");
    wait_past_saves(vcx);
    let calls = daemon.calls::<methods::DraftsSave>();
    assert!(
        calls.iter().all(|c| c["chatId"] == "c9"),
        "a draft was written under the old id: {calls:?}"
    );
    assert_eq!(
        saves(&daemon),
        vec!["Pea trellis plan, north side".to_string()]
    );
}

/// Left before the draft read landed (typing then is not taken):
/// nothing is written, and the stored draft stays as it was.
#[gpui_kit::test]
fn leaving_before_the_draft_read_lands_writes_nothing(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::DraftsGet>(|p| {
        let text = if p["chatId"] == "c1" {
            "Pea trellis plan "
        } else {
            ""
        };
        Ok(serde_json::json!({"text": text, "stored": true}))
    });
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("the beds");
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    read.release();
    for _ in 0..2 {
        vcx.executor()
            .advance_clock(std::time::Duration::from_millis(500));
        vcx.run_until_parked();
    }
    assert!(
        daemon.calls::<methods::DraftsSave>().is_empty(),
        "a draft was written: {:?}",
        daemon.calls::<methods::DraftsSave>()
    );
}

/// A draft read that fails ends the wait as a read does: the
/// prefill lands.
#[gpui_kit::test]
fn a_prefill_lands_when_the_draft_read_fails(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.once::<methods::DraftsGet>(Err(conduit_daemon::protocol::error(
        "rpc.timeout",
        "no draft",
    )));
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        let ticket = p.composer_store.read(cx).ticket();
        p.take_given_text(ticket, "/plan ", window, cx);
    });
    vcx.run_until_parked();
    read.release();
    vcx.run_until_parked();
    let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(text, "/plan ");
}

/// Two prefills given while the draft is read both land, in order.
#[gpui_kit::test]
fn every_prefill_given_while_the_draft_is_read_lands(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        let ticket = p.composer_store.read(cx).ticket();
        p.take_given_text(ticket, "/plan ", window, cx);
        p.take_given_text(ticket, "the beds", window, cx);
    });
    vcx.run_until_parked();
    read.release();
    vcx.run_until_parked();
    let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(text, "/plan the beds");
}

fn no_draft() -> conduit_protocol::RpcError {
    conduit_daemon::protocol::error("rpc.timeout", "no draft")
}

/// A daemon whose first read of chat c1's draft fails, and that
/// answers every later read with what each chat keeps.
fn first_read_fails(daemon: &FakeDaemon) {
    daemon.once::<methods::DraftsGet>(Err(no_draft()));
    daemon.on::<methods::DraftsGet>(|p| {
        let text = if p["chatId"] == "c1" {
            "Pea trellis plan"
        } else {
            ""
        };
        Ok(serde_json::json!({"text": text, "stored": true}))
    });
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
}

/// A draft read that fails is no draft: the prefill still shows,
/// and nothing is ever saved over the stored draft by this
/// composer.
#[gpui_kit::test]
fn a_failed_draft_read_never_lets_a_prefill_replace_the_stored_draft(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    first_read_fails(&daemon);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        let ticket = p.composer_store.read(cx).ticket();
        p.take_given_text(ticket, "/plan ", window, cx);
    });
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "/plan ");
    assert!(
        saves(&daemon).is_empty(),
        "a draft nobody read was written over"
    );
}

/// A file waits in its own chat while another is open. It goes along as
/// Save Chat opens the saved chat, and goes when its chat is deleted.
#[gpui_kit::test]
fn a_file_stays_with_its_chat(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsSaveTemporary>(conduit_protocol::ChatForked {
        chat_id: "saved".into(),
    });
    daemon.returns::<methods::ChatsDelete>(conduit_protocol::ChatList::default());
    // What waits is back once the words are.
    daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
    let files = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.composer_store.read(cx).attachments.len())
    };
    let open = |vcx: &mut VisualTestContext, id: &str| {
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
    };
    open(vcx, "local:draft");
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, _| {
            let file = crate::stores::composer::Attachment::uploaded_for_test(1, "tides.txt", "f1");
            c.attachments.push(file);
        })
    });
    open(vcx, "c2");
    assert_eq!(files(vcx), 0);
    open(vcx, "local:draft");
    assert_eq!(files(vcx), 1);

    pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
    // The daemon tells every window of the new id.
    stores.router.update(vcx, |_, cx| {
        cx.emit(RouterEvent::Remapped {
            from: "local:draft".into(),
            to: "saved".into(),
        })
    });
    vcx.run_until_parked();
    let shown = pane.read_with(vcx, |p, _| p.composer_store.clone());
    assert_eq!(
        shown.read_with(vcx, |c, _| c.chat_id()).as_deref(),
        Some("saved")
    );
    assert_eq!(files(vcx), 1);

    open(vcx, "c2");
    stores
        .chat_list
        .update(vcx, |c, cx| c.delete("saved", cx).detach());
    vcx.run_until_parked();
    open(vcx, "saved");
    assert_eq!(files(vcx), 0);
}

fn typed_after_a_failed_read(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Stores, Entity<ChatPane>, &mut VisualTestContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    first_read_fails(&daemon);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("the beds");
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "the beds");
    assert!(saves(&daemon).is_empty(), "the stored draft is not known");
    (daemon, stores, pane, vcx)
}

/// After a failed draft read the field takes typing, and nothing is
/// written over the stored draft. Once that can be read, it is shown
/// above what was typed, the caret where it was, and both are stored.
#[gpui_kit::test]
fn what_is_typed_after_a_failed_draft_read_goes_below_the_draft(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = typed_after_a_failed_read(cx);
    daemon.once::<methods::DraftsGet>(Err(no_draft()));
    vcx.simulate_keystrokes("left left left left");
    for _ in 0..8 {
        wait_past_saves(vcx);
    }
    assert_eq!(text_of(&pane, vcx), "Pea trellis plan\n\nthe beds");
    vcx.simulate_input("new ");
    wait_past_saves(vcx);
    assert_eq!(
        saves(&daemon),
        vec![
            "Pea trellis plan\n\nthe beds".to_string(),
            "Pea trellis plan\n\nthe new beds".to_string(),
        ]
    );
}

/// Spaces alone give way to the draft, wherever the caret is in them.
#[gpui_kit::test]
fn a_draft_read_late_takes_the_place_of_spaces(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    first_read_fails(&daemon);
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "A"})));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("    ");
    vcx.simulate_keystrokes("left left left left");
    for _ in 0..3 {
        wait_past_saves(vcx);
    }
    assert_eq!(text_of(&pane, vcx), "A");
}

/// Left before the draft could be read, what was typed is stored below
/// it once it can be, though the chat is not opened again.
#[gpui_kit::test]
fn what_was_typed_after_a_failed_draft_read_is_kept_on_leaving(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = typed_after_a_failed_read(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    assert!(saves(&daemon).is_empty(), "the stored draft is not known");
    for _ in 0..3 {
        wait_past_saves(vcx);
    }
    assert_eq!(text_of(&pane, vcx), "");
    let saved = daemon.calls::<methods::DraftsSave>();
    assert_eq!(
        saved,
        vec![serde_json::json!({
            "chatId": "c1", "text": "Pea trellis plan\n\nthe beds", "account": "a"
        })]
    );
}

/// Back in the chat after a failed read, typed and left: the draft is
/// read afresh, above what was typed, and nothing from the visit before
/// lands later.
#[gpui_kit::test]
fn a_chat_opened_again_after_a_failed_read_has_both(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    first_read_fails(&daemon);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("the beds", window, cx));
    });
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let both = "Pea trellis plan\n\nthe beds";
    assert_eq!(text_of(&pane, vcx), both);
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.set_text("Pea trellis plan, north side", window, cx)
        });
    });
    for _ in 0..3 {
        wait_past_saves(vcx);
    }
    assert_eq!(
        saves(&daemon),
        vec![both.to_string(), "Pea trellis plan, north side".to_string()]
    );
}

/// Back in the chat after a failed read, typed and left, then sent:
/// the send clears the draft and nothing from before restores it.
#[gpui_kit::test]
fn a_chat_opened_again_after_a_failed_read_and_sent_stays_cleared(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    first_read_fails(&daemon);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("the beds", window, cx));
    });
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    // What a send does with the draft it sent.
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| {
            let along = c.clear_draft(cx);
            c.draft_settled(&along, true, cx);
        })
    });
    for _ in 0..3 {
        wait_past_saves(vcx);
    }
    assert_eq!(
        saves(&daemon),
        vec!["Pea trellis plan\n\nthe beds".to_string(), String::new()],
        "a sent draft came back"
    );
}

/// What the daemon stores of New Chat's draft for each account, and who has the chats
/// there. It takes a draft only for that one, and none while `settling`.
#[derive(Default)]
struct Accounts {
    drafts: std::collections::HashMap<String, String>,
    in_charge: String,
    settling: bool,
    /// Which stored drafts account a has now.
    kept_in: Option<String>,
    /// Nothing is read or stored without a session.
    no_session: bool,
}

fn two_accounts(daemon: &FakeDaemon) -> Arc<Mutex<Accounts>> {
    let accounts = Arc::new(Mutex::new(Accounts {
        in_charge: "a".into(),
        kept_in: Some("first".into()),
        ..Accounts::default()
    }));
    let not_yet = || {
        let code = conduit_protocol::ErrorCode::Timeout;
        Err(conduit_daemon::RpcError::new(code))
    };
    let there = accounts.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let mut there = there.lock().unwrap();
        if there.settling || there.no_session || p["account"] != there.in_charge.as_str() {
            return not_yet();
        }
        let of = there.in_charge.clone();
        if let Some(text) = p["text"].as_str() {
            there.drafts.insert(of, text.into());
        }
        Ok(serde_json::json!({"text": p["text"], "stored": true}))
    });
    let there = accounts.clone();
    daemon.on::<methods::DraftsGet>(move |_| {
        let there = there.lock().unwrap();
        if there.settling || there.no_session {
            return not_yet();
        }
        let text = there.drafts.get(&there.in_charge).cloned();
        let kept_in = match there.in_charge.as_str() {
            "a" => there.kept_in.clone(),
            _ => Some("of b".into()),
        };
        let text = text.unwrap_or_default();
        Ok(serde_json::json!({"text": text, "stored": true, "keptIn": kept_in}))
    });
    accounts
}

/// `id` has the chats now, on the Mac too.
fn has_the_chats(
    id: &str,
    accounts: &Mutex<Accounts>,
    stores: &Stores,
    vcx: &mut VisualTestContext,
) {
    use crate::stores::accounts::tests::{account, list};
    accounts.lock().unwrap().in_charge = id.into();
    stores.accounts.update(vcx, |a, cx| {
        let both = [("a", "Avery"), ("b", "Blake")];
        let both = both.map(|(one, name)| account(one, name, one == id, true));
        a.adopt(list(both.to_vec()), cx)
    });
    vcx.run_until_parked();
}

/// "Peas first" is typed in New Chat with account a, and stored.
fn types_in_new_chat(
    accounts: &Mutex<Accounts>,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) {
    has_the_chats("a", accounts, stores, vcx);
    // The bench asked for the draft before anything answered.
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("Peas first");
    wait_past_saves(vcx);
    assert_eq!(accounts.lock().unwrap().drafts["a"], "Peas first");
}

/// The last words are stored before another account is asked for, though typing has
/// only just stopped. A daemon that doesn't answer holds the switch up only shortly.
#[gpui_kit::test]
fn the_last_words_are_stored_before_the_account_is_left(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    for answers in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        let saving = (!answers).then(|| daemon.hold::<methods::DraftsSave>());
        vcx.simulate_input(" quickly");
        let switch = AccountChange::Switch {
            account_id: "b".into(),
        };
        // Nobody waits for the answer.
        drop((stores.accounts).update(vcx, |a, cx| a.change(switch, false, cx)));
        vcx.run_until_parked();
        let switches = || daemon.calls::<methods::AccountsSwitch>().len();
        assert_eq!(switches(), usize::from(answers));
        let log = daemon.log();
        let last = |name: &str| log.iter().rposition(|call| *call == name);
        assert!(last("drafts.save") < last("accounts.switch") || !answers);
        if answers {
            assert_eq!(accounts.lock().unwrap().drafts["a"], "Peas first quickly");
        } else {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
            assert_eq!(switches(), 1, "held up by a daemon that doesn't answer");
        }
        drop(saving);
    }
}

/// Words the daemon did not take any more as the account was left are in its box again
/// with that account, before what was stored behind them since. No other gets them.
#[gpui_kit::test]
fn words_refused_as_the_account_is_left_come_back_with_it(cx: &mut TestAppContext) {
    for (typed_late, since, shown) in [
        // The save was refused.
        (false, "Peas first", "Peas first quickly"),
        // Typed so late that it was never asked for.
        (true, "Peas first", "Peas first quickly"),
        // A message that waited was put behind them.
        (
            false,
            "Peas first\n\nThen the beans",
            "Peas first quickly\n\nThen the beans",
        ),
        // It was stored all the same.
        (
            false,
            "Peas first quickly\n\nThen the beans",
            "Peas first quickly\n\nThen the beans",
        ),
        // Written anew elsewhere: neither is lost.
        (false, "Beans", "Beans\n\nPeas first quickly"),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        accounts.lock().unwrap().settling = true;
        vcx.simulate_input(" quickly");
        if !typed_late {
            wait_past_saves(vcx);
        }

        accounts.lock().unwrap().settling = false;
        has_the_chats("b", &accounts, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), "", "{since:?}");
        let of_b = accounts.lock().unwrap().drafts.get("b").cloned();
        assert!(of_b.unwrap_or_default().is_empty(), "{since:?}");

        (accounts.lock().unwrap().drafts).insert("a".into(), since.into());
        has_the_chats("a", &accounts, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), shown, "{since:?}");
        assert_eq!(accounts.lock().unwrap().drafts["a"], shown, "{since:?}");
    }
}

/// Words typed into a box whose draft could not be read are below that draft once the
/// account is back.
#[gpui_kit::test]
fn words_typed_over_an_unread_draft_come_back_with_the_account(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("Peas first");
    has_the_chats("b", &accounts, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
    (accounts.lock().unwrap().drafts).insert("a".into(), "Beans".into());
    has_the_chats("a", &accounts, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Beans\n\nPeas first");
}

/// An account whose session can't be read for a moment, or that a list doesn't name for
/// one, was not signed out of: its words stay.
#[gpui_kit::test]
fn refused_words_stay_with_an_account_that_has_no_session(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    types_in_new_chat(&accounts, &stores, &pane, vcx);
    vcx.simulate_input(" quickly");
    has_the_chats("b", &accounts, &stores, vcx);
    let b = || account("b", "Blake", true, true);
    for told in [
        list(vec![account("a", "Avery", false, false), b()]),
        list(vec![b()]),
    ] {
        stores.accounts.update(vcx, |a, cx| a.adopt(told, cx));
        vcx.run_until_parked();
    }
    has_the_chats("a", &accounts, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Peas first quickly");
}

/// What is kept goes into the drafts it was typed for, and waits while it can't be told
/// which these are; the words of drafts that were deleted go. The list of accounts says
/// nothing of it, early or late.
#[gpui_kit::test]
fn refused_words_go_only_into_the_same_ones_drafts(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let typed = "Peas first quickly";
    for (read_first, kept_in, shown) in [
        (true, vec![Some("first")], typed),
        (true, vec![Some("second")], ""),
        (true, vec![Some("second"), Some("first")], ""),
        (true, vec![None, Some("first")], typed),
        (true, vec![None, Some("second")], ""),
        (false, vec![Some("first")], ""),
        (false, vec![Some("second")], ""),
    ] {
        for named in ["Avery", "Casey"] {
            let (daemon, stores, pane, vcx) = bench(cx);
            let accounts = two_accounts(&daemon);
            if read_first {
                types_in_new_chat(&accounts, &stores, &pane, vcx);
                vcx.simulate_input(" quickly");
            } else {
                pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
                vcx.simulate_input(typed);
            }
            has_the_chats("b", &accounts, &stores, vcx);
            // The session of a ends, and there is another.
            stores.accounts.update(vcx, |a, cx| {
                let ended = account("a", "Avery", false, false);
                a.adopt(list(vec![ended, account("b", "Blake", true, true)]), cx)
            });
            vcx.run_until_parked();
            for now in &kept_in {
                {
                    let mut there = accounts.lock().unwrap();
                    there.drafts.remove("a");
                    there.kept_in = now.map(str::to_string);
                    there.in_charge = "a".into();
                }
                stores.accounts.update(vcx, |a, cx| {
                    let signed_in = account("a", named, true, true);
                    a.adopt(
                        list(vec![signed_in, account("b", "Blake", false, true)]),
                        cx,
                    )
                });
                vcx.run_until_parked();
                wait_past_saves(vcx);
                if now.is_none() {
                    assert_eq!(text_of(&pane, vcx), "", "put in where it can't be told");
                    has_the_chats("b", &accounts, &stores, vcx);
                }
                if *now == Some("second") {
                    assert_eq!(text_of(&pane, vcx), "", "{named}, read first: {read_first}");
                    has_the_chats("b", &accounts, &stores, vcx);
                    has_the_chats("a", &accounts, &stores, vcx);
                }
            }
            wait_past_saves(vcx);
            let said = format!("{kept_in:?}, listed as {named}, read first: {read_first}");
            assert_eq!(text_of(&pane, vcx), shown, "{said}");
        }
    }
}

/// The box of the account in charge, over the end of its session. It goes on for the same
/// stored drafts, with all that was typed meanwhile, and is read again for others.
#[gpui_kit::test]
fn the_box_goes_on_for_the_same_drafts_only(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Typed {
        Before,
        /// The session is gone, but that is not known yet.
        Unknowing,
        Without,
        /// And other drafts are read before it is known that there is a session.
        WithoutAndRead,
    }
    for (typed, same) in [
        Typed::Before,
        Typed::Unknowing,
        Typed::Without,
        Typed::WithoutAndRead,
    ]
    .into_iter()
    .flat_map(|typed| [(typed, true), (typed, false)])
    {
        let said = format!("typed {typed:?}, same: {same}");
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        let session = |has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        };
        let adds = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(" quickly");
            wait_past_saves(vcx);
        };
        if typed == Typed::Before {
            adds(vcx);
        }
        accounts.lock().unwrap().no_session = true;
        if typed == Typed::Unknowing {
            adds(vcx);
        }
        session(false, vcx);
        if matches!(typed, Typed::Without | Typed::WithoutAndRead) {
            adds(vcx);
        }
        assert_eq!(text_of(&pane, vcx), "Peas first quickly", "{said}");
        {
            let mut there = accounts.lock().unwrap();
            there.no_session = false;
            if !same {
                there.kept_in = Some("second".into());
                there.drafts.insert("a".into(), "Beans".into());
            }
        }
        if typed == Typed::WithoutAndRead {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
        }
        session(true, vcx);
        let text = if same { "Peas first quickly" } else { "Beans" };
        assert_eq!(text_of(&pane, vcx), text, "{said}");
        wait_past_saves(vcx);
        assert_eq!(accounts.lock().unwrap().drafts["a"], text, "{said}");
        // And on as ever.
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input("!");
        wait_past_saves(vcx);
        assert_eq!(
            accounts.lock().unwrap().drafts["a"],
            format!("{text}!"),
            "{said}"
        );
    }
}

/// Another person signs in to the account in charge: the search and what is open go, as
/// with another account. For the same person they stay.
#[gpui_kit::test]
fn what_is_shown_starts_over_for_another_person_only(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    for same in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("lantern", cx));
        vcx.run_until_parked();
        for has in [false, true] {
            {
                let mut there = accounts.lock().unwrap();
                there.no_session = !has;
                if !same {
                    there.kept_in = Some("second".into());
                }
            }
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        }
        let query = stores
            .chat_list
            .read_with(vcx, |c, _| c.query().to_string());
        let open = stores
            .navigation
            .read_with(vcx, |n, _| n.selection().chat_id());
        let kept = ("lantern".to_string(), Some("c1".to_string()));
        let over = (String::new(), None);
        assert_eq!((query, open), if same { kept } else { over });
    }
}

/// A session that is only said to be gone holds nothing back for long.
#[gpui_kit::test]
fn the_box_is_stored_on_though_its_session_is_said_to_be_gone(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    types_in_new_chat(&accounts, &stores, &pane, vcx);
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(list(vec![account("a", "Avery", true, false)]), cx)
    });
    vcx.run_until_parked();
    vcx.simulate_input(" quickly");
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Peas first quickly");
    assert_eq!(accounts.lock().unwrap().drafts["a"], "Peas first quickly");
}

/// The session is gone for a moment as the account's draft is read, and its window stays:
/// what was kept is in the box once it is back, with what was typed meanwhile.
#[gpui_kit::test]
fn kept_words_are_in_the_box_once_its_session_is_back(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    // " And on" is typed where the caret is once they are.
    for (typed, whole, on) in [
        ("", "Peas first quickly", "Peas first quickly And on"),
        (
            "!",
            "Peas first!\n\nPeas first quickly",
            "Peas first! And on\n\nPeas first quickly",
        ),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        accounts.lock().unwrap().settling = true;
        vcx.simulate_input(" quickly");
        wait_past_saves(vcx);
        accounts.lock().unwrap().settling = false;
        has_the_chats("b", &accounts, &stores, vcx);
        {
            let mut there = accounts.lock().unwrap();
            (there.in_charge, there.no_session) = ("a".into(), true);
        }
        let read = serde_json::json!({"text": "Peas first", "keptIn": "first"});
        daemon.once::<methods::DraftsGet>(Ok(serde_json::from_value(read).unwrap()));
        let session = |has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        };
        session(false, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(typed);
        assert_eq!(text_of(&pane, vcx), format!("Peas first{typed}"));

        accounts.lock().unwrap().no_session = false;
        session(true, vcx);
        assert_eq!(text_of(&pane, vcx), whole);
        vcx.simulate_input(" And on");
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), on);
        assert_eq!(accounts.lock().unwrap().drafts["a"], on);
    }
}

/// The first draft is read as the session is gone. What was in the box before is not of
/// those drafts, also where it is a file alone.
#[gpui_kit::test]
fn a_file_added_before_any_draft_was_read_is_not_of_the_next(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("notes.md")], cx)
        });
    });
    let session = |has: bool, vcx: &mut VisualTestContext| {
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
        });
        vcx.run_until_parked();
    };
    let look = daemon.hold_one::<methods::DraftsGet>(0);
    accounts.lock().unwrap().kept_in = Some("second".into());
    session(false, vcx);
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    assert_eq!(attachment_names(&pane, vcx), ["notes.md"]);
    look.release();
    session(true, vcx);
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    assert_eq!(attachment_names(&pane, vcx), Vec::<String>::new());
}

/// A chat is open, shown or behind another area, as the account's drafts turn out to be
/// others: opened next, it is read from the start, with its draft, and what is typed is
/// stored for it.
#[gpui_kit::test]
fn an_open_chat_is_read_again_for_other_drafts(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    for behind in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let before = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.entity_id());
        if behind {
            let note = crate::stores::navigation::AreaItem::Note("n1".into());
            (stores.navigation).update(vcx, |n, cx| n.open_item(note, cx));
            vcx.run_until_parked();
        }
        let reads = daemon.calls::<methods::ChatsGet>().len();
        let session = |has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        };
        accounts.lock().unwrap().no_session = true;
        session(false, vcx);
        {
            let mut there = accounts.lock().unwrap();
            there.no_session = false;
            there.kept_in = Some("second".into());
            there.drafts.insert("a".into(), "Beans".into());
        }
        session(true, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), "Beans", "behind: {behind}");
        let now = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.entity_id());
        assert_ne!(now, before, "the chat is still the one before");
        assert!(daemon.calls::<methods::ChatsGet>().len() > reads);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(" too");
        wait_past_saves(vcx);
        let saves = daemon.calls::<methods::DraftsSave>();
        let last = saves.last().unwrap();
        assert_eq!(
            (&last["chatId"], &last["text"]),
            (&"c1".into(), &"Beans too".into())
        );
    }
}

/// A text from outside, changed just before its window or its account goes without a
/// session: it is there again as it was then, before the draft.
#[gpui_kit::test]
fn a_change_to_a_text_from_outside_is_left_behind_too(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    for window_goes in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        super::outside_text::share("Shared note", false, &pane, vcx);
        accounts.lock().unwrap().no_session = true;
        let session = |has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        };
        session(false, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(" today");
        assert_eq!(text_of(&pane, vcx), "Shared note today");

        let next = if window_goes {
            drop(pane);
            vcx.update(|window, _| window.remove_window());
            vcx.run_until_parked();
            None
        } else {
            let switch = AccountChange::Switch {
                account_id: "b".into(),
            };
            drop((stores.accounts).update(vcx, |a, cx| a.change(switch, false, cx)));
            vcx.run_until_parked();
            accounts.lock().unwrap().no_session = false;
            has_the_chats("b", &accounts, &stores, vcx);
            Some(pane)
        };
        accounts.lock().unwrap().no_session = false;
        let whole = "Shared note today\n\nPeas first";
        let (pane, vcx) = match next {
            Some(pane) => {
                has_the_chats("a", &accounts, &stores, vcx);
                (pane, vcx)
            }
            None => {
                session(true, vcx);
                pane_in_a_window(&stores, &mut vcx.cx)
            }
        };
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), whole, "the window goes: {window_goes}");
        assert_eq!(accounts.lock().unwrap().drafts["a"], whole);
    }
}

/// The main window is replaced by the sign-in window, and there is a new one once there
/// is a session again: what was in its box is there, for the same stored drafts only.
#[gpui_kit::test]
fn the_box_outlasts_its_window(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    /// Where words are that were kept for the account and are taken up as its session ends.
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum At {
        /// Its draft can't be read any more.
        Unread,
        /// It is read, but the session is known to be gone.
        Unsure,
        /// In the box, and asked to be stored.
        Unanswered,
        Refused,
    }
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Typed {
        /// The window goes before the last words were asked to be stored.
        JustNow,
        /// The session is gone, but that is not known yet.
        Unknowing,
        Without,
        /// The window goes with a session, and the save is refused.
        Refused,
        /// Before, and kept for the account.
        Kept(At),
    }
    use Typed::*;
    let kept = [At::Unread, At::Unsure, At::Unanswered, At::Refused].map(Kept);
    for (typed, same) in [JustNow, Unknowing, Without, Refused]
        .into_iter()
        .chain(kept)
        .flat_map(|typed| [(typed, true), (typed, false)])
    {
        let said = format!("typed {typed:?}, same: {same}");
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        let session = |has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, has)]), cx)
            });
            vcx.run_until_parked();
        };
        match typed {
            JustNow => {}
            Refused | Kept(_) => accounts.lock().unwrap().settling = true,
            Unknowing | Without => accounts.lock().unwrap().no_session = true,
        }
        if typed == Without {
            session(false, vcx);
        }
        vcx.simulate_input(" quickly");
        if typed != JustNow {
            wait_past_saves(vcx);
        }
        assert_eq!(text_of(&pane, vcx), "Peas first quickly", "{said}");
        if typed != Refused {
            accounts.lock().unwrap().no_session = true;
        }
        let saving = (typed == Kept(At::Unanswered)).then(|| daemon.hold::<methods::DraftsSave>());
        if let Kept(at) = typed {
            accounts.lock().unwrap().settling = false;
            has_the_chats("b", &accounts, &stores, vcx);
            if at != At::Unread {
                // Just before the session is gone.
                let read = serde_json::json!({"text": "Peas first", "keptIn": "first"});
                daemon.once::<methods::DraftsGet>(Ok(serde_json::from_value(read).unwrap()));
            }
            let asked = saves(&daemon).len();
            if at == At::Unsure {
                accounts.lock().unwrap().in_charge = "a".into();
                session(false, vcx);
            } else {
                has_the_chats("a", &accounts, &stores, vcx);
            }
            let (shown, sent) = match at {
                At::Unread => ("", false),
                At::Unsure => ("Peas first", false),
                At::Unanswered | At::Refused => ("Peas first quickly", true),
            };
            assert_eq!(text_of(&pane, vcx), shown, "{said}");
            assert_eq!(saves(&daemon).len() > asked, sent, "{said}");
        }
        if typed != Refused {
            session(false, vcx);
        }
        assert_eq!(accounts.lock().unwrap().drafts["a"], "Peas first", "{said}");

        let gone = pane.downgrade();
        drop(pane);
        vcx.update(|window, _| window.remove_window());
        vcx.run_until_parked();
        assert!(gone.upgrade().is_none(), "the pane is still held");
        if let Some(saving) = saving {
            saving.release();
            vcx.run_until_parked();
        }
        {
            let mut there = accounts.lock().unwrap();
            (there.no_session, there.settling) = (false, false);
            if !same {
                there.kept_in = Some("second".into());
                there.drafts.insert("a".into(), "Beans".into());
            }
        }
        session(true, vcx);
        let (pane, vcx) = pane_in_a_window(&stores, &mut vcx.cx);
        wait_past_saves(vcx);
        let text = if same { "Peas first quickly" } else { "Beans" };
        assert_eq!(text_of(&pane, vcx), text, "{said}");
        assert_eq!(accounts.lock().unwrap().drafts["a"], text, "{said}");
    }
}

/// A window that goes with a session has the last words stored at once. The next one can
/// be there before it is gone, and has read the draft without them.
#[gpui_kit::test]
fn the_last_words_are_stored_as_the_window_goes(cx: &mut TestAppContext) {
    for next_is_there in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        vcx.simulate_input(" quickly");
        let old = vcx.update(|window, _| window.window_handle());
        drop(pane);
        let cx = &mut vcx.cx;
        let reading = daemon.hold::<methods::DraftsGet>();
        let next = next_is_there.then(|| pane_in_a_window(&stores, cx).0);
        let _ = cx.update_window(old, |_, window, _| window.remove_window());
        cx.run_until_parked();
        let stored = std::mem::replace(
            accounts.lock().unwrap().drafts.get_mut("a").unwrap(),
            // As it was when it was asked for.
            "Peas first".into(),
        );
        assert_eq!(stored, "Peas first quickly");
        let next = next.unwrap_or_else(|| pane_in_a_window(&stores, cx).0);
        reading.release();
        cx.run_until_parked();
        let shown = next.read_with(cx, |p, cx| p.composer.read(cx).text(cx));
        assert_eq!(shown, "Peas first quickly", "{next_is_there}");
    }
}

/// Words of a chat that is not open any more are stored by the next window, too.
#[gpui_kit::test]
fn words_of_another_chat_outlast_the_window(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    types_in_new_chat(&accounts, &stores, &pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    accounts.lock().unwrap().settling = true;
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(" and beans");
    wait_past_saves(vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    drop(pane);
    vcx.update(|window, _| window.remove_window());
    vcx.run_until_parked();
    accounts.lock().unwrap().settling = false;
    let asked = daemon.calls::<methods::DraftsSave>().len();
    let (_pane, _) = pane_in_a_window(&stores, &mut vcx.cx);
    vcx.cx.run_until_parked();
    let saves = daemon.calls::<methods::DraftsSave>().split_off(asked);
    let of_c1 = saves.iter().filter(|save| save["chatId"] == "c1");
    let of_c1: Vec<_> = of_c1.map(|save| save["text"].clone()).collect();
    assert_eq!(of_c1, ["Peas first and beans"]);
}

/// Nothing is stored any more of an account that was signed out of as the window goes.
#[gpui_kit::test]
fn a_window_that_goes_with_a_sign_out_stores_nothing(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountsEvent;
    let (daemon, stores, pane, vcx) = bench(cx);
    let accounts = two_accounts(&daemon);
    types_in_new_chat(&accounts, &stores, &pane, vcx);
    vcx.simulate_input(" quickly");
    let asked = saves(&daemon).len();
    (stores.accounts).update(vcx, |_, cx| cx.emit(AccountsEvent::SignedOut("a".into())));
    drop(pane);
    vcx.update(|window, _| window.remove_window());
    vcx.cx.run_until_parked();
    assert_eq!(saves(&daemon).len(), asked);
}

/// The ways to delete what an account has on this computer.
#[derive(Clone, Copy, Debug)]
enum Deletes {
    SignOut,
    /// The daemon says that the accounts changed before it answers, and the list read
    /// for that comes last.
    SignOutListedLate,
    SignOutOfAll,
    ClearLocalData,
}

/// Nothing is kept of an account whose drafts are deleted, in charge or not, whichever
/// way that is done.
#[gpui_kit::test]
fn refused_words_go_with_the_drafts(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    let ways = [
        Deletes::SignOut,
        Deletes::SignOutListedLate,
        Deletes::SignOutOfAll,
        Deletes::ClearLocalData,
    ];
    let mut back = vec![];
    for (way, in_charge) in ways.into_iter().flat_map(|way| [(way, true), (way, false)]) {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        accounts.lock().unwrap().settling = true;
        vcx.simulate_input(" quickly");
        if !in_charge {
            accounts.lock().unwrap().settling = false;
            has_the_chats("b", &accounts, &stores, vcx);
        }
        let done = |left| conduit_protocol::AccountChangeResult {
            outcome: conduit_protocol::AccountChangeOutcome::Done,
            accounts: list(left),
            leaving: None,
        };
        match way {
            Deletes::SignOut | Deletes::SignOutListedLate => {
                let left = vec![account("b", "Blake", true, true)];
                daemon.returns::<methods::AccountsList>(list(left.clone()));
                daemon.returns::<methods::AccountsRemove>(done(left));
                let late = matches!(way, Deletes::SignOutListedLate);
                let answer = late.then(|| daemon.hold::<methods::AccountsRemove>());
                let listed = late.then(|| daemon.hold::<methods::AccountsList>());
                let change = AccountChange::Remove {
                    account_id: "a".into(),
                };
                drop((stores.accounts).update(vcx, |a, cx| a.change(change, false, cx)));
                vcx.run_until_parked();
                assert_eq!(daemon.calls::<methods::AccountsRemove>().len(), 1);
                if late {
                    stores.accounts.update(vcx, |a, cx| a.refresh(cx));
                    vcx.run_until_parked();
                }
                if let Some(answer) = answer {
                    answer.release();
                }
                vcx.run_until_parked();
                if let Some(listed) = listed {
                    listed.release();
                }
                vcx.run_until_parked();
            }
            Deletes::SignOutOfAll => {
                daemon.returns::<methods::ProfileSignOutAll>(done(vec![]));
                signs_out_of_all(&stores, vcx);
                assert_eq!(daemon.calls::<methods::ProfileSignOutAll>().len(), 1);
            }
            Deletes::ClearLocalData => {
                stores.connection.update(vcx, |_, cx| {
                    cx.emit(ConnectionEvent::LocalDataReset {
                        moved_to: "aside".into(),
                    })
                });
                vcx.run_until_parked();
            }
        }
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
        vcx.run_until_parked();
        {
            let mut there = accounts.lock().unwrap();
            there.settling = false;
            there.drafts.remove("a");
        }
        let again = vec![account("a", "Avery", true, true)];
        daemon.returns::<methods::AccountsList>(list(again));
        has_the_chats("a", &accounts, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(
            stores.accounts.read_with(vcx, |a, _| a.in_charge_id()),
            Some("a".into())
        );
        let words = text_of(&pane, vcx);
        if !words.is_empty() {
            back.push((way, in_charge, words));
        }
    }
    assert!(back.is_empty(), "way, in charge, words: {back:?}");
}

/// An answer that names the account still ends nothing: one that says nothing of a
/// sign-out, or a sign-out of all that is refused, also when it is forced.
#[gpui_kit::test]
fn refused_words_stay_with_an_account_that_is_still_there(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    use conduit_protocol::AccountChangeOutcome;
    for of_all in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        vcx.simulate_input(" quickly");
        has_the_chats("b", &accounts, &stores, vcx);
        let both = vec![
            account("a", "Avery", false, true),
            account("b", "Blake", true, true),
        ];
        let answer = |outcome| conduit_protocol::AccountChangeResult {
            outcome,
            accounts: list(both),
            leaving: None,
        };
        if of_all {
            let refused = answer(AccountChangeOutcome::BlockedByActiveReply);
            daemon.returns::<methods::ProfileSignOutAll>(refused);
            signs_out_of_all(&stores, vcx);
            assert_eq!(daemon.calls::<methods::ProfileSignOutAll>().len(), 2);
        } else {
            daemon.returns::<methods::AccountsRemove>(answer(AccountChangeOutcome::Unknown));
            let sign_out = AccountChange::Remove {
                account_id: "a".into(),
            };
            drop((stores.accounts).update(vcx, |a, cx| a.change(sign_out, false, cx)));
            vcx.run_until_parked();
        }
        has_the_chats("a", &accounts, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(
            text_of(&pane, vcx),
            "Peas first quickly",
            "of all: {of_all}"
        );
    }
}

/// Settings' Sign Out of All Accounts, and yes to all it asks.
fn signs_out_of_all(stores: &Stores, vcx: &mut VisualTestContext) {
    use crate::views::settings::{SettingsView, Tab};
    vcx.update(|window, cx| {
        cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
        let file = crate::temp_dir_kept_for_test().join("prefs.json");
        let settings = cx
            .new(|_| crate::stores::settings::SettingsStore::load(file, false, vec!["en".into()]));
        let stores = stores.clone();
        cx.new(|cx| SettingsView::new(settings, stores, Tab::Profile, window, cx))
            .update(cx, |view, cx| view.sign_out_all(window, cx));
    });
    vcx.run_until_parked();
}

//! A new chat's first message while its send is on its way: only the answer
//! names the chat, which can take long.

use super::*;
use crate::stores::rpc::fake::Hold;

const ACCEPTED: &str = r#"{"chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"}"#;

/// A new chat with "Any herons?" just sent, its answer held.
pub(super) fn sent(
    refused: bool,
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<ChatPane>,
    Hold,
    &mut VisualTestContext,
) {
    sent_in(false, refused, cx)
}

fn sent_in(
    temporary: bool,
    refused: bool,
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<ChatPane>,
    Hold,
    &mut VisualTestContext,
) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::TurnsSend>(move |_| match refused {
        true => Err(conduit_daemon::protocol::error("internal", "refused")),
        false => Ok(serde_json::from_str(ACCEPTED).unwrap()),
    });
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    daemon.returns::<methods::QueueAdd>(crate::stores::chat::empty_queue("c1".into()));
    daemon.returns::<methods::ComposerOptions>(conduit_protocol::ComposerOptions {
        context: true,
        ..Default::default()
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat(temporary, cx));
    pane.update(vcx, |p, cx| {
        p.composer.update(cx, |c, _| c.offline = false);
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    vcx.run_until_parked();
    let held = daemon.hold::<methods::TurnsSend>();
    type_and_send("Any herons?", &pane, vcx);
    (daemon, stores, pane, held, vcx)
}

fn type_and_send(text: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.set_text(text, window, cx);
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
}

fn typed(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> String {
    pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
}

/// The questions shown, and the messages shown as waiting.
fn shown(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> (Vec<String>, Vec<String>) {
    pane.read_with(vcx, |p, cx| {
        let store = p.shown_store(cx).expect("nothing is shown");
        let store = store.read(cx);
        let questions = store.pending.iter().map(|p| p.text.clone()).collect();
        let waiting = store.queue.drafts.iter().map(|d| d.text.clone());
        (questions, waiting.collect())
    })
}

fn queued(daemon: &FakeDaemon) -> Vec<(String, String)> {
    let word = |add: &serde_json::Value, key: &str| add[key].as_str().unwrap().to_string();
    let adds = daemon.calls::<methods::QueueAdd>();
    adds.iter()
        .map(|add| (word(add, "chatId"), word(add, "text")))
        .collect()
}

#[gpui_kit::test]
fn a_first_message_shows_at_once_and_later_ones_queue_behind_it(cx: &mut TestAppContext) {
    let (daemon, _, pane, held, vcx) = sent(false, cx);
    assert_eq!(shown(&pane, vcx), (vec!["Any herons?".into()], vec![]));

    for text in ["And egrets?", "Or a grebe?", "No, a coot"] {
        type_and_send(text, &pane, vcx);
        assert_eq!(typed(&pane, vcx), "");
    }
    let waiting = |vcx: &mut VisualTestContext| shown(&pane, vcx).1;
    assert_eq!(waiting(vcx), ["And egrets?", "Or a grebe?", "No, a coot"]);
    // One is taken out, one goes back to the message box to be changed.
    pane.update_in(vcx, |p, window, cx| {
        p.remove_queued("1", cx);
        p.edit_queued("1", "No, a coot", window, cx)
    });
    assert_eq!(typed(&pane, vcx), "No, a coot");
    type_and_send("A coot", &pane, vcx);
    assert_eq!(waiting(vcx), ["And egrets?", "A coot"]);

    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
    assert!(queued(&daemon).is_empty());
    held.release();
    vcx.run_until_parked();
    let there = |text: &str| ("c1".to_string(), text.to_string());
    assert_eq!(queued(&daemon), [there("And egrets?"), there("A coot")]);
    assert!(pane.read_with(vcx, |p, _| p.first.is_none() && p.chat.is_some()));
}

/// Undo is for a chat that exists: a message that waits for its chat to be made
/// is said to be removed, and nothing offers to put it back.
#[gpui_kit::test]
fn a_message_waiting_for_its_chat_is_removed_without_undo(cx: &mut TestAppContext) {
    use crate::views::chat::queue::QueueShown;
    let (_, stores, pane, _held, vcx) = sent(false, cx);
    type_and_send("And egrets?", &pane, vcx);
    type_and_send("Or a grebe?", &pane, vcx);
    let toasts = |vcx: &mut VisualTestContext| {
        let said = |t: &crate::stores::toasts::ToastStore| {
            t.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        };
        stores.toasts.read_with(vcx, |t, _| said(t))
    };
    let before = toasts(vcx).len();
    pane.update(vcx, |p, cx| p.remove_queued("0", cx));
    vcx.run_until_parked();
    let removed = pane.read_with(vcx, |_, cx| {
        crate::l10n::ActiveL10n::l10n(cx).queued_draft_removed()
    });
    assert_eq!(toasts(vcx)[before..], [removed]);
    assert_eq!(shown(&pane, vcx).1, ["Or a grebe?"]);
    let undo = pane.read_with(vcx, |p, cx| {
        let store = p.shown_store(cx).expect("nothing is shown");
        QueueShown::of(store.read(cx)).removed.len()
    });
    assert_eq!(undo, 0);
}

/// Hermes has no turn to hand words to before the chat is made: they stay in the
/// box, and are said to.
#[gpui_kit::test]
fn words_for_a_hermes_chat_still_being_made_say_why_they_stay(cx: &mut TestAppContext) {
    use crate::stores::chat::BusyMode;
    let (_, stores, pane, _held, vcx) = sent(false, cx);
    pane.update_in(vcx, |p, window, cx| {
        p.steer_text("And egrets?".into(), vec![], BusyMode::Next, window, cx)
    });
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "And egrets?");
    pane.read_with(vcx, |_, cx| {
        let why = crate::l10n::ActiveL10n::l10n(cx).chat_data_controls_response_running();
        let toasts = &stores.toasts.read(cx).toasts;
        assert!(toasts.iter().any(|t| t.message == why), "no notice");
    });
}

#[gpui_kit::test]
fn a_refused_first_message_gives_every_word_back(cx: &mut TestAppContext) {
    let (daemon, _, pane, held, vcx) = sent(true, cx);
    type_and_send("And egrets?", &pane, vcx);
    type_and_send("Or a grebe?", &pane, vcx);
    held.release();
    vcx.run_until_parked();
    assert_eq!(
        typed(&pane, vcx),
        "Any herons?\n\nAnd egrets?\n\nOr a grebe?"
    );
    pane.read_with(vcx, |p, cx| {
        assert!(p.shown_store(cx).is_none());
        assert!(!p.composer.read(cx).streaming);
    });
    assert!(queued(&daemon).is_empty());
}

/// Gone to another chat meanwhile: what waited is queued in its own, and a
/// Stop pressed goes there.
#[gpui_kit::test]
fn what_waits_goes_to_the_first_messages_chat_from_elsewhere(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    type_and_send("And egrets?", &pane, vcx);
    pane.update(vcx, |p, cx| p.stop(cx));
    assert!(daemon.calls::<methods::TurnsStop>().is_empty());
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert_eq!(queued(&daemon), [("c1".into(), "And egrets?".into())]);
    let stops = daemon.calls::<methods::TurnsStop>();
    assert_eq!(stops.len(), 1);
    assert_eq!(stops[0]["chatId"], "c1");
    let open = pane.read_with(vcx, |p, cx| p.open_chat_id(cx));
    assert_eq!(open.as_deref(), Some("c9"));
}

/// Its chat's queue refuses what waited: the words are in that chat's message
/// box, or in its draft while another chat is shown.
#[gpui_kit::test]
fn what_the_new_chats_queue_refuses_is_kept_with_that_chat(cx: &mut TestAppContext) {
    for elsewhere in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        daemon.on::<methods::QueueAdd>(|_| {
            Err(conduit_daemon::protocol::error("internal", "refused"))
        });
        daemon.returns::<methods::DraftsGet>(Default::default());
        daemon.returns::<methods::DraftsSave>(Default::default());
        type_and_send("And egrets?", &pane, vcx);
        if elsewhere {
            stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
            vcx.run_until_parked();
        }
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            typed(&pane, vcx),
            if elsewhere { "" } else { "And egrets?" }
        );
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        let saves = daemon.calls::<methods::DraftsSave>();
        let last = saves.iter().rfind(|s| s["chatId"] == "c1");
        assert_eq!(last.map(|s| &s["text"]), Some(&"And egrets?".into()));
    }
}

fn refuse_the_queue(daemon: &FakeDaemon) {
    daemon.on::<methods::QueueAdd>(|_| Err(conduit_daemon::protocol::error("internal", "refused")));
    daemon.returns::<methods::DraftsGet>(Default::default());
    daemon.returns::<methods::DraftsSave>(Default::default());
}

fn type_text(text: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.set_text(text, window, cx);
            c.text_changed(cx)
        })
    });
    vcx.run_until_parked();
}

/// The ids of the knowledge in the message box.
fn knowledge(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
    pane.read_with(vcx, |p, cx| {
        let store = p.composer_store.read(cx);
        store.knowledge.iter().map(|k| k.id.clone()).collect()
    })
}

/// "And egrets?" waits, sent with the knowledge `k1`.
fn waits_with_knowledge(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        let item = serde_json::from_value(serde_json::json!({"id": "k1", "name": "Marsh"}));
        p.composer_store
            .update(cx, |c, cx| c.add_knowledge(item.unwrap(), cx))
    });
    type_and_send("And egrets?", pane, vcx);
    assert!(knowledge(pane, vcx).is_empty());
}

/// The new chat is opened while its queue has yet to refuse what waited: that
/// goes into the open message box, before what was typed there since.
#[gpui_kit::test]
fn what_is_refused_after_the_new_chat_opened_goes_into_its_message_box(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    waits_with_knowledge(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    let adding = daemon.hold::<methods::QueueAdd>();
    held.release();
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    type_text("Good morning", &pane, vcx);
    adding.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "And egrets?\n\nGood morning");
    assert_eq!(knowledge(&pane, vcx), ["k1"]);
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::DraftsSave>();
    let last = saves.iter().rfind(|s| s["chatId"] == "c1").unwrap();
    assert_eq!(last["text"], "And egrets?\n\nGood morning");
}

/// Refused with another chat open: what went with the words is back with them,
/// once their chat is opened and not before.
#[gpui_kit::test]
fn what_went_with_refused_words_is_back_with_their_chat(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    waits_with_knowledge(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert!(knowledge(&pane, vcx).is_empty());
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "And egrets?");
    assert_eq!(knowledge(&pane, vcx), ["k1"]);
}

/// Its chat's draft can't be read at first: what went with the words is back
/// only with them.
#[gpui_kit::test]
fn what_went_with_refused_words_waits_for_a_draft_that_cannot_be_read(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    waits_with_knowledge(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    daemon.on::<methods::DraftsGet>(|_| {
        Err(conduit_daemon::protocol::error("internal", "unreadable"))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let shown = |vcx: &mut VisualTestContext| (typed(&pane, vcx), knowledge(&pane, vcx));
    let nothing = (String::new(), Vec::<String>::new());
    assert_eq!(shown(vcx), nothing);
    let wait = |vcx: &mut VisualTestContext| {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(10));
        vcx.run_until_parked();
    };
    wait(vcx);
    assert_eq!(shown(vcx), nothing, "after another try");
    daemon.returns::<methods::DraftsGet>(Default::default());
    wait(vcx);
    assert_eq!(shown(vcx), ("And egrets?".into(), vec!["k1".into()]));
}

/// "Which heron?" goes out with a file the daemon will say it no longer holds.
fn sends_a_file_that_is_gone(
    daemon: &FakeDaemon,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) -> Hold {
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
    });
    daemon.on::<methods::TurnsSend>(|_| {
        let mut gone = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::NotFound);
        gone.args.insert("reason".into(), "heldFileGone".into());
        gone.args
            .insert("fileId".into(), "direct-local:held-7".into());
        Err(gone)
    });
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.hold_for_test(7, "Heron.png", "direct-local:held-7");
            c.refresh_options(cx)
        })
    });
    vcx.run_until_parked();
    let sending = daemon.hold::<methods::TurnsSend>();
    type_and_send("Which heron?", pane, vcx);
    sending
}

fn the_file_failed(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.read_with(vcx, |p, cx| {
        let files = &p.composer_store.read(cx).attachments;
        assert_eq!(files.len(), 1);
        assert!(files[0].failed(), "{:?}", files[0].state);
    });
}

/// A first message refused because the daemon no longer holds its file, with
/// another chat open: the file is back in New Chat as one that failed, not as
/// one the next Send takes along.
#[gpui_kit::test]
fn a_file_gone_at_send_is_back_as_failed_from_elsewhere(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    refuse_the_queue(&daemon);
    held.release();
    vcx.run_until_parked();
    let sending = sends_a_file_that_is_gone(&daemon, &pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    sending.release();
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "Which heron?");
    the_file_failed(&pane, vcx);
}

/// The same while New Chat's draft is still being read: the message waits for
/// that, and its file comes back as failed with it.
#[gpui_kit::test]
fn a_file_gone_at_send_is_failed_also_behind_a_draft_being_read(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    refuse_the_queue(&daemon);
    held.release();
    vcx.run_until_parked();
    let sending = sends_a_file_that_is_gone(&daemon, &pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    let reading = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    sending.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "", "not waiting for the draft");
    let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(told, 0, "its chip says it");
    reading.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "Which heron?");
    the_file_failed(&pane, vcx);
}

/// Several refused ones are back in the order they were sent, a new chat's as
/// those queued in an open one.
#[gpui_kit::test]
fn refused_messages_are_back_in_their_order(cx: &mut TestAppContext) {
    for waited in [true, false] {
        let (daemon, _, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let mut held = Some(held);
        if !waited {
            held.take().unwrap().release();
            vcx.run_until_parked();
        }
        let adding = daemon.hold::<methods::QueueAdd>();
        for text in ["And egrets?", "Or a grebe?"] {
            pane.update_in(vcx, |p, window, cx| {
                p.queue_text(text.into(), vec![], window, cx)
            });
        }
        if let Some(held) = held {
            held.release();
        }
        vcx.run_until_parked();
        type_text("Good morning", &pane, vcx);
        adding.release();
        vcx.run_until_parked();
        assert_eq!(
            typed(&pane, vcx),
            "And egrets?\n\nOr a grebe?\n\nGood morning",
            "waited: {waited}"
        );
    }
}

/// Stop, with its new chat still the one shown, goes to the chat once it is
/// made.
#[gpui_kit::test]
fn a_stop_before_the_chat_is_made_goes_to_it(cx: &mut TestAppContext) {
    let (daemon, _, pane, held, vcx) = sent(false, cx);
    pane.update(vcx, |p, cx| p.stop(cx));
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TurnsStop>().is_empty());
    held.release();
    vcx.run_until_parked();
    let stops = daemon.calls::<methods::TurnsStop>();
    assert_eq!(stops.len(), 1);
    assert_eq!(stops[0]["chatId"], "c1");
}

fn notices(stores: &Stores, vcx: &mut VisualTestContext) -> usize {
    stores.toasts.read_with(vcx, |t, _| {
        let lost = t
            .toasts
            .iter()
            .filter(|t| t.message == "Your message wasn't sent.");
        lost.count()
    })
}

/// The first message is refused with another chat open: it and what waited are
/// New Chat's draft, and what went with them is back there.
#[gpui_kit::test]
fn a_first_message_refused_from_elsewhere_is_new_chats_draft(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    refuse_the_queue(&daemon);
    waits_with_knowledge(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "");
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    let words = "Any herons?\n\nAnd egrets?";
    let saves = daemon.calls::<methods::DraftsSave>();
    let last = saves.iter().rfind(|s| s["chatId"].is_null());
    assert_eq!(last.map(|s| &s["text"]), Some(&words.into()));
    assert!(saves.iter().all(|s| s["chatId"] != "c9"));
    daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft {
        text: words.into(),
        stored: true,
        items: None,
        model: None,
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), words);
    assert_eq!(knowledge(&pane, vcx), ["k1"]);
    assert_eq!(notices(&stores, vcx), 0);
}

/// A temporary chat's words are never stored: refused with another chat open,
/// they are said to be lost.
#[gpui_kit::test]
fn a_temporary_chats_lost_words_are_told_and_not_stored(cx: &mut TestAppContext) {
    for first in [true, false] {
        let (daemon, stores, pane, held, vcx) = sent_in(true, first, cx);
        refuse_the_queue(&daemon);
        type_and_send("And egrets?", &pane, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        assert_eq!(notices(&stores, vcx), 1, "the first one refused: {first}");
        assert_eq!(typed(&pane, vcx), "");
        let saves = daemon.calls::<methods::DraftsSave>();
        assert!(
            saves.iter().all(|s| !s.to_string().contains("egrets")),
            "{saves:?}"
        );
    }
}

pub(super) fn switch_account(stores: &Stores, vcx: &mut VisualTestContext) {
    use crate::stores::accounts::tests::{account, list};
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
}

/// Another account takes over while a message waits: for its chat to be made,
/// or for the one before it to be queued. It goes out in nobody's name, no box
/// gets it, and it is told once.
#[gpui_kit::test]
fn what_waits_is_never_sent_as_another_account(cx: &mut TestAppContext) {
    for made in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        type_and_send("And egrets?", &pane, vcx);
        type_and_send("Or a grebe?", &pane, vcx);
        let adding = daemon.hold::<methods::QueueAdd>();
        if made {
            held.release();
            vcx.run_until_parked();
        }
        switch_account(&stores, vcx);
        assert_eq!(notices(&stores, vcx), 1, "made: {made}");
        adding.release();
        vcx.run_until_parked();
        // Only what was out before the switch.
        let out: &[_] = if made {
            &[("c1".to_string(), "And egrets?".to_string())]
        } else {
            &[]
        };
        assert_eq!(queued(&daemon), out, "made: {made}");
        assert_eq!(typed(&pane, vcx), "");
        assert_eq!(notices(&stores, vcx), 1);
    }
}

/// A waiting message taken away lets go of its file.
#[gpui_kit::test]
fn a_waiting_message_taken_away_lets_go_of_its_file(cx: &mut TestAppContext) {
    let (daemon, _, pane, _held, vcx) = sent(false, cx);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
    });
    daemon.returns::<methods::FilesReleaseHeld>(conduit_protocol::OkResult { ok: true });
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_options(cx))
    });
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, _| {
            c.hold_for_test(7, "Heron.png", "direct-local:held-7")
        })
    });
    type_and_send("And egrets?", &pane, vcx);
    assert_eq!(shown(&pane, vcx).1, ["And egrets?"]);
    assert!(daemon.calls::<methods::FilesReleaseHeld>().is_empty());
    pane.update(vcx, |p, cx| p.remove_queued("0", cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::FilesReleaseHeld>(),
        [serde_json::json!({"ids": ["direct-local:held-7"]})]
    );
}

/// Where the chat is by the time its queue refuses a file.
#[derive(Clone, Copy, Debug, PartialEq)]
enum ByThen {
    /// Shown, and its own verdict on files is in: what was held for New Chat is
    /// held anew.
    Shown,
    Elsewhere,
    /// Shown again, its draft still being read.
    Reading,
}

/// The stored words by their chat; New Chat's by an empty id.
type Drafts = std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, String>>>;

/// Each chat's draft is what was saved of it last.
fn keeps_drafts(daemon: &FakeDaemon) -> Drafts {
    let drafts = Drafts::default();
    let of = |p: &serde_json::Value| p["chatId"].as_str().unwrap_or_default().to_string();
    daemon.on::<methods::DraftsGet>({
        let drafts = drafts.clone();
        move |p| {
            let text = drafts.lock().unwrap().get(&of(p)).cloned();
            Ok(serde_json::json!({"text": text.unwrap_or_default()}))
        }
    });
    let saved = drafts.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        if let Some(text) = p["text"].as_str() {
            saved.lock().unwrap().insert(of(p), text.to_string());
        }
        Ok(serde_json::json!({"text": p["text"].as_str().unwrap_or_default()}))
    });
    drafts
}

/// Words that were stored as they were typed, and are refused by the queue with
/// another chat open, are in their chat's draft once, and in no other: also those that
/// waited behind the first message of a new chat, whether that is shown then, or
/// another, or New Chat again.
#[gpui_kit::test]
fn refused_words_that_were_stored_before_are_back_once(cx: &mut TestAppContext) {
    for (made, then) in [
        (true, "elsewhere"),
        (false, "elsewhere"),
        (false, "stays"),
        (false, "new chat"),
    ] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let wait = |vcx: &mut VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
        };
        let mut held = Some(held);
        if made {
            held.take().unwrap().release();
            vcx.run_until_parked();
        }
        type_text("And egrets?", &pane, vcx);
        wait(vcx);
        let saves = daemon.calls::<methods::DraftsSave>();
        let stored = saves.last().expect("not stored");
        assert_eq!(stored["text"], "And egrets?");
        assert_eq!(stored["chatId"] == "c1", made);
        let adding = daemon.hold::<methods::QueueAdd>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                (c.streaming, c.queue_offer) = (true, true);
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| match then {
            "elsewhere" => n.open("c9", cx),
            "new chat" => n.new_chat(false, cx),
            _ => {}
        });
        vcx.run_until_parked();
        if let Some(held) = held {
            held.release();
            vcx.run_until_parked();
        }
        let words = |text: &str| ("c1".to_string(), text.to_string());
        assert_eq!(queued(&daemon), [words("And egrets?")]);
        adding.release();
        vcx.run_until_parked();
        wait(vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "And egrets?", "{made} {then}");
        wait(vcx);
        let drafts = drafts.lock().unwrap();
        assert_eq!(drafts["c1"], "And egrets?", "{made} {then}");
        let new_chats = drafts.get("").map_or("", String::as_str);
        assert_eq!(new_chats, "", "{made} {then}");
    }
}

/// The new chat that a message waited for is deleted before its queue refuses it:
/// the words, and what went with them, are in New Chat again, where they were
/// written, also when something newer was written there since.
#[gpui_kit::test]
fn refused_words_of_a_deleted_chat_are_back_in_new_chat(cx: &mut TestAppContext) {
    for newer in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let wait = |vcx: &mut VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
        };
        type_text("And egrets?", &pane, vcx);
        wait(vcx);
        let adding = daemon.hold::<methods::QueueAdd>();
        waits_with_knowledge(&pane, vcx);
        if newer {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            type_text("Or a grebe?", &pane, vcx);
            wait(vcx);
        }
        stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert_eq!(queued(&daemon).len(), 1, "not on its way");
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.chat_deleted("c1", cx))
        });
        adding.release();
        vcx.run_until_parked();
        wait(vcx);
        let words = match newer {
            true => "Or a grebe?\n\nAnd egrets?",
            false => "And egrets?",
        };
        assert_eq!(drafts.lock().unwrap()[""], words);
        assert!(!drafts.lock().unwrap().contains_key("c1"));
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), words);
        assert_eq!(knowledge(&pane, vcx), ["k1"]);
        assert_eq!(notices(&stores, vcx), 0, "nothing is lost");
    }
}

/// The daemon puts the words of a first message it refuses back into New Chat's
/// draft: with another chat open, they are there once.
#[gpui_kit::test]
fn a_refused_first_message_put_back_by_the_daemon_is_there_once(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    let drafts = keeps_drafts(&daemon);
    let wait = |vcx: &mut VisualTestContext| {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
    };
    // Refused in place once, and its draft is read by then.
    held.release();
    vcx.run_until_parked();
    wait(vcx);
    let sending = daemon.hold::<methods::TurnsSend>();
    type_and_send("Which heron?", &pane, vcx);
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2, "not sent");
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    let put_back = "Which heron?".to_string();
    drafts.lock().unwrap().insert(String::new(), put_back);
    sending.release();
    vcx.run_until_parked();
    wait(vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "Which heron?");
}

/// Files held on this computer wait with their messages. One the queue has no
/// room for is back with its words, wherever its chat is by then, and says why on
/// its own chip; the file of the message the queue took is the queue's.
fn a_refused_file_is_back(by_then: ByThen, cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    keeps_drafts(&daemon);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
    });
    daemon.returns::<methods::FilesReleaseHeld>(conduit_protocol::OkResult { ok: true });
    daemon.on::<methods::QueueAdd>(|add| {
        if add["fileIds"] != serde_json::json!(["direct-local:held-8"]) {
            return Ok(
                serde_json::to_value(crate::stores::chat::empty_queue("c1".into())).unwrap(),
            );
        }
        let mut full = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
        for (key, value) in [
            ("reason", "tooManyDocuments"),
            ("limit", "4"),
            ("fileId", "direct-local:held-8"),
        ] {
            full.args.insert(key.into(), value.into());
        }
        Err(full)
    });
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_options(cx))
    });
    vcx.run_until_parked();
    for (id, text) in [(7, "And egrets?"), (8, "Or a nightjar?")] {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, _| {
                c.hold_for_test(id, "Heron.txt", &format!("direct-local:held-{id}"))
            })
        });
        type_and_send(text, &pane, vcx);
    }
    let adding = daemon.hold::<methods::QueueAdd>();
    held.release();
    vcx.run_until_parked();
    pane.read_with(vcx, |p, cx| {
        let store = p.composer_store.read(cx);
        assert_eq!(store.chat_id().as_deref(), Some("c1"));
        assert_eq!(store.files(), crate::stores::composer::Files::Device);
    });
    let open = |chat: &str, vcx: &mut VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        vcx.run_until_parked();
    };
    let reading = (by_then != ByThen::Shown).then(|| {
        open("c9", vcx);
        let reading = daemon.hold::<methods::DraftsGet>();
        if by_then == ByThen::Reading {
            open("c1", vcx);
        }
        reading
    });
    adding.release();
    vcx.run_until_parked();

    let files: Vec<_> = (daemon.calls::<methods::QueueAdd>().iter())
        .map(|add| add["fileIds"].clone())
        .collect();
    assert_eq!(
        files,
        [
            serde_json::json!(["direct-local:held-7"]),
            serde_json::json!(["direct-local:held-8"])
        ]
    );
    let (why, failed) = pane.read_with(vcx, |_, cx| {
        let l10n = crate::l10n::ActiveL10n::l10n(cx);
        (
            l10n.desktop_direct_file_too_many_documents(4),
            l10n.desktop_action_failed(),
        )
    });
    let said = stores.toasts.read_with(vcx, |t, _| {
        t.toasts
            .iter()
            .map(|t| t.message.clone())
            .collect::<Vec<_>>()
    });
    assert_eq!(said.iter().filter(|t| **t == why).count(), 1, "{said:?}");
    assert!(!said.contains(&failed), "{said:?}");
    if by_then == ByThen::Elsewhere {
        assert_eq!(typed(&pane, vcx), "");
        assert!(pane.read_with(vcx, |p, cx| {
            p.composer_store.read(cx).attachments.is_empty()
        }));
    }
    if let Some(reading) = reading {
        reading.release();
        vcx.run_until_parked();
    }
    if by_then == ByThen::Elsewhere {
        // Its words are stored with its draft first.
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        open("c1", vcx);
    }
    the_file_failed(&pane, vcx);
    pane.read_with(vcx, |p, cx| {
        assert_eq!(
            p.composer_store.read(cx).attachments[0].refusal(),
            Some(crate::stores::composer::Refusal::NotYetForModel)
        );
    });
    assert_eq!(typed(&pane, vcx), "Or a nightjar?");
    assert_eq!(
        daemon.calls::<methods::FilesReleaseHeld>(),
        [serde_json::json!({"ids": ["direct-local:held-8"]})]
    );
}

#[gpui_kit::test]
fn a_file_the_queue_refuses_is_back_and_says_why_in_the_chat_shown(cx: &mut TestAppContext) {
    a_refused_file_is_back(ByThen::Shown, cx);
}

#[gpui_kit::test]
fn a_file_the_queue_refuses_is_back_and_says_why_from_elsewhere(cx: &mut TestAppContext) {
    a_refused_file_is_back(ByThen::Elsewhere, cx);
}

#[gpui_kit::test]
fn a_file_the_queue_refuses_is_back_and_says_why_as_the_draft_is_read(cx: &mut TestAppContext) {
    a_refused_file_is_back(ByThen::Reading, cx);
}

/// New Chat while a first message is on its way begins another chat, with what
/// was typed: that is sent as a first message, too, and what waits behind the
/// first one goes to that one's chat, which isn't opened. Refused, the first
/// one's words are back in New Chat, above those typed since.
#[gpui_kit::test]
fn new_chat_beside_a_first_message_on_its_way_is_another(cx: &mut TestAppContext) {
    for refused in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(refused, cx);
        daemon.returns::<methods::DraftsGet>(Default::default());
        daemon.returns::<methods::DraftsSave>(Default::default());
        if !refused {
            daemon.on::<methods::TurnsSend>(|p| {
                let chat = match p["text"].as_str() {
                    Some("Any herons?") => "c1",
                    _ => "c2",
                };
                Ok(serde_json::json!({
                    "chatId": chat, "userMessageId": "m", "assistantMessageId": "a"
                }))
            });
        }
        type_and_send("And egrets?", &pane, vcx);
        type_text("Any owls?", &pane, vcx);
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "Any owls?");
        pane.read_with(vcx, |p, cx| {
            assert!(p.shown_store(cx).is_none(), "the first one still shows");
            assert!(!p.composer.read(cx).streaming);
        });
        if refused {
            held.release();
            vcx.run_until_parked();
            let words = "Any herons?\n\nAnd egrets?\n\nAny owls?";
            assert_eq!(typed(&pane, vcx), words);
            continue;
        }
        type_and_send("Any owls?", &pane, vcx);
        assert_eq!(shown(&pane, vcx), (vec!["Any owls?".into()], vec![]));
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2);
        held.release();
        vcx.run_until_parked();
        assert_eq!(queued(&daemon), [("c1".into(), "And egrets?".into())]);
        let open = pane.read_with(vcx, |p, cx| p.open_chat_id(cx));
        assert_eq!(open.as_deref(), Some("c2"));
    }
}

/// New Chat of the other kind while a first message is on its way: what is typed
/// goes along, and is no draft of the chat left. As a temporary chat's it is
/// stored nowhere; as an ordinary one's it stands below New Chat's own draft.
#[gpui_kit::test]
fn what_is_typed_goes_along_to_a_new_chat_of_the_other_kind(cx: &mut TestAppContext) {
    for to_temporary in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent_in(!to_temporary, false, cx);
        if !to_temporary {
            daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft {
                text: "A list of birds".into(),
                ..Default::default()
            });
        }
        daemon.returns::<methods::DraftsSave>(Default::default());
        type_text("Any owls?", &pane, vcx);
        vcx.run_until_parked();
        let saved = daemon.calls::<methods::DraftsSave>().len();
        (stores.navigation).update(vcx, |n, cx| n.new_chat(to_temporary, cx));
        vcx.run_until_parked();
        let kind = pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary);
        assert_eq!(kind, to_temporary);
        assert!(pane.read_with(vcx, |p, cx| p.shown_store(cx).is_none()));
        let words = match to_temporary {
            true => "Any owls?",
            false => "A list of birds\n\nAny owls?",
        };
        assert_eq!(typed(&pane, vcx), words);
        if to_temporary {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(5));
            vcx.run_until_parked();
            let now = daemon.calls::<methods::DraftsSave>();
            assert!(
                now[saved..].iter().all(|save| save["text"] == ""),
                "{now:?}"
            );
        }
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.submit(window, cx))
        });
        vcx.run_until_parked();
        let sends = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sends.len(), 2);
        assert_eq!(sends[1]["text"], words);
        assert_eq!(sends[1]["temporary"], to_temporary);
        drop(held);
    }
}

/// New Temporary Chat while a first message is on its way takes what is typed
/// along, stored already or about to be: New Chat's draft holds it no more. It
/// is stored again once the chat is no longer temporary, below the first message
/// if that was refused, which is New Chat's and not the temporary chat's.
#[gpui_kit::test]
fn what_goes_to_a_temporary_chat_is_stored_no_more(cx: &mut TestAppContext) {
    for stored_before in [true, false] {
        let (daemon, stores, pane, held, vcx) = sent(true, cx);
        let kept = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        daemon.on::<methods::DraftsSave>({
            let kept = kept.clone();
            move |p| {
                *kept.lock().unwrap() = p["text"].as_str().unwrap().to_string();
                Ok(serde_json::json!({"text": p["text"]}))
            }
        });
        daemon.on::<methods::DraftsGet>({
            let kept = kept.clone();
            move |_| Ok(serde_json::json!({"text": *kept.lock().unwrap()}))
        });
        let wait = |vcx: &mut VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(5));
            vcx.run_until_parked();
        };
        wait(vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input("Any owls?");
        if stored_before {
            wait(vcx);
            assert_eq!(*kept.lock().unwrap(), "Any owls?");
        }
        stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
        wait(vcx);
        assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
        assert_eq!(typed(&pane, vcx), "Any owls?");
        assert_eq!(*kept.lock().unwrap(), "", "stored before: {stored_before}");

        held.release();
        wait(vcx);
        assert_eq!(
            typed(&pane, vcx),
            "Any owls?",
            "given to the temporary chat"
        );
        assert_eq!(*kept.lock().unwrap(), "Any herons?");

        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        wait(vcx);
        assert!(!pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
        let both = "Any herons?\n\nAny owls?";
        assert_eq!(typed(&pane, vcx), both);
        assert_eq!(*kept.lock().unwrap(), both);
    }
}

/// A first message refused while the next new chat's own is on its way is New
/// Chat's draft again, not the words of that next chat; were that one refused
/// too, both are back in their order.
#[gpui_kit::test]
fn a_refused_first_message_is_not_the_next_new_chats(cx: &mut TestAppContext) {
    for next_refused in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(true, cx);
        daemon.returns::<methods::DraftsGet>(Default::default());
        daemon.returns::<methods::DraftsSave>(Default::default());
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        daemon.on::<methods::TurnsSend>(move |p| {
            if next_refused || p["text"] == "Any herons?" {
                return Err(conduit_daemon::protocol::error("internal", "refused"));
            }
            Ok(serde_json::json!({
                "chatId": "c2", "userMessageId": "m", "assistantMessageId": "a"
            }))
        });
        type_and_send("Any owls?", &pane, vcx);
        held.release_one();
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "", "given to the next chat");
        held.release();
        vcx.run_until_parked();
        if next_refused {
            assert_eq!(typed(&pane, vcx), "Any herons?\n\nAny owls?");
            continue;
        }
        let open = pane.read_with(vcx, |p, cx| p.open_chat_id(cx));
        assert_eq!(open.as_deref(), Some("c2"));
        assert_eq!(typed(&pane, vcx), "");
        // Stored once the draft has been read again.
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(2));
        vcx.run_until_parked();
        let kept = daemon.calls::<methods::DraftsSave>();
        let kept = kept.iter().rfind(|save| save["text"] != "").expect("lost");
        assert_eq!(kept["text"], "Any herons?");
        assert!(kept["chatId"].is_null(), "{kept}");
    }
}

/// What a share brings to New Chat while a first message is on its way lands in
/// the chat begun beside it.
#[gpui_kit::test]
fn what_a_share_brings_beside_a_first_message_lands(cx: &mut TestAppContext) {
    let (_, stores, pane, _held, vcx) = sent(false, cx);
    let ticket = vcx.update(|_, cx| {
        stores.navigation.update(cx, |n, cx| n.new_chat(false, cx));
        pane.update(cx, |p, cx| p.take_new_chat_ticket(true, None, cx))
    });
    vcx.run_until_parked();
    let content = crate::views::chat_pane::NewChatContent {
        text: Some("A shared page".into()),
        ..Default::default()
    };
    let landed = pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    });
    vcx.run_until_parked();
    assert!(landed);
    assert_eq!(typed(&pane, vcx), "A shared page");
    assert!(pane.read_with(vcx, |p, cx| p.shown_store(cx).is_none()));
}

/// The greeting's way out belongs to the new chat alone.
#[gpui_kit::test]
fn the_greeting_leaves_only_for_its_new_chat(cx: &mut TestAppContext) {
    let (_, stores, pane, _held, vcx) = sent(false, cx);
    assert!(pane.read_with(vcx, |p, _| p.handoff.is_some()));
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    assert!(pane.read_with(vcx, |p, _| p.handoff.is_none()));
}

/// The new chat's queue takes messages while those that waited are still on
/// their way there: one sent then comes after them, and a Stop asked for before
/// goes out first.
#[gpui_kit::test]
fn a_stop_goes_before_what_waits_and_newer_ones_behind(cx: &mut TestAppContext) {
    let (daemon, _, pane, held, vcx) = sent(false, cx);
    type_and_send("And egrets?", &pane, vcx);
    type_and_send("Or a grebe?", &pane, vcx);
    pane.update(vcx, |p, cx| p.stop(cx));
    let adding = daemon.hold::<methods::QueueAdd>();
    held.release();
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsStop>().len(), 1);
    pane.update_in(vcx, |p, window, cx| {
        p.queue_text("A coot".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    adding.release();
    vcx.run_until_parked();
    let texts: Vec<_> = queued(&daemon).into_iter().map(|(_, text)| text).collect();
    assert_eq!(texts, ["And egrets?", "Or a grebe?", "A coot"]);
}

/// Temporary switched off in New Chat: the draft that is read then has what
/// went with its words.
#[gpui_kit::test]
fn a_draft_shown_as_temporary_is_switched_off_has_what_went_with_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    refuse_the_queue(&daemon);
    waits_with_knowledge(&pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "");
    assert!(knowledge(&pane, vcx).is_empty());
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "Any herons?\n\nAnd egrets?");
    assert_eq!(knowledge(&pane, vcx), ["k1"]);
}

/// Two new chats' first messages are out, each with one waiting behind it, as
/// another account takes over: both are told of, and neither goes out.
#[gpui_kit::test]
fn what_waits_behind_an_older_first_message_is_told_of_too(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    let waits_with_file = |id: u64, text: &str, vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, _| {
                c.hold_for_test(id, "Heron.png", &format!("direct-local:held-{id}"))
            })
        });
        type_and_send(text, &pane, vcx);
        assert_eq!(shown(&pane, vcx).1, [text]);
    };
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
    });
    daemon.returns::<methods::FilesReleaseHeld>(conduit_protocol::OkResult { ok: true });
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_options(cx))
    });
    vcx.run_until_parked();
    waits_with_file(7, "And egrets?", vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    type_and_send("Any owls?", &pane, vcx);
    waits_with_file(8, "Or a nightjar?", vcx);

    switch_account(&stores, vcx);
    assert_eq!(notices(&stores, vcx), 1);
    let mut let_go: Vec<String> = (daemon.calls::<methods::FilesReleaseHeld>().iter())
        .flat_map(|call| call["ids"].as_array().unwrap().clone())
        .map(|id| id.as_str().unwrap().to_string())
        .collect();
    let_go.sort();
    assert_eq!(let_go, ["direct-local:held-7", "direct-local:held-8"]);
    held.release();
    vcx.run_until_parked();
    assert!(queued(&daemon).is_empty());
    assert_eq!(typed(&pane, vcx), "");
}

/// The change is over, but its reply is older than a read of the accounts on
/// its way: whose a message refused then was is known once that is in.
#[gpui_kit::test]
fn a_refusal_before_the_accounts_are_read_again_waits_for_them(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    let to = list(vec![
        account("a", "Avery", false, true),
        account("b", "Blake", true, true),
    ]);
    // The first reading fails, which tells nothing.
    daemon
        .on::<methods::AccountsList>(|_| Err(conduit_daemon::protocol::error("internal", "busy")));
    daemon.returns::<methods::AccountsSwitch>(conduit_protocol::AccountChangeResult {
        outcome: conduit_protocol::AccountChangeOutcome::Done,
        accounts: to.clone(),
        leaving: None,
    });
    let switching = daemon.hold::<methods::AccountsSwitch>();
    let reading = daemon.hold::<methods::AccountsList>();
    stores.accounts.update(vcx, |a, cx| {
        let account_id = "b".to_string();
        a.change(AccountChange::Switch { account_id }, false, cx)
            .detach();
        // `accounts.changed` comes before the reply.
        a.refresh(cx)
    });
    vcx.run_until_parked();
    switching.release();
    vcx.run_until_parked();
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    held.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "", "taken for the last account's");
    assert_eq!(notices(&stores, vcx), 0, "told before it is known");
    reading.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "", "taken by the list from before");
    assert_eq!(notices(&stores, vcx), 0, "told by the list from before");
    daemon.returns::<methods::AccountsList>(to);
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(1));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "");
    assert_eq!(notices(&stores, vcx), 1);
}

/// The new chat has its server's id by the time its Stop goes out.
#[gpui_kit::test]
fn a_stop_goes_to_the_id_the_new_chat_has_by_then(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    pane.update(vcx, |p, cx| p.stop(cx));
    stores
        .router
        .update(vcx, |r, cx| r.on_remap("c1".into(), "s1".into(), cx));
    held.release();
    vcx.run_until_parked();
    let stops = daemon.calls::<methods::TurnsStop>();
    assert_eq!(stops.len(), 1);
    assert_eq!(stops[0]["chatId"], "s1");
}

/// The daemon refuses what the last account sent as it changes the account, so
/// before the window hears of the new one: a first message with one waiting
/// behind it, a message on its way into the queue, one sent in an open chat, or
/// a suggested follow-up there.
/// No box gets the words, and the one notice says that they weren't sent. A
/// switch that comes to nothing gives them back.
#[gpui_kit::test]
fn a_refusal_of_an_account_switch_is_told_as_one(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    for (what, switched) in [
        ("first", true),
        ("queued", true),
        ("open", true),
        ("suggested", true),
        ("first", false),
        ("open", false),
        ("suggested", false),
    ] {
        let (daemon, stores, pane, held, vcx) = sent(what == "first", cx);
        refuse_the_queue(&daemon);
        let to = list(vec![
            account("a", "Avery", !switched, true),
            account("b", "Blake", switched, true),
        ]);
        daemon.returns::<methods::AccountsList>(to.clone());
        daemon.returns::<methods::AccountsSwitch>(conduit_protocol::AccountChangeResult {
            outcome: match switched {
                true => conduit_protocol::AccountChangeOutcome::Done,
                false => conduit_protocol::AccountChangeOutcome::BlockedByActiveReply,
            },
            accounts: to,
            leaving: None,
        });
        let mut held = Some(held);
        let adding = daemon.hold::<methods::QueueAdd>();
        let there = ["open", "suggested"].contains(&what);
        if there {
            held.take().unwrap().release();
            stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
            vcx.run_until_parked();
            daemon.on::<methods::TurnsSend>(|_| {
                Err(conduit_daemon::protocol::error("internal", "refused"))
            });
            held = Some(daemon.hold::<methods::TurnsSend>());
        }
        if what == "suggested" {
            pane.update_in(vcx, |p, window, cx| {
                p.send_suggestion("And egrets?".into(), window, cx)
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::TurnsSend>();
            let drafts: Vec<_> = sent.iter().map(|turn| &turn["fromDraft"]).collect();
            assert_eq!(drafts, [true, false], "the box's own takes its draft");
        } else {
            type_and_send("And egrets?", &pane, vcx);
        }
        if what == "queued" {
            held.take().unwrap().release();
            vcx.run_until_parked();
        }
        let switching = daemon.hold::<methods::AccountsSwitch>();
        stores.accounts.update(vcx, |a, cx| {
            let account_id = "b".to_string();
            a.change(AccountChange::Switch { account_id }, false, cx)
                .detach()
        });
        vcx.run_until_parked();
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        drop(held);
        adding.release();
        vcx.run_until_parked();
        switching.release();
        vcx.run_until_parked();
        let case = format!("{what}, switched: {switched}");
        let told: Vec<_> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        });
        let vague = told.iter().filter(|t| t.starts_with("That didn")).count();
        assert_eq!(
            notices(&stores, vcx),
            usize::from(switched),
            "{case}: {told:?}"
        );
        assert_eq!(vague, usize::from(!switched), "{case}: {told:?}");
        let words = match (switched, what) {
            (true, _) | (false, "suggested") => "",
            (false, "first") => "Any herons?\n\nAnd egrets?",
            (false, _) => "And egrets?",
        };
        assert_eq!(typed(&pane, vcx), words, "{case}");
    }
}

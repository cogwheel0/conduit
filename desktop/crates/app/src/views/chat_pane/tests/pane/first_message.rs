//! A new chat's first message while its send is on its way: only the answer
//! names the chat, which can take long.

use super::*;
use crate::stores::rpc::fake::Hold;

const ACCEPTED: &str = r#"{"chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"}"#;

/// A new chat with "Any herons?" just sent, its answer held.
fn sent(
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
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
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

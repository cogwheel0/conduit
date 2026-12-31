//! A temporary chat a Direct model answered in goes on with a model of the
//! account's: the window asks before the daemon sends its server what was
//! said (`earlierMessagesNotSent`).

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::HeldAnswers;

const CHAT: &str = "local:kept-here";
const NEXT: &str = "local:accounts";

fn refusal(agreement: &str) -> conduit_daemon::RpcError {
    let mut e = conduit_daemon::protocol::error("conflict", "not sent yet");
    for (key, value) in [
        ("reason", "earlierMessagesNotSent"),
        ("agreement", agreement),
        ("server", "Harbour"),
        ("model", "Kestrel"),
    ] {
        e.args.insert(key.into(), value.into());
    }
    e
}

/// [`refusal`] unless `asked` carries the yes to it, else `taken`.
fn unless_agreed(
    asked: &serde_json::Value,
    taken: serde_json::Value,
) -> Result<serde_json::Value, conduit_daemon::RpcError> {
    if asked["earlierMessages"] == "up-to-m4" {
        Ok(taken)
    } else {
        Err(refusal("up-to-m4"))
    }
}

/// The chat open in the pane, its questions held for [`answer`].
fn opened(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Stores, Entity<ChatPane>, &mut VisualTestContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::ChatsGet>(|p| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": p["id"], "title": "Tides", "updatedAtMs": 1},
            "temporary": true,
        }}))
    });
    stores.navigation.update(vcx, |n, cx| n.open(CHAT, cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    (daemon, stores, pane, vcx)
}

/// Answers the one question up.
fn answer(yes: bool, vcx: &mut VisualTestContext) {
    let mut asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
    assert_eq!(asked.len(), 1, "questions up");
    let _ = asked.remove(0).send(yes);
    vcx.run_until_parked();
}

fn asks_nothing(vcx: &mut VisualTestContext) -> bool {
    vcx.update(|_, cx| cx.global::<HeldAnswers>().0.is_empty())
}

fn said(stores: &Stores, vcx: &mut VisualTestContext) -> Vec<String> {
    stores.toasts.read_with(vcx, |t, _| {
        t.toasts.iter().map(|t| t.message.clone()).collect()
    })
}

fn agreements<M: conduit_daemon::protocol::RpcMethod>(daemon: &FakeDaemon) -> Vec<Option<String>> {
    daemon
        .calls::<M>()
        .iter()
        .map(|c| c["earlierMessages"].as_str().map(str::to_string))
        .collect()
}

fn yes_to(agreement: &str) -> Option<String> {
    Some(agreement.to_string())
}

/// A no leaves the words and the file in the composer and says nothing; a yes
/// sends the same message with the agreement.
#[gpui_kit::test]
fn a_message_goes_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsSend>(|p| {
        unless_agreed(
            p,
            serde_json::json!({
                "chatId": NEXT, "userMessageId": "m5", "assistantMessageId": "a5"
            }),
        )
    });
    let send = |vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.set_text("", window, cx));
            p.send_text("Which tide next?".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
    };
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("tides.md")], cx)
        })
    });
    send(vcx);
    answer(false, vcx);
    assert_eq!(text_of(&pane, vcx), "Which tide next?");
    assert_eq!(attachment_names(&pane, vcx), ["tides.md"]);
    assert_eq!(agreements::<methods::TurnsSend>(&daemon), [None]);

    send(vcx);
    answer(true, vcx);
    assert!(asks_nothing(vcx));
    assert_eq!(text_of(&pane, vcx), "");
    assert_eq!(
        agreements::<methods::TurnsSend>(&daemon),
        [None, None, yes_to("up-to-m4")]
    );
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent[2]["text"], "Which tide next?");
    assert_eq!(sent[2]["fileIds"], serde_json::json!(["file-tides.md"]));
    assert!(said(&stores, vcx).is_empty(), "{:?}", said(&stores, vcx));
}

/// A suggested follow-up asks as well: until the answer, and after a no, no
/// request carries an agreement. The composer keeps its words either way.
#[gpui_kit::test]
fn a_follow_up_goes_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsSend>(|p| {
        unless_agreed(
            p,
            serde_json::json!({
                "chatId": NEXT, "userMessageId": "m5", "assistantMessageId": "a5"
            }),
        )
    });
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("My own words", window, cx));
    });
    let sink = crate::views::chat::rows::RowSink::Pane(pane.downgrade());
    let tap = |vcx: &mut VisualTestContext| {
        vcx.update(|window, cx| sink.send("And at night?".into(), window, cx));
        vcx.run_until_parked();
    };
    tap(vcx);
    assert_eq!(agreements::<methods::TurnsSend>(&daemon), [None], "asked");
    answer(false, vcx);
    assert_eq!(agreements::<methods::TurnsSend>(&daemon), [None], "a no");
    assert_eq!(text_of(&pane, vcx), "My own words");

    tap(vcx);
    answer(true, vcx);
    assert_eq!(
        agreements::<methods::TurnsSend>(&daemon),
        [None, None, yes_to("up-to-m4")]
    );
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent[2]["text"], "And at night?");
    assert_eq!(text_of(&pane, vcx), "My own words");
    let transcript = pane.read_with(vcx, |p, cx| p.shown_transcript(cx).expect("the chat"));
    assert!(
        transcript.read_with(vcx, |t, _| t.holds_turn()),
        "sent again, it is pinned"
    );
}

/// More was said while the question was up: the daemon refuses the yes, and
/// the window asks about the chat as it is now.
#[gpui_kit::test]
fn a_yes_to_less_than_the_chat_holds_is_asked_again(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsSend>(|p| {
        Err(refusal(match p["earlierMessages"].as_str() {
            None => "up-to-m4",
            Some(_) => "up-to-m6",
        }))
    });
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which tide next?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    answer(true, vcx);
    answer(true, vcx);
    answer(false, vcx);
    assert_eq!(
        agreements::<methods::TurnsSend>(&daemon),
        [None, yes_to("up-to-m4"), yes_to("up-to-m6")]
    );
    assert_eq!(text_of(&pane, vcx), "Which tide next?");
}

/// An answer asked for again asks as well. A no leaves it as it was and says
/// nothing; a yes asks for the same with the agreement, in the chat that takes
/// this one's place.
#[gpui_kit::test]
fn an_answer_is_asked_for_again_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsRegenerate>(|p| {
        unless_agreed(
            p,
            serde_json::json!({
                "chatId": NEXT, "userMessageId": "m1", "assistantMessageId": "a2"
            }),
        )
    });
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let again = |vcx: &mut VisualTestContext| {
        store.update(vcx, |s, cx| {
            s.regenerate_with("a1", Some("kestrel".into()), true, cx)
        });
        vcx.run_until_parked();
    };
    again(vcx);
    answer(false, vcx);
    assert_eq!(agreements::<methods::TurnsRegenerate>(&daemon), [None]);
    store.read_with(vcx, |s, _| {
        assert!(!s.is_streaming());
        assert_eq!(s.chat_id(), CHAT);
    });

    again(vcx);
    answer(true, vcx);
    assert!(asks_nothing(vcx));
    assert_eq!(
        agreements::<methods::TurnsRegenerate>(&daemon),
        [None, None, yes_to("up-to-m4")]
    );
    for asked in daemon.calls::<methods::TurnsRegenerate>() {
        assert_eq!(asked["messageId"], "a1");
        assert_eq!(asked["model"], "kestrel");
        assert_eq!(asked["withoutReasoningEffort"], true);
    }
    store.read_with(vcx, |s, _| {
        assert!(s.is_streaming());
        assert_eq!(s.chat_id(), NEXT);
    });
    assert!(said(&stores, vcx).is_empty(), "{:?}", said(&stores, vcx));
}

/// The question goes with its chat: once another one is open, as from a link,
/// there is nothing left to say yes to.
#[gpui_kit::test]
fn the_question_about_an_answer_goes_with_its_chat(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsRegenerate>(|p| unless_agreed(p, serde_json::json!({})));
    pane.update(vcx, |p, cx| {
        let store = p.chat.as_ref().unwrap().store.clone();
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    });
    vcx.run_until_parked();
    let up = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            let asked = &cx.global::<HeldAnswers>().0;
            asked.iter().map(|a| !a.is_canceled()).collect::<Vec<_>>()
        })
    };
    assert_eq!(up(vcx), [true]);
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    assert_eq!(up(vcx), [false]);
    assert_eq!(daemon.calls::<methods::TurnsRegenerate>().len(), 1);
}

fn waiting(chat: &str, refused: bool) -> serde_json::Value {
    let mut queue = serde_json::json!({
        "chatId": chat,
        "drafts": [{"id": "d1", "text": "And after that?"}],
        "admissionFailed": refused,
    });
    if refused {
        queue["refusalArgs"] = serde_json::to_value(refusal("up-to-m4").args).unwrap();
    }
    queue
}

/// Try Again on the waiting messages asks, and so does Stop & Send. After a
/// yes the pane shows the queue of the chat that took this one's place.
#[gpui_kit::test]
fn waiting_messages_go_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::QueueRetry>(|p| unless_agreed(p, waiting(NEXT, false)));
    daemon.on::<methods::QueueSendNow>(|_| {
        Ok(serde_json::json!({
            "outcome": "admissionFailed", "queue": waiting(CHAT, true)
        }))
    });
    let shown = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let store = p.chat.as_ref().unwrap().store.read(cx);
            (store.queue.chat_id.clone(), store.queue.admission_failed)
        })
    };
    pane.update_in(vcx, |p, window, cx| p.retry_queue(window, cx));
    vcx.run_until_parked();
    answer(false, vcx);
    assert_eq!(agreements::<methods::QueueRetry>(&daemon), [None]);

    pane.update_in(vcx, |p, window, cx| p.send_queued_now("d1", window, cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (CHAT.to_string(), true));
    answer(true, vcx);
    assert_eq!(
        agreements::<methods::QueueRetry>(&daemon),
        [None, None, yes_to("up-to-m4")]
    );
    // Try Again is for all that waits, Stop & Send for its own message.
    let named: Vec<_> = daemon
        .calls::<methods::QueueRetry>()
        .iter()
        .map(|p| p["draftId"].as_str().map(str::to_string))
        .collect();
    assert_eq!(named, [None, Some("d1".into()), Some("d1".into())]);
    assert_eq!(shown(vcx), (NEXT.to_string(), false));
    assert!(said(&stores, vcx).is_empty(), "{:?}", said(&stores, vcx));
}

/// The chat's new id is heard of before the answer to the yes, which can still
/// name the old one: the pane stays with the chat that took the messages.
#[gpui_kit::test]
fn an_answer_with_the_old_id_does_not_undo_the_new_one(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::QueueRetry>(|p| unless_agreed(p, waiting(CHAT, false)));
    pane.update_in(vcx, |p, window, cx| p.retry_queue(window, cx));
    vcx.run_until_parked();
    let retried = daemon.hold::<methods::QueueRetry>();
    answer(true, vcx);
    vcx.update(|_, cx| stores.on_route_remap(CHAT.into(), NEXT.into(), cx));
    vcx.run_until_parked();
    retried.release();
    vcx.run_until_parked();
    pane.read_with(vcx, |p, cx| {
        let store = p.chat.as_ref().unwrap().store.read(cx);
        assert_eq!(store.chat_id(), NEXT);
        assert_eq!(store.queue.chat_id, NEXT);
    });
}

/// Another chat is opened before Stop & Send is answered: the question, and the
/// yes, are for the chat it was pressed in.
#[gpui_kit::test]
fn stop_and_send_stays_with_its_chat(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::QueueRetry>(|p| unless_agreed(p, waiting(NEXT, false)));
    daemon.on::<methods::QueueSendNow>(|_| {
        Ok(serde_json::json!({
            "outcome": "admissionFailed", "queue": waiting(CHAT, true)
        }))
    });
    let sending = daemon.hold::<methods::QueueSendNow>();
    pane.update_in(vcx, |p, window, cx| p.send_queued_now("d1", window, cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.open("harbour-log", cx));
    vcx.run_until_parked();
    sending.release();
    vcx.run_until_parked();
    answer(true, vcx);
    let asked: Vec<_> = daemon
        .calls::<methods::QueueRetry>()
        .iter()
        .map(|p| (p["id"].clone(), p["draftId"].clone()))
        .collect();
    assert_eq!(asked, vec![(CHAT.into(), "d1".into()); 2]);
}

#[gpui_kit::test]
fn a_voice_call_starts_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    vcx.update(|_, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        crate::stores::call::wire(&stores, cx);
    });
    // An answer is read aloud meanwhile, until the call is on.
    daemon.on::<methods::SpeechToggle>(|_| {
        Ok(serde_json::json!({
            "progress": {"status": "speaking", "messageId": "a4", "chatId": CHAT}
        }))
    });
    stores.speech.update(vcx, |s, cx| {
        s.toggle(CHAT.into(), "a4".into(), cx);
    });
    vcx.run_until_parked();
    let stops = |daemon: &FakeDaemon| daemon.calls::<methods::SpeechStop>().len();
    daemon.on::<methods::CallsStart>(|p| {
        unless_agreed(
            p,
            serde_json::json!({"phase": "starting", "call": 1, "chatId": NEXT}),
        )
    });
    let on = |vcx: &mut VisualTestContext| stores.call.read_with(vcx, |c, _| c.is_active());
    // What the daemon says of the call beside its answer to the start.
    let told = |phase: &str, vcx: &mut VisualTestContext| {
        let state = serde_json::json!({"phase": phase, "call": 1, "chatId": CHAT});
        let event = conduit_protocol::Event::CallsChanged(serde_json::from_value(state).unwrap());
        stores.connection.update(vcx, |_, cx| {
            cx.emit(crate::stores::connection::ConnectionEvent::Daemon(
                Box::new(event),
            ))
        });
        vcx.run_until_parked();
    };
    let refused = daemon.hold::<methods::CallsStart>();
    pane.update(vcx, |p, cx| p.begin_call(cx));
    told("starting", vcx);
    assert!(on(vcx));
    told("idle", vcx);
    refused.release();
    vcx.run_until_parked();
    answer(false, vcx);
    assert!(!on(vcx));
    assert_eq!(agreements::<methods::CallsStart>(&daemon), [None]);
    assert_eq!(stops(&daemon), 0, "still read after a no");

    pane.update(vcx, |p, cx| p.begin_call(cx));
    vcx.run_until_parked();
    answer(true, vcx);
    assert!(on(vcx));
    assert_eq!(stops(&daemon), 0, "not on yet");
    told("listening", vcx);
    assert_eq!(stops(&daemon), 1);
    assert_eq!(
        agreements::<methods::CallsStart>(&daemon),
        [None, None, yes_to("up-to-m4")]
    );
}

/// An account that may not have temporary chats: nothing is asked, and the
/// window says why the message and the call did not go.
#[gpui_kit::test]
fn an_account_without_temporary_chats_is_told_so_and_not_asked(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = opened(cx);
    let refused = || {
        let mut e = conduit_daemon::protocol::error("unsupported", "not allowed");
        e.args
            .insert("reason".into(), "temporaryChatCannotGoOn".into());
        Err::<serde_json::Value, _>(e)
    };
    daemon.on::<methods::TurnsSend>(move |_| refused());
    daemon.on::<methods::CallsStart>(move |_| refused());
    daemon.on::<methods::QueueSendNow>(|_| {
        let mut queue = waiting(CHAT, true);
        queue["refusalArgs"] = serde_json::json!({"reason": "temporaryChatCannotGoOn"});
        Ok(serde_json::json!({"outcome": "admissionFailed", "queue": queue}))
    });
    let words = vcx.update(|_, cx| cx.l10n().temporary_chat_cannot_go_on());

    pane.update(vcx, |p, cx| p.begin_call(cx));
    vcx.run_until_parked();
    assert!(asks_nothing(vcx));
    assert!(!stores.call.read_with(vcx, |c, _| c.is_active()));

    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text("", window, cx));
        p.send_text("Which tide next?".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    assert!(asks_nothing(vcx));
    assert_eq!(said(&stores, vcx), std::slice::from_ref(&words));
    assert_eq!(text_of(&pane, vcx), "Which tide next?");
    assert_eq!(agreements::<methods::TurnsSend>(&daemon), [None]);

    // Stop & Send says what the card says.
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    pane.update_in(vcx, |p, window, cx| p.send_queued_now("d1", window, cx));
    vcx.run_until_parked();
    assert!(asks_nothing(vcx));
    assert_eq!(said(&stores, vcx), [words]);
}

/// Does `press` in the chat, and has another account in use by the time `M`
/// is refused: the question was the last account's, and is not put to this one.
fn refused_too_late<M: conduit_daemon::protocol::RpcMethod>(
    cx: &mut TestAppContext,
    press: impl FnOnce(&mut ChatPane, &mut gpui_kit::Window, &mut gpui_kit::Context<ChatPane>),
) -> FakeDaemon {
    let (daemon, stores, pane, vcx) = opened(cx);
    daemon.on::<methods::TurnsSend>(|_| Err(refusal("up-to-m4")));
    daemon.on::<methods::QueueRetry>(|_| Err(refusal("up-to-m4")));
    daemon.on::<methods::CallsStart>(|_| Err(refusal("up-to-m4")));
    daemon.on::<methods::QueueSendNow>(|_| {
        Ok(serde_json::json!({
            "outcome": "admissionFailed", "queue": waiting(CHAT, true)
        }))
    });
    let held = daemon.hold::<M>();
    pane.update_in(vcx, press);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<M>().len(), 1);
    crate::views::sheet::bench::switch_account(&stores, vcx);
    held.release();
    vcx.run_until_parked();
    assert!(asks_nothing(vcx), "asked under another account");
    assert_eq!(daemon.calls::<M>().len(), 1);
    daemon
}

#[gpui_kit::test]
fn a_message_refused_under_another_account_asks_nothing(cx: &mut TestAppContext) {
    refused_too_late::<methods::TurnsSend>(cx, |p, window, cx| {
        p.send_text("Which tide next?".into(), vec![], window, cx)
    });
}

#[gpui_kit::test]
fn waiting_messages_refused_under_another_account_ask_nothing(cx: &mut TestAppContext) {
    refused_too_late::<methods::QueueRetry>(cx, |p, window, cx| p.retry_queue(window, cx));
}

#[gpui_kit::test]
fn a_stop_and_send_refused_under_another_account_goes_no_further(cx: &mut TestAppContext) {
    let daemon = refused_too_late::<methods::QueueSendNow>(cx, |p, window, cx| {
        p.send_queued_now("d1", window, cx)
    });
    assert!(daemon.calls::<methods::QueueRetry>().is_empty());
}

#[gpui_kit::test]
fn a_call_refused_under_another_account_asks_nothing(cx: &mut TestAppContext) {
    refused_too_late::<methods::CallsStart>(cx, |p, _, cx| p.begin_call(cx));
}

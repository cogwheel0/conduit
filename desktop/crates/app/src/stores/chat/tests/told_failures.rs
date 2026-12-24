//! An answer that fails is told once, with the error its row shows: a
//! comparison's too, never again as the chat opens, and a retry's own.

use super::*;

/// A failed answer is told to the views with the error its row shows,
/// once: screen readers hear it where the row only draws it. The same
/// failure again (a reconnect's replay) is not news.
#[gpui_kit::test]
fn a_failed_answer_is_told_with_the_error_its_row_shows(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told_failures(&store, cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx);
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx);
    });
    cx.run_until_parked();
    assert_eq!(*told.borrow(), ["Synthetic model failure"]);
}

/// In a comparison, an answer other than the first that fails is told
/// too; the ones that finish are not.
#[gpui_kit::test]
fn a_comparisons_failed_answer_is_told(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told_failures(&store, cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a9", &["a9", "b9"]), cx);
        s.on_event(&turn_failed("b9", "Synthetic second-model failure"), cx);
        s.on_event(
            &Event::TurnCompleted(TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a9".into(),
                text: "Synthetic first answer".into(),
                reasoning: None,
                usage: None,
            }),
            cx,
        );
    });
    cx.run_until_parked();
    assert_eq!(*told.borrow(), ["Synthetic second-model failure"]);
}

/// A chat opened again (or shown in Quick Ask and the main window) gets
/// the turn that failed replayed: what was told already stays quiet.
#[gpui_kit::test]
fn a_failure_told_once_stays_quiet_when_the_chat_opens_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
    let (first, _) = open(&daemon, "c1", cx);
    let told = told_failures(&first, cx);
    first.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx);
    });
    cx.run_until_parked();
    assert_eq!(told.borrow().len(), 1);
    drop(first);
    let (again, _) = open(&daemon, "c1", cx);
    let told_again = told_failures(&again, cx);
    // The daemon's catch-up: the ended turn's failure, no `turn.started`.
    again.update(cx, |s, cx| {
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx)
    });
    cx.run_until_parked();
    assert!(told_again.borrow().is_empty(), "{:?}", told_again.borrow());
}

/// Run again under the same id (Direct's regenerate, Hermes' Retry), a
/// failure is a new attempt's, and told.
#[gpui_kit::test]
fn a_retry_under_the_same_id_tells_its_own_failure(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        vec![message("u1", "user", "hi"), message("a1", "assistant", "")],
    ));
    let (store, _) = open(&daemon, "c1", cx);
    let told = told_failures(&store, cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx);
    });
    cx.run_until_parked();
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        s.on_event(&turn_failed("a1", "Synthetic model failure"), cx);
    });
    cx.run_until_parked();
    assert_eq!(told.borrow().len(), 2, "{:?}", told.borrow());
}

/// Stop while an edit is prepared: it stays open with its words, and that is
/// no failure to tell. One the daemon could not take is.
#[gpui_kit::test]
fn an_edit_stopped_before_it_went_out_is_no_failure(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let chat = vec![
        message("u1", "user", "hi"),
        message("a1", "assistant", "hello"),
    ];
    daemon.returns::<methods::ChatsGet>(branchable("c1", chat));
    let (store, _) = open(&daemon, "c1", cx);
    let told = Rc::new(std::cell::Cell::new(0));
    let heard = told.clone();
    let _watch = cx.update(|cx| {
        cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
            if matches!(e, ChatStoreEvent::Failed { .. }) {
                heard.set(heard.get() + 1);
            }
        })
    });
    for (reason, failures) in [("stopped", 0), ("generating", 1)] {
        let mut refused = conduit_daemon::protocol::error("rpc.conflict", "not sent");
        refused.args.insert("reason".into(), reason.into());
        daemon.once::<methods::TurnsEdit>(Err(refused));
        store.update(cx, |s, cx| {
            s.set_question_edit("u1", "hi again".into(), cx);
            s.edit("u1", "hi again".into(), cx);
        });
        cx.run_until_parked();
        assert_eq!(told.get(), failures, "{reason}");
        store.read_with(cx, |s, _| {
            assert_eq!(s.question_edit(), Some(("u1", "hi again")));
        });
    }
}

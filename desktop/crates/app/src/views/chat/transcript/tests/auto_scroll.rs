//! Response Auto-Scroll and Scroll on Version Change (moved whole from
//! `transcript.rs`).

use super::*;

/// The account's Interface settings, as the daemon answers them, in
/// the app's state the transcript reads.
fn interface_settings(
    daemon: &FakeDaemon,
    settings: conduit_protocol::InterfaceSettingsDto,
    cx: &mut VisualTestContext,
) {
    daemon.returns::<methods::SettingsInterface>(settings);
    cx.update(|_, cx| {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = crate::stores::Stores::for_test(daemon.rpc(), &scratch, cx);
        stores.interface.update(cx, |s, cx| s.refresh(cx));
        crate::install_state_for_test(stores, cx);
    });
    cx.run_until_parked();
}

/// Response Auto-Scroll off: the answer is written below the view,
/// which stays on the question.
#[gpui_kit::test]
fn with_response_auto_scroll_off_the_view_stays_as_the_answer_grows(cx: &mut TestAppContext) {
    let (store, transcript, cx, daemon) = open_with(
        vec![
            message("u1", "user", "How far is the moon?"),
            message("a1", "assistant", ""),
        ],
        cx,
    );
    interface_settings(
        &daemon,
        conduit_protocol::InterfaceSettingsDto {
            available: true,
            scroll_on_response_generation: false,
            ..Default::default()
        },
        cx,
    );
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    stream(&store, 2, cx);
    settle(&transcript, cx);
    let (question, _) = painted(&list, 0).expect("the question is on screen");
    stream(&store, 60, cx);
    settle(&transcript, cx);
    let (after, _) = painted(&list, 0).expect("the question stayed on screen");
    assert!(
        (after - question).abs() < 0.5,
        "the view moved {} with the answer",
        question - after
    );
}

/// Response Auto-Scroll off holds from the answer's first snapshot,
/// however tall, and through its end.
#[gpui_kit::test]
fn with_response_auto_scroll_off_a_tall_first_snapshot_stays_on_the_question(
    cx: &mut TestAppContext,
) {
    let (store, transcript, cx, daemon) =
        open_with(vec![message("u1", "user", "How far is the moon?")], cx);
    interface_settings(
        &daemon,
        conduit_protocol::InterfaceSettingsDto {
            available: true,
            scroll_on_response_generation: false,
            ..Default::default()
        },
        cx,
    );
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    settle(&transcript, cx);
    let (question, _) = painted(&list, 0).expect("the question is on screen");
    // The answer's first event is its first snapshot (a fast model's
    // turn caught up as the chat's events begin): it draws the answer
    // row anew rather than growing it.
    stream(&store, 60, cx);
    settle(&transcript, cx);
    let (after, _) = painted(&list, 0).expect("the question stayed on screen");
    assert!(
        (after - question).abs() < 0.5,
        "the view moved {} with the first snapshot",
        question - after
    );
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                text: String::new(),
                reasoning: None,
                usage: None,
            }),
            cx,
        )
    });
    settle(&transcript, cx);
    let (end, _) = painted(&list, 0).expect("the question stayed on screen as it ended");
    assert!((end - question).abs() < 0.5);
}

/// Scroll on Version Change (on unless the account turns it off):
/// another version of a message shown goes to the chat's end.
#[gpui_kit::test]
fn showing_another_version_goes_to_the_end(cx: &mut TestAppContext) {
    let (store, transcript, cx) = open(cx);
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    stream(&store, 60, cx);
    settle(&transcript, cx);
    transcript.update(cx, |t, cx| t.scroll_by(px(-600.), cx));
    draw(&transcript, cx);
    assert!(!transcript.read_with(cx, |t, _| t.follows_end()));
    store.update(cx, |s, cx| s.show_version("u1", 0, cx));
    settle(&transcript, cx);
    assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    assert!(list.is_following_tail() || transcript.read_with(cx, |t, _| t.chase.is_some()));
}

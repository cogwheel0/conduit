//! The buttons under a question that an answer asks: they come into view with its end.

use super::*;

/// The answer `a1` of `lines` paragraphs, which asks.
fn asking(lines: usize) -> ChatMessageDto {
    let asks = serde_json::json!({
        "canRegenerate": false, "footerActions": [], "question": {"options": ["High", "Low"]},
    });
    ChatMessageDto {
        answer: Some(serde_json::from_value(asks).unwrap()),
        ..answer("a1", lines, &[])
    }
}

/// Where the row of `a1` ends, and how high its buttons are.
fn end_and_buttons(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) -> (f32, f32) {
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    let (_, end) = painted(&list, 1).expect("the answer is on screen");
    (end, end - answer_end(transcript, &list, 1, cx))
}

/// Followed to its end in Quick Ask's area, an answer that asks has its buttons above the
/// view's end, where it had its last line.
#[gpui_kit::test]
fn the_buttons_come_into_view_with_the_answers_end(cx: &mut TestAppContext) {
    for still in [false, true] {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        cx.update(|_, cx| cx.set_reduce_motion(still));
        quick_ask_frames(&transcript, cx);
        stream(&store, 12, cx);
        quick_ask_frames(&transcript, cx);
        complete_turn_with(&store, &daemon, &question, asking(12), cx);
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let (end, buttons) = end_and_buttons(&transcript, cx);
        assert!(buttons > 20., "no buttons: {buttons}");
        let bottom = QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        assert!(
            (end - bottom).abs() < 1.,
            "still: {still}: the buttons end at {end}, not at {bottom}"
        );
    }
}

/// Somebody who reads further up stays there as the buttons come.
#[gpui_kit::test]
fn buttons_that_come_below_the_view_move_nothing(cx: &mut TestAppContext) {
    let question = message("u1", "user", "How far is the moon?");
    let (store, transcript, cx, daemon) =
        open_with(vec![question.clone(), answer("a1", 12, &[])], cx);
    quick_ask_frames(&transcript, cx);
    transcript.update(cx, |t, cx| {
        t.let_go();
        t.list.pause_following_tail();
        t.list.scroll_by(px(-60.));
        t.keep_place();
        cx.notify();
    });
    quick_ask_frames(&transcript, cx);
    let at = transcript.read_with(cx, |t, _| t.scroll_offset());
    daemon.returns::<methods::ChatsGet>(chat_result(vec![question, asking(12)]));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    quick_ask_frames(&transcript, cx);
    let now = transcript.read_with(cx, |t, _| t.scroll_offset());
    assert!((now - at).abs() < 0.5, "from {at} to {now}");
}

/// A button for each of several answers would send one alone: there are none.
#[gpui_kit::test]
fn a_question_that_takes_several_answers_has_no_buttons(cx: &mut TestAppContext) {
    for several in [false, true] {
        let mut asks = asking(1);
        let said = asks.answer.as_mut().and_then(|a| a.question.as_mut());
        said.unwrap().several = several;
        let question = message("u1", "user", "Which tides?");
        let (store, _transcript, cx, _daemon) = open_with(vec![question, asks], cx);
        let offers = store.read_with(cx, |s, _| {
            let row = s.row_for_key("a1").expect("the answer");
            s.item(row).is_some_and(|item| item.question.is_some())
        });
        assert_eq!(offers, !several);
    }
}

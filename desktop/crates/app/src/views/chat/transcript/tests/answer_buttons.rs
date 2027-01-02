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

/// What is ticked stays while somebody reads far up in a long chat, whose rows are made
/// again when they come back into view.
#[gpui_kit::test]
fn what_is_ticked_outlives_a_prune_of_the_row_cache(cx: &mut TestAppContext) {
    let mut messages = vec![];
    for i in 0..225 {
        messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
        messages.push(answer(&format!("a{i}"), 1, &[]));
    }
    let asks = serde_json::json!({
        "canRegenerate": false, "footerActions": [],
        "question": {"options": ["High", "Low"], "several": true},
    });
    messages.last_mut().unwrap().answer = Some(serde_json::from_value(asks).unwrap());
    let (store, transcript, cx, _daemon) = open_with(messages, cx);
    store.update(cx, |s, cx| {
        for _ in 0..4 {
            s.load_older(cx);
        }
    });
    let rows = store.read_with(cx, |s, _| s.rows().len());
    assert!(rows > ROW_CACHE, "{rows} rows, not enough to prune");
    let ticks = |cx: &mut VisualTestContext| {
        transcript.read_with(cx, |t, cx| t.rows.get("a224").map(|row| row.has_ticks(cx)))
    };
    draw(&transcript, cx);
    transcript.update(cx, |t, cx| {
        let Some(RowView::Assistant(row)) = t.rows.get("a224") else {
            panic!("the answer that asks is not drawn");
        };
        row.clone().update(cx, |row, _| row.tick("Low"));
        t.let_go();
        t.list.set_follow_mode(gpui_kit::FollowMode::Normal);
        t.list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(0.),
        });
        cx.notify();
    });
    // The first prune keeps what was drawn before it.
    for _ in 0..2 {
        transcript.update(cx, |t, cx| {
            for ix in 0..rows {
                t.find_row_view(ix, cx);
            }
        });
        draw(&transcript, cx);
    }
    let pruned = transcript.read_with(cx, |t, _| !t.rows.contains_key("a223"));
    assert!(pruned, "the row above it is out of view and still there");
    assert_eq!(ticks(cx), Some(true));
}

//! The line of a question that ran out before the user answered it.

use super::*;

/// Under the answer that asked, and under no other.
#[gpui_kit::test]
fn the_line_stands_under_the_answer_that_asked(cx: &mut TestAppContext) {
    let mut asked = answer("a1", 1, &[]);
    asked.question_ran_out = true;
    let messages = vec![
        message("u1", "user", "Pack the charts."),
        asked,
        message("u2", "user", "And the lamp?"),
        answer("a2", 1, &[]),
    ];
    let (_, transcript, cx, _) = open_with(messages, cx);
    draw(&transcript, cx);
    let rows = transcript.read_with(cx, |t, _| t.list.clone());
    let line = cx.debug_bounds("question-ran-out-a1").expect("no line");
    let row = rows.bounds_for_item(1).unwrap();
    assert!(line.top() > row.top() && line.bottom() < row.bottom());
    assert!(cx.debug_bounds("question-ran-out-a2").is_none());
}

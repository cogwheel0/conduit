//! Edit sent with its words unchanged.

use super::*;

/// A question without an answer is asked again with its own words; one that has
/// its answer, or whose answer the server owes, keeps it and the field closes.
#[gpui_kit::test]
fn edit_sends_the_same_words_again_only_without_an_answer(cx: &mut TestAppContext) {
    let question = || message("u1", "user", "Which glaze?");
    let held = ChatMessageDto {
        held: true,
        ..question()
    };
    for (messages, sent) in [
        (vec![question()], 1),
        (vec![question(), answer("a1", 1, &[])], 0),
        (vec![held], 0),
    ] {
        let (_, transcript, cx, daemon) = open_with(messages, cx);
        daemon.returns::<methods::TurnsEdit>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        draw(&transcript, cx);
        assert!(
            cx.update(|window, cx| transcript.update(cx, |t, cx| t.edit_last_message(window, cx)))
        );
        transcript.update(cx, |t, cx| {
            let Some(RowView::User(row)) = t.rows.get("u1") else {
                panic!("the question has its row");
            };
            row.clone().update(cx, |r, cx| r.save(cx));
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsEdit>().len(), sent);
    }
}

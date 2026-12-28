//! Edit sent with its words unchanged.

use super::*;

/// The core's shared cases (`isUnansweredQuestion`): the same words go out
/// again, or the field closes and nothing does.
#[gpui_kit::test]
fn edit_sends_the_same_words_again_only_without_an_answer(cx: &mut TestAppContext) {
    let shared = crate::shared_cases::file("chat_page/stop_and_ask_again.json");
    for case in shared["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let messages: Vec<ChatMessageDto> = case["messages"]
            .as_array()
            .unwrap()
            .iter()
            .enumerate()
            .map(|(i, m)| ChatMessageDto {
                held: m["held"].as_bool().unwrap_or(false),
                ..message(
                    &format!("m{i}"),
                    m["role"].as_str().unwrap(),
                    "Which glaze?",
                )
            })
            .collect();
        let asked = case["question"]
            .as_u64()
            .map_or(messages.len() - 1, |i| i as usize);
        let (_, transcript, cx, daemon) = open_with(messages, cx);
        daemon.returns::<methods::TurnsEdit>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        draw(&transcript, cx);
        let row = transcript.read_with(cx, |t, _| match t.rows.get(&format!("m{asked}")) {
            Some(RowView::User(row)) => row.clone(),
            _ => panic!("the question has its row: {name}"),
        });
        cx.update(|window, cx| row.update(cx, |r, cx| r.start_editing(window, cx)));
        row.update(cx, |r, cx| {
            assert!(r.editing(), "{name}");
            r.save(cx);
        });
        cx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsEdit>().len() == 1;
        assert_eq!(sent, case["sentAgain"].as_bool().unwrap(), "{name}");
    }
}

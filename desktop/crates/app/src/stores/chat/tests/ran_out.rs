//! An answer whose question ran out before the user answered it.

use super::*;

/// Said once the answer has ended, though it is known earlier, and not of
/// another version shown in its place.
#[gpui_kit::test]
fn a_question_that_ran_out_is_said_of_its_ended_answer(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let asked = |streaming: bool| {
        let mut answer = message("a1", "assistant", "Packed without it.");
        answer.question_ran_out = true;
        answer.streaming = streaming;
        answer.versions = vec![
            serde_json::from_value(json!({"id": "a0", "content": "Earlier", "timestampMs": 1}))
                .unwrap(),
        ];
        chat(
            "c1",
            vec![message("q1", "user", "Pack the charts."), answer],
        )
    };
    let said = |s: &ChatStore| {
        let row = s.row_for_key("a1").unwrap();
        s.item(row).unwrap().question_ran_out
    };
    daemon.returns::<methods::ChatsGet>(asked(true));
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| assert!(!said(s), "still being written"));

    daemon.returns::<methods::ChatsGet>(asked(false));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    store.update(cx, |s, _| {
        assert!(said(s));
        s.versions.insert("a1".into(), 0);
        assert!(!said(s), "another version");
    });
}

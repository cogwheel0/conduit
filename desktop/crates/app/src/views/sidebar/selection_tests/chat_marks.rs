//! What a chat's row says of its answer.

use super::*;

/// A chat that answers turns its mark, and one that waits for the user has the
/// hand instead, also while its answer runs.
#[gpui_kit::test]
fn a_row_says_that_its_chat_answers_or_waits(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let chat = |id: &str, answering: bool, waits: bool| {
        serde_json::json!({
            "id": id, "title": id, "updatedAtMs": now,
            "answering": answering, "awaitingApproval": waits,
        })
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [
                chat("quiet", false, false),
                chat("answers", true, false),
                chat("waits", true, true),
            ],
            "folders": [],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon, cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    view.read_with(vcx, |s, cx| {
        let row = |id: &str| {
            let chat = s.stores.chat_list.read(cx).find(id).cloned().unwrap();
            let (row, state) = s.chat_row_model(&chat, 0, &Local::now(), cx);
            use conduit_components::views::sidebar::{chat_row_label, row_mark};
            (row_mark(&row, state), chat_row_label(&row, state))
        };
        use conduit_components::views::sidebar::RowMark;
        let (mark, said) = row("quiet");
        assert_eq!(mark, RowMark::None);
        assert!(
            !said.contains("Answering") && !said.contains("Needs"),
            "{said}"
        );
        let (mark, said) = row("answers");
        assert_eq!(mark, RowMark::Working);
        assert!(said.contains("Answering"), "{said}");
        let (mark, said) = row("waits");
        assert_eq!(mark, RowMark::Waiting);
        assert!(said.contains("Needs"), "{said}");
    });
}

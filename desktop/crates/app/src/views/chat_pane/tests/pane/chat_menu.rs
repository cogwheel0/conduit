//! The Chat menu's items that act on the newest answer, on an answer of
//! several messages (a Hermes turn): each targets the message it must.

use super::*;

/// `chat-a` open, its newest answer three messages whose row is the last's
/// (the daemon's `answerParts`), the first with a code block.
fn open_turn_of_three(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ChatPane>, &mut VisualTestContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Plot the tide.", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": "Reading:\n\n```\ngauge --tide\n```",
            "timestampMs": 2, "model": "k"},
        {"id": "a2", "role": "assistant", "content": "High water at noon.",
            "timestampMs": 3, "model": "k"},
        {"id": "a3", "role": "assistant", "content": "Low water at six.",
            "timestampMs": 4, "model": "k", "answerParts": ["a1", "a2", "a3"], "regenerateFrom": "a1"}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    (daemon, pane, vcx)
}

/// Chat › Read Aloud names the part that owns the answer's row, whose
/// words the daemon joins with every part's: the whole answer is read.
#[gpui_kit::test]
fn read_aloud_reads_the_whole_newest_answer(cx: &mut TestAppContext) {
    let (daemon, pane, vcx) = open_turn_of_three(cx);
    pane.update(vcx, |p, cx| p.read_aloud_last(cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::SpeechToggle>(),
        vec![serde_json::json!({"chatId": "chat-a", "messageId": "a3"})]
    );
}

/// Chat › Regenerate (⌘R, and the error's Retry) names the first part, so
/// the whole turn is answered again.
#[gpui_kit::test]
fn regenerate_answers_the_whole_turn_again(cx: &mut TestAppContext) {
    let (daemon, pane, vcx) = open_turn_of_three(cx);
    pane.update(vcx, |p, cx| p.regenerate_last(cx));
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::TurnsRegenerate>();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["messageId"], "a1");
}

/// Chat › Copy Last Answer (⇧⌘C) copies every part, joined.
#[gpui_kit::test]
fn copy_last_answer_copies_the_whole_answer(cx: &mut TestAppContext) {
    let (_daemon, pane, vcx) = open_turn_of_three(cx);
    pane.update(vcx, |p, cx| p.copy_last_response(cx));
    assert_eq!(
        vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
        Some("Reading:\n\n```\ngauge --tide\n```\n\nHigh water at noon.\n\nLow water at six.")
    );
}

/// Chat › Copy Last Code Block finds the answer's last code block in any of
/// its parts, not only in the last one.
#[gpui_kit::test]
fn copy_last_code_block_looks_in_every_part(cx: &mut TestAppContext) {
    let (_daemon, pane, vcx) = open_turn_of_three(cx);
    pane.update(vcx, |p, cx| p.copy_last_code_block(cx));
    assert_eq!(
        vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
        Some("gauge --tide")
    );
}

//! The Chat menu's items that act on the newest answer, on an answer of
//! several messages (a Hermes turn): each targets the message it must.

use gpui_kit::ClipboardItem;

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
    vcx.run_until_parked();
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
    vcx.run_until_parked();
    assert_eq!(
        vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
        Some("gauge --tide")
    );
}

/// Copy Last Answer and Copy Last Code Block take the answer's words, not
/// what it thought before them: as the core gives them, or as drawn where it
/// can't.
#[gpui_kit::test]
fn copying_the_last_answer_leaves_its_thinking_out(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "a1", "role": "assistant", "timestampMs": 1, "model": "k",
            "content": "Run this:\n\n```\ngauge\n```\n<details type=\"reasoning\">\n```\nguess\n```\n</details>",
            "blocks": [{"kind": "text", "markdown": "Run this:\n\n```\ngauge\n```"},
                {"kind": "reasoning", "body": "guess"}]}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let copied = |vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| p.copy_last_response(cx));
        vcx.run_until_parked();
        let answer = vcx.read_from_clipboard().and_then(|c| c.text()).unwrap();
        pane.update(vcx, |p, cx| p.copy_last_code_block(cx));
        vcx.run_until_parked();
        let code = vcx.read_from_clipboard().and_then(|c| c.text()).unwrap();
        (answer, code)
    };
    assert_eq!(
        copied(vcx),
        ("Run this:\n\n```\ngauge\n```".into(), "gauge".into())
    );
    daemon.returns::<methods::MessagesCopyText>(conduit_protocol::MessageCopyText {
        text: "As stored:\n```\ngauge --tide\n```".into(),
    });
    assert_eq!(
        copied(vcx),
        (
            "As stored:\n```\ngauge --tide\n```".into(),
            "gauge --tide".into()
        )
    );
}

/// A copy that waits for the core's words writes them only while it is the
/// latest copy, whatever the later one was and even if that had nothing to
/// copy, and only under the account it began in.
#[gpui_kit::test]
fn a_waiting_copy_gives_way_to_what_came_after_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([answered(
        "a1",
        "Low water at six.",
        1
    )])));
    daemon.returns::<methods::MessagesCopyText>(conduit_protocol::MessageCopyText {
        text: "Low water at six.".into(),
    });
    let clipboard = |vcx: &mut VisualTestContext| vcx.read_from_clipboard().and_then(|c| c.text());
    type Later = fn(&Stores, &Entity<ChatPane>, &mut VisualTestContext);
    let later: [(&str, Later, &str); 4] = [
        ("nothing came", |_, _, _| {}, "Low water at six."),
        (
            "a code block's button",
            |_, _, vcx| {
                vcx.update(|_, cx| {
                    cx.write_to_clipboard(ClipboardItem::new_string("gauge --tide".into()))
                })
            },
            "gauge --tide",
        ),
        (
            "a copy in a new chat, which has nothing",
            |stores, pane, vcx| {
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                vcx.run_until_parked();
                pane.update(vcx, |p, cx| p.copy_last_response(cx));
            },
            "before",
        ),
        (
            "another account",
            |stores, _, vcx| switch_account(stores, vcx),
            "before",
        ),
    ];
    for (what, then, copied) in later {
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| cx.write_to_clipboard(ClipboardItem::new_string("before".into())));
        let held = daemon.hold_one::<methods::MessagesCopyText>(0);
        pane.update(vcx, |p, cx| p.copy_last_response(cx));
        vcx.run_until_parked();
        then(&stores, &pane, vcx);
        vcx.run_until_parked();
        drop(held);
        vcx.run_until_parked();
        assert_eq!(clipboard(vcx).as_deref(), Some(copied), "{what}");
    }
}

/// An empty last code block is nothing to copy.
#[gpui_kit::test]
fn an_empty_last_code_block_leaves_the_clipboard(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([answered(
        "a1",
        "Run this:\n\n```\n\n```",
        1
    )])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.write_to_clipboard(ClipboardItem::new_string("before".into()));
    pane.update(vcx, |p, cx| p.copy_last_code_block(cx));
    vcx.run_until_parked();
    assert_eq!(
        vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
        Some("before")
    );
}

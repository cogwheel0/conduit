//! An answer that is read again as several messages stands where it stood as one.

use super::held::{Page, text, thought};
use super::*;
use crate::views::chat::markdown::stable_chunks;

fn tools() -> MessageBlockDto {
    serde_json::from_value(serde_json::json!({
        "kind": "status", "pending": false,
        "statuses": [{"description": "tide_table", "done": true}],
    }))
    .expect("a status")
}

/// Where each text of the chat stands whose answer is made of `messages`.
fn places(messages: Vec<Vec<MessageBlockDto>>, cx: &mut TestAppContext) -> Vec<(String, f32)> {
    let ids: Vec<String> = (0..messages.len()).map(|n| format!("a{n}")).collect();
    let mut chat = vec![message("u1", "user", "When is high water?")];
    for (n, blocks) in messages.into_iter().enumerate() {
        chat.push(ChatMessageDto {
            blocks,
            answer_parts: (n + 1 == ids.len()).then(|| ids.clone()),
            ..message(&ids[n], "assistant", "")
        });
    }
    chat.push(message("u2", "user", "And low water?"));
    let mut page = Page::open(chat, cx);
    let texts = page.texts().into_iter();
    texts
        .map(|t| (t.text.to_string(), f32::from(t.bounds.top())))
        .collect()
}

#[gpui_kit::test]
fn an_answer_stands_the_same_as_one_message_and_as_several(cx: &mut TestAppContext) {
    let first = || text("I look at the table.");
    let then = || text("High water is at six.");
    // Long enough that the page cuts the text between them.
    let long_first = "I look at the table, line by line. ".repeat(30);
    let long_then = "High water is at six, or a little later. ".repeat(30);
    let (long_first, long_then) = (long_first.trim_end(), long_then.trim_end());
    assert_eq!(
        stable_chunks(&format!("{long_first}\n\n{long_then}")).len(),
        2
    );
    for (what, fresh, stored) in [
        (
            "a tool, then words",
            vec![tools(), then()],
            vec![vec![tools()], vec![then()]],
        ),
        (
            "words, a tool, then words",
            vec![
                tools(),
                text("I look at the table.\n\nHigh water is at six."),
            ],
            vec![vec![tools(), first()], vec![then()]],
        ),
        (
            "long words, then long words",
            vec![text(&format!("{long_first}\n\n{long_then}"))],
            vec![vec![text(long_first)], vec![text(long_then)]],
        ),
        (
            "a tool, a message that says nothing, then words",
            vec![tools(), then()],
            vec![vec![tools()], vec![], vec![then()]],
        ),
        (
            "a tool and words, then a message that says nothing",
            vec![tools(), then()],
            vec![vec![tools(), then()], vec![]],
        ),
        (
            "a tool, then a thought and words",
            vec![tools(), thought(), then()],
            vec![vec![tools()], vec![thought(), then()]],
        ),
    ] {
        let fresh = places(vec![fresh], cx);
        assert!(
            fresh
                .iter()
                .any(|(text, _)| text.contains("High water is at six")),
            "{what}: {fresh:?}"
        );
        assert_eq!(places(stored, cx), fresh, "{what}");
    }
}

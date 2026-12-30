//! A finished answer while the server still has the copy it saved as it was written.

use super::*;

/// With a thought before its words, too: the half copy has that as one not over, so its
/// text is no beginning of the answer's.
#[gpui_kit::test]
fn a_finished_answer_with_a_thought_stays_whole(cx: &mut TestAppContext) {
    const WORDS: &str = "The moon pulls the sea.\n\nThe sea follows, twice a day.";
    let answer = |words: &str, done: bool| {
        let thought = MessageBlockDto {
            body: Some("Orbits first.".into()),
            done: Some(done),
            ..empty_block(MessageBlockKind::Reasoning)
        };
        let text =
            format!("<details type=\"reasoning\" done=\"{done}\">Orbits first.</details>\n{words}");
        (text, vec![thought, text_block(words)])
    };
    let stored = |words: &str, done: bool| {
        let (text, blocks) = answer(words, done);
        let answer = ChatMessageDto {
            blocks,
            ..message("a1", "assistant", &text)
        };
        chat("c1", vec![message("u1", "user", "Why tides?"), answer])
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(stored("", false));
    let (store, _) = open(&daemon, "c1", cx);
    let (text, whole) = answer(WORDS, true);
    daemon.returns::<methods::ChatsGet>(stored("The moon pulls", false));
    store.update(cx, |s, cx| {
        s.on_event(&blocks("c1", "a1", whole), cx);
        let ended = TurnCompleted {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            text,
            reasoning: None,
            usage: None,
        };
        s.on_event(&Event::TurnCompleted(ended), cx);
    });
    let shown = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let item = s.item(*s.rows().last().unwrap()).unwrap();
            item.blocks.last().unwrap().markdown.clone().unwrap()
        })
    };
    cx.run_until_parked();
    assert_eq!(shown(cx), WORDS, "while the server has half of it");
    daemon.returns::<methods::ChatsGet>(stored(WORDS, true));
    cx.executor().advance_clock(BEHIND_RETRY);
    cx.run_until_parked();
    assert_eq!(shown(cx), WORDS);
    store.read_with(cx, |s, _| {
        assert!(s.live.is_none(), "the stored copy is taken")
    });
}

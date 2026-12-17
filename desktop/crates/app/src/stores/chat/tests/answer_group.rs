//! One action row per answer: what the rows draw, and what the chat's
//! commands act on, as the daemon places an answer of several messages.

use super::*;

fn owning(mut m: ChatMessageDto, parts: &[&str]) -> ChatMessageDto {
    m.answer_parts = Some(parts.iter().map(|p| p.to_string()).collect());
    m
}

/// A Hermes turn of three messages after an earlier answer, as the daemon
/// sends it: each answer's row is its last part's.
fn chat_with_a_turn_of_three() -> Vec<ChatMessageDto> {
    vec![
        message("q0", "user", "Is the harbour open?"),
        owning(message("a0", "assistant", "It is."), &["a0"]),
        message("q1", "user", "Plot the tide."),
        message("a1", "assistant", "Reading the gauge."),
        message("a2", "assistant", "High water at noon."),
        owning(
            message("a3", "assistant", "Low water at six."),
            &["a1", "a2", "a3"],
        ),
    ]
}

fn item(store: &Entity<ChatStore>, row: usize, cx: &mut TestAppContext) -> RowItem {
    store.read_with(cx, |s, _| s.item(Row::Stored(row)).unwrap())
}

const WHOLE: &str = "Reading the gauge.\n\nHigh water at noon.\n\nLow water at six.";

#[gpui_kit::test]
fn an_answer_of_several_messages_has_one_row_on_its_last_part(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    assert_eq!(item(&store, 1, cx).group, AnswerGroup::Alone);
    for part in [3, 4] {
        assert_eq!(
            item(&store, part, cx).group,
            AnswerGroup::Part { owner: "a3".into() }
        );
    }
    assert_eq!(
        item(&store, 5, cx).group,
        AnswerGroup::Owner {
            ids: vec!["a1".into(), "a2".into(), "a3".into()],
            text: WHOLE.into(),
            markdown: WHOLE.into(),
        }
    );
    // The questions are no answer's.
    assert_eq!(item(&store, 2, cx).group, AnswerGroup::Alone);
}

#[gpui_kit::test]
fn the_pointer_over_any_part_shows_the_answers_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    store.update(cx, |s, cx| s.hover_answer("a1", "a3", true, cx));
    assert!(item(&store, 5, cx).group_hovered);
    assert!(!item(&store, 1, cx).group_hovered);
    // Straight on to the next part, its enter before the last one's leave:
    // the row stays.
    store.update(cx, |s, cx| s.hover_answer("a2", "a3", true, cx));
    store.update(cx, |s, cx| s.hover_answer("a1", "a3", false, cx));
    assert!(item(&store, 5, cx).group_hovered);
    store.update(cx, |s, cx| s.hover_answer("a2", "a3", false, cx));
    assert!(!item(&store, 5, cx).group_hovered);
}

#[gpui_kit::test]
fn while_the_turn_runs_its_answers_have_no_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    // Its third part still streaming: the turn has not ended.
    messages.last_mut().unwrap().streaming = true;
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    let (store, _) = open(&daemon, "c1", cx);

    for part in [3, 4, 5] {
        assert!(item(&store, part, cx).turn_running, "part {part}");
    }
    assert!(!item(&store, 1, cx).turn_running);
}

#[gpui_kit::test]
fn copy_last_answer_and_regenerate_take_the_whole_newest_answer(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(chat("c1", chat_with_a_turn_of_three()));
    let (store, _) = open(&daemon, "c1", cx);

    store.read_with(cx, |s, _| {
        assert_eq!(s.last_reply().as_deref(), Some(WHOLE));
        // Regenerate names the first part: the whole turn is answered again.
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a1"));
        // Read Aloud names the part that owns the row: every part is read.
        assert_eq!(s.last_answer_id().as_deref(), Some("a3"));
    });
}

#[gpui_kit::test]
fn an_answer_alone_is_copied_and_regenerated_as_before(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut messages = chat_with_a_turn_of_three();
    messages.truncate(2);
    daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    let (store, _) = open(&daemon, "c1", cx);

    store.read_with(cx, |s, _| {
        assert_eq!(s.last_reply().as_deref(), Some("It is."));
        assert_eq!(s.last_answer_id().as_deref(), Some("a0"));
    });
}

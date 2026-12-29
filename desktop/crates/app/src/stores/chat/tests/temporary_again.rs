//! A temporary chat's answers are asked for again, and the first ones stay to
//! step back to.

use super::*;

fn temporary(answer: ChatMessageDto) -> ChatResult {
    let mut kept = chat("c1", vec![message("u1", "user", "Low?"), answer]);
    kept.chat.as_mut().unwrap().temporary = true;
    kept
}

/// Opened from the daemon's copy, as one shown again is. The arrows only change
/// what is shown: there is no branch to move the chat to.
#[gpui_kit::test]
fn an_answer_is_asked_for_again_and_the_first_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(temporary(message("a1", "assistant", "At six.")));
    daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| {
        assert!(s.can_run_again() && !s.can_branch());
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a1"));
    });
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    let asked = daemon.calls::<methods::TurnsRegenerate>();
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0]["messageId"], "a1");

    let mut again = message("a1", "assistant", "At seven.");
    again.versions = vec![ChatMessageVersionDto {
        id: "a1-first".into(),
        content: "At six.".into(),
        blocks: vec![text_block("At six.")],
        ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
    }];
    daemon.returns::<methods::ChatsGet>(temporary(again));
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &[]), cx);
        let end = TurnFinished {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            ok: true,
            code: None,
            queued: false,
            held: false,
            stopped_empty: false,
        };
        s.on_event(&Event::TurnFinished(end), cx);
        s.fetch(cx);
    });
    cx.run_until_parked();
    let shown = |s: &ChatStore| {
        let item = s.item(*s.rows().last().unwrap()).unwrap();
        (item.version, item.text)
    };
    store.read_with(cx, |s, _| {
        assert_eq!(shown(s), (Some((2, 2)), "At seven.".to_string()));
    });
    let step = store.update(cx, |s, cx| s.step_version("a1", -1, cx));
    assert!(step.is_some_and(|step| !step.branch));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(shown(s), (Some((1, 2)), "At six.".to_string()));
    });
    assert!(daemon.calls::<methods::ChatsSetCurrent>().is_empty());
}

/// Answered again by the account's server, the first answer keeps an id of its
/// own and is sent beside the new one, hidden: one row, with both to step
/// through.
#[gpui_kit::test]
fn an_answer_under_a_new_id_takes_the_firsts_row(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let first = ChatMessageDto {
        hidden: true,
        ..message("a1", "assistant", "At six.")
    };
    let mut again = message("a2", "assistant", "At seven.");
    again.versions = vec![ChatMessageVersionDto {
        id: "a1".into(),
        content: "At six.".into(),
        ..serde_json::from_value(json!({"id": "", "content": "", "timestampMs": 1})).unwrap()
    }];
    let mut kept = chat("c1", vec![message("u1", "user", "Low?"), first, again]);
    kept.chat.as_mut().unwrap().temporary = true;
    daemon.returns::<methods::ChatsGet>(kept);
    let (store, _) = open(&daemon, "c1", cx);
    store.read_with(cx, |s, _| {
        assert_eq!(s.rows(), &[Row::Stored(0), Row::Stored(2)]);
        assert_eq!(s.item(Row::Stored(2)).unwrap().version, Some((2, 2)));
        assert_eq!(s.last_answer_to_regenerate().as_deref(), Some("a2"));
    });
}

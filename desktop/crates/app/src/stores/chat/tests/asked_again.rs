//! An answer asked for again in a chat that is read from Hermes's gateway.

use super::*;

/// The gateway keeps no answer that was replaced: none is counted as the new one is written,
/// as it ends, and as the chat is read again. So also where it says the same once more.
#[gpui_kit::test]
fn an_answer_of_the_gateway_is_never_one_of_two(cx: &mut TestAppContext) {
    for (gateway, words) in [(true, "At noon."), (true, "At six."), (false, "At noon.")] {
        let what = format!("gateway: {gateway}, {words}");
        let daemon = FakeDaemon::new();
        let read = |answer: ChatMessageDto| {
            let turns = vec![message("u1", "user", "High water?"), answer];
            let mut read = chat("local:hermes_s1", turns);
            let detail = read.chat.as_mut().unwrap();
            detail.hermes = serde_json::from_value(serde_json::json!({"sessionId": "s1"})).unwrap();
            detail.abilities.export_json_only = gateway;
            read
        };
        let old = message("a1", "assistant", "At six.");
        daemon.returns::<methods::ChatsGet>(read(old.clone()));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "local:hermes_s1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "local:hermes_s1", cx);
        let pager = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let item = s.item(*s.rows().last().unwrap()).expect("the answer");
                (item.text, item.version)
            })
        };
        let count = (!gateway).then_some((2, 2));
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        assert_eq!(pager(cx).1, count, "{what}: asked");

        let mut new = ChatMessageDto {
            timestamp_ms: 2,
            blocks: vec![text_block(words)],
            ..message("a1", "assistant", words)
        };
        if !gateway {
            let kept = serde_json::json!([{"id": "a1", "content": "At six.", "timestampMs": 1}]);
            new.versions = serde_json::from_value(kept).unwrap();
        }
        daemon.returns::<methods::ChatsGet>(read(new));
        store.update(cx, |s, cx| {
            let on = |event: Event, s: &mut ChatStore, cx: &mut Context<ChatStore>| {
                s.on_event(&event, cx);
            };
            let mut started = turn_started("a1", &[]);
            if let Event::TurnStarted(e) = &mut started {
                e.chat_id = "local:hermes_s1".into();
            }
            on(started, s, cx);
            on(
                blocks("local:hermes_s1", "a1", vec![text_block(words)]),
                s,
                cx,
            );
            let ended = TurnCompleted {
                chat_id: "local:hermes_s1".into(),
                message_id: "a1".into(),
                text: words.into(),
                reasoning: None,
                usage: None,
            };
            on(Event::TurnCompleted(ended), s, cx);
        });
        assert_eq!(pager(cx), (words.to_string(), count), "{what}: ended");
        cx.run_until_parked();
        assert_eq!(pager(cx), (words.to_string(), count), "{what}: read again");
        assert!(
            store.read_with(cx, |s, _| s.live.is_none()),
            "{what}: settled"
        );
    }
}

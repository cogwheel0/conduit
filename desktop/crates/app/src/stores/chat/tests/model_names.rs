//! What an answer's header is named after.

use super::*;

#[gpui_kit::test]
fn an_answer_row_carries_the_name_its_model_went_by(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    // A Hermes answer after a confirmed model switch: an agent id no
    // model on offer has, and the name the answer kept.
    let mut answer = message("a2", "assistant", "Basil and thyme.");
    answer.model = Some("hermes:agent:desktop:7f3a9c".into());
    answer.answer = Some(
        serde_json::from_value(json!({
            "displayName": "Demo Model Large", "canRegenerate": false, "footerActions": [],
        }))
        .unwrap(),
    );
    let version = |id: &str, model: Option<&str>, name: Option<&str>| ChatMessageVersionDto {
        open_web_ui_links: false,
        artifacts: vec![],
        slot: None,
        merged: None,
        streaming: false,
        error_code: None,
        id: id.into(),
        content: "Rosemary.".into(),
        timestamp_ms: 1,
        model: model.map(Into::into),
        model_name: None,
        display_name: name.map(Into::into),
        sources: vec![],
        usage: None,
        blocks: vec![text_block("Rosemary.")],
    };
    answer.versions = vec![
        version("a0", Some("demo-model"), Some("Demo Model")),
        version("a1", None, None),
    ];
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), answer]));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        let named = |s: &ChatStore| {
            let item = s.item(Row::Stored(1)).unwrap();
            (item.model, item.model_name)
        };
        assert_eq!(
            named(s),
            (
                Some("hermes:agent:desktop:7f3a9c".into()),
                Some("Demo Model Large".into())
            )
        );
        // A version with a model of its own goes by its own name...
        s.show_version("a2", 0, cx);
        assert_eq!(
            named(s),
            (Some("demo-model".into()), Some("Demo Model".into()))
        );
        // ...and one without, by the message's.
        s.show_version("a2", 1, cx);
        assert_eq!(
            named(s),
            (
                Some("hermes:agent:desktop:7f3a9c".into()),
                Some("Demo Model Large".into())
            )
        );
        // A question has no model name to show.
        assert_eq!(s.item(Row::Stored(0)).unwrap().model_name, None);
    });
    // While it is written, by what the turn's start says; until then the
    // row has no name of its own.
    store.update(cx, |s, cx| {
        s.model_hint = Some("lab/cedar".into());
        s.live = Some(LiveTurn::new("a3"));
        assert_eq!(s.item(Row::Live).unwrap().model_name, None);
        let Event::TurnStarted(mut started) = turn_started("a3", &["b3"]) else {
            unreachable!()
        };
        started.display_names = [("a3", "cedar"), ("b3", "Juniper")]
            .map(|(id, name)| (id.to_string(), name.to_string()))
            .into();
        s.on_event(&Event::TurnStarted(started), cx);
        let item = s.item(Row::Live).unwrap();
        assert_eq!(item.model_name.as_deref(), Some("cedar"));
        let columns: Vec<_> = item
            .columns
            .iter()
            .map(|c| c.model_name.as_deref())
            .collect();
        assert_eq!(columns, [Some("cedar"), Some("Juniper")]);
    });
}

/// Opened before the models were read, a chat's answers go by their models'
/// ids; once the list is there they are named by it, and a later change of
/// it (a pick) reads the chat no more.
#[gpui_kit::test]
fn answers_are_named_anew_once_the_models_are_read(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let named = |name: &str, matched: Option<&str>| {
        let mut answer = message("a1", "assistant", "Basil.");
        answer.model = Some("juniper-7b".into());
        answer.answer = Some(
            serde_json::from_value(json!({
                "displayName": name, "matchedModelId": matched,
                "canRegenerate": false, "footerActions": [],
            }))
            .unwrap(),
        );
        chat("c1", vec![message("u1", "user", "q"), answer])
    };
    daemon.returns::<methods::ChatsGet>(named("juniper-7b", None));
    let (store, _) = open(&daemon, "c1", cx);
    daemon.returns::<methods::ChatsGet>(named("Juniper", Some("juniper-7b")));
    let mut reads = vec![];
    for _ in 0..2 {
        store.update(cx, |s, cx| s.on_event(&Event::ModelsChanged, cx));
        cx.run_until_parked();
        let name = store.read_with(cx, |s, _| s.item(Row::Stored(1)).unwrap().model_name);
        assert_eq!(name.as_deref(), Some("Juniper"));
        reads.push(daemon.calls::<methods::ChatsGet>().len());
    }
    assert_eq!(reads[0], reads[1], "read again though every model is known");
}

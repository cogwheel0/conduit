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
        shown_text: None,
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

/// `chat("c1")` whose answer a1 has an older version a0, both named `name`.
fn named(name: &str) -> ChatResult {
    let mut answer = message("a1", "assistant", "Basil.");
    answer.model = Some("juniper-7b".into());
    answer.model_name = Some("Older".into());
    answer.answer = Some(
        serde_json::from_value(json!({
            "displayName": name, "canRegenerate": false, "footerActions": [],
        }))
        .unwrap(),
    );
    answer.versions = vec![ChatMessageVersionDto {
        slot: None,
        model_name: None,
        display_name: Some(name.into()),
        ..column_version("a0", 0, "lab/retired")
    }];
    chat("c1", vec![message("u1", "user", "q"), answer])
}

fn names(stored: &[&str], written: &[(&str, &str)]) -> conduit_protocol::AnswerNames {
    let written = written
        .iter()
        .map(|(id, n)| (id.to_string(), n.to_string()));
    conduit_protocol::AnswerNames {
        names: stored.iter().map(|n| n.to_string()).collect(),
        written: written.collect(),
    }
}

/// The names a1, its version and its row being written show.
fn shown(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> [Option<String>; 3] {
    store.read_with(cx, |s, _| {
        let a1 = s.messages().iter().find(|m| m.id == "a1").unwrap();
        [
            answer_name(a1),
            version_name(&a1.versions[0]),
            s.live.as_ref().and_then(|l| l.model_name.clone()),
        ]
    })
}

/// The models give other names (the first list, a rename, one gone): the
/// chat's are asked for alone, its versions' and its running answer's too. The
/// chat is not read again, and an older page on its way is not lost. A pick
/// asks for nothing, whatever models the answers name.
#[gpui_kit::test]
fn other_names_are_asked_for_alone(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut first = named("juniper-7b");
    first.chat.as_mut().unwrap().has_older = true;
    daemon.returns::<methods::ChatsGet>(first);
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a2", &["b2"]), cx);
    });
    cx.run_until_parked();
    // Not counting the one for this answer's question.
    let reads = daemon.calls::<methods::ChatsGet>().len();
    store.update(cx, |s, cx| {
        for _ in 0..2 {
            s.on_event(&Event::ModelsChanged, cx);
        }
    });
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ChatsAnswerNames>().len(),
        0,
        "a pick"
    );

    let mut older = message("a-1", "assistant", "Thyme.");
    older.model = Some("juniper-7b".into());
    daemon.returns::<methods::ChatsLoadOlder>(conduit_protocol::ChatOlderResult {
        messages: vec![older],
        has_older: false,
        reset: false,
    });
    let page = daemon.hold::<methods::ChatsLoadOlder>();
    store.update(cx, |s, cx| {
        s.load_older(cx);
        assert!(s.loading_older());
    });
    daemon.returns::<methods::ChatsAnswerNames>(names(
        &["Juniper", "Old Helper"],
        &[("a2", "Cedar"), ("b2", "Sage")],
    ));
    store.update(cx, |s, cx| s.on_event(&Event::ModelsRenamed, cx));
    cx.run_until_parked();
    let asked = daemon.calls::<methods::ChatsAnswerNames>();
    assert_eq!(
        asked[0],
        json!({"chatId": "c1", "answers": [
            {"model": "juniper-7b", "modelName": "Older"},
            {"model": "lab/retired"},
        ]})
    );
    let want = ["Juniper", "Old Helper", "Cedar"].map(|n| Some(n.to_string()));
    assert_eq!(shown(&store, cx), want);
    store.read_with(cx, |s, _| {
        assert_eq!(s.companions[0].model_name.as_deref(), Some("Sage"));
        assert!(s.loading_older(), "the older page was given up");
    });
    // The page was asked for before the names were told of: once it is here
    // they are asked for again, its own with them.
    drop(page);
    cx.run_until_parked();
    let asked = daemon.calls::<methods::ChatsAnswerNames>();
    assert_eq!(asked.len(), 2);
    assert_eq!(asked[1]["answers"][0], json!({"model": "juniper-7b"}));
    assert_eq!(
        daemon.calls::<methods::ChatsGet>().len(),
        reads,
        "read again"
    );
}

/// Names told of while the chat is first read are asked for once it is here:
/// it may have been named before them.
#[gpui_kit::test]
fn names_told_of_during_the_first_read_are_not_lost(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(named("juniper-7b"));
    let held = daemon.hold::<methods::ChatsGet>();
    let (store, _) = open(&daemon, "c1", cx);
    daemon.returns::<methods::ChatsAnswerNames>(names(&["Juniper"], &[]));
    store.update(cx, |s, cx| s.on_event(&Event::ModelsRenamed, cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ChatsAnswerNames>().len(), 0);
    drop(held);
    cx.run_until_parked();
    assert_eq!(shown(&store, cx)[0].as_deref(), Some("Juniper"));
}

/// A daemon that names no version: it goes by the name it was stored with.
#[gpui_kit::test]
fn an_unnamed_version_goes_by_its_stored_name(_: &mut TestAppContext) {
    let mut v = column_version("a0", 0, "lab/retired");
    assert_eq!(version_name(&v), None);
    v.model_name = Some("Old Helper".into());
    assert_eq!(version_name(&v).as_deref(), Some("Old Helper"));
}

/// A Direct answer asked for again keeps its id, and the one before it is a
/// version of it with the same id: each goes by its own model.
#[gpui_kit::test]
fn a_version_with_its_answers_id_keeps_its_own_name(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut chat = named("juniper-7b");
    let versions = &mut chat.chat.as_mut().unwrap().messages[1].versions;
    versions[0].id = "a1".into();
    daemon.returns::<methods::ChatsGet>(chat);
    let (store, _) = open(&daemon, "c1", cx);
    daemon.returns::<methods::ChatsAnswerNames>(names(&["Juniper", "Old Helper"], &[]));
    store.update(cx, |s, cx| s.on_event(&Event::ModelsRenamed, cx));
    cx.run_until_parked();
    let want = [Some("Juniper".into()), Some("Old Helper".into()), None];
    assert_eq!(shown(&store, cx), want);
}

/// A switch of versions, and an edited answer, bring the chat as well: if
/// other names were told of while they were out, those are asked for.
#[gpui_kit::test]
fn a_chat_that_came_with_a_change_is_named_anew(cx: &mut TestAppContext) {
    let calls: [fn(&mut ChatStore, &mut Context<ChatStore>); 3] = [
        |s, cx| s.delete_messages(vec!["u9".into()], cx),
        |s, cx| s.set_current("a0", None, cx).detach(),
        |s, cx| s.edit_answer("a1", "Thyme.".into(), false, cx),
    ];
    for call in calls {
        let daemon = FakeDaemon::new();
        let mut chat = named("juniper-7b");
        let abilities = &mut chat.chat.as_mut().unwrap().abilities;
        (abilities.branch, abilities.edit_messages) = (true, true);
        daemon.returns::<methods::ChatsGet>(chat.clone());
        daemon.returns::<methods::ChatsSetCurrent>(chat.clone());
        daemon.returns::<methods::MessagesDelete>(conduit_protocol::MessagesDeleted {
            count: 1,
            chat: chat.chat.clone(),
        });
        daemon.returns::<methods::MessagesEditAnswer>(chat);
        let (store, _) = open(&daemon, "c1", cx);
        daemon.returns::<methods::ChatsAnswerNames>(names(&["Juniper", "Old Helper"], &[]));
        let held = [
            daemon.hold::<methods::ChatsSetCurrent>(),
            daemon.hold::<methods::MessagesDelete>(),
            daemon.hold::<methods::MessagesEditAnswer>(),
        ];
        store.update(cx, |s, cx| {
            call(s, cx);
            s.on_event(&Event::ModelsRenamed, cx);
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, cx)[0].as_deref(), Some("Juniper"));
        drop(held);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx)[0].as_deref(), Some("Juniper"));
        assert_eq!(daemon.calls::<methods::ChatsAnswerNames>().len(), 2);
    }
}

/// A window hears only what it subscribed to ([`CHAT_EVENTS`], the chat pane's
/// and Quick Ask's): every event the store has an arm for is in it.
#[test]
fn a_window_subscribes_to_every_event_its_chat_handles() {
    let source = include_str!("../../chat.rs");
    let start = source.find("    pub fn on_event(").unwrap();
    let arms = &source[start..];
    let arms = &arms[..arms.find("_ => return false").unwrap()];
    let mut handled = std::collections::BTreeSet::new();
    for (at, _) in arms.match_indices("Event::") {
        // The store's own (`ChatStoreEvent::`) come from no subscription.
        if arms[..at].ends_with(char::is_alphanumeric) {
            continue;
        }
        let after = arms[at + "Event::".len()..].chars();
        let name: String = after.take_while(|c| c.is_alphanumeric()).collect();
        let mut constant = String::new();
        for (i, c) in name.chars().enumerate() {
            if c.is_uppercase() && i > 0 {
                constant.push('_');
            }
            constant.extend(c.to_uppercase());
        }
        handled.insert(constant);
    }
    assert!(handled.contains("TURN_STARTED") && handled.contains("MODELS_RENAMED"));
    let list = source.split("pub const CHAT_EVENTS").nth(1).unwrap();
    let list = &list[..list.find("];").unwrap()];
    for event in handled {
        assert!(list.contains(&format!("events::{event},")), "{event}");
    }
}

/// Names asked for while an answer was written are that attempt's: asked for
/// again with another model meanwhile, it keeps the name its own turn gave.
#[gpui_kit::test]
fn a_name_asked_for_an_earlier_attempt_does_not_reach_the_next(cx: &mut TestAppContext) {
    let start = |model: &str, name: &str| {
        let Event::TurnStarted(mut started) = turn_started("a1", &[]) else {
            unreachable!()
        };
        started.model = model.into();
        started.display_names = [("a1".to_string(), name.to_string())].into();
        Event::TurnStarted(started)
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(named("juniper-7b"));
    daemon.returns::<methods::ChatsAnswerNames>(names(
        &["Juniper", "Old Helper"],
        &[("a1", "Juniper XL")],
    ));
    for (next, want) in [
        (("juniper-7b", "Juniper"), "Juniper XL"),
        (("lab/cedar", "Cedar"), "Cedar"),
    ] {
        let (store, _) = open(&daemon, "c1", cx);
        let held = daemon.hold::<methods::ChatsAnswerNames>();
        store.update(cx, |s, cx| {
            s.on_event(&start("juniper-7b", "Juniper"), cx);
            s.on_event(&Event::ModelsRenamed, cx);
            s.on_event(&start(next.0, next.1), cx);
        });
        drop(held);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx)[2].as_deref(), Some(want));
    }
}

/// Regenerate With on one column of a comparison: the old answer shows, by its
/// own name, until the new one has words, which go by the new model's.
#[gpui_kit::test]
fn a_column_asked_of_another_model_goes_by_that_ones_name(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut chat = named("Juniper");
    let detail = chat.chat.as_mut().unwrap();
    detail.abilities.branch = true;
    detail.messages[1].sibling_ids = vec!["a1".into(), "a0".into()];
    detail.messages[1].comparison = serde_json::from_value(json!([
        {"index": 0, "model": "juniper-7b", "answerIds": ["a1"]},
        {"index": 1, "model": "lab/retired", "answerIds": ["a0"]},
    ]))
    .unwrap();
    daemon.returns::<methods::ChatsGet>(chat);
    let (store, _) = open(&daemon, "c1", cx);
    let columns = |store: &Entity<ChatStore>, cx: &mut TestAppContext| -> Vec<_> {
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            let of = |c: &CompareColumn| (c.model.clone(), c.model_name.clone());
            item.columns.iter().map(of).collect()
        })
    };
    let pair =
        |model: &str, name: Option<&str>| (Some(model.to_string()), name.map(|n| n.to_string()));
    let other = pair("lab/retired", Some("Juniper"));
    let _held = daemon.hold::<methods::TurnsRegenerate>();
    store.update(cx, |s, cx| s.regenerate("a1", Some("lab/cedar".into()), cx));
    let before = [pair("juniper-7b", Some("Juniper")), other.clone()];
    assert_eq!(columns(&store, cx), before);
    for name in [None, Some("Cedar")] {
        let Event::TurnStarted(mut started) = turn_started("a1", &[]) else {
            unreachable!()
        };
        started.model = "lab/cedar".into();
        started.display_names = name
            .map(|n| ("a1".to_string(), n.to_string()))
            .into_iter()
            .collect();
        store.update(cx, |s, cx| {
            s.on_event(&Event::TurnStarted(started), cx);
            s.on_event(
                &Event::TurnBlocks(TurnBlocks {
                    open_web_ui_links: None,
                    artifacts: vec![],
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    blocks: vec![text_block("Thyme.")],
                    tasks: None,
                    change: None,
                }),
                cx,
            );
        });
        assert_eq!(
            columns(&store, cx),
            [pair("lab/cedar", name), other.clone()]
        );
    }
}

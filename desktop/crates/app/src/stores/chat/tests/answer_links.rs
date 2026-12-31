//! Whose the links in the answer drawn are: what the daemon says of that very
//! answer, never of another version, column or answer of its row.

use super::*;

fn answered(id: &str, links: bool) -> ChatMessageDto {
    ChatMessageDto {
        open_web_ui_links: links,
        ..message(id, "assistant", "[Plot B4](/channels/c1)")
    }
}

fn version(id: &str, links: bool) -> ChatMessageVersionDto {
    serde_json::from_value(json!({
        "id": id, "content": "Earlier", "timestampMs": 1, "openWebUiLinks": links,
    }))
    .unwrap()
}

fn blocks(id: &str, links: Option<bool>) -> Event {
    Event::TurnBlocks(
        serde_json::from_value(json!({
            "chatId": "c1", "messageId": id, "openWebUiLinks": links,
            "blocks": [{"kind": "text", "markdown": "Now"}],
        }))
        .unwrap(),
    )
}

#[gpui_kit::test]
fn an_answer_carries_whose_its_links_are(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut paged = answered("a1", true);
    paged.versions = vec![version("a0", false)];
    let mut compared = answered("b1", false);
    compared.versions = vec![version("b2", true)];
    compared.comparison = serde_json::from_value(json!([
        {"index": 0, "answerIds": ["b1"]}, {"index": 1, "answerIds": ["b2"]},
    ]))
    .unwrap();
    let question = |id: &str| message(id, "user", "Where?");
    daemon.returns::<methods::ChatsGet>(chat(
        "c1",
        vec![question("q1"), paged, question("q2"), compared],
    ));
    let (store, _) = open(&daemon, "c1", cx);
    let item = |s: &ChatStore, key: &str| s.item(s.row_for_key(key).unwrap()).unwrap();
    store.update(cx, |s, _| {
        assert!(item(s, "a1").open_web_ui_links);
        s.versions.insert("a1".into(), 0);
        assert!(!item(s, "a1").open_web_ui_links, "the version shown");
        let columns = item(s, "b1").columns;
        let links: Vec<bool> = columns.iter().map(|c| c.open_web_ui_links).collect();
        assert_eq!(links, [false, true]);
    });

    // Being written: each column by its own snapshots, and one that can't
    // say any more changes nothing.
    let started = Event::TurnStarted(TurnStarted {
        display_names: Default::default(),
        queued_here: false,
        chat_id: "c1".into(),
        message_id: "n1".into(),
        model: "m".into(),
        companion_ids: vec!["n2".into(), "n3".into()],
        over: vec![],
    });
    store.update(cx, |s, cx| {
        s.on_event(&started, cx);
        s.on_event(&blocks("n1", Some(true)), cx);
        s.on_event(&blocks("n2", Some(false)), cx);
        s.on_event(&blocks("n3", Some(true)), cx);
        s.on_event(&blocks("n1", None), cx);
        s.on_event(&blocks("n3", None), cx);
        let live = s.item(Row::Live).unwrap();
        assert!(live.open_web_ui_links);
        let links: Vec<bool> = live.columns.iter().map(|c| c.open_web_ui_links).collect();
        assert_eq!(links, [true, false, true]);
    });
}

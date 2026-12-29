//! A question is drawn with the names of what was picked in it, whichever of
//! its versions is shown.

use super::*;

#[gpui_kit::test]
fn an_earlier_version_of_a_question_shows_its_names(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut question = message("q1", "user", "And now?");
    question.versions = vec![
        serde_json::from_value(json!({
            "id": "q0", "timestampMs": 1,
            "content": "Is <@M:tide|Tide> right?", "shownText": "Is @Tide right?",
        }))
        .unwrap(),
    ];
    daemon.returns::<methods::ChatsGet>(chat("c1", vec![question]));
    let (store, _) = open(&daemon, "c1", cx);
    store.update(cx, |s, _| {
        assert_eq!(s.version_text("q0").as_deref(), Some("Is @Tide right?"));
        assert_eq!(s.version_text("q1").as_deref(), Some("And now?"));
        s.versions.insert("q1".into(), 0);
        let item = s.item(s.row_for_key("q1").unwrap()).unwrap();
        assert_eq!(item.shown(), "Is @Tide right?");
        assert_eq!(
            item.text, "Is <@M:tide|Tide> right?",
            "what Edit starts from"
        );
    });
}

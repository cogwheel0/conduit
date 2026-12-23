//! Whose words an answer's links are, by the core's `answerLinksAreOpenWebUi`.

use super::*;
use crate::views::channels::link::answer_is_open_web_ui;

/// An Open WebUI chat's answer names its server's channels, but not one a
/// Direct model or a Hermes agent wrote there; nor does any other chat's.
#[gpui_kit::test]
fn only_an_open_web_ui_models_answer_links_to_its_server(cx: &mut TestAppContext) {
    for (open_web_ui, model, links) in [
        (true, "tide-model", true),
        (true, "direct:studio:tide-model", false),
        (true, "hermes:agent:default", false),
        (false, "tide-model", false),
    ] {
        let daemon = FakeDaemon::new();
        let mut answer = message("a1", "assistant", "[Plot B4](/channels/c1)");
        answer.model = Some(model.into());
        let mut detail = chat("c1", vec![message("q1", "user", "Where?"), answer]);
        detail.chat.as_mut().unwrap().abilities.open_web_ui = open_web_ui;
        daemon.returns::<methods::ChatsGet>(detail);
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| {
            assert_eq!(answer_is_open_web_ui(s, "a1"), links, "{model}");
            assert!(!answer_is_open_web_ui(s, "another-row"));
        });
    }
}

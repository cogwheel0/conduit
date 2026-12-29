//! A chat's pictures on screen.

use super::*;
use crate::views::chat::blocks::pictures::DECODINGS;

/// A message is built again for every frame. Its picture is decoded for the
/// first one, and again only when it is another picture.
#[gpui_kit::test]
fn a_picture_is_decoded_once_while_it_is_on_screen(cx: &mut TestAppContext) {
    let asked = |data: &str| {
        let mut asked = message("u1", "user", "What is this?");
        let file = serde_json::json!({
            "name": "heron.png", "image": true, "contentType": "image/png",
            "dataUrl": format!("data:image/png;base64,{data}"),
        });
        asked.files = vec![serde_json::from_value(file).expect("a file")];
        asked
    };
    let answer = message("a1", "assistant", "A heron.");
    let (store, transcript, cx, daemon) = open_with(vec![asked("AAAA"), answer.clone()], cx);
    DECODINGS.set(0);
    let draw_some = |cx: &mut VisualTestContext| {
        for _ in 0..5 {
            draw(&transcript, cx);
        }
        DECODINGS.get()
    };
    assert_eq!(draw_some(cx), 1);
    daemon.returns::<methods::ChatsGet>(chat_result(vec![asked("BBBB"), answer]));
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    assert_eq!(draw_some(cx), 2, "another picture");
}

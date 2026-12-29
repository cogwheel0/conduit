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

/// A question's words stand below its files, however those wrap: also below a
/// picture that couldn't be loaded beside another file.
#[gpui_kit::test]
fn a_question_stands_below_a_picture_that_did_not_load(cx: &mut TestAppContext) {
    let picture = |name: &str| {
        serde_json::json!({
            "name": name, "image": true, "contentType": "image/png", "dataUrl": "data:image/png;base64,AAAA",
        })
    };
    let text = |name: &str| serde_json::json!({"name": name, "contentType": "text/plain"});
    let long = "a-lamp-on-the-pier-at-night-".repeat(8);
    let (store, transcript, cx, daemon) = open_with(vec![message("u1", "user", "")], cx);
    for (case, files) in [
        ("alone", vec![picture("lamp.png")]),
        ("after a file", vec![text("tides.txt"), picture("lamp.png")]),
        (
            "two of them",
            vec![picture("lamp.png"), picture("pier.png")],
        ),
        ("a long name", vec![text("tides.txt"), picture(&long)]),
        (
            "many",
            vec![
                text("tides.txt"),
                text("moon.txt"),
                text("harbour.txt"),
                picture(&long),
                picture("lamp.png"),
            ],
        ),
    ] {
        let mut asked = message("u1", "user", "What do you see in these?");
        asked.files = files
            .into_iter()
            .map(|f| serde_json::from_value(f).expect("a file"))
            .collect();
        daemon.returns::<methods::ChatsGet>(chat_result(vec![asked]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        for width in [360., 520., 800., 1200.] {
            for _ in 0..2 {
                let view = transcript.clone();
                cx.draw(point(px(0.), px(0.)), size(px(width), px(900.)), |_, _| {
                    div().flex().flex_col().size_full().child(view)
                });
                cx.run_until_parked();
            }
            let tile = cx.debug_bounds("picture-failed").expect("the tile");
            let words = cx.debug_bounds("question-bubble-u1").expect("the question");
            assert!(
                words.top() >= tile.bottom(),
                "{case}, {width} wide: the words begin at {:?}, the tile ends at {:?}",
                words.top(),
                tile.bottom()
            );
            assert!(
                tile.left() >= px(0.) && tile.right() <= px(width),
                "{case}, {width} wide: the tile is {tile:?}"
            );
        }
    }
}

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

/// A picture that gets its height above the page grows upwards: what is read below it
/// stays, in every frame. One that begins on the page keeps its own top.
#[gpui_kit::test]
fn a_picture_above_the_page_moves_nothing_that_is_read(cx: &mut TestAppContext) {
    use base64::Engine as _;
    let asked = |height: u32| {
        let mut png = std::io::Cursor::new(vec![]);
        (image::RgbaImage::new(300, height).write_to(&mut png, image::ImageFormat::Png))
            .expect("a png");
        let data = base64::engine::general_purpose::STANDARD.encode(png.into_inner());
        let mut asked = message("u1", "user", &"What stands at the pier?\n\n".repeat(60));
        let file = serde_json::json!({
            "name": "pier.png", "image": true, "contentType": "image/png",
            "dataUrl": format!("data:image/png;base64,{data}"),
        });
        asked.files = vec![serde_json::from_value(file).expect("a file")];
        asked
    };
    let answer = answer("a1", 80, &[]);
    let (store, transcript, cx, daemon) = open_with(vec![asked(40), answer.clone()], cx);
    let place = |offset: f32, cx: &mut VisualTestContext| {
        transcript.update(cx, |t, cx| {
            t.rest = None;
            t.list.set_follow_mode(gpui_kit::FollowMode::Normal);
            t.list.scroll_to(ListOffset {
                item_ix: 0,
                offset_in_item: px(offset),
            });
            cx.notify();
        });
        draw(&transcript, cx);
        cx.run_until_parked();
        draw(&transcript, cx);
    };
    let words = |cx: &mut VisualTestContext| {
        f32::from(
            cx.debug_bounds("question-bubble-u1")
                .expect("the words")
                .top(),
        )
    };
    for (case, into_the_words, rests, heights) in [
        ("read from the middle of it", -30., false, vec![280]),
        ("read below it", 20., false, vec![60, 220, 40]),
        ("where an answer ended", 20., true, vec![280, 60, 220, 40]),
    ] {
        for height in heights {
            place(0., cx);
            let offset = words(cx) - TOP_INSET + into_the_words;
            place(offset, cx);
            assert!(
                (words(cx) - (TOP_INSET - into_the_words)).abs() < 1.,
                "scrolled"
            );
            if rests {
                transcript.update(cx, |t, _| t.keep_place());
            }
            let before = words(cx);
            daemon.returns::<methods::ChatsGet>(chat_result(vec![asked(height), answer.clone()]));
            store.update(cx, |s, cx| s.fetch(cx));
            for frame in 0..8 {
                paint_once(&transcript, cx);
                let now = words(cx);
                assert!(
                    (now - before).abs() < 1.,
                    "{case}, {height} high, frame {frame}: the words went from {before} to {now}"
                );
                cx.run_until_parked();
            }
            let up = transcript.update(cx, |t, _| t.list.logical_scroll_top().offset_in_item);
            assert!(
                (f32::from(up) - offset).abs() > 5.,
                "{case}: the picture got its height"
            );
        }
    }
    // On the page, it grows downwards.
    place(0., cx);
    let before = words(cx);
    daemon.returns::<methods::ChatsGet>(chat_result(vec![asked(280), answer]));
    store.update(cx, |s, cx| s.fetch(cx));
    for _ in 0..8 {
        draw(&transcript, cx);
        cx.run_until_parked();
    }
    draw(&transcript, cx);
    assert!(words(cx) > before + 100.);
    let top = transcript.update(cx, |t, _| t.list.logical_scroll_top().offset_in_item);
    assert_eq!(top, px(0.));
}

/// A picture that loads while its row is off the page: scrolled up to, the row comes in
/// by just what was scrolled. Also where it had never been on the page, only measured.
#[gpui_kit::test]
fn a_picture_loaded_off_the_page_makes_no_step_later(cx: &mut TestAppContext) {
    use base64::Engine as _;
    let mut loading = 0.;
    for (drawn, high) in [(true, 280), (false, 281)] {
        let mut png = std::io::Cursor::new(vec![]);
        (image::RgbaImage::new(300, high).write_to(&mut png, image::ImageFormat::Png))
            .expect("a png");
        let data = base64::engine::general_purpose::STANDARD.encode(png.into_inner());
        let mut asked = message("u1", "user", "What stands at the pier?");
        let file = serde_json::json!({
            "name": "pier.png", "image": true, "contentType": "image/png",
            "dataUrl": format!("data:image/png;base64,{data}"),
        });
        asked.files = vec![serde_json::from_value(file).expect("a file")];
        let messages = vec![
            asked,
            answer("a1", 80, &[]),
            message("u2", "user", "And then?"),
        ];
        let (_, transcript, cx, _) = open_with(messages, cx);
        let row = |ix: usize, cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, _| {
                let row = t.list.bounds_for_item(ix)?;
                Some((f32::from(row.top()), f32::from(row.size.height)))
            })
        };
        let goes_to = |item_ix: usize, offset: f32, cx: &mut VisualTestContext| {
            transcript.update(cx, |t, cx| {
                t.list.set_follow_mode(gpui_kit::FollowMode::Normal);
                t.list.scroll_to(ListOffset {
                    item_ix,
                    offset_in_item: px(offset),
                });
                cx.notify();
            })
        };
        if drawn {
            // Once while it still loads, then off the page.
            goes_to(0, 0., cx);
            paint_once(&transcript, cx);
            loading = row(0, cx).expect("on the page").1;
        }
        goes_to(1, 90., cx);
        (0..5).for_each(|_| draw(&transcript, cx));
        assert_eq!(row(0, cx), None, "the premise: off the page");
        let mut before = row(1, cx).expect("the answer").0;
        for step in 0..12 {
            transcript.update(cx, |t, cx| t.scroll_by(px(-30.), cx));
            paint_once(&transcript, cx);
            let now = row(1, cx).expect("the answer").0;
            assert!(
                (now - before - 30.).abs() < 1.,
                "drawn {drawn}, step {step}: by {}",
                now - before
            );
            before = now;
            cx.run_until_parked();
        }
        let loaded = row(0, cx).expect("on the page").1;
        assert!(
            loaded > loading + 50.,
            "the premise: {loading}, then {loaded}"
        );
    }
}

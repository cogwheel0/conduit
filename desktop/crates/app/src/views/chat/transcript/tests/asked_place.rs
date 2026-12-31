//! A place that somebody asks for, by Tab or by Find, comes into view, also as something
//! grows above the words read at that very moment.

use super::held::{chat, page, text, words};
use super::*;

/// The page reads the middle of row `reads`, in which a tool's page further up says its
/// height as a place far below in row `asks` is asked for.
fn comes_into_view(find: bool, reads: usize, asks: usize, cx: &mut TestAppContext) {
    let what = format!("find {find}, from row {reads} to {asks}");
    let mut messages = chat(vec![text(&format!(
        "{}> [!TIP]  \n> Double the lines.\n\n{}",
        words(0, 30),
        words(30, 32)
    ))]);
    messages[1] = ChatMessageDto {
        blocks: vec![text(&words(50, 80))],
        ..message("a1", "assistant", "")
    };
    messages[reads].blocks.insert(0, page());
    let (_, transcript, _, _) = open_with(messages, cx);
    let host = transcript.clone();
    let (_, cx) = cx.add_window_view(move |_, _| Hosted(host));
    cx.update(|window, _| {
        window.set_focus_reveal_inset(Some(px(conduit_components::window::FOCUS_REVEAL_INSET)))
    });
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    let to = |item_ix: usize, offset: f32, cx: &mut VisualTestContext| {
        transcript.update(cx, |t, cx| {
            t.stop_following();
            t.list.scroll_to(ListOffset {
                item_ix,
                offset_in_item: px(offset),
            });
            cx.notify();
        });
        (0..4).for_each(|_| real_frame(cx));
    };
    to(reads, 0., cx);
    let tool = transcript.read_with(cx, |t, cx| t.embed_views(cx));
    let tool = tool.first().expect("the tool's page").clone();
    tool.update(cx, |p, cx| p.opened(None, cx));
    (0..4).for_each(|_| real_frame(cx));
    let tall = height(&list, reads);
    // The other row is there, and goes on below the page.
    let down = match asks {
        3 if reads == 3 => 900.,
        3 => tall - 200.,
        _ => tall - VIEWPORT + 20.,
    };
    to(reads, down, cx);
    // A row that was off the page has others.
    let buttons = transcript.read_with(cx, |t, cx| {
        (t.rows.get(&t.keys[asks])).and_then(|row| row.actions_focus(cx))
    });
    let buttons = buttons.expect("its buttons");
    cx.simulate_keystrokes("f13");
    cx.update(|window, cx| {
        let says = serde_json::json!({"type": "height", "height": 640}).to_string();
        tool.update(cx, |p, cx| p.on_page(says, window, cx));
        if find {
            transcript.update(cx, |t, cx| t.set_find(Some("tip".into()), cx));
        } else {
            window.focus(&buttons, cx);
        }
    });
    (0..8).for_each(|_| real_frame(cx));
    if find {
        let mark = cx.debug_bounds("fill-0.30").expect("a mark");
        let is = mark.top() >= px(0.) && mark.bottom() <= px(VIEWPORT);
        assert!(is, "{what}: {mark:?}");
    } else {
        let is = list
            .bounds_for_item(asks)
            .map(|row| f32::from(row.bottom()));
        let is_there = is.is_some_and(|end| end <= VIEWPORT && end > 60.);
        assert!(is_there, "{what}: it ends at {is:?}");
    }
    to(reads, 0., cx);
    assert!(height(&list, reads) > tall + 100., "{what}: it grew");
}

#[gpui_kit::test]
fn focus_in_the_row_read_comes_into_view(cx: &mut TestAppContext) {
    comes_into_view(false, 3, 3, cx);
}

#[gpui_kit::test]
fn focus_in_another_row_comes_into_view(cx: &mut TestAppContext) {
    comes_into_view(false, 1, 2, cx);
}

#[gpui_kit::test]
fn a_match_in_the_row_read_comes_into_view(cx: &mut TestAppContext) {
    comes_into_view(true, 3, 3, cx);
}

#[gpui_kit::test]
fn a_match_in_another_row_comes_into_view(cx: &mut TestAppContext) {
    comes_into_view(true, 1, 3, cx);
}

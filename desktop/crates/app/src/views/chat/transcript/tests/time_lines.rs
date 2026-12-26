//! What stands above the first rows: Load Older Messages, and the line with the
//! time.

use super::*;

/// Load Older Messages, pinned to the transcript's top, sits below a
/// header floating over the list (and the Find bar under it): 8 below
/// the inset they take, not 8 from the list's top edge under them.
#[gpui_kit::test]
fn load_older_sits_below_the_floating_header(cx: &mut TestAppContext) {
    let mut messages = vec![];
    for i in 0..225 {
        messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
        messages.push(answer(&format!("a{i}"), 1, &[]));
    }
    let (store, transcript, cx, _daemon) = open_with(messages, cx);
    assert!(store.read_with(cx, |s, _| s.has_older()), "no older page");
    for inset in [48., 88.] {
        transcript.update(cx, |t, cx| t.set_top_inset(inset, cx));
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(0.),
        });
        // At the top, as a scroll there would mark it (the button shows
        // only then).
        transcript.update(cx, |t, cx| {
            t.at_top = true;
            cx.notify();
        });
        draw(&transcript, cx);
        draw(&transcript, cx);
        let button = cx
            .debug_bounds("load-older")
            .expect("Load Older Messages is shown at the top");
        assert!(
            f32::from(button.top()) >= inset + 8. - 0.5,
            "under a {inset} pt inset, Load Older Messages at {:?}",
            button.top()
        );
    }
}

/// An older page that says a day starts with the first message there was puts
/// a line above it, and the words on screen stay where they are; so do they
/// when a later read has it no more.
#[gpui_kit::test]
fn the_words_stay_where_they_are_when_a_line_comes_or_goes(cx: &mut TestAppContext) {
    let day = chrono::Local::now().timestamp_millis() - 3 * 86_400_000;
    let turns = |from: usize, to: usize, lines: &[&str]| {
        let mut turns = vec![];
        for i in from..to {
            turns.push(message(&format!("u{i}"), "user", "Which glaze?"));
            turns.push(answer(&format!("a{i}"), 1, &[]));
        }
        for m in &mut turns {
            m.time_line_ms = lines.contains(&m.id.as_str()).then_some(day);
        }
        turns
    };
    let (store, transcript, cx, daemon) = open_with(vec![], cx);
    let list = transcript.read_with(cx, |t, _| t.list_state().clone());
    let words = |cx: &mut VisualTestContext| {
        draw(&transcript, cx);
        let ix = store.read_with(cx, |s, _| {
            let key = |row: &Row| s.row_key(*row) == "a5";
            s.rows().iter().position(key).expect("a5 is a row")
        });
        painted(&list, ix).expect("a5 is on screen").0
    };
    let read = |messages, has_older, cx: &mut VisualTestContext| {
        let mut chat = chat_result(messages);
        chat.chat.as_mut().unwrap().has_older = has_older;
        daemon.returns::<methods::ChatsGet>(chat);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
    };
    // At the first message's start, and a little into it.
    for offset in [0., 12.] {
        read(turns(5, 20, &[]), true, cx);
        draw(&transcript, cx);
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(offset),
        });
        let before = words(cx);
        assert!(cx.debug_bounds("time-line").is_none());

        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            // The first row there was comes again, with its line.
            messages: [turns(0, 5, &["u0"]), turns(5, 6, &["u5"])].concat(),
            has_older: false,
            reset: false,
        }));
        store.update(cx, |s, cx| s.load_older(cx));
        cx.run_until_parked();
        // Read again before a frame is drawn.
        read(turns(0, 20, &["u0", "u5"]), false, cx);
        let after = words(cx);
        assert!((after - before).abs() < 0.5, "comes: {before}, {after}");

        read(turns(0, 20, &["u0"]), false, cx);
        let after = words(cx);
        assert!((after - before).abs() < 0.5, "goes: {before}, {after}");
    }

    // It is drawn above the words of its message.
    list.scroll_to(ListOffset::default());
    draw(&transcript, cx);
    let line = cx.debug_bounds("time-line").expect("a line");
    let (top, bottom) = painted(&list, 0).expect("the first row");
    assert!(line.size.height > px(10.));
    assert!(f32::from(line.top()) >= top - 0.5 && f32::from(line.bottom()) < bottom);
}

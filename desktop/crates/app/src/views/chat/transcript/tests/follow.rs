//! Following the end under the floating header and the composer: where
//! the eased follow aims and rests, and the scroll-to-bottom button's
//! distance, against the list's real end.

use super::*;

/// The rows as measured, the list's paddings and view, where the chase
/// aims and where the list is: (rows, top, bottom, view, target, at).
fn ends(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) -> Option<[f32; 6]> {
    transcript.read_with(cx, |t, _| {
        let first = t.list.bounds_for_item(0)?;
        let last = t.list.bounds_for_item(t.keys.len().checked_sub(1)?)?;
        Some([
            f32::from(last.bottom() - first.top()),
            t.top_inset,
            t.bottom_inset(),
            f32::from(t.list.viewport_bounds().size.height),
            t.reachable_end()?,
            t.scroll_offset(),
        ])
    })
}

/// Streaming rows that fit the view only before the header's and the
/// composer's insets, with no pin: the eased follow takes the list to
/// its real end (the rows and both insets less the view), under a 48 pt
/// header and then a taller one. `bounds_for_item` leaves the top
/// inset out, so it is not taken off the rows again.
#[gpui_kit::test]
fn a_streaming_answer_overflowing_only_by_the_insets_reaches_its_end(cx: &mut TestAppContext) {
    let (store, transcript, cx) = open(cx);
    for header in [48., 60.] {
        transcript.update(cx, |t, cx| t.set_top_inset(header, cx));
        let mut found = false;
        for n in 1..=40 {
            stream(&store, n, cx);
            settle(&transcript, cx);
            let Some([rows, top, bottom, view, target, at]) = ends(&transcript, cx) else {
                continue;
            };
            if rows > view || rows + top + bottom <= view {
                continue;
            }
            let end = rows + top + bottom - view;
            eprintln!(
                "header {header}: rows {rows}, view {view}, insets {top}+{bottom}: \
                 real end {end}, target {target}, at {at}"
            );
            assert!(
                (target - end).abs() < 0.5,
                "header {header}: aims at {target}, the end is {end}"
            );
            assert!(
                (at - end).abs() < 0.5,
                "header {header}: rests at {at}, the end is {end}"
            );
            found = true;
            break;
        }
        assert!(
            found,
            "the premise under a {header} pt header: rows that overflow only by the insets"
        );
    }
}

/// A streamed line re-measures the last row just before the frame's
/// step: unmeasured, the follow waits a frame rather than aiming at the
/// top.
#[gpui_kit::test]
fn an_unmeasured_last_row_does_not_send_the_follow_up(cx: &mut TestAppContext) {
    let (store, transcript, cx) = open(cx);
    transcript.update(cx, |t, cx| t.set_top_inset(48., cx));
    let mut lines = 0;
    for n in 1..=40 {
        stream(&store, n, cx);
        settle(&transcript, cx);
        let Some([rows, top, bottom, view, ..]) = ends(&transcript, cx) else {
            continue;
        };
        if rows <= view && rows + top + bottom > view + 20. {
            lines = n;
            break;
        }
    }
    assert!(lines > 0, "the premise: overflowing by the insets");
    let before = transcript.read_with(cx, |t, _| t.scroll_offset());
    stream(&store, lines + 1, cx);
    assert!(
        transcript.read_with(cx, |t, _| t.reachable_end()).is_none(),
        "the premise: the streamed line left the last row unmeasured"
    );
    cx.executor()
        .advance_clock(std::time::Duration::from_millis(16));
    draw(&transcript, cx);
    let after = transcript.read_with(cx, |t, _| t.scroll_offset());
    assert!(
        after >= before - 0.5,
        "the follow went up, {before} to {after}"
    );
}

/// The header's room above the first row counts too (the floating
/// header sets it, not a fixed 12 pt): 150 above the end shows the
/// button under a 48 pt header.
#[gpui_kit::test]
fn the_buttons_distance_counts_the_headers_inset(cx: &mut TestAppContext) {
    let mut messages = vec![];
    for i in 0..12 {
        messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
        messages.push(answer(&format!("a{i}"), 4, &[]));
    }
    let (_, transcript, cx, _) = open_with(messages, cx);
    transcript.update(cx, |t, cx| t.set_top_inset(48., cx));
    draw(&transcript, cx);
    transcript.update(cx, |t, cx| t.scroll_to_end(cx));
    for _ in 0..20 {
        frame(&transcript, 16, cx);
    }
    transcript.update(cx, |t, _| {
        t.stop_following();
        t.list.scroll_by(px(-150.));
    });
    for _ in 0..20 {
        frame(&transcript, 16, cx);
    }
    assert!(
        cx.debug_bounds("scroll-to-bottom").is_some(),
        "not shown 150 above the end under a 48 pt header"
    );
}

/// A page opened in the last answer grows from where it is: the chat stops
/// following its end, which would take the page's top out of view at once. In a
/// chat scrolled up, nothing about following changes.
#[gpui_kit::test]
fn a_page_opened_under_the_last_answer_keeps_its_top(cx: &mut TestAppContext) {
    let mut last = answer("a1", 40, &[]);
    last.blocks.push(MessageBlockDto {
        embeds: Some(vec![
            serde_json::from_value(serde_json::json!({
                "kind": "html", "source": "<h1>Tide board</h1>",
            }))
            .unwrap(),
        ]),
        ..empty_block(MessageBlockKind::Embeds)
    });
    let (_, transcript, cx, _) = open_with(vec![message("u1", "user", "The board?"), last], cx);
    // A test's window takes no web view.
    let open = |cx: &mut VisualTestContext| {
        let page = transcript
            .read_with(cx, |t, cx| t.embed_views(cx))
            .remove(0);
        page.update(cx, |p, cx| p.opened(None, cx));
        cx.run_until_parked();
    };
    settle(&transcript, cx);
    assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    let before = transcript.read_with(cx, |t, _| t.scroll_offset());
    open(cx);
    assert!(!transcript.read_with(cx, |t, _| t.follows_end()));
    draw(&transcript, cx);
    assert_eq!(
        transcript.read_with(cx, |t, _| t.scroll_offset()),
        before,
        "where the chat was"
    );

    transcript.update(cx, |t, cx| t.scroll_to_end(cx));
    settle(&transcript, cx);
    transcript.update(cx, |t, cx| t.scroll_by(px(-200.), cx));
    draw(&transcript, cx);
    open(cx);
    transcript.update(cx, |t, _| t.list.scroll_to_end());
    draw(&transcript, cx);
    assert!(
        transcript.read_with(cx, |t, _| t.follows_end()),
        "back at the end, it follows again"
    );
}

/// A page or an app that could not be opened takes no room: the chat goes on
/// following its end.
#[gpui_kit::test]
fn a_page_that_could_not_be_opened_leaves_the_following(cx: &mut TestAppContext) {
    let embeds = [
        serde_json::json!({"kind": "html", "source": "<h1>Tide board</h1>"}),
        serde_json::json!({
            "kind": "mcpApp",
            "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
        }),
    ];
    let mut last = answer("a1", 40, &[]);
    last.blocks.push(MessageBlockDto {
        embeds: Some(embeds.map(|e| serde_json::from_value(e).unwrap()).into()),
        ..empty_block(MessageBlockKind::Embeds)
    });
    let messages = vec![message("u1", "user", "The board?"), last];
    let (_, transcript, cx, daemon) = open_with(messages, cx);
    daemon.once::<conduit_protocol::methods::McpAppsOpen>(Err(conduit_daemon::protocol::error(
        conduit_daemon::protocol::codes::DISCONNECTED,
        "lost",
    )));
    settle(&transcript, cx);
    for page in transcript.read_with(cx, |t, cx| t.embed_views(cx)) {
        cx.update(|window, cx| page.update(cx, |p, cx| p.open(window, cx)));
        cx.run_until_parked();
        assert!(
            page.read_with(cx, |p, _| p.failure().is_some()),
            "the premise"
        );
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }
}

/// A page held to rules takes its room, and the chat stops following, together
/// and only once they are set: else the page would push its own top out of view.
/// Where they can't be set, it never takes any, and the chat goes on.
#[gpui_kit::test]
fn a_page_held_to_rules_opens_only_once_they_are_set(cx: &mut TestAppContext) {
    let mut last = answer("a1", 40, &[]);
    last.blocks.push(MessageBlockDto {
        embeds: Some(vec![
            serde_json::from_value(serde_json::json!({
                "kind": "html", "source": "<h1>Tide board</h1>",
            }))
            .unwrap(),
        ]),
        ..empty_block(MessageBlockKind::Embeds)
    });
    let (_, transcript, cx, _) = open_with(vec![message("u1", "user", "The board?"), last], cx);
    settle(&transcript, cx);
    let page = transcript
        .read_with(cx, |t, cx| t.embed_views(cx))
        .remove(0);
    let end =
        |cx: &mut VisualTestContext| transcript.read_with(cx, |t, _| t.reachable_end().unwrap());
    for refused in [true, false] {
        let (answer, rules) = futures::channel::oneshot::channel();
        page.update(cx, |p, cx| p.opened(Some(rules), cx));
        settle(&transcript, cx);
        let (before, was) = (transcript.read_with(cx, |t, _| t.scroll_offset()), end(cx));
        assert!((before - was).abs() < 1., "at the end: {before} of {was}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
        if refused {
            answer.send(()).unwrap();
        } else {
            drop(answer);
        }
        settle(&transcript, cx);
        let grown = end(cx) - was;
        assert_eq!(page.read_with(cx, |p, _| p.failure().is_some()), refused);
        assert_eq!(transcript.read_with(cx, |t, _| t.follows_end()), refused);
        if refused {
            assert!(grown < 100., "a card: {grown}");
        } else {
            assert!(grown > 200., "its room: {grown}");
            let now = transcript.read_with(cx, |t, _| t.scroll_offset());
            assert_eq!(now, before, "where the chat was");
        }
    }
}

/// A clicked link in a page of an answer leads to a part of it: that comes right
/// under the header, up or down, or as near as the chat's end allows, and the
/// chat no longer follows its end.
#[gpui_kit::test]
fn a_part_of_a_page_comes_under_the_header(cx: &mut TestAppContext) {
    let messages = vec![message("u1", "user", "The board?"), answer("a1", 200, &[])];
    let (store, transcript, cx, _) = open_with(messages, cx);
    transcript.update(cx, |t, cx| t.set_top_inset(48., cx));
    settle(&transcript, cx);
    let row = |cx: &mut VisualTestContext| {
        transcript.read_with(cx, |t, _| {
            let view = t.list.viewport_bounds().top();
            f32::from(t.list.bounds_for_item(1).unwrap().top() - view)
        })
    };
    // `down` in the answer, wherever that is now.
    let lead_to = |down: f32, cx: &mut VisualTestContext| {
        let y = transcript.read_with(cx, |t, _| t.list.viewport_bounds().top());
        let y = y + px(row(cx) + down);
        store.update(cx, |_, cx| cx.emit(ChatStoreEvent::PagePart { y }));
        settle(&transcript, cx);
    };
    assert!(
        transcript.read_with(cx, |t, _| t.follows_end()),
        "the premise"
    );
    for down in [300., 900.] {
        lead_to(down, cx);
        let at = row(cx) + down;
        assert!((at - 48.).abs() < 1., "{down} down is at {at}");
        assert!(!transcript.read_with(cx, |t, _| t.follows_end()));
    }
    lead_to(1e6, cx);
    let (at, end) = transcript.read_with(cx, |t, _| (t.scroll_offset(), t.reachable_end()));
    assert!(
        (at - end.unwrap()).abs() < 1.,
        "at {at}, the end is {end:?}"
    );
}

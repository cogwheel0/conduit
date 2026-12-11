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

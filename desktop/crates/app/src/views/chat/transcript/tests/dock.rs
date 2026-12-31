//! What docks over the page by itself moves nothing ([`super::super::dock`]).

use super::*;

const BOX: f32 = 60.;

struct Page<'a> {
    store: Entity<ChatStore>,
    transcript: Entity<Transcript>,
    cx: &'a mut VisualTestContext,
}

impl<'a> Page<'a> {
    /// A long chat, at its end.
    fn open(cx: &'a mut TestAppContext) -> Self {
        let mut messages: Vec<_> = (0..4)
            .flat_map(|i| {
                [
                    message(&format!("u{i}"), "user", "Which glaze?"),
                    answer(&format!("b{i}"), 12, &[]),
                ]
            })
            .collect();
        messages.extend([
            message("q", "user", "And then?"),
            message("a1", "assistant", ""),
        ]);
        let (store, transcript, cx, daemon) = open_with(messages.clone(), cx);
        messages.pop();
        messages.push(answer("a1", 20, &[]));
        daemon.returns::<methods::ChatsGet>(chat_result(messages));
        let mut page = Self {
            store,
            transcript,
            cx,
        };
        page.docks(0., 0.);
        page.frames(60);
        page
    }

    fn frames(&mut self, n: usize) {
        for _ in 0..n {
            self.cx
                .executor()
                .advance_clock(std::time::Duration::from_micros(16_667));
            paint_in(&self.transcript, 600., self.cx);
            self.cx.run_until_parked();
        }
    }

    /// Over the message box, a card and a notice this high.
    fn docks(&mut self, card: f32, notice: f32) {
        self.docks_on(BOX, card, notice);
    }

    fn docks_on(&mut self, message_box: f32, card: f32, notice: f32) {
        self.transcript.update(self.cx, |t, cx| {
            t.dock().all.set(message_box + card + notice);
            t.dock().message_box.set(Some(message_box));
            t.dock().notices.set(notice);
            cx.notify();
        });
    }

    fn at(&mut self) -> f32 {
        self.transcript.read_with(self.cx, |t, _| t.scroll_offset())
    }

    fn end(&mut self) -> f32 {
        self.transcript
            .read_with(self.cx, |t, _| t.reachable_end().expect("laid out"))
    }

    fn writes(&mut self, lines: usize) {
        stream(&self.store, lines, self.cx);
        self.frames(90);
    }

    fn ends(&mut self) {
        self.over();
        self.frames(90);
    }

    /// The answer has ended.
    fn over(&mut self) {
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            text: streamed_text(20),
            reasoning: None,
            usage: None,
        });
        self.store.update(self.cx, |s, cx| s.on_event(&ended, cx));
    }

    fn wheel(&mut self, down: f32) {
        self.cx.simulate_event(gpui_kit::ScrollEvent {
            position: point(px(400.), px(200.)),
            delta: gpui_kit::ScrollDelta::Pixels(point(px(0.), px(-down))),
            ..Default::default()
        });
        self.frames(3);
    }

    /// Nothing moves for so many frames.
    fn stays(&mut self, frames: usize, what: &str, faults: &mut Vec<String>) {
        let before = self.at();
        for n in 0..frames {
            self.frames(1);
            let by = self.at() - before;
            if by.abs() > 1. {
                faults.push(format!("{what}: by {by} in frame {n}"));
                return;
            }
        }
    }
}

/// A notice, and a card, that come and go over a page at the chat's end, one an answer is
/// written on, one where it ended, and one that is read further up. Scrolled down, the
/// page's last line stands above them, and doesn't fall as they go.
#[gpui_kit::test]
fn what_comes_by_itself_moves_nothing(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for state in ["at the end", "written on", "ended", "read further up"] {
        for (what, card, notice) in [("a notice", 0., 52.), ("a card", 180., 0.)] {
            let page = &mut Page::open(cx);
            if state != "at the end" {
                page.store
                    .update(page.cx, |s, cx| s.on_event(&started("a1"), cx));
                page.writes(20);
            }
            match state {
                "ended" => page.ends(),
                "read further up" => page.wheel(-300.),
                _ => {}
            }
            let name = format!("{state}, {what}");
            for scrolls in [false, true] {
                // It opens and closes over a few frames.
                for part in [0.3, 0.7, 1.] {
                    page.docks(card * part, notice * part);
                    page.stays(2, &format!("{name} comes"), &mut faults);
                }
                page.stays(30, &format!("{name} stands"), &mut faults);
                if scrolls {
                    page.wheel(5000.);
                    let (at, end) = (page.at(), page.end());
                    if (at - end).abs() > 1. {
                        faults.push(format!("{name}: scrolls to {at} of {end}"));
                    }
                }
                for part in [0.7, 0.3, 0.] {
                    page.docks(card * part, notice * part);
                    page.stays(2, &format!("{name} goes"), &mut faults);
                }
                page.stays(30, &format!("{name} is gone"), &mut faults);
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// The next words of an answer go on above a card, but don't make room for a notice.
#[gpui_kit::test]
fn an_answer_goes_on_above_a_card(cx: &mut TestAppContext) {
    for (card, notice) in [(180., 0.), (0., 52.), (180., 52.)] {
        let page = &mut Page::open(cx);
        page.store
            .update(page.cx, |s, cx| s.on_event(&started("a1"), cx));
        page.writes(14);
        page.docks(card, notice);
        page.frames(3);
        page.writes(20);
        let below = page.end() - page.at();
        assert!(
            (below - notice).abs() < 2.,
            "{card} {notice}: {below} below"
        );
        let mut faults = vec![];
        page.docks(0., 0.);
        page.stays(30, "both go", &mut faults);
        assert!(faults.is_empty(), "{card} {notice}: {faults:?}");
    }
}

/// A notice gets lower while an answer grows by a line, in the frame of that or in one
/// near it: the page goes on by what the notice leaves free, no further.
#[gpui_kit::test]
fn a_lower_notice_moves_the_page_once(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for between in 0..6 {
        let page = &mut Page::open(cx);
        page.store
            .update(page.cx, |s, cx| s.on_event(&started("a1"), cx));
        page.writes(14);
        page.docks(0., 52.);
        page.frames(3);
        page.writes(17);
        let below = page.end() - page.at();
        assert!((below - 52.).abs() < 2., "the premise: {below} below");
        stream(&page.store, 18, page.cx);
        page.frames(between);
        page.docks(0., 30.);
        page.frames(90);
        let below = page.end() - page.at();
        if (below - 30.).abs() > 1. {
            faults.push(format!("{between} frames between: {below} below"));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// Lines typed into the message box push up what stands above it, as before.
#[gpui_kit::test]
fn the_message_box_moves_the_page(cx: &mut TestAppContext) {
    for notice in [0., 52.] {
        let page = &mut Page::open(cx);
        page.docks(0., notice);
        page.frames(3);
        let before = page.at();
        page.docks_on(BOX + 40., 0., notice);
        page.frames(30);
        assert!(
            (page.at() - before - 40.).abs() < 1.,
            "with {notice} over it"
        );
    }
}

/// With a notice over it the page is scrolled to the very end, which the list follows from
/// there, or follows it by itself, as under Reduce Motion: the next words, and the
/// answer's end, take it no way back.
#[gpui_kit::test]
fn a_page_at_the_real_end_never_goes_back(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for reduce in [false, true] {
        for scrolls in [false, true] {
            let page = &mut Page::open(cx);
            page.cx.update(|_, cx| cx.set_reduce_motion(reduce));
            page.store
                .update(page.cx, |s, cx| s.on_event(&started("a1"), cx));
            page.writes(10);
            page.docks(0., 52.);
            page.frames(5);
            if scrolls {
                page.wheel(5000.);
            }
            let mut before = page.at();
            let mut no_way_back = |page: &mut Page, what: &str| {
                for n in 0..20 {
                    page.frames(1);
                    let at = page.at();
                    if at < before - 1. {
                        let by = before - at;
                        faults.push(format!("{reduce} {scrolls}, {what}: {by} back, {n}"));
                    }
                    before = at;
                }
            };
            for lines in 11..=20 {
                stream(&page.store, lines, page.cx);
                no_way_back(page, "words");
            }
            page.over();
            no_way_back(page, "the end");
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

//! A sent message at the top of the page ([`super::super::turn_pin`]).

use super::*;
use crate::stores::chat::PendingMessage;
use conduit_protocol::{QueuePhase, SendTurnAccepted};

const HEADER: f32 = 48.;
const PAGE: f32 = 600.;

fn long_chat() -> Vec<ChatMessageDto> {
    (0..12)
        .flat_map(|i| {
            [
                message(&format!("u{i}"), "user", "Which glaze?"),
                answer(&format!("b{i}"), 4, &[]),
            ]
        })
        .collect()
}

struct Page {
    store: Entity<ChatStore>,
    transcript: Entity<Transcript>,
    daemon: FakeDaemon,
    height: f32,
}

impl Page {
    fn open(
        messages: Vec<ChatMessageDto>,
        cx: &mut TestAppContext,
    ) -> (Self, &mut VisualTestContext) {
        let (store, transcript, cx, daemon) = open_with(messages, cx);
        transcript.update(cx, |t, cx| {
            t.set_top_inset(HEADER, cx);
            t.composer_room().set(60.);
        });
        let page = Self {
            store,
            transcript,
            daemon,
            height: PAGE,
        };
        page.frames(30, cx);
        (page, cx)
    }

    /// One frame, painted once: what comes a frame late is seen.
    fn frame(&self, cx: &mut VisualTestContext) {
        cx.executor()
            .advance_clock(std::time::Duration::from_micros(16_667));
        paint_in(&self.transcript, self.height, cx);
        cx.run_until_parked();
    }

    fn frames(&self, n: usize, cx: &mut VisualTestContext) {
        for _ in 0..n {
            self.frame(cx);
        }
    }

    /// Where row `key` starts under the header, if it is laid out.
    fn top(&self, key: &str, cx: &mut VisualTestContext) -> Option<f32> {
        self.transcript.read_with(cx, |t, _| {
            let ix = t.keys.iter().position(|k| k == key)?;
            let row = t.list.bounds_for_item(ix)?;
            Some(f32::from(row.top() - t.list.viewport_bounds().top()))
        })
    }

    fn send(&self, cx: &mut VisualTestContext) {
        self.daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "q".into(),
            assistant_message_id: "a1".into(),
        });
        self.sends(cx);
        self.store
            .update(cx, |s, cx| s.on_event(&started("a1"), cx));
    }

    /// The words go out, with what the daemon answers then.
    fn sends(&self, cx: &mut VisualTestContext) {
        self.store.update(cx, |s, cx| {
            let turn = crate::stores::chat::TurnOptions::default().into_turn(
                "And on Mars?".into(),
                None,
                false,
            );
            s.send(turn, PendingMessage::new("And on Mars?"), cx)
                .detach();
        });
        self.transcript.update(cx, |t, cx| t.pin_sent(false, cx));
        cx.run_until_parked();
    }

    /// Sent, and at the top.
    fn sent(&self, cx: &mut VisualTestContext) {
        self.send(cx);
        self.frames(60, cx);
        assert_eq!(self.top("pending", cx), Some(0.), "the premise: at the top");
    }

    /// The answer ends after two lines.
    fn answered(&self, cx: &mut VisualTestContext) {
        let mut messages = long_chat();
        messages.extend([message("q", "user", "And on Mars?"), answer("a1", 2, &[])]);
        self.daemon
            .returns::<methods::ChatsGet>(chat_result(messages));
        let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
            chat_id: "c1".into(),
            message_id: "a1".into(),
            text: streamed_text(2),
            reasoning: None,
            usage: None,
        });
        self.store.update(cx, |s, cx| s.on_event(&ended, cx));
        self.frames(30, cx);
        assert_eq!(self.top("q", cx), Some(0.), "the premise: a short answer");
    }

    fn sends_again(&self, cx: &mut VisualTestContext) {
        self.daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "q2".into(),
            assistant_message_id: "a2".into(),
        });
        self.sends(cx);
    }

    fn jump_shown(&self, cx: &mut VisualTestContext) -> bool {
        self.transcript.read_with(cx, |t, _| t.is_away_from_end())
    }

    fn wheel(&self, down: f32, cx: &mut VisualTestContext) {
        cx.simulate_event(gpui_kit::ScrollEvent {
            position: point(px(400.), px(200.)),
            delta: gpui_kit::ScrollDelta::Pixels(point(px(0.), px(-down))),
            ..Default::default()
        });
        self.frame(cx);
    }
}

/// It goes up without a step back, and stays while the answer is written, outgrows the
/// page, ends and is stored. Then there is a way to the end, which is followed.
#[gpui_kit::test]
fn a_sent_message_goes_to_the_top_and_stays(cx: &mut TestAppContext) {
    let (page, cx) = Page::open(long_chat(), cx);
    page.send(cx);
    let mut tops = vec![];
    for _ in 0..60 {
        page.frame(cx);
        tops.extend(page.top("pending", cx));
    }
    assert!(tops[0] > 200., "it starts where it was sent: {tops:?}");
    assert!(tops.windows(2).all(|w| w[1] <= w[0] + 0.5), "{tops:?}");
    let there = tops.iter().position(|top| *top < 1.).expect("it arrives");
    assert!((6..=30).contains(&there), "after {there} frames: {tops:?}");

    for lines in 1..=60 {
        stream(&page.store, lines, cx);
        page.frame(cx);
        assert_eq!(page.top("pending", cx), Some(0.), "at {lines} lines");
        if lines == 3 {
            assert!(!page.jump_shown(cx), "a short answer");
        }
    }
    page.frames(60, cx);
    assert!(page.jump_shown(cx), "the answer goes on below");

    let mut messages = long_chat();
    messages.extend([
        message("q", "user", "And on Mars?"),
        answer("a1", 60, &["Why?"]),
    ]);
    page.daemon
        .returns::<methods::ChatsGet>(chat_result(messages));
    let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a1".into(),
        text: streamed_text(60),
        reasoning: None,
        usage: None,
    });
    page.store.update(cx, |s, cx| s.on_event(&ended, cx));
    for _ in 0..60 {
        page.frame(cx);
        let top = page.top("q", cx).or_else(|| page.top("pending", cx));
        assert_eq!(top, Some(0.), "under its stored id");
    }
    assert!(page.top("q", cx).is_some(), "the premise: it is stored");

    page.transcript.update(cx, |t, cx| t.scroll_to_end(cx));
    page.frames(3, cx);
    assert!(page.transcript.read_with(cx, |t, _| t.follows_end()));
    assert!(!page.jump_shown(cx));
}

/// Nothing around it moves it, in no frame: the window made higher and lower, the box
/// growing by lines or by a card over it, the header by the find bar.
#[gpui_kit::test]
fn what_changes_around_it_does_not_move_it(cx: &mut TestAppContext) {
    let (mut page, cx) = Page::open(long_chat(), cx);
    page.sent(cx);
    for lines in [2, 40] {
        stream(&page.store, lines, cx);
        page.frames(30, cx);
        for height in [640., 900., 620., 300., PAGE] {
            page.height = height;
            for frame in 0..3 {
                page.frame(cx);
                assert_eq!(page.top("pending", cx), Some(0.), "{height} high, {frame}");
            }
        }
        for room in [82., 240., 60.] {
            page.transcript.update(cx, |t, cx| {
                t.composer_room().set(room);
                cx.notify();
            });
            for frame in 0..3 {
                page.frame(cx);
                assert_eq!(page.top("pending", cx), Some(0.), "{room} below, {frame}");
            }
        }
        for header in [92., HEADER] {
            page.transcript
                .update(cx, |t, cx| t.set_top_inset(header, cx));
            for frame in 0..3 {
                page.frame(cx);
                assert_eq!(page.top("pending", cx), Some(0.), "{header} above, {frame}");
            }
        }
    }
}

/// The room under a short answer is out of reach, and doesn't fall in as the person
/// scrolls. Where they read, the answer goes on below.
#[gpui_kit::test]
fn a_scroll_lets_go_of_it_and_nothing_falls(cx: &mut TestAppContext) {
    let (page, cx) = Page::open(long_chat(), cx);
    page.sent(cx);
    stream(&page.store, 2, cx);
    page.frames(30, cx);
    page.wheel(200., cx);
    assert_eq!(page.top("pending", cx), Some(0.), "no further down");
    page.wheel(-40., cx);
    let at = page.top("pending", cx);
    assert_eq!(at, Some(40.));
    for lines in 3..=40 {
        stream(&page.store, lines, cx);
        page.frame(cx);
        assert_eq!(page.top("pending", cx), at, "at {lines} lines");
    }
    page.frames(60, cx);
    assert_eq!(page.top("pending", cx), at);
    assert!(page.jump_shown(cx));

    page.wheel(5000., cx);
    page.frames(3, cx);
    assert!(page.transcript.read_with(cx, |t, _| t.follows_end()));
}

/// The next one, under a short answer, takes the place of the one before without a step
/// back. Sent from far up, it comes from no further than a page away.
#[gpui_kit::test]
fn the_next_question_takes_its_place(cx: &mut TestAppContext) {
    for far in [false, true] {
        let (page, cx) = Page::open(long_chat(), cx);
        page.sent(cx);
        page.answered(cx);
        if far {
            page.wheel(-1500., cx);
        }

        page.sends_again(cx);
        let mut tops = vec![];
        for _ in 0..60 {
            page.frame(cx);
            tops.extend(page.top("pending", cx));
        }
        assert!(tops[0] < PAGE, "{far}: {tops:?}");
        assert!(
            tops.windows(2).all(|w| w[1] <= w[0] + 0.5),
            "{far}: {tops:?}"
        );
        assert_eq!(tops.last(), Some(&0.), "{far}");
    }
}

/// The wheel turned before the next one is laid out keeps the page: nothing pins it.
#[gpui_kit::test]
fn the_wheel_right_after_sending_again_lets_go(cx: &mut TestAppContext) {
    let (page, cx) = Page::open(long_chat(), cx);
    page.sent(cx);
    page.answered(cx);
    page.sends_again(cx);
    page.wheel(-40., cx);
    let at = page.transcript.read_with(cx, |t, _| t.scroll_offset());
    page.frames(30, cx);
    page.transcript.read_with(cx, |t, _| {
        assert!(!t.holds_turn());
        assert!((t.scroll_offset() - at).abs() < 1.);
    });
}

/// Refused, it leaves the chat, which rests at its end.
#[gpui_kit::test]
fn a_refused_message_leaves_the_page_at_the_end(cx: &mut TestAppContext) {
    let (page, cx) = Page::open(long_chat(), cx);
    page.daemon
        .once::<methods::TurnsSend>(Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::DISCONNECTED,
            "lost",
        )));
    page.sends(cx);
    page.frames(30, cx);
    assert_eq!(page.top("pending", cx), None);
    page.transcript.read_with(cx, |t, _| {
        let end = t.reachable_end().expect("the end is laid out");
        assert!((t.scroll_offset() - end).abs() < 1.);
        assert!(!t.has_room);
    });
}

/// A message that comes out of the queue goes to the top, of Conduit's own or of Hermes's,
/// but not where that takes somebody away from what they read; nor does another device's.
#[gpui_kit::test]
fn a_queued_message_is_pinned_where_nobody_reads_further_up(cx: &mut TestAppContext) {
    for (queued, at_hermes, reads_up, pins) in [
        (true, false, false, true),
        (true, false, true, false),
        (false, true, false, true),
        (false, true, true, false),
        (false, false, false, false),
    ] {
        let (page, cx) = Page::open(long_chat(), cx);
        if reads_up {
            page.wheel(-300., cx);
        }
        let read = page.transcript.read_with(cx, |t, _| t.scroll_offset());
        if queued {
            page.store.update(cx, |s, cx| {
                s.queue.phase = QueuePhase::Admitting;
                cx.notify();
            });
            cx.run_until_parked();
        }
        let mut began = started("a1");
        if let Event::TurnStarted(e) = &mut began {
            e.queued_here = at_hermes;
        }
        page.store.update(cx, |s, cx| s.on_event(&began, cx));
        let mut messages = long_chat();
        messages.extend([
            message("q", "user", "And on Mars?"),
            message("a1", "assistant", ""),
        ]);
        page.daemon
            .returns::<methods::ChatsGet>(chat_result(messages));
        page.store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        page.frames(60, cx);
        assert_eq!(
            page.top("q", cx) == Some(0.),
            pins,
            "{queued} {at_hermes} {reads_up}"
        );
        if reads_up {
            let now = page.transcript.read_with(cx, |t, _| t.scroll_offset());
            assert_eq!(now, read, "it moved away");
        }
    }
}

/// Messages that waited come back to the queue, not sent: the next question is none of
/// theirs.
#[gpui_kit::test]
fn a_message_back_in_the_queue_pins_no_other(cx: &mut TestAppContext) {
    let (page, cx) = Page::open(long_chat(), cx);
    let mut waits: conduit_protocol::QueuedDraftDto =
        serde_json::from_value(serde_json::json!({"id": "w1", "text": "Is it far?"})).unwrap();
    for frozen in [true, false] {
        waits.frozen = frozen;
        let drafts = vec![waits.clone()];
        page.store.update(cx, |s, cx| {
            s.queue.drafts = drafts;
            cx.notify();
        });
        cx.run_until_parked();
    }
    let mut messages = long_chat();
    messages.extend([
        message("q", "user", "From the phone"),
        message("a1", "assistant", ""),
    ]);
    page.daemon
        .returns::<methods::ChatsGet>(chat_result(messages));
    page.store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    page.frames(60, cx);
    assert!(!page.transcript.read_with(cx, |t, _| t.holds_turn()));
}

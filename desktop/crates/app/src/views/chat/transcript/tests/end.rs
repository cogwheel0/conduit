//! What is on the page as an answer ends, frame by frame ([`super::super::rest`]).

use super::super::rest::Rest;
use super::*;

const HEADER: f32 = 48.;
const ROOM: f32 = 76.;
const PAGE: f32 = 800.;

/// `n` paragraphs, some of them code and tables.
fn words(n: usize) -> String {
    (0..n)
        .map(|n| match n % 7 {
            3 => format!(
                "```rust\nfn orbit_{n}(period: f64) -> f64 {{\n    360.0 / period\n}}\n```\n\n"
            ),
            5 => format!("| Moon | Days |\n|---|---|\n| Io {n} | 1.8 |\n| Europa | 3.6 |\n\n"),
            _ => format!(
                "Paragraph {n}: a steady stream of words about orbits, tides and clockwork, \
                 with **bold** and `code`, so that it takes more than one line.\n\n"
            ),
        })
        .collect()
}

fn text(md: &str) -> MessageBlockDto {
    MessageBlockDto {
        markdown: Some(md.into()),
        ..empty_block(MessageBlockKind::Text)
    }
}

fn thought(done: bool) -> MessageBlockDto {
    MessageBlockDto {
        body: Some("First the orbits.\n\nThen the tides.".into()),
        done: Some(done),
        pending: Some(!done),
        duration_seconds: done.then_some(3),
        ..empty_block(MessageBlockKind::Reasoning)
    }
}

fn picture() -> MessageBlockDto {
    MessageBlockDto {
        statuses: Some(vec![]),
        ..text("![A moon](https://moons.example/io.png)")
    }
}

fn said(id: &str, blocks: Vec<MessageBlockDto>) -> ChatMessageDto {
    let content: String = blocks.iter().filter_map(|b| b.markdown.clone()).collect();
    ChatMessageDto {
        blocks,
        ..message(id, "assistant", &content)
    }
}

type Cut = fn(&str) -> Vec<MessageBlockDto>;

const WHOLE: Cut = |md| vec![text(md)];
const AFTER_A_THOUGHT: Cut = |md| vec![thought(true), text(md)];
const AROUND_A_THOUGHT: Cut = |md| {
    let (one, two) = md.split_at(md.find("\n\n").map_or(md.len(), |at| at + 2));
    vec![text(one), thought(true), text(two)]
};

#[derive(Clone, Copy)]
struct Case {
    name: &'static str,
    /// How the answer is cut while it is written, and as it is stored.
    live: Cut,
    stored: Cut,
    suggestions: usize,
    /// The first stored copy has them already.
    at_once: bool,
    /// Scrolled up by this much before the end.
    up: f32,
    /// Nothing is drawn for so many frames after the end.
    hidden: usize,
    reduce: bool,
}

const PLAIN: Case = Case {
    name: "plain",
    live: WHOLE,
    stored: WHOLE,
    suggestions: 0,
    at_once: false,
    up: 0.,
    hidden: 0,
    reduce: false,
};

const CASES: &[Case] = &[
    PLAIN,
    Case {
        name: "with suggestions",
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "with many suggestions",
        suggestions: 9,
        ..PLAIN
    },
    Case {
        name: "under Reduce Motion",
        suggestions: 3,
        reduce: true,
        ..PLAIN
    },
    Case {
        name: "with suggestions at once",
        suggestions: 9,
        at_once: true,
        ..PLAIN
    },
    Case {
        name: "with suggestions at once, under Reduce Motion",
        suggestions: 9,
        at_once: true,
        reduce: true,
        ..PLAIN
    },
    Case {
        name: "while the window is hidden",
        suggestions: 3,
        hidden: 60,
        ..PLAIN
    },
    Case {
        name: "a thought that ends with it",
        live: |md| vec![thought(false), text(md)],
        stored: AFTER_A_THOUGHT,
        ..PLAIN
    },
    Case {
        name: "a thought only the stored copy has",
        stored: AFTER_A_THOUGHT,
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "stored as one text",
        live: AROUND_A_THOUGHT,
        // The thought's line is kept: an answer that loses one takes its end back.
        stored: AFTER_A_THOUGHT,
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "stored as two texts",
        stored: AROUND_A_THOUGHT,
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "stored in other words",
        stored: |md| vec![text(&format!("Well: {md}"))],
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "stored with a line more",
        stored: |md| vec![text(&format!("{md}That is all."))],
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "stored with a picture",
        stored: |md| vec![text(md), picture()],
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "read further up",
        up: 260.,
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "read further up, a thought more",
        up: 260.,
        stored: AFTER_A_THOUGHT,
        suggestions: 3,
        ..PLAIN
    },
    Case {
        name: "read further up, stored as one text",
        up: 260.,
        live: AROUND_A_THOUGHT,
        ..PLAIN
    },
];

/// How far what is in view moved in each frame from the end of the answer on (up is
/// negative), and whether the view had come to rest before it.
fn moves(case: &Case, long: usize, chat: usize, cx: &mut TestAppContext) -> Vec<(f32, bool)> {
    let before: Vec<_> = (0..chat)
        .flat_map(|i| {
            [
                message(&format!("u{i}"), "user", "Which moon?"),
                said(&format!("b{i}"), vec![text(&words(3))]),
            ]
        })
        .collect();
    let question = message("q", "user", "How long is a day there?");
    let mut messages = before.clone();
    messages.extend([question.clone(), message("a1", "assistant", "")]);
    let (store, transcript, cx, daemon) = open_with(messages, cx);
    cx.update(|_, cx| cx.set_reduce_motion(case.reduce));
    transcript.update(cx, |t, cx| {
        t.set_top_inset(HEADER, cx);
        t.composer_room().set(ROOM);
    });
    let frame = |draws: bool, cx: &mut VisualTestContext| {
        cx.executor()
            .advance_clock(std::time::Duration::from_micros(16_667));
        if draws {
            paint_in(&transcript, PAGE, cx);
        }
        cx.run_until_parked();
    };
    let md = words(long);
    store.update(cx, |s, cx| s.on_event(&started("a1"), cx));
    let mut out = 0;
    while out < md.len() {
        out = (out + 120).min(md.len());
        let blocks = (case.live)(&md[..out]);
        store.update(cx, |s, cx| s.on_event(&blocks_event("a1", blocks), cx));
        frame(true, cx);
    }
    if case.up > 0. {
        transcript.update(cx, |t, cx| t.scroll_by(px(-case.up), cx));
        (0..5).for_each(|_| frame(true, cx));
    }
    let copy = |suggestions: usize| {
        let mut blocks = (case.stored)(&md);
        blocks.extend((suggestions > 0).then(|| MessageBlockDto {
            follow_ups: Some((0..suggestions).map(|i| format!("And moon {i}?")).collect()),
            ..empty_block(MessageBlockKind::FollowUps)
        }));
        let turn = [question.clone(), said("a1", blocks)];
        chat_result(before.iter().cloned().chain(turn).collect())
    };
    // Each row in view, by its key, and where it starts.
    let places = |cx: &mut VisualTestContext| -> Vec<(String, f32)> {
        transcript.read_with(cx, |t, _| {
            let view = t.list.viewport_bounds();
            let rows = t.keys.iter().enumerate();
            let rows = rows.filter_map(|(ix, key)| Some((key, t.list.bounds_for_item(ix)?)));
            rows.filter(|(_, row)| row.bottom() > view.top() && row.top() < view.bottom())
                .map(|(key, row)| (key.clone(), f32::from(row.top())))
                .collect()
        })
    };
    let mut was = places(cx);
    daemon.returns::<methods::ChatsGet>(copy(if case.at_once { case.suggestions } else { 0 }));
    let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a1".into(),
        text: md.clone(),
        reasoning: None,
        usage: None,
    });
    store.update(cx, |s, cx| s.on_event(&ended, cx));
    let mut moves = vec![];
    for n in 0..140 {
        // Its suggestions come, and then its chat's name.
        if n == 21 {
            daemon.returns::<methods::ChatsGet>(copy(case.suggestions));
        }
        if n == 21 || n == 100 {
            store.update(cx, |s, cx| s.fetch(cx));
        }
        let rests = transcript.read_with(cx, |t, _| matches!(t.rest, Some(Rest::At { .. })));
        frame(n >= case.hidden, cx);
        if n < case.hidden {
            continue;
        }
        let now = places(cx);
        let moved = (was.iter())
            .find_map(|(key, at)| now.iter().find(|(k, _)| k == key).map(|(_, now)| now - at));
        moves.push((
            moved.expect("something stays in view"),
            rests || case.up > 0.,
        ));
        was = now;
    }
    moves
}

/// The page never goes back up, and nothing on it moves once the answer's last words are
/// there; nor at all under somebody who reads further up.
#[gpui_kit::test]
fn nothing_moves_after_the_last_word(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for (long, chat) in [(4, 3), (9, 0), (10, 3)] {
        // A chat that fits its page has nothing further up.
        for case in CASES.iter().filter(|case| case.up == 0. || chat > 0) {
            let moves = moves(case, long, chat, cx);
            let at = |n: usize| format!("frame {n} by {:.0}", moves[n].0);
            let back = (0..moves.len()).find(|n| moves[*n].0 > 1.);
            let late = (0..moves.len()).find(|n| moves[*n].1 && moves[*n].0.abs() > 1.);
            let rested = moves.last().is_some_and(|(_, rests)| *rests);
            for (fault, n) in [("back", back), ("late", late)] {
                faults.extend(
                    n.map(|n| format!("{} ({long}, {chat}): {fault}, {}", case.name, at(n))),
                );
            }
            if !rested {
                faults.push(format!("{} ({long}, {chat}): never at rest", case.name));
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// An answer of `long` paragraphs under `chat` others that was just written, as soon as
/// the page is as `at` says.
fn just_ended(
    chat: usize,
    long: usize,
    at: fn(&Transcript, usize) -> bool,
    cx: &mut TestAppContext,
) -> (
    Entity<ChatStore>,
    Entity<Transcript>,
    &mut VisualTestContext,
) {
    let question = message("q", "user", "How long is a day there?");
    let before: Vec<_> = (0..chat)
        .map(|i| said(&format!("b{i}"), vec![text(&words(10))]))
        .collect();
    let mut messages = before.clone();
    messages.extend([question.clone(), message("a1", "assistant", "")]);
    let (store, transcript, cx, daemon) = open_with(messages, cx);
    let md = words(long);
    store.update(cx, |s, cx| s.on_event(&started("a1"), cx));
    let blocks = blocks_event("a1", vec![text(&md)]);
    store.update(cx, |s, cx| s.on_event(&blocks, cx));
    let turn = [question, said("a1", vec![text(&md)])];
    let stored = before.into_iter().chain(turn).collect();
    daemon.returns::<methods::ChatsGet>(chat_result(stored));
    let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a1".into(),
        text: md,
        reasoning: None,
        usage: None,
    });
    store.update(cx, |s, cx| s.on_event(&ended, cx));
    for _ in 0..400 {
        frame(&transcript, 16, cx);
        if transcript.read_with(cx, |t, _| at(t, chat)) {
            return (store, transcript, cx);
        }
    }
    panic!("never as asked");
}

fn at_rest(t: &Transcript, _: usize) -> bool {
    matches!(t.rest, Some(Rest::At { .. }))
}

/// The answer has ended, and its words are still let out: the page goes with them.
fn goes_on(t: &Transcript) -> bool {
    t.chase.is_some() && matches!(t.rest, Some(Rest::Awaited { .. }))
}

/// The buttons under an answer have their room while it is written: as it ends, with all
/// its words out, nothing moves.
#[gpui_kit::test]
fn the_buttons_come_without_moving_the_page(cx: &mut TestAppContext) {
    let question = message("q", "user", "How long is a day there?");
    let messages = vec![question.clone(), message("a1", "assistant", "")];
    let (store, transcript, cx, daemon) = open_with(messages, cx);
    let md = words(20);
    store.update(cx, |s, cx| s.on_event(&started("a1"), cx));
    let blocks = blocks_event("a1", vec![text(&md)]);
    store.update(cx, |s, cx| s.on_event(&blocks, cx));
    (0..300).for_each(|_| frame(&transcript, 16, cx));
    let at = |cx: &mut VisualTestContext| transcript.read_with(cx, |t, _| t.scroll_offset());
    let before = at(cx);
    (0..20).for_each(|_| frame(&transcript, 16, cx));
    assert_eq!(at(cx), before, "the premise: all is out");
    daemon.returns::<methods::ChatsGet>(chat_result(vec![question, said("a1", vec![text(&md)])]));
    let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a1".into(),
        text: md,
        reasoning: None,
        usage: None,
    });
    store.update(cx, |s, cx| s.on_event(&ended, cx));
    for n in 0..60 {
        frame(&transcript, 16, cx);
        assert!(
            (at(cx) - before).abs() < 1.,
            "frame {n}: from {before} to {}",
            at(cx)
        );
    }
}

/// The wheel takes the page on from where it rests. The list calls the page while it
/// holds its own state, which nothing may read there.
#[gpui_kit::test]
fn the_wheel_moves_a_page_that_rests(cx: &mut TestAppContext) {
    let (_, transcript, cx) = just_ended(0, 20, at_rest, cx);
    let at = |cx: &mut VisualTestContext| transcript.read_with(cx, |t, _| t.scroll_offset());
    let wheel = |by: f32, cx: &mut VisualTestContext| {
        cx.simulate_event(gpui_kit::ScrollEvent {
            position: point(px(400.), px(200.)),
            delta: gpui_kit::ScrollDelta::Pixels(point(px(0.), px(by))),
            ..Default::default()
        });
        (0..5).for_each(|_| frame(&transcript, 16, cx));
    };
    let end = at(cx);
    wheel(150., cx);
    assert!(
        (at(cx) - (end - 150.)).abs() < 1.,
        "from {end} to {}",
        at(cx)
    );
    wheel(-400., cx);
    assert!((at(cx) - end).abs() < 1., "from {end} to {}", at(cx));
    assert!(transcript.read_with(cx, |t, _| t.follows_end()));
}

/// A question opened for editing comes to the top of the page, also where that rests or
/// still goes to the answer's end. One that is on the page already stays where it is.
#[gpui_kit::test]
fn a_question_edited_from_the_message_box_is_on_the_page(cx: &mut TestAppContext) {
    let mut faults = vec![];
    let gone: fn(&Transcript, usize) -> bool =
        |t, chat| goes_on(t) && t.list.logical_scroll_top().item_ix > chat;
    for (chat, long, at, there) in [
        (0, 20, at_rest as fn(&Transcript, usize) -> bool, false),
        (2, 20, at_rest, false),
        (2, 1, at_rest, true),
        (2, 20, gone, false),
        (2, 2, |t, chat| goes_on(t) && t.is_on_page(chat), true),
    ] {
        let (_, transcript, cx) = just_ended(chat, long, at, cx);
        let top = |cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, _| {
                let row = t.list.bounds_for_item(chat)?;
                Some(f32::from(row.top() - t.list.viewport_bounds().top()))
            })
        };
        let before = top(cx);
        assert_eq!(before.is_some_and(|top| top > 0.), there, "{before:?}");
        assert!(cx.update(|window, cx| {
            transcript.update(cx, |t, cx| t.edit_last_message(window, cx))
        }));
        (0..60).for_each(|_| frame(&transcript, 16, cx));
        let goes_to = if there { before } else { Some(0.) };
        let is = top(cx);
        if is != goes_to {
            faults.push(format!(
                "{chat} before it, {long} long: at {is:?}, not {goes_to:?}"
            ));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// A question opened for editing stays on the page as the answer under it grows, also
/// where the list itself follows the end, as it does under Reduce Motion.
#[gpui_kit::test]
fn a_question_being_edited_is_not_followed_past(cx: &mut TestAppContext) {
    let before: Vec<_> = (0..3)
        .map(|i| said(&format!("b{i}"), vec![text(&words(10))]))
        .collect();
    let chat = |long: usize| {
        let turn = [
            message("q", "user", "How long is a day there?"),
            said("a1", vec![text(&words(long))]),
        ];
        before.iter().cloned().chain(turn).collect::<Vec<_>>()
    };
    let (store, transcript, cx, daemon) = open_with(chat(1), cx);
    cx.update(|_, cx| cx.set_reduce_motion(true));
    (0..10).for_each(|_| frame(&transcript, 16, cx));
    let top = |cx: &mut VisualTestContext| {
        transcript.read_with(cx, |t, _| t.list.bounds_for_item(3).map(|row| row.top()))
    };
    let there = top(cx).expect("the question");
    assert!(
        cx.update(|window, cx| { transcript.update(cx, |t, cx| t.edit_last_message(window, cx)) })
    );
    frame(&transcript, 16, cx);
    daemon.returns::<methods::ChatsGet>(chat_result(chat(12)));
    store.update(cx, |s, cx| s.fetch(cx));
    (0..10).for_each(|_| frame(&transcript, 16, cx));
    assert_eq!(top(cx), Some(there));
}

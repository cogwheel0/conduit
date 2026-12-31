//! Which answer takes a page at the chat's end along ([`super::super::along`]).

use super::held::{Page, chat, first, place, text, words};
use super::*;

type Step = fn(&mut Page);

fn stored(lines: usize) -> Vec<ChatMessageDto> {
    chat(vec![text(&words(0, lines))])
}

/// The chat with a question more, and `answer` to it.
fn asked(answer: Option<ChatMessageDto>) -> Vec<ChatMessageDto> {
    let mut all = stored(12);
    all.push(message("u3", "user", "And on Europa?"));
    all.extend(answer);
    all
}

fn begins(page: &mut Page, id: &str) {
    (page.store).update(page.cx, |s, cx| s.on_event(&started(id), cx));
}

/// Answer `id` has the lines up to `to` from now on.
fn writes(page: &mut Page, id: &str, (from, to): (usize, usize)) {
    let blocks = blocks_event(id, vec![text(&words(from, to))]);
    page.store.update(page.cx, |s, cx| s.on_event(&blocks, cx));
}

fn follows(page: &mut Page) -> bool {
    page.transcript.read_with(page.cx, |t, _| t.follows_end())
}

/// Another device asks, or goes on with an answer: nothing on the page moves, in whatever
/// order the news of it comes. Taken to the end, the page goes along with that answer, too.
#[gpui_kit::test]
fn an_answer_asked_elsewhere_moves_nothing_in_any_order(cx: &mut TestAppContext) {
    let cases: [(&str, &str, Vec<Step>); 7] = [
        (
            "its answer before its question",
            "a3",
            vec![
                |p| begins(p, "a3"),
                |p| writes(p, "a3", (50, 53)),
                |p| p.copy(asked(Some(message("a3", "assistant", "")))),
                |p| writes(p, "a3", (50, 60)),
            ],
        ),
        (
            "its answer, then its question alone",
            "a3",
            vec![
                |p| begins(p, "a3"),
                |p| writes(p, "a3", (50, 53)),
                |p| p.copy(asked(None)),
                |p| writes(p, "a3", (50, 60)),
            ],
        ),
        (
            "its question alone, then its answer",
            "a3",
            vec![|p| p.copy(asked(None)), |p| begins(p, "a3"), |p| {
                writes(p, "a3", (50, 60))
            }],
        ),
        (
            "the words before the start",
            "a3",
            vec![|p| writes(p, "a3", (50, 53)), |p| writes(p, "a3", (50, 60))],
        ),
        (
            "both stored, being written",
            "a3",
            vec![
                |p| {
                    p.copy(asked(Some(ChatMessageDto {
                        streaming: true,
                        ..message("a3", "assistant", "")
                    })))
                },
                |p| begins(p, "a3"),
                |p| writes(p, "a3", (50, 60)),
            ],
        ),
        (
            "the last answer goes on",
            "a2",
            vec![|p| begins(p, "a2"), |p| writes(p, "a2", (0, 14)), |p| {
                writes(p, "a2", (0, 24))
            }],
        ),
        (
            "a longer copy, then the answer goes on",
            "a2",
            vec![
                |p| p.copy(stored(16)),
                |p| begins(p, "a2"),
                |p| writes(p, "a2", (0, 18)),
                |p| writes(p, "a2", (0, 24)),
            ],
        ),
    ];
    let mut faults = vec![];
    for (what, id, steps) in cases {
        let mut page = Page::open(stored(12), cx);
        assert!(follows(&mut page), "at the end");
        let (says, before) = first(&page.frame());
        let long = page.length();
        'steps: for (n, step) in steps.iter().enumerate() {
            step(&mut page);
            for frame in 0..14 {
                let is = place(&page.frame(), says, before);
                if is.is_none_or(|is| (is - before).abs() > 0.5) {
                    faults.push(format!(
                        "{what}, step {n}, frame {frame}: from {before} to {is:?}"
                    ));
                    break 'steps;
                }
            }
        }
        page.frames(20);
        let there = page.length() > long + 100.;
        assert!(there || !faults.is_empty(), "{what}: it is there");
        if page.cx.debug_bounds("scroll-to-bottom").is_none() {
            faults.push(format!("{what}: no button to the end"));
        }
        (page.transcript).update(page.cx, |t, cx| t.scroll_to_end(cx));
        page.frames(30);
        let from = if id == "a2" { 0 } else { 50 };
        writes(&mut page, id, (from, from + 40));
        page.frames(120);
        if !follows(&mut page) || page.cx.debug_bounds("scroll-to-bottom").is_some() {
            faults.push(format!("{what}: not followed from the end"));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// An answer that was asked for here takes the page along, and so does one that was being
/// written as the chat was opened, found out at once or later.
#[gpui_kit::test]
fn an_answer_asked_here_or_running_already_is_followed(cx: &mut TestAppContext) {
    let accepted = || conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u2".into(),
        assistant_message_id: "a2".into(),
    };
    let opened = |streaming: bool| {
        let mut all = stored(12);
        all[3] = ChatMessageDto {
            streaming,
            ..message("a2", "assistant", "")
        };
        all
    };
    let mut only_asked = stored(12);
    only_asked.pop();
    for (what, messages) in [
        ("Continue Response", stored(12)),
        ("Regenerate", stored(12)),
        ("running, as the chat says", opened(true)),
        ("running, found out later", opened(false)),
        ("its question alone was there", only_asked),
    ] {
        let mut page = Page::open(messages, cx);
        match what {
            "Continue Response" => {
                page.daemon.returns::<methods::TurnsContinue>(accepted());
                (page.store).update(page.cx, |s, cx| s.continue_response("a2", cx));
            }
            "Regenerate" => {
                page.daemon.returns::<methods::TurnsRegenerate>(accepted());
                (page.store).update(page.cx, |s, cx| s.regenerate("a2", None, cx));
            }
            _ => {}
        }
        page.frames(3);
        begins(&mut page, "a2");
        for to in [14, 24, 40] {
            writes(&mut page, "a2", (0, to));
            page.frames(120);
            let button = page.cx.debug_bounds("scroll-to-bottom").is_some();
            assert!(follows(&mut page) && !button, "{what}, {to} lines");
        }
    }
}

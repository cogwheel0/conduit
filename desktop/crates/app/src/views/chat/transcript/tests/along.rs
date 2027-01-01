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

/// The news of an answer that another device asked for comes before its question: it isn't
/// drawn under the answer before it, but with its question, once the chat is read. If that
/// fails, or brings none or no chat, it is drawn all the same.
#[gpui_kit::test]
fn an_answer_is_not_drawn_before_its_question(cx: &mut TestAppContext) {
    for what in [
        "its question comes",
        "none comes",
        "the chat is gone",
        "the read fails",
    ] {
        let mut page = Page::open(stored(12), cx);
        let reads = page.daemon.calls::<methods::ChatsGet>().len();
        match what {
            "its question comes" => {
                let copy = asked(Some(message("a3", "assistant", "")));
                (page.daemon).returns::<methods::ChatsGet>(chat_result(copy));
            }
            "none comes" => {
                (page.daemon).returns::<methods::ChatsGet>(chat_result(stored(12)));
            }
            "the chat is gone" => {
                (page.daemon)
                    .returns::<methods::ChatsGet>(conduit_protocol::ChatResult { chat: None });
            }
            _ => {
                (page.daemon)
                    .once::<methods::ChatsGet>(Err(conduit_protocol::RpcError::internal("gone")));
            }
        }
        let reply = page.daemon.hold::<methods::ChatsGet>();
        begins(&mut page, "a3");
        let rows = |page: &mut Page| {
            (page.transcript).read_with(page.cx, |t, _| t.keys.iter().any(|key| key == "a3"))
        };
        for to in [53, 56] {
            writes(&mut page, "a3", (50, to));
            page.frames(3);
            assert!(!rows(&mut page), "{what}: it stands alone");
            assert!(page.store.read_with(page.cx, |s, _| s.is_streaming()));
        }
        let asked_for = page.daemon.calls::<methods::ChatsGet>().len() - reads;
        assert_eq!(asked_for, 1, "{what}: the chat is read once for it");
        reply.release();
        page.frames(3);
        assert!(rows(&mut page), "{what}: it is there");
        let question =
            (page.transcript).read_with(page.cx, |t, _| t.keys.iter().rev().nth(1).cloned());
        let question = question.as_deref() == Some("u3");
        assert_eq!(question, what == "its question comes", "{what}");
    }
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

/// The chat's copy, and whether the daemon says that it is being answered.
fn copy_of(messages: Vec<ChatMessageDto>, answering: bool) -> ChatResult {
    let mut copy = chat_result(messages);
    copy.chat.as_mut().expect("a chat").summary.answering = answering;
    copy
}

fn reads(page: &mut Page, copy: ChatResult) {
    page.daemon.returns::<methods::ChatsGet>(copy);
    page.store.update(page.cx, |s, cx| s.fetch(cx));
}

/// The chat with a question more, and what is stored of the answer that is being written.
/// It says so itself (`streaming`) only where the daemon knows it by then.
fn running(lines: usize, streaming: bool) -> Vec<ChatMessageDto> {
    let md = words(50, 50 + lines);
    asked(Some(ChatMessageDto {
        streaming,
        blocks: (lines > 0).then(|| text(&md)).into_iter().collect(),
        ..message("a3", "assistant", &md)
    }))
}

/// A chat that is opened while its last answer is written goes along with that, in whatever
/// order the window hears of it: also asked here, with another chat shown meanwhile.
#[gpui_kit::test]
fn a_chat_opened_while_it_is_answered_goes_along(cx: &mut TestAppContext) {
    let told = || {
        let words = blocks_event("a3", vec![text(&words(50, 60))]);
        vec![started("a3"), words]
    };
    type Case = (&'static str, ChatResult, Vec<Event>, Vec<Step>);
    let replay: Step = |p| {
        begins(p, "a3");
        writes(p, "a3", (50, 60));
    };
    let cases: [Case; 6] = [
        (
            "its copy, then the turn",
            copy_of(running(8, false), true),
            vec![],
            vec![replay],
        ),
        (
            "its copy, which says so, then the turn",
            copy_of(running(8, true), true),
            vec![],
            vec![replay],
        ),
        (
            "its copy without a word yet, then the turn",
            copy_of(running(0, false), true),
            vec![],
            vec![replay],
        ),
        (
            "two copies, then the turn",
            copy_of(running(8, false), true),
            vec![],
            vec![|p| reads(p, copy_of(running(9, false), true)), replay],
        ),
        (
            "the turn, then its copy",
            copy_of(running(8, false), true),
            told(),
            vec![],
        ),
        (
            "the turn, then its copy, which says so",
            copy_of(running(8, true), true),
            told(),
            vec![],
        ),
    ];
    let mut faults = vec![];
    for (what, copy, events, steps) in cases {
        let mut page = Page::shows(open_hearing(copy, &events, cx));
        for step in steps {
            step(&mut page);
            page.frames(10);
        }
        for to in [64, 72, 90] {
            writes(&mut page, "a3", (50, to));
            page.frames(120);
            let button = page.cx.debug_bounds("scroll-to-bottom").is_some();
            if !follows(&mut page) || button {
                faults.push(format!("{what}, up to line {to}: button {button}"));
                break;
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// Opened with an older copy, the turn that runs comes below, and the page stays. So it
/// does where the chat was busy as it was opened, but no more, and its last answer goes on
/// elsewhere later.
#[gpui_kit::test]
fn what_an_older_copy_lacked_comes_below(cx: &mut TestAppContext) {
    let cases: [(&str, Vec<Step>); 3] = [
        (
            "the newer copy, then the turn",
            vec![
                |p| reads(p, copy_of(running(4, false), true)),
                |p| begins(p, "a3"),
                |p| writes(p, "a3", (50, 60)),
            ],
        ),
        (
            "the turn, then the newer copy",
            vec![
                |p| begins(p, "a3"),
                |p| writes(p, "a3", (50, 53)),
                |p| reads(p, copy_of(running(3, false), true)),
                |p| writes(p, "a3", (50, 60)),
            ],
        ),
        (
            "no more busy, and later the last answer goes on",
            vec![
                |p| reads(p, copy_of(stored(12), false)),
                |p| begins(p, "a2"),
                |p| writes(p, "a2", (0, 14)),
                |p| writes(p, "a2", (0, 24)),
            ],
        ),
    ];
    let mut faults = vec![];
    for (what, steps) in cases {
        let mut page = Page::shows(open_hearing(copy_of(stored(12), true), &[], cx));
        let (says, before) = first(&page.frame());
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
        if page.cx.debug_bounds("scroll-to-bottom").is_none() {
            faults.push(format!("{what}: no button to the end"));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

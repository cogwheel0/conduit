//! A newer copy of the chat has fewer words: an answer's end or middle was taken out, by a
//! filter on the server or on another device. What is read stays ([`super::super::shorter`]).

use super::held::{Page, chat, first, place, text, words};
use super::*;

fn stored(md: String) -> Vec<ChatMessageDto> {
    chat(vec![text(&md)])
}

/// Where the text stands that begins with line `n`.
fn line(page: &mut Page, n: usize) -> Option<f32> {
    let name = format!("Line {n}:");
    let texts = page.texts();
    let text = texts.iter().find(|text| text.text.starts_with(&name));
    text.map(|text| f32::from(text.bounds.top()))
}

/// Where the page is, and where the chat's own end is.
fn at(page: &mut Page) -> (f32, f32) {
    (page.transcript).read_with(page.cx, |t, _| {
        (t.scroll_offset(), t.reachable_end().expect("laid out"))
    })
}

#[gpui_kit::test]
fn what_one_reads_stays_as_the_answer_gets_shorter(cx: &mut TestAppContext) {
    let cases = [
        ("its last line goes", words(0, 39)),
        ("its last lines go", words(0, 35)),
        (
            "lines above and its last ones go",
            words(0, 4) + &words(9, 35),
        ),
    ];
    let mut faults = vec![];
    for (what, md) in cases {
        for (how, rests) in [("scrolled there", false), ("the page rests", true)] {
            let mut page = Page::open(stored(words(0, 40)), cx);
            // Near the end: what goes leaves less than a page.
            let end = at(&mut page).1;
            page.transcript
                .update(page.cx, |t, cx| t.scroll_by(px(-40.), cx));
            page.frames(5);
            if rests {
                page.transcript.update(page.cx, |t, _| t.keep_place());
            }
            let (says, before) = first(&page.frame());
            page.copy(stored(md.clone()));
            for frame in 0..90 {
                let is = place(&page.frame(), says, before);
                if is.is_none_or(|is| (is - before).abs() > 0.5) {
                    faults.push(format!(
                        "{what}, {how}, frame {frame}: from {before} to {is:?}"
                    ));
                    break;
                }
            }
            assert!(at(&mut page).1 < end - 30., "{what}: it is shorter");
            // Somebody scrolls: up, and down again as far as the chat goes.
            for by in [-400., 2000.] {
                (page.transcript).update(page.cx, |t, cx| t.scroll_by(px(by), cx));
                page.frames(5);
            }
            let (is, end) = at(&mut page);
            if (is - end).abs() > 1. {
                faults.push(format!("{what}, {how}: scrolled to {is}, the end is {end}"));
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// None of the lines read are left: the nearest one above that still is takes their place.
#[gpui_kit::test]
fn the_nearest_line_above_takes_the_place_of_those_gone(cx: &mut TestAppContext) {
    for (what, md, nearest) in [
        ("the lines read go", words(0, 18) + &words(30, 40), 17),
        ("all from there on goes", words(0, 18), 17),
        ("nearly all goes", words(0, 2), 1),
    ] {
        let mut page = Page::open(stored(words(0, 40)), cx);
        page.reads(3, 0.);
        let by = line(&mut page, 20).expect("line 20") - 60.;
        page.transcript
            .update(page.cx, |t, cx| t.scroll_by(px(by), cx));
        page.frames(5);
        let before = line(&mut page, 20).expect("line 20");
        assert!((before - 60.).abs() < 1., "{before}");
        page.copy(stored(md));
        page.frames(30);
        let is = line(&mut page, nearest);
        // Its beginning, or a later line of the same paragraph.
        assert!(
            is.is_some_and(|is| is < before + 1. && is > before - 50.),
            "{what}: line {nearest} from {before} to {is:?}"
        );
    }
}

/// A chat that is open at its end stays there, and so does one whose last turn is deleted.
#[gpui_kit::test]
fn the_chats_end_stays_the_end(cx: &mut TestAppContext) {
    for (what, reads, copy) in [
        ("only opened", false, stored(words(0, 30))),
        ("the turn read is gone", true, {
            let mut all = stored(words(0, 40));
            all.truncate(2);
            all
        }),
    ] {
        let mut page = Page::open(stored(words(0, 40)), cx);
        if reads {
            page.reads(3, 700.);
        }
        page.copy(copy);
        page.frames(90);
        let (is, end) = at(&mut page);
        assert!((is - end).abs() < 1., "{what}: at {is}, the end is {end}");
    }
}

/// Nothing of the answer read is as it was: the page isn't empty.
#[gpui_kit::test]
fn an_answer_written_all_anew_and_short_is_on_the_page(cx: &mut TestAppContext) {
    let mut page = Page::open(stored(words(0, 40)), cx);
    page.reads(3, 1200.);
    page.copy(stored("Seven hours.".into()));
    page.frames(90);
    let (is, end) = at(&mut page);
    assert!((is - end).abs() < 1., "at {is}, the end is {end}");
}

/// A filter on the server takes the answer's last lines out once it has ended. The page
/// went along with it and rests: the lines on it stay, however long the shorter copy is
/// taken for one that is behind.
#[gpui_kit::test]
fn a_filter_after_the_last_word_moves_nothing(cx: &mut TestAppContext) {
    let mut asked = stored(String::new());
    asked[3].blocks.clear();
    let mut page = Page::open(asked, cx);
    let all = words(0, 24);
    let kept = words(0, 20);
    for event in [started("a2"), blocks_event("a2", vec![text(&all)])] {
        page.store.update(page.cx, |s, cx| s.on_event(&event, cx));
    }
    page.frames(400);
    page.daemon
        .returns::<methods::ChatsGet>(chat_result(stored(kept)));
    let ended = Event::TurnCompleted(conduit_protocol::TurnCompleted {
        chat_id: "c1".into(),
        message_id: "a2".into(),
        text: all,
        reasoning: None,
        usage: None,
    });
    page.store.update(page.cx, |s, cx| s.on_event(&ended, cx));
    page.frames(4);
    let (says, before) = first(&page.frame());
    let long = at(&mut page).1;
    for frame in 0..300 {
        let is = place(&page.frame(), says, before);
        assert!(
            is.is_some_and(|is| (is - before).abs() < 1.),
            "frame {frame}: from {before} to {is:?}"
        );
    }
    assert!(at(&mut page).1 < long - 100., "the filter's copy is there");
}

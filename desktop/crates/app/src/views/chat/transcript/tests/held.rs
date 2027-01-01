//! What one reads stays, whatever comes above it ([`super::super::held_words`]).

use super::*;
use serde_json::{Value, json};

const HEADER: f32 = 48.;
const ROOM: f32 = 76.;
const PAGE: f32 = 800.;

fn paragraph(name: &str) -> String {
    format!(
        "{name}: a steady stream of words about orbits, tides and clockwork, with **bold** and \
         `code`, so that it takes more than one line.\n\n"
    )
}

pub(super) fn words(from: usize, to: usize) -> String {
    (from..to)
        .map(|n| paragraph(&format!("Line {n}")))
        .collect()
}

fn block(value: Value) -> MessageBlockDto {
    serde_json::from_value(value).expect("a block")
}

pub(super) fn text(md: &str) -> MessageBlockDto {
    block(json!({"kind": "text", "markdown": md}))
}

pub(super) fn thought() -> MessageBlockDto {
    block(
        json!({"kind": "reasoning", "body": "First the orbits.", "done": true,
        "pending": false, "durationSeconds": 3}),
    )
}

pub(super) fn picture() -> MessageBlockDto {
    block(json!({"kind": "files", "files": [picture_of(300, 280)]}))
}

fn picture_of(width: u32, height: u32) -> Value {
    use base64::Engine as _;
    let mut png = std::io::Cursor::new(vec![]);
    let image = image::RgbaImage::new(width, height);
    (image.write_to(&mut png, image::ImageFormat::Png)).expect("a png");
    let data = base64::engine::general_purpose::STANDARD.encode(png.into_inner());
    json!({"name": "pier.png", "image": true, "contentType": "image/png",
        "dataUrl": format!("data:image/png;base64,{data}")})
}

pub(super) fn page() -> MessageBlockDto {
    block(json!({"kind": "embeds", "embeds": [{"kind": "html", "source": "<h1>Tides</h1>"}]}))
}

pub(super) fn chat(last: Vec<MessageBlockDto>) -> Vec<ChatMessageDto> {
    let content: String = last.iter().filter_map(|b| b.markdown.clone()).collect();
    vec![
        message("u1", "user", "Which moon?"),
        answer("a1", 12, &[]),
        message("u2", "user", "How long is a day there?"),
        ChatMessageDto {
            blocks: last,
            ..message("a2", "assistant", &content)
        },
    ]
}

pub(super) struct Page<'a> {
    pub store: Entity<ChatStore>,
    pub transcript: Entity<Transcript>,
    pub daemon: FakeDaemon,
    width: f32,
    pub cx: &'a mut VisualTestContext,
}

impl<'a> Page<'a> {
    pub fn open(messages: Vec<ChatMessageDto>, cx: &'a mut TestAppContext) -> Self {
        Self::shows(open_with(messages, cx))
    }

    /// The parts of an open chat, drawn as a page.
    pub fn shows(
        (store, transcript, cx, daemon): (
            Entity<ChatStore>,
            Entity<Transcript>,
            &'a mut VisualTestContext,
            FakeDaemon,
        ),
    ) -> Self {
        transcript.update(cx, |t, cx| {
            t.set_top_inset(HEADER, cx);
            t.composer_room().set(ROOM);
        });
        let mut page = Self {
            store,
            transcript,
            daemon,
            width: 800.,
            cx,
        };
        page.frames(30);
        page
    }

    /// One frame, and where each text begins in it, by the hash of what it says.
    pub fn frame(&mut self) -> Vec<(u64, f32)> {
        let texts = self.texts().into_iter();
        texts
            .map(|text| (text.says, f32::from(text.bounds.top())))
            .collect()
    }

    pub fn texts(&mut self) -> Vec<gpui_kit::TextPlace> {
        self.cx
            .executor()
            .advance_clock(std::time::Duration::from_micros(16_667));
        let view = self.transcript.clone();
        let area = size(px(self.width), px(PAGE));
        let cx = &mut *self.cx;
        let (_, texts) = gpui_kit::watch_text(|| {
            cx.draw(point(px(0.), px(0.)), area, |_, _| {
                div().flex().flex_col().size_full().child(view)
            });
        });
        self.cx.run_until_parked();
        texts
    }

    pub fn frames(&mut self, n: usize) {
        (0..n).for_each(|_| drop(self.frame()));
    }

    /// Scrolls until `offset` of row `ix` is under the header.
    pub fn reads(&mut self, ix: usize, offset: f32) {
        self.transcript.update(self.cx, |t, cx| {
            t.stop_following();
            t.list.scroll_to(ListOffset {
                item_ix: ix,
                offset_in_item: px(offset),
            });
            cx.notify();
        });
        self.frames(10);
    }

    pub fn copy(&mut self, messages: Vec<ChatMessageDto>) {
        (self.daemon).returns::<methods::ChatsGet>(chat_result(messages));
        self.store.update(self.cx, |s, cx| s.fetch(cx));
    }

    pub fn length(&mut self) -> f32 {
        (self.transcript).read_with(self.cx, |t, _| t.reachable_end().expect("laid out"))
    }
}

/// The first text that begins on the page and is in the chat only once.
pub(super) fn first(texts: &[(u64, f32)]) -> (u64, f32) {
    let once = |says: u64| texts.iter().filter(|(is, _)| *is == says).count() == 1;
    let on_page = texts.iter().copied().filter(|(_, top)| *top >= HEADER);
    let on_page = on_page.filter(|(says, _)| once(*says));
    on_page.min_by(|a, b| a.1.total_cmp(&b.1)).expect("words")
}

pub(super) fn place(texts: &[(u64, f32)], says: u64, near: f32) -> Option<f32> {
    let same = texts.iter().filter(|(is, _)| *is == says);
    let same = same.map(|(_, top)| *top);
    same.min_by(|a, b| (a - near).abs().total_cmp(&(b - near).abs()))
}

#[gpui_kit::test]
fn what_one_reads_stays_whatever_comes_above_it(cx: &mut TestAppContext) {
    let stored = || text(&words(0, 40));
    let above = |what: MessageBlockDto| chat(vec![what, stored()]);
    let changes = [
        ("a thought", above(thought())),
        (
            "a line in a text of its own",
            above(text("From the tide desk.")),
        ),
        (
            "a line in the same text",
            chat(vec![text(&format!(
                "From the tide desk.\n\n{}",
                words(0, 40)
            ))]),
        ),
        ("a picture", above(picture())),
        ("two lines less", chat(vec![text(&words(2, 40))])),
        (
            "an earlier line in other words",
            chat(vec![text(&format!(
                "{}{}{}",
                words(0, 4),
                paragraph("Another line, which says a good deal more than the one before it did")
                    .repeat(3),
                words(5, 40)
            ))]),
        ),
    ];
    let mut faults = vec![];
    for (what, copy) in changes {
        for (how, rests) in [("scrolled there", false), ("the page rests", true)] {
            let mut page = Page::open(chat(vec![stored()]), cx);
            page.reads(3, 700.);
            if rests {
                page.transcript.update(page.cx, |t, _| t.keep_place());
            }
            let (says, before) = first(&page.frame());
            let long = page.length();
            page.copy(copy.clone());
            for frame in 0..8 {
                let is = place(&page.frame(), says, before);
                if is.is_none_or(|is| (is - before).abs() > 0.5) {
                    faults.push(format!(
                        "{what}, {how}, frame {frame}: from {before} to {is:?}"
                    ));
                }
            }
            assert!((page.length() - long).abs() > 10., "{what}: it is there");
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// What comes on the page itself grows down: what stands above it stays, and a question
/// at the page's top does.
#[gpui_kit::test]
fn what_comes_on_the_page_grows_down(cx: &mut TestAppContext) {
    let stored = text(&words(0, 40));
    let mut page = Page::open(chat(vec![stored.clone()]), cx);
    page.reads(2, 0.);
    let texts = page.frame();
    let (question, at) = first(&texts);
    let line = texts.iter().filter(|(_, top)| *top > at + 40.);
    let line = line
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .copied()
        .expect("the answer");
    page.copy(chat(vec![picture(), stored]));
    let mut grown = 0.;
    for _ in 0..8 {
        let texts = page.frame();
        assert_eq!(place(&texts, question, at), Some(at));
        grown = place(&texts, line.0, line.1).expect("the answer") - line.1;
    }
    assert!(grown > 200., "by {grown}");
}

/// A page from a tool says its height long after it is there.
#[gpui_kit::test]
fn a_page_that_grows_above_what_one_reads_moves_nothing(cx: &mut TestAppContext) {
    for height in [640., 60.] {
        let mut look = Page::open(chat(vec![page(), text(&words(0, 40))]), cx);
        look.reads(3, 0.);
        let view = (look.transcript).read_with(look.cx, |t, cx| t.embed_views(cx));
        let view = view.first().expect("the page").clone();
        view.update(look.cx, |p, cx| p.opened(None, cx));
        look.frames(5);
        look.reads(3, 900.);
        let (says, before) = first(&look.frame());
        let long = look.length();
        look.cx.update(|window, cx| {
            let says = json!({"type": "height", "height": height}).to_string();
            view.update(cx, |p, cx| p.on_page(says, window, cx))
        });
        for frame in 0..6 {
            let is = place(&look.frame(), says, before);
            assert!(
                is.is_some_and(|is| (is - before).abs() < 0.5),
                "{height} high, frame {frame}: from {before} to {is:?}"
            );
        }
        assert!((look.length() - long).abs() > 100., "it grew");
    }
}

/// The hold takes nothing from who scrolls, also as something comes above.
#[gpui_kit::test]
fn a_page_goes_as_far_as_it_is_scrolled(cx: &mut TestAppContext) {
    let stored = || text(&words(0, 40));
    let mut page = Page::open(chat(vec![stored()]), cx);
    page.reads(3, 1500.);
    let mut texts = page.frame();
    for (step, by) in [-40., -40., 25., 25., 60., -90.].into_iter().enumerate() {
        let (says, before) = first(&texts);
        if step == 3 {
            page.copy(chat(vec![picture(), stored()]));
        }
        page.transcript
            .update(page.cx, |t, cx| t.scroll_by(px(by), cx));
        texts = page.frame();
        let is = place(&texts, says, before - by);
        assert!(
            is.is_some_and(|is| (is - (before - by)).abs() < 0.5),
            "step {step} of {by}: from {before} to {is:?}"
        );
    }
}

/// The page gets narrower, by the window or the side pane, and wide again: the lines break
/// anew, all above the ones read, too. A line with code in it is drawn in pieces, which
/// say something else then. The line with the first word on the page stays, also at the
/// chat's end.
#[gpui_kit::test]
fn what_one_reads_stays_as_the_page_gets_narrower(cx: &mut TestAppContext) {
    // No word is there twice.
    let numbered = |code: bool| -> String {
        let word = |line: usize, n: usize| match n {
            9 if code => format!("`w{line}x{n}`"),
            _ => format!("w{line}x{n}"),
        };
        let line = |line: usize| {
            let words: Vec<_> = (0..24).map(|n| word(line, n)).collect();
            words.join(" ") + "\n\n"
        };
        (0..40).map(line).collect()
    };
    let has = |text: &str, word: &str| text.split_whitespace().any(|one| one == word);
    let mut faults = vec![];
    for (what, md) in [
        ("with code in the lines", numbered(true)),
        ("plain", numbered(false)),
    ] {
        for (whereto, at_end) in [("inside the answer", false), ("at the chat's end", true)] {
            for (how, steps) in [
                ("at once", vec![440.]),
                ("in steps", (1..13).map(|n| 800. - 30. * n as f32).collect()),
            ] {
                let mut page = Page::open(chat(vec![text(&md)]), cx);
                if !at_end {
                    page.reads(3, 1500.);
                }
                let texts = page.texts().into_iter();
                let first = texts
                    .map(|text| (text.text, f32::from(text.bounds.top())))
                    .filter(|(says, top)| says.starts_with('w') && *top >= HEADER)
                    .min_by(|a, b| a.1.total_cmp(&b.1));
                let (says, before) = first.expect("a line");
                let word = says.split_whitespace().next().expect("a word").to_string();
                let is = |page: &mut Page| {
                    let texts = page.texts();
                    let text = texts.iter().find(|text| has(&text.text, &word));
                    text.map(|text| f32::from(text.bounds.top()))
                };
                let back = steps.iter().rev().skip(1).copied().chain([800.]);
                for width in steps.iter().copied().chain(back.collect::<Vec<_>>()) {
                    page.width = width;
                    let now = is(&mut page);
                    if now.is_none_or(|now| (now - before).abs() > 0.5) {
                        faults.push(format!(
                            "{what}, {whereto}, {how}, {width} wide: {word} from {before} to {now:?}"
                        ));
                    }
                }
                if at_end {
                    page.frames(4);
                    let now = is(&mut page);
                    let follows = page.transcript.read_with(page.cx, |t, _| t.follows_end());
                    if now != Some(before) || !follows {
                        faults.push(format!(
                            "{what}, {how}: wide again, from {before} to {now:?}, follows: {follows}"
                        ));
                    }
                }
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// A question that is only a picture has no words to hold. Where the page's top cuts it,
/// the answer below is what is read; whole on the page, it grows down from its place.
#[gpui_kit::test]
fn a_picture_alone_that_grows_above_the_words_read_moves_none(cx: &mut TestAppContext) {
    // The line with the time above it is a text of its row, and off the page before it.
    for (above, cut, has_time) in [
        (40., true, false),
        (40., true, true),
        (90., true, true),
        (0., false, false),
    ] {
        let asked = |height: u32| {
            let mut all = chat(vec![text(&words(0, 40))]);
            all[2].time_line_ms = has_time.then_some(1_790_000_000_000);
            all[2].content.clear();
            all[2].blocks.clear();
            let file = picture_of(300, height);
            all[2].files = vec![serde_json::from_value(file).expect("a file")];
            all
        };
        let mut page = Page::open(asked(60), cx);
        // Once more, as it is higher while it loads.
        page.reads(2, above);
        page.reads(2, above);
        let (says, before) = first(&page.frame());
        page.copy(asked(280));
        let mut now = None;
        for frame in 0..8 {
            now = place(&page.frame(), says, before);
            if cut {
                assert!(
                    now.is_some_and(|now| (now - before).abs() < 0.5),
                    "frame {frame}: from {before} to {now:?}"
                );
            }
        }
        if !cut {
            assert!(now.is_some_and(|now| now > before + 50.), "{now:?}");
            let top = (page.transcript).read_with(page.cx, |t, _| t.list.logical_scroll_top());
            assert_eq!((top.item_ix, top.offset_in_item), (2, px(0.)));
        }
    }
}

/// A chat that is open at its end, with nobody touching: what a newer copy of it brings,
/// or another device, comes below. The button to the end shows then. Where nothing came,
/// the page goes on with its end.
#[gpui_kit::test]
fn a_page_at_the_chats_end_goes_nowhere_by_itself(cx: &mut TestAppContext) {
    let stored = |to: usize| chat(vec![text(&words(0, to))]);
    let turn = |answer: ChatMessageDto| {
        let mut all = stored(12);
        all.extend([message("u3", "user", "And on Europa?"), answer]);
        all
    };
    let mut faults = vec![];
    for (what, live) in [
        ("a longer answer", false),
        ("one turn more", false),
        ("a turn another device began", true),
    ] {
        let mut page = Page::open(stored(12), cx);
        page.copy(stored(12));
        page.frames(5);
        assert!(
            page.transcript.read_with(page.cx, |t, _| t.follows_end()),
            "the same again"
        );
        let (says, before) = first(&page.frame());
        let long = page.length();
        match what {
            "a longer answer" => page.copy(stored(20)),
            _ if live => {
                page.copy(turn(message("a3", "assistant", "")));
                page.store
                    .update(page.cx, |s, cx| s.on_event(&started("a3"), cx));
            }
            _ => page.copy(turn(answer("a3", 14, &[]))),
        }
        for frame in 0..60 {
            if live && frame < 30 {
                let blocks = blocks_event("a3", vec![text(&words(50, 51 + frame / 3))]);
                page.store.update(page.cx, |s, cx| s.on_event(&blocks, cx));
            }
            let is = place(&page.frame(), says, before);
            if is.is_none_or(|is| (is - before).abs() > 0.5) {
                faults.push(format!("{what}, frame {frame}: from {before} to {is:?}"));
                break;
            }
        }
        assert!(page.length() > long + 100., "{what}: it is there");
        if page.cx.debug_bounds("scroll-to-bottom").is_none() {
            faults.push(format!("{what}: no button to the end"));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// The daemon has only the beginning of an answer for a while: a page that rests is at its
/// place again once there is all of it.
#[gpui_kit::test]
fn a_page_that_rests_is_back_once_all_of_the_chat_is(cx: &mut TestAppContext) {
    let stored = || chat(vec![text(&words(0, 40))]);
    let mut page = Page::open(stored(), cx);
    page.reads(3, 1500.);
    page.transcript.update(page.cx, |t, _| t.keep_place());
    let (says, before) = first(&page.frame());
    page.copy(chat(vec![text(&words(0, 8))]));
    page.frames(10);
    let texts = page.frame();
    assert_eq!(place(&texts, says, before), None, "it is gone meanwhile");
    page.copy(stored());
    page.frames(3);
    let is = place(&page.frame(), says, before);
    assert!(
        is.is_some_and(|is| (is - before).abs() < 0.5),
        "from {before} to {is:?}"
    );
}

/// The chat can be read before the page is drawn for the first time, and that learns only
/// then how high the header is. No row has been measured yet.
#[gpui_kit::test]
fn a_chat_read_before_the_first_frame_is_where_it_was_left(cx: &mut TestAppContext) {
    let mut page = Page::open(chat(vec![text(&words(0, 40))]), cx);
    let mut faults = vec![];
    for (ix, offset) in [(1, 300.), (3, 900.)] {
        for (read_first, still) in [(true, true), (true, false), (false, true), (false, false)] {
            page.cx.update(|_, cx| cx.set_reduce_motion(still));
            page.reads(ix, offset);
            let (says, before) = first(&page.frame());
            let (left, host) = (page.transcript).read_with(page.cx, |t, cx| {
                (t.place(cx).expect("a place"), t.host.clone())
            });
            let store = page.store.clone();
            page.transcript = page.cx.new(|cx| Transcript::new(store, host, cx));
            page.transcript.update(page.cx, |t, cx| {
                t.come_back(left);
                t.composer_room().set(ROOM);
                if read_first {
                    t.sync(cx);
                    assert!(t.list.item_count() > 0, "the premise");
                    t.set_top_inset(HEADER, cx);
                } else {
                    t.set_top_inset(HEADER, cx);
                    t.sync(cx);
                }
            });
            // Its words come a frame after its rows.
            page.frames(3);
            for frame in 0..30 {
                let is = place(&page.frame(), says, before);
                if is.is_none_or(|is| (is - before).abs() > 1.) {
                    faults.push(format!(
                        "row {ix}, read first {read_first}, still {still}, frame {frame}: \
                         from {before} to {is:?}"
                    ));
                    break;
                }
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

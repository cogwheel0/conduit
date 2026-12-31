//! A code card scrolled sideways keeps its place while its code grows (a
//! block still streaming in): its state goes by the block's place in its
//! message, not by its length.

use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
use conduit_components::views::code_marks::{CodeMarks, Place};
use conduit_components::views::markdown::CodeBlock;
use gpui_kit::prelude::*;
use gpui_kit::{
    Context, Entity, Modifiers, ScrollDelta, ScrollEvent, TestAppContext, VisualTestContext,
    Window, div, point, px,
};

struct Card(String);

impl Render for Card {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().w(px(300.)).child(
            CodeBlock::new(self.0.clone())
                .lang(Some("rust".into()))
                .fold_key("a1-0"),
        )
    }
}

/// Draws `card`, the window's root view (so its state carries from frame
/// to frame), with `code` in it.
fn draw(card: &Entity<Card>, code: &str, cx: &mut VisualTestContext) {
    card.update(cx, |c, cx| {
        c.0 = code.to_string();
        cx.notify();
    });
    cx.update(|window, cx| window.draw(cx).clear(cx));
}

fn text_left(cx: &mut VisualTestContext) -> f32 {
    f32::from(
        cx.debug_bounds("code-card-text")
            .expect("the code is drawn")
            .origin
            .x,
    )
}

#[gpui_kit::test]
fn a_growing_code_block_keeps_its_sideways_scroll(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        install(
            ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
    });
    let (card, cx) = cx.add_window_view(|_, _| Card(String::new()));
    let line = format!("let tide = \"{}\";", "high-water-".repeat(20));
    draw(&card, &line, cx);
    let at_rest = text_left(cx);

    cx.simulate_mouse_move(point(px(150.), px(50.)), None, Modifiers::default());
    draw(&card, &line, cx);
    cx.simulate_event(ScrollEvent {
        position: point(px(150.), px(50.)),
        delta: ScrollDelta::Pixels(point(px(-120.), px(0.))),
        ..Default::default()
    });
    draw(&card, &line, cx);
    draw(&card, &line, cx);
    let scrolled = text_left(cx);
    assert!(
        scrolled < at_rest - 50.,
        "not scrolled: {scrolled} from {at_rest}"
    );

    // More code streams in.
    draw(&card, &format!("{line}\nlet ebb = 1;"), cx);
    assert_eq!(text_left(cx), scrolled, "the scroll went back");
}

/// Wider than the card, the code body is a scroll view the keyboard
/// reaches after the head's buttons: → steps sideways, End and Home go to
/// the ends. Arrows sent while it is not focused move nothing.
#[gpui_kit::test]
fn a_wide_code_block_scrolls_from_the_keyboard(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        install(
            ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
        cx.set_global(conduit_components::views::focus::KeyboardAccess { all_controls: true });
    });
    let (card, cx) = cx.add_window_view(|_, _| Card(String::new()));
    let line = format!("let tide = \"{}\";", "high-water-".repeat(20));
    draw(&card, &line, cx);
    draw(&card, &line, cx);
    let at_rest = text_left(cx);

    // Not focused: the arrow is the transcript's, not the block's.
    cx.simulate_keystrokes("right");
    draw(&card, &line, cx);
    assert_eq!(text_left(cx), at_rest, "moved while not focused");

    // Tab, as the window's key view loop moves it: Fold, Copy, the body
    // (tests have no Tab binding, so focus moves as it would).
    cx.simulate_keystrokes("tab");
    for _ in 0..3 {
        cx.update(|window, cx| window.focus_next(cx));
        draw(&card, &line, cx);
    }
    cx.simulate_keystrokes("right");
    draw(&card, &line, cx);
    assert_eq!(
        text_left(cx),
        at_rest - conduit_components::views::markdown::CODE_SCROLL_STEP
    );
    cx.simulate_keystrokes("end");
    draw(&card, &line, cx);
    let end = text_left(cx);
    let body = cx.debug_bounds("code-card-body").expect("the body");
    let text = cx.debug_bounds("code-card-text").expect("the code");
    // The line's tail in view, inside the body's padding.
    let (tail, edge) = (f32::from(text.right()), f32::from(body.right()));
    assert!(
        tail <= edge - 12. && tail >= edge - 30.,
        "End leaves the line's tail at {tail}, the body's edge at {edge}"
    );
    assert!(end < at_rest);
    cx.simulate_keystrokes("home");
    draw(&card, &line, cx);
    assert_eq!(text_left(cx), at_rest);
}

#[test]
fn the_scroll_steps_stop_at_the_ends() {
    use conduit_components::views::markdown::code_scroll_step;
    assert_eq!(code_scroll_step("right", -380., 400.), Some(-400.));
    assert_eq!(code_scroll_step("left", -20., 400.), Some(0.));
    assert_eq!(code_scroll_step("end", 0., 400.), Some(-400.));
    assert_eq!(code_scroll_step("up", 0., 400.), None);
}

/// A card with a mark to show, `collapsed` until it is opened.
#[derive(Default)]
struct Marked {
    code: String,
    marks: CodeMarks,
    collapsed: bool,
}

impl Render for Marked {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().w(px(300.)).child(
            CodeBlock::new(self.code.clone())
                .lang(Some("rust".into()))
                .collapsed(self.collapsed)
                .marks(self.marks.clone())
                .fold_key("a1-0"),
        )
    }
}

fn marked<'a>(
    code: &str,
    collapsed: bool,
    cx: &'a mut TestAppContext,
) -> (Entity<Marked>, &'a mut VisualTestContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        install(
            ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
    });
    let card = Marked {
        code: code.into(),
        collapsed,
        ..Default::default()
    };
    cx.add_window_view(|_, _| card)
}

/// Marks `word` in the code, and shows it if there is a `place` to say.
fn mark(card: &Entity<Marked>, word: &str, place: Option<&Place>, cx: &mut VisualTestContext) {
    card.update(cx, |card, cx| {
        let at = card.code.find(word).expect(word);
        let range = at..at + word.len();
        card.marks = CodeMarks {
            fills: vec![(range.clone(), gpui_kit::black())],
            show: place.map(|place| (range, place.clone())),
        };
        cx.notify();
    });
    for _ in 0..3 {
        cx.update(|window, cx| window.draw(cx).clear(cx));
    }
}

/// A mark far to the right is brought into view, and one back at the start; after
/// that the block stays where the reader moves it.
#[gpui_kit::test]
fn a_mark_in_a_wide_line_is_scrolled_to(cx: &mut TestAppContext) {
    let code = format!(
        "let ebb = 1;\nlet tide = \"{}mooring\";",
        "high-water-".repeat(20)
    );
    let (card, cx) = marked(&code, false, cx);
    mark(&card, "mooring", None, cx);
    let at_rest = text_left(cx);
    let place = Place::default();
    let shown = |word: &str, cx: &mut VisualTestContext| {
        mark(&card, word, Some(&place), cx);
        let (at, body) = (
            place.get().expect(word),
            cx.debug_bounds("code-card-body").unwrap(),
        );
        assert!(at.size.width > px(10.), "{word}: {at:?}");
        assert!(
            at.left() >= body.left() && at.right() <= body.right(),
            "{word}: {at:?}"
        );
        text_left(cx)
    };
    let far = shown("mooring", cx);
    let back = shown("ebb", cx);
    assert!(far < back - 50., "{far}, then {back}");
    shown("mooring", cx);
    mark(&card, "mooring", None, cx);
    cx.simulate_mouse_move(point(px(150.), px(50.)), None, Modifiers::default());
    cx.simulate_event(ScrollEvent {
        position: point(px(150.), px(50.)),
        delta: ScrollDelta::Pixels(point(px(5_000.), px(0.))),
        ..Default::default()
    });
    mark(&card, "mooring", None, cx);
    assert_eq!(text_left(cx), at_rest, "pulled to the mark again");
}

/// A folded block opens for the mark that is shown, not for others, and stays open.
#[gpui_kit::test]
fn a_folded_block_opens_for_its_mark(cx: &mut TestAppContext) {
    let (card, cx) = marked("let mooring = 1;", true, cx);
    let place = Place::default();
    for (place, open) in [(None, false), (Some(&place), true), (None, true)] {
        mark(&card, "mooring", place, cx);
        assert_eq!(cx.debug_bounds("code-card-body").is_some(), open);
    }
}

/// Copy gives the code, whatever is marked in it.
#[gpui_kit::test]
fn copy_gives_the_code_alone(cx: &mut TestAppContext) {
    let code = "let mooring = 1;\nlet ebb = 2;\n";
    let (card, cx) = marked(code, false, cx);
    mark(&card, "mooring", None, cx);
    let head = cx.debug_bounds("code-card").expect("the card");
    cx.simulate_click(
        point(head.right() - px(18.), head.top() + px(18.)),
        Modifiers::default(),
    );
    let copied = cx.read_from_clipboard().and_then(|item| item.text());
    assert_eq!(copied.as_deref(), Some(code));
}

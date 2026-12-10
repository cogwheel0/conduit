//! A code card scrolled sideways keeps its place while its code grows (a
//! block still streaming in): its state goes by the block's place in its
//! message, not by its length.

use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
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

//! What takes the keyboard from the message box and then goes gives it back.

use conduit_components::views::focus::KeyboardAccess;

use super::*;

fn draw(cx: &mut VisualTestContext) {
    cx.update(|window, cx| window.draw(cx).clear(cx));
    cx.run_until_parked();
    cx.update(|window, cx| window.draw(cx).clear(cx));
}

/// Stop, with or without macOS's Full Keyboard Access, which decides whether
/// a click leaves the keyboard where it was.
fn typed_after_stop(all_controls: bool, cx: &mut TestAppContext) {
    let (view, cx, seen) = composer(cx);
    // A window in the back has no focus to tell of.
    cx.update(|window, _| window.activate_window());
    cx.update(|_, cx| cx.set_global(KeyboardAccess { all_controls }));
    view.update(cx, |c, cx| {
        c.streaming = true;
        cx.notify();
    });
    draw(cx);
    let stop = cx.debug_bounds("composer-stop").expect("Stop is offered");
    cx.simulate_click(stop.center(), gpui_kit::Modifiers::none());
    draw(cx);
    assert_eq!(*seen.borrow(), vec![ChatComposerEvent::Stop]);
    view.update(cx, |c, cx| {
        c.streaming = false;
        cx.notify();
    });
    draw(cx);
    cx.simulate_input("And the north side?");
    assert_eq!(
        view.read_with(cx, |c, cx| c.text(cx)),
        "And the north side?"
    );
}

/// A second click meant for Send lands on Stop, which has just come there; a
/// key's press on it stops at once, and every message sent starts that anew.
/// Stop for an answer that ran when the chat came up takes a click at once.
#[gpui_kit::test]
fn a_click_as_stop_takes_sends_place_is_not_a_stop(cx: &mut TestAppContext) {
    use super::super::round_button::STOP_TAKES_SENDS_PLACE;
    let shared = crate::shared_cases::file("chat_page/stop_and_ask_again.json");
    assert_eq!(
        STOP_TAKES_SENDS_PLACE.as_millis() as u64,
        shared["stopTakesSendsPlaceMs"].as_u64().unwrap()
    );
    let (view, cx, seen) = composer(cx);
    let wait = |ms: u64, cx: &mut VisualTestContext| {
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(ms));
    };
    let answers = |on: bool, cx: &mut VisualTestContext| {
        view.update(cx, |c, cx| {
            c.streaming = on;
            cx.notify();
        });
        draw(cx);
    };
    let click = |cx: &mut VisualTestContext| {
        let stop = cx.debug_bounds("composer-stop").expect("Stop is offered");
        cx.simulate_click(stop.center(), gpui_kit::Modifiers::none());
    };
    for _ in 0..2 {
        cx.simulate_input("Which glaze?");
        cx.simulate_keystrokes("enter");
        assert!(
            matches!(seen.take()[..], [ChatComposerEvent::Submit { .. }]),
            "the message went out"
        );
        view.update(cx, |c, _| c.went_out());
        answers(true, cx);
        click(cx);
        wait(490, cx);
        draw(cx);
        click(cx);
        assert!(seen.borrow().is_empty(), "a click meant for Send stopped");
        view.update(cx, |c, cx| {
            c.stop_pressed(&gpui_kit::ClickEvent::default(), cx)
        });
        assert_eq!(seen.take(), vec![ChatComposerEvent::Stop], "a key's press");
        wait(10, cx);
        click(cx);
        assert_eq!(seen.take(), vec![ChatComposerEvent::Stop]);
        answers(false, cx);
    }
    answers(true, cx);
    click(cx);
    assert_eq!(seen.take(), vec![ChatComposerEvent::Stop], "it ran already");
}

#[gpui_kit::test]
fn a_click_on_stop_leaves_the_keyboard_in_the_message_box(cx: &mut TestAppContext) {
    typed_after_stop(false, cx);
}

#[gpui_kit::test]
fn so_it_does_with_full_keyboard_access(cx: &mut TestAppContext) {
    typed_after_stop(true, cx);
}

#[gpui_kit::test]
fn a_control_that_goes_under_the_keyboard_hands_it_to_the_message_box(cx: &mut TestAppContext) {
    let (view, cx, seen) = composer(cx);
    // A window in the back has no focus to tell of.
    cx.update(|window, _| window.activate_window());
    view.update(cx, |c, cx| {
        c.streaming = true;
        cx.notify();
    });
    draw(cx);
    // Tab goes on until Stop has the keyboard, and Space presses it.
    for _ in 0..12 {
        cx.update(|window, cx| window.focus_next(cx));
        draw(cx);
        cx.simulate_keystrokes("space");
        cx.simulate_event(gpui_kit::KeyUpEvent {
            keystroke: gpui_kit::Keystroke::parse("space").unwrap(),
        });
        if seen.borrow().contains(&ChatComposerEvent::Stop) {
            break;
        }
    }
    assert!(
        seen.borrow().contains(&ChatComposerEvent::Stop),
        "Tab never reached Stop"
    );
    let before = view.read_with(cx, |c, cx| c.text(cx));
    view.update(cx, |c, cx| {
        c.streaming = false;
        cx.notify();
    });
    draw(cx);
    cx.simulate_input("And the north side?");
    let typed = view.read_with(cx, |c, cx| c.text(cx));
    assert_eq!(typed, format!("{before}And the north side?"));
}

//! The message box behind an answer that only waits to be sent.

use super::*;

/// Behind an answer that only waits to be sent there is nothing to stop:
/// Send stands there, dimmed until there are words to queue, and never a
/// call. Nothing is sent beside the answer where the queue is not offered.
#[gpui_kit::test]
fn a_waiting_answer_leaves_send_to_queue_with(cx: &mut TestAppContext) {
    let (view, cx, seen) = composer(cx);
    cx.update(|_, cx| {
        view.update(cx, |c, _| {
            (c.streaming, c.waits, c.call_offer, c.call_ready) = (true, true, true, true);
        })
    });
    let state = |cx: &mut gpui_kit::VisualTestContext| {
        view.read_with(cx, |c, cx| (c.round_button(cx), c.send_offered(cx)))
    };
    assert_eq!(state(cx), (RoundButton::Send, false));
    cx.simulate_input("And the south side?");
    assert_eq!(state(cx), (RoundButton::Send, false), "no queue offered");
    cx.simulate_keystrokes("enter");
    assert!(seen.borrow().is_empty(), "sent beside the waiting answer");
    view.update(cx, |c, _| c.queue_offer = true);
    assert_eq!(state(cx), (RoundButton::Send, true));
    cx.simulate_keystrokes("enter");
    assert!(matches!(
        seen.borrow().as_slice(),
        [ChatComposerEvent::Queue { .. }]
    ));
    // It goes out: Stop, whatever is typed.
    view.update(cx, |c, _| c.waits = false);
    assert_eq!(state(cx).0, RoundButton::Stop);
    cx.simulate_input("And the west side?");
    assert_eq!(state(cx).0, RoundButton::Stop);
}

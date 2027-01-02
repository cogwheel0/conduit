//! The menu of words selected in an answer.

use gpui_kit::{Modifiers, MouseButton, MouseDownEvent, MouseUpEvent, point};

use super::*;
use crate::actions::{AskConduit, CopySelection};

/// Both of its picks act on the panel, not on the main window.
#[gpui_kit::test]
fn an_answers_selected_words_are_copied_and_asked_about_here(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": "chat-q", "title": "Quick", "updatedAtMs": 1},
            "messages": [
                {"id": "u1", "role": "user", "content": "When is low tide?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "Noon.", "timestampMs": 2,
                 "blocks": [{"kind": "text", "markdown": "Noon."}]},
            ],
        }}))
    });
    vcx.update(|window, cx| {
        crate::views::chat_pane::register_actions(cx);
        window.activate_window();
    });
    view.update_in(vcx, |v, window, cx| {
        v.set_shown(true, cx);
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();

    let text = vcx.debug_bounds("answer-text-a1").expect("the answer");
    let position = point(text.left() + px(8.), text.top() + px(8.));
    for (button, click_count) in [
        (MouseButton::Left, 1),
        (MouseButton::Left, 2),
        (MouseButton::Right, 1),
    ] {
        vcx.simulate_event(MouseDownEvent {
            position,
            button,
            modifiers: Modifiers::default(),
            click_count,
            first_mouse: false,
        });
        vcx.simulate_event(MouseUpEvent {
            position,
            button,
            modifiers: Modifiers::default(),
            click_count,
        });
    }
    let selected = view.read_with(vcx, |v, cx| {
        v.shown_transcript()
            .and_then(|t| t.read(cx).selected_reply_text(cx))
    });
    assert_eq!(selected.as_deref(), Some("Noon"));
    assert!(vcx.update(|window, cx| window.is_action_available(&AskConduit, cx)));

    // What AppKit answers with, once the menu it drew is picked from. The clipboard is
    // the test platform's.
    vcx.dispatch_action(CopySelection);
    let copied = vcx.read_from_clipboard().and_then(|c| c.text());
    assert_eq!(copied.as_deref(), Some("Noon"));
    vcx.dispatch_action(AskConduit);
    vcx.run_until_parked();
    let box_says = view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx));
    assert!(box_says.contains("Noon"), "{box_says:?}");
}

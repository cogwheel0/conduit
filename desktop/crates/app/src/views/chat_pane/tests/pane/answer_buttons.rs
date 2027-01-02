//! The buttons under a question Hermes asks in its answer.

use gpui_kit::px;
use serde_json::json;

use super::*;

fn asks(question: serde_json::Value, more: &[serde_json::Value]) -> conduit_protocol::ChatResult {
    let mut messages = vec![
        json!({"id": "u1", "role": "user", "content": "When do we sail?", "timestampMs": 1}),
        json!({"id": "a1", "role": "assistant", "content": "Which tide?", "timestampMs": 2,
            "model": "k", "blocks": [{"kind": "text", "markdown": "Which tide?"}],
            "answer": {"canRegenerate": false, "footerActions": [], "question": question}}),
    ];
    messages.extend_from_slice(more);
    chat_a(json!(messages))
}

fn draw(vcx: &mut VisualTestContext) {
    for _ in 0..8 {
        vcx.run_until_parked();
        vcx.executor()
            .advance_clock(std::time::Duration::from_millis(100));
        vcx.update(|window, cx| {
            window.refresh();
            window.draw(cx).clear(cx)
        });
    }
}

/// A press sends the answer's words, once, however often it comes before the
/// chat is drawn again; then the question is answered.
#[gpui_kit::test]
fn an_answer_is_pressed_once(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(asks(json!({"options": ["High", "Low"]}), &[]));
    stores.navigation.update(vcx, |n, cx| n.open("a", cx));
    draw(vcx);
    assert!(vcx.debug_bounds("answer-a1-0-button").is_some());
    let low = vcx.debug_bounds("answer-a1-1-button").expect("Low");
    assert!(low.size.height > px(0.));
    let sending = daemon.hold::<methods::TurnsSend>();
    for _ in 0..2 {
        vcx.simulate_click(low.center(), gpui_kit::Modifiers::none());
    }
    vcx.run_until_parked();
    sending.release();
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Low");
}

/// Until the chat's own list of models is there, no message can go: the buttons rest, and a
/// click leaves the message box as it is, with the keyboard in it.
#[gpui_kit::test]
fn the_buttons_rest_until_a_message_can_go(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(asks(json!({"options": ["High", "Low"]}), &[]));
    stores.navigation.update(vcx, |n, cx| n.open("a", cx));
    draw(vcx);
    let listing = daemon.hold::<methods::ModelsList>();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    draw(vcx);
    vcx.update(|window, _| window.activate_window());
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    draw(vcx);
    // What the message box has once the button was clicked and something typed.
    let press = |vcx: &mut VisualTestContext| {
        let low = vcx.debug_bounds("answer-a1-1-button").expect("Low");
        vcx.simulate_click(low.center(), gpui_kit::Modifiers::none());
        draw(vcx);
        vcx.simulate_input("?");
        pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
    };
    assert_eq!(press(vcx), "?");
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());

    listing.release();
    draw(vcx);
    assert_eq!(press(vcx), "??");
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Low");
}

/// Pressed with Space, a button goes with its press: the keyboard is in the message box
/// then. It stays there where the message is refused, and the buttons are there again.
#[gpui_kit::test]
fn the_message_box_has_the_keyboard_after_space(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(asks(json!({"options": ["High", "Low"]}), &[]));
    daemon.on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("server.error", "no")));
    stores.navigation.update(vcx, |n, cx| n.open("a", cx));
    vcx.update(|window, cx| {
        window.activate_window();
        cx.set_global(conduit_components::views::focus::KeyboardAccess { all_controls: true });
    });
    draw(vcx);
    let low = vcx
        .debug_bounds("answer-a1-1-button")
        .expect("Low")
        .center();
    let on_it = (0..60).any(|_| {
        vcx.update(|window, cx| window.focus_next(cx));
        draw(vcx);
        (vcx.debug_bounds("focus-ring")).is_some_and(|ring| ring.contains(&low))
    });
    assert!(on_it, "Tab never reached it");
    let sending = daemon.hold::<methods::TurnsSend>();
    vcx.simulate_keystrokes("space");
    vcx.simulate_event(gpui_kit::KeyUpEvent {
        keystroke: gpui_kit::Keystroke::parse("space").unwrap(),
    });
    draw(vcx);
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
    assert!(vcx.debug_bounds("answer-a1-1-button").is_none());
    let types = |words: &str, vcx: &mut VisualTestContext| {
        vcx.simulate_input(words);
        pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
    };
    assert_eq!(types("Which", vcx), "Which");
    sending.release();
    draw(vcx);
    assert!(vcx.debug_bounds("answer-a1-1-button").is_some(), "refused");
    assert_eq!(types(" one?", vcx), "Which one?");
}

/// Yes and No without options; none under an answer that a message follows, nor
/// while one waits in the queue.
#[gpui_kit::test]
fn only_an_open_question_has_buttons(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let yes_or_no = json!({"options": [], "danger": true});
    daemon.returns::<methods::ChatsGet>(asks(yes_or_no, &[]));
    stores.navigation.update(vcx, |n, cx| n.open("a", cx));
    draw(vcx);
    let shown = |vcx: &mut VisualTestContext| {
        (0..3)
            .filter(|i| match i {
                0 => vcx.debug_bounds("answer-a1-0-button").is_some(),
                1 => vcx.debug_bounds("answer-a1-1-button").is_some(),
                _ => vcx.debug_bounds("answer-a1-2-button").is_some(),
            })
            .count()
    };
    assert_eq!(shown(vcx), 2);

    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let queue = |drafts: serde_json::Value, vcx: &mut VisualTestContext| {
        store.update(vcx, |s, cx| {
            s.queue.drafts = serde_json::from_value(drafts).unwrap();
            cx.notify();
        });
        draw(vcx);
    };
    queue(json!([{"id": "d1", "text": "Neither"}]), vcx);
    assert_eq!(shown(vcx), 0);
    queue(json!([]), vcx);
    assert_eq!(shown(vcx), 2);

    // So does one that waits at the gateway of a Hermes chat.
    let at_gateway = |turns: serde_json::Value, vcx: &mut VisualTestContext| {
        let work: conduit_protocol::HermesWork = serde_json::from_value(json!({
            "chatId": "a", "loaded": true, "queueListed": true, "queue": turns,
        }))
        .unwrap();
        store.update(vcx, |s, cx| {
            s.hermes.update(cx, |h, cx| {
                h.on_event(&conduit_protocol::Event::HermesWorkChanged(work), cx)
            });
        });
        draw(vcx);
    };
    at_gateway(
        json!([{"id": "q1", "text": "Neither", "editable": true}]),
        vcx,
    );
    assert_eq!(shown(vcx), 0);
    at_gateway(json!([]), vcx);
    assert_eq!(shown(vcx), 2);

    // The daemon names none any more, once the answer isn't the last message.
    daemon.returns::<methods::ChatsGet>(asks(
        json!(null),
        &[json!({"id": "u2", "role": "user", "content": "Yes", "timestampMs": 3})],
    ));
    store.update(vcx, |s, cx| s.fetch(cx));
    draw(vcx);
    assert_eq!(shown(vcx), 0);
}

//! The buttons under a question Hermes asks, in Quick Ask.

use serde_json::json;

use super::*;

/// A chat whose last answer asks.
fn asks() -> serde_json::Value {
    json!({"chat": {
        "summary": {"id": "a", "title": "Tides", "updatedAtMs": 1, "pinned": false,
            "archived": false, "tags": [], "shared": false, "readOnly": false},
        "messages": [
            {"id": "u1", "role": "user", "content": "When do we sail?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Which tide?", "timestampMs": 2,
                "model": "k", "blocks": [{"kind": "text", "markdown": "Which tide?"}],
                "answer": {"canRegenerate": false, "footerActions": [],
                    "question": {"options": ["High", "Low"]}}},
        ],
        "readOnly": false,
    }})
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

/// Pressed with Space, a button goes with its press: the keyboard is in the message box
/// then. It stays there where the message is refused, and the buttons are there again.
#[gpui_kit::test]
fn the_message_box_has_the_keyboard_after_space(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| Ok(asks()));
    daemon.on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("server.error", "no")));
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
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
        view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx))
    };
    assert_eq!(types("Which", vcx), "Which");
    sending.release();
    draw(vcx);
    assert!(vcx.debug_bounds("answer-a1-1-button").is_some(), "refused");
    assert_eq!(types(" one?", vcx), "Which one?");
}

/// As in the main window, they rest until the chat's own list of models is there, and a
/// click leaves the message box as it is, with the keyboard in it.
#[gpui_kit::test]
fn the_buttons_rest_until_a_message_can_go(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| Ok(asks()));
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    draw(vcx);
    let listing = daemon.hold::<methods::ModelsList>();
    view.update(vcx, |v, cx| {
        v.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    draw(vcx);
    vcx.update(|window, _| window.activate_window());
    view.update_in(vcx, |v, window, cx| v.focus_composer(window, cx));
    draw(vcx);
    // What the message box has once the button was clicked and something typed.
    let press = |vcx: &mut VisualTestContext| {
        let low = vcx.debug_bounds("answer-a1-1-button").expect("Low");
        vcx.simulate_click(low.center(), gpui_kit::Modifiers::none());
        draw(vcx);
        vcx.simulate_input("?");
        view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx))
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

/// Several answers are ticked and go together: in the order they were asked in, a line
/// each, once. Send rests until one is, and the message box keeps its words.
#[gpui_kit::test]
fn several_answers_go_together(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        let mut chat = asks();
        chat["chat"]["messages"][1]["answer"]["question"] =
            json!({"options": ["High", "Low, late", "Neap"], "several": true});
        Ok(chat)
    });
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    draw(vcx);
    vcx.update(|window, _| window.activate_window());
    view.update_in(vcx, |v, window, cx| v.focus_composer(window, cx));
    draw(vcx);
    vcx.simulate_input("And?");
    let press = |what: &'static str, vcx: &mut VisualTestContext| {
        let at = vcx.debug_bounds(what).expect(what).center();
        vcx.simulate_click(at, gpui_kit::Modifiers::none());
        draw(vcx);
    };
    let sent = || daemon.calls::<methods::TurnsSend>();
    press("answer-a1-send-button", vcx);
    // Ticked and taken back, it is none.
    press("choose-a1-0", vcx);
    press("choose-a1-0", vcx);
    press("answer-a1-send-button", vcx);
    assert!(sent().is_empty());
    press("choose-a1-2", vcx);
    press("choose-a1-1", vcx);
    let held = daemon.hold::<methods::TurnsSend>();
    press("answer-a1-send-button", vcx);
    assert!(vcx.debug_bounds("choose-a1-0").is_none(), "answered");
    held.release();
    draw(vcx);
    assert_eq!(sent().len(), 1);
    assert_eq!(sent()[0]["text"], "Low, late\nNeap");
    let words = view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx));
    assert_eq!(words, "And?");
}

/// What was ticked belongs to its question. Regenerated, the answer keeps its id and asks
/// something else: nothing of that is ticked, also where an answer is offered again.
#[gpui_kit::test]
fn another_question_has_nothing_ticked(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    let asks = |title: &str, options: [&str; 2]| {
        let mut chat = asks();
        let answer = &mut chat["chat"]["messages"][1];
        answer["content"] = json!(title);
        answer["blocks"][0]["markdown"] = json!(title);
        answer["answer"]["question"] = json!({"options": options, "several": true});
        chat
    };
    let first = asks("Which tides?", ["High", "Low"]);
    daemon.on::<methods::ChatsGet>({
        let first = first.clone();
        move |_| Ok(first.clone())
    });
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    draw(vcx);
    let press = |what: &'static str, vcx: &mut VisualTestContext| {
        let at = vcx.debug_bounds(what).expect(what).center();
        vcx.simulate_click(at, gpui_kit::Modifiers::none());
        draw(vcx);
    };
    let read = |chat: serde_json::Value, vcx: &mut VisualTestContext| {
        daemon.on::<methods::ChatsGet>(move |_| Ok(chat.clone()));
        let store = view.read_with(vcx, |v, _| v.chat.as_ref().unwrap().store.clone());
        store.update(vcx, |s, cx| s.fetch(cx));
        draw(vcx);
    };
    let sent = || daemon.calls::<methods::TurnsSend>();
    press("choose-a1-0", vcx);
    for (title, options) in [
        ("And then?", ["Low", "Ebb"]),
        ("And then?", ["High", "Ebb"]),
        ("Which of them again?", ["High", "Low"]),
    ] {
        read(asks(title, options), vcx);
        press("answer-a1-send-button", vcx);
        assert!(sent().is_empty(), "{title} {options:?}");
    }
    // The same question, read again, has its ticks still.
    read(first, vcx);
    press("answer-a1-send-button", vcx);
    assert_eq!(sent().len(), 1);
    assert_eq!(sent()[0]["text"], "High");
}

/// Tab reaches the rows and Send, and Space ticks and sends.
#[gpui_kit::test]
fn several_answers_are_chosen_by_keyboard(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        let mut chat = asks();
        chat["chat"]["messages"][1]["answer"]["question"] =
            json!({"options": ["High", "Low", "Neap"], "several": true});
        Ok(chat)
    });
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    vcx.update(|window, cx| {
        window.activate_window();
        cx.set_global(conduit_components::views::focus::KeyboardAccess { all_controls: true });
    });
    draw(vcx);
    for what in ["choose-a1-1", "choose-a1-2", "answer-a1-send-button"] {
        let at = vcx.debug_bounds(what).expect(what).center();
        let on_it = (0..60).any(|_| {
            vcx.update(|window, cx| window.focus_next(cx));
            draw(vcx);
            (vcx.debug_bounds("focus-ring")).is_some_and(|ring| ring.contains(&at))
        });
        assert!(on_it, "Tab never reached {what}");
        vcx.simulate_keystrokes("space");
        vcx.simulate_event(gpui_kit::KeyUpEvent {
            keystroke: gpui_kit::Keystroke::parse("space").unwrap(),
        });
        draw(vcx);
    }
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Low\nNeap");
}

/// The longest answer that is offered is whole in a narrow window: on more lines, none of
/// them past its edge.
#[gpui_kit::test]
fn a_long_answer_wraps_in_its_row(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        let mut chat = asks();
        let long = "as late as the boat can wait ".repeat(3);
        chat["chat"]["messages"][1]["answer"]["question"] =
            json!({"options": ["Low", long.trim()], "several": true});
        Ok(chat)
    });
    vcx.simulate_resize(gpui_kit::size(px(320.), px(480.)));
    view.update_in(vcx, |v, window, cx| v.open_chat("a".into(), window, cx));
    draw(vcx);
    let row = |what: &'static str, vcx: &mut VisualTestContext| vcx.debug_bounds(what).expect(what);
    let (short, long) = (row("choose-a1-0", vcx), row("choose-a1-1", vcx));
    assert!(long.right() <= px(320.), "{long:?}");
    assert!(long.size.height > short.size.height, "{long:?}");
}

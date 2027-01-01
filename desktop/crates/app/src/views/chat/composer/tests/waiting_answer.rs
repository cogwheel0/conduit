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

/// An answer of another device's that is only told of has its Stop, in the place of Send
/// and of a call; words that are typed keep their Send.
#[gpui_kit::test]
fn an_answer_only_told_of_leaves_send_to_words(cx: &mut TestAppContext) {
    let (view, cx, seen) = composer(cx);
    view.update(cx, |c, _| {
        (c.told, c.call_offer, c.call_ready) = (true, true, true)
    });
    let button =
        |cx: &mut gpui_kit::VisualTestContext| view.read_with(cx, |c, cx| c.round_button(cx));
    assert_eq!(button(cx), RoundButton::Stop);
    cx.simulate_input("And the south side?");
    assert_eq!(button(cx), RoundButton::Send);
    cx.simulate_keystrokes("enter");
    assert!(matches!(
        seen.borrow().as_slice(),
        [ChatComposerEvent::Submit { .. }]
    ));
}

const FILES: &str = "only words are queued, once their files are uploaded";

/// The core's shared cases (`chat_page/busy_composer.json`) against what the
/// message box offers here. The facts come as the pane gives them
/// (`ChatStore::is_streaming`, `answer_waits` and `queue_offered`).
#[gpui_kit::test]
fn the_cores_shared_busy_cases(cx: &mut TestAppContext) {
    use crate::shared_cases::{cases, same, verdict};
    use crate::stores::composer::{Attachment, UploadState};

    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ComposerOptions>(
        serde_json::from_value(
            serde_json::json!({"attachmentRoute": {"destination": "openWebUi"}}),
        )
        .unwrap(),
    );
    let (view, cx, _) = composer_on(daemon, cx);
    let mut results = vec![];
    for case in cases("chat_page/busy_composer.json") {
        let f = case.take(&["facts", "inputs", "expected"]);
        let (facts, inputs, expected) = (&f["facts"], &f["inputs"], &f["expected"]);
        let on = |v: &serde_json::Value, key: &str| v[key].as_bool().unwrap_or(false);
        let answering = on(facts, "answering");
        cx.update(|window, cx| {
            view.update(cx, |c, cx| {
                c.streaming = answering;
                c.waits = answering && !on(facts, "stop");
                c.queue_offer = on(facts, "queue");
                (c.call_offer, c.call_ready) = (on(inputs, "voiceCall"), true);
                let mut files = vec![];
                if on(inputs, "files") {
                    let mut file = Attachment::uploaded_for_test(0, "map.pdf", "file-map");
                    if on(inputs, "uploading") {
                        file.state = UploadState::Uploading { sent: 1, total: 3 };
                    }
                    files.push(file);
                }
                c.composer.update(cx, |s, cx| {
                    s.options.steer = facts["hermes"] == "steer";
                    let own = on(inputs, "ownModels").then(owl);
                    s.set_mention(own, cx);
                    s.attachments.clear();
                    s.adopt_attachments(files, cx);
                });
                let words = if on(inputs, "typed") {
                    "And the south side?"
                } else {
                    ""
                };
                c.set_text(words, window, cx);
            })
        });
        let got = view.read_with(cx, |c, cx| {
            let (button, busy) = (c.round_button(cx), c.busy_action(cx));
            (
                button == RoundButton::Stop,
                answering && busy == Some(true),
                busy == Some(false),
                match busy {
                    Some(true) => "queue",
                    Some(false) => "sendNext",
                    None if c.can_send(cx) => "send",
                    None => "nothing",
                }
                .to_string(),
                button == RoundButton::Call,
            )
        });
        let want = (
            on(expected, "stop"),
            on(expected, "queue"),
            on(expected, "steer"),
            expected["returnKey"].as_str().unwrap().to_string(),
            on(expected, "voiceCall"),
        );
        results.push((case.name.clone(), same(got, want)));
    }
    verdict(
        "chat_page/busy_composer.json",
        results,
        &[
            ("files alone are queued", FILES),
            ("a file still uploading is queued with the words", FILES),
            (
                "words being sent offer no Queue for the answer they start",
                "the field is empty as soon as they are sent",
            ),
            (
                "words with a file on a Hermes turn: no words go without their file",
                "Steer and Send Next are still offered",
            ),
            (
                "a gateway that reports no running turn: Return sends next, with no Steer",
                "`QueueState.hermes` is not read: Return does nothing",
            ),
        ],
    );
}

/// A file held on this computer for a Direct model waits with its words.
#[gpui_kit::test]
fn a_message_with_a_held_file_is_queued(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ComposerOptions>(
        serde_json::from_value(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
            .unwrap(),
    );
    let (view, cx, seen) = composer_on(daemon, cx);
    view.update(cx, |c, cx| {
        (c.streaming, c.queue_offer) = (true, true);
        c.composer.update(cx, |s, _| {
            s.hold_for_test(1, "tides.txt", "direct-local:held-1");
        });
    });
    cx.simulate_input("What do the notes say?");
    cx.simulate_keystrokes("enter");
    assert!(matches!(
        seen.borrow().as_slice(),
        [ChatComposerEvent::Queue { .. }]
    ));
}

/// Files without words are nothing for a running Hermes turn, nor for the
/// queue: they stay in the box, and Enter says why, also while the chat is still
/// being made.
#[gpui_kit::test]
fn files_alone_wait_in_the_box(cx: &mut TestAppContext) {
    use crate::stores::composer::{Attachment, ComposerEvent};
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ComposerOptions>(
        serde_json::from_value(serde_json::json!({
            "steer": true, "attachmentRoute": {"destination": "openWebUi"},
        }))
        .unwrap(),
    );
    let (view, cx, seen) = composer_on(daemon, cx);
    let said = Rc::new(RefCell::new(0));
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let _said = cx.update(|_, cx| {
        let said = said.clone();
        cx.subscribe(&store, move |_, event: &ComposerEvent, _| {
            if matches!(event, ComposerEvent::KeptForAnswer { waits: false }) {
                *said.borrow_mut() += 1;
            }
        })
    });
    for (queue, id) in [
        (false, "hermes-local:held-1"),
        (true, "direct-local:held-1"),
    ] {
        view.update(cx, |c, cx| {
            (c.streaming, c.queue_offer) = (true, queue);
            c.composer.update(cx, |s, _| {
                s.options.steer = !queue;
                s.attachments = vec![Attachment::uploaded_for_test(1, "tides.txt", id)];
            });
            assert!(c.steers(cx) != queue && c.has_message(cx));
        });
        cx.simulate_keystrokes("enter");
        assert_eq!(std::mem::take(&mut *said.borrow_mut()), 1, "queue: {queue}");
        assert!(seen.borrow().is_empty());
        view.read_with(cx, |c, cx| {
            assert_eq!(c.composer.read(cx).attachments.len(), 1);
        });
    }
}

/// A model picked for this message alone.
fn owl() -> conduit_protocol::ModelSummary {
    serde_json::from_value(serde_json::json!({"id": "owl", "name": "Owl"})).unwrap()
}

/// A message for an `@` model is not queued, which would send it to the
/// chat's: Enter says why, and it stays with its model until it is sent by
/// hand once the answer has ended.
#[gpui_kit::test]
fn a_message_for_an_at_model_waits_in_the_box(cx: &mut TestAppContext) {
    use crate::stores::composer::ComposerEvent;
    let (view, cx, seen) = composer(cx);
    let said = Rc::new(RefCell::new(vec![]));
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let _said = cx.update(|_, cx| {
        let said = said.clone();
        cx.subscribe(&store, move |_, event: &ComposerEvent, _| {
            if let ComposerEvent::KeptForAnswer { waits } = event {
                said.borrow_mut().push(*waits);
            }
        })
    });
    view.update(cx, |c, cx| {
        (c.streaming, c.queue_offer) = (true, true);
        c.composer
            .update(cx, |s, cx| s.set_mention(Some(owl()), cx));
    });
    cx.simulate_input("And the south side?");
    for waits in [false, true] {
        view.update(cx, |c, _| c.waits = waits);
        cx.simulate_keystrokes("enter");
        assert_eq!(said.borrow_mut().pop(), Some(waits));
        assert!(seen.borrow().is_empty(), "queued without its model");
    }
    view.update(cx, |c, _| (c.streaming, c.waits) = (false, false));
    cx.run_until_parked();
    assert!(seen.borrow().is_empty(), "sent by itself");
    view.read_with(cx, |c, cx| {
        assert_eq!(c.text(cx).trim(), "And the south side?");
        assert_eq!(c.composer.read(cx).mention, Some(owl()));
    });
    cx.simulate_keystrokes("enter");
    assert!(matches!(
        seen.borrow().as_slice(),
        [ChatComposerEvent::Submit { .. }]
    ));
}

/// A file still uploading, or one that failed, is something to send: Send
/// stays, and no call takes its place.
#[gpui_kit::test]
fn a_file_with_no_words_keeps_send(cx: &mut TestAppContext) {
    use crate::stores::composer::{Attachment, UploadState};
    let (view, cx, _) = composer(cx);
    view.update(cx, |c, _| (c.call_offer, c.call_ready) = (true, true));
    assert_eq!(
        view.read_with(cx, |c, cx| c.round_button(cx)),
        RoundButton::Call
    );
    let mut file = Attachment::uploaded_for_test(0, "map.pdf", "file-map");
    file.state = UploadState::Uploading { sent: 1, total: 3 };
    view.update(cx, |c, cx| {
        c.composer
            .update(cx, |s, cx| s.adopt_attachments(vec![file], cx))
    });
    assert_eq!(
        view.read_with(cx, |c, cx| c.round_button(cx)),
        RoundButton::Send
    );
}

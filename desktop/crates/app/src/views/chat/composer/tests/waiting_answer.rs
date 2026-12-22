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
                "a file still uploading holds Return on a Hermes turn",
                "Steer waits for the file too",
            ),
            (
                "a gateway that reports no running turn: Return sends next, with no Steer",
                "`QueueState.hermes` is not read: Return does nothing",
            ),
        ],
    );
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

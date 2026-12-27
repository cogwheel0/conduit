//! The chat's reading order in the accessibility tree.

use serde_json::Value;

use super::*;

/// The roles of the window's accessibility tree, in the order a screen
/// reader goes through them.
fn reading_order(vcx: &mut VisualTestContext) -> Vec<String> {
    let tree = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree: accessibility is off");
    let tree: Value = serde_json::from_str(&tree).unwrap();
    let nodes = &tree["nodes"];
    let mut order = vec![];
    let mut next = vec![tree["root"].as_str().unwrap().to_string()];
    while let Some(id) = next.pop() {
        let node = &nodes[&id];
        order.push(node["aria"]["role"].as_str().unwrap_or("").to_string());
        if let Some(children) = node["children"].as_array() {
            next.extend(
                children
                    .iter()
                    .rev()
                    .filter_map(|c| c.as_str())
                    .map(String::from),
            );
        }
    }
    order
}

/// VoiceOver goes through an open chat as it looks: the header's toolbar,
/// drawn after the transcript to float over it, comes before the
/// transcript (a Log) and its messages.
#[gpui_kit::test]
fn the_headers_toolbar_is_read_before_the_messages(cx: &mut TestAppContext) {
    let (daemon, stores, _, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": "Broad beans.", "timestampMs": 2,
            "model": "k"}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    vcx.run_until_parked();
    let order = reading_order(vcx);
    let at = |role: &str| order.iter().position(|r| r == role);
    let (Some(toolbar), Some(transcript)) = (at("Toolbar"), at("Log")) else {
        panic!("no toolbar or transcript in {order:?}");
    };
    assert!(at("Article").is_some(), "no message in {order:?}");
    assert!(
        toolbar < transcript,
        "the toolbar comes after the transcript: {order:?}"
    );
}

/// A message's buttons say whose they are, so the rotor's list of buttons
/// tells them apart: "Copy Answer" and "More Actions for Answer" under an
/// answer, "Copy Message" beside a question, while the header's stays
/// "More" (the tooltips still say Copy and More).
#[gpui_kit::test]
fn a_messages_buttons_say_whose_they_are(cx: &mut TestAppContext) {
    let (daemon, stores, _, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": "Broad beans.", "timestampMs": 2,
            "model": "k"}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    vcx.run_until_parked();
    let tree = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree");
    let tree: Value = serde_json::from_str(&tree).unwrap();
    let buttons: Vec<String> = tree["nodes"]
        .as_object()
        .unwrap()
        .values()
        .filter(|n| n["aria"]["role"] == "Button")
        .filter_map(|n| n["aria"]["label"].as_str().map(String::from))
        .collect();
    for name in ["Copy Answer", "More Actions for Answer", "Copy Message"] {
        assert!(buttons.iter().any(|b| b == name), "no {name}: {buttons:?}");
    }
    assert_eq!(
        buttons.iter().filter(|b| *b == "More").count(),
        1,
        "only the header's More is just \"More\": {buttons:?}"
    );
    assert!(!buttons.iter().any(|b| b == "Copy"), "{buttons:?}");
}

/// In a Compare Models answer each column's Copy says it copies an answer:
/// the current column's (the row's own) and the other column's alike.
#[gpui_kit::test]
fn each_compared_answers_copy_says_whose_it_is(cx: &mut TestAppContext) {
    let (daemon, stores, _, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": "Broad beans.", "timestampMs": 2,
            "model": "k", "siblingIds": ["a1", "b1"],
            "comparison": [
                {"index": 0, "answerIds": ["a1"], "model": "k"},
                {"index": 1, "answerIds": ["b1"], "model": "k"}
            ],
            "versions": [
                {"id": "b1", "content": "Runner beans.", "timestampMs": 2, "model": "k"}
            ]}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1400.), gpui_kit::px(900.)));
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    vcx.run_until_parked();
    let tree = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree");
    let tree: Value = serde_json::from_str(&tree).unwrap();
    let buttons: Vec<String> = tree["nodes"]
        .as_object()
        .unwrap()
        .values()
        .filter(|n| n["aria"]["role"] == "Button")
        .filter_map(|n| n["aria"]["label"].as_str().map(String::from))
        .collect();
    assert_eq!(
        buttons.iter().filter(|b| *b == "Copy Answer").count(),
        2,
        "both answers' Copy: {buttons:?}"
    );
    assert!(!buttons.iter().any(|b| b == "Copy"), "{buttons:?}");
}

/// The model picker is modal to VoiceOver while it is open, and leaves no
/// modal dialog behind once it closes.
#[gpui_kit::test]
fn the_model_picker_is_modal_only_while_open(cx: &mut TestAppContext) {
    let (_, _, pane, vcx) = bench(cx);
    vcx.update(|window, _| window.simulate_a11y_activation());
    let modal_dialogs = |vcx: &mut VisualTestContext| -> Vec<bool> {
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
        let tree = vcx
            .update(|window, _| window.debug_a11y_tree_json())
            .expect("no tree");
        let tree: Value = serde_json::from_str(&tree).unwrap();
        tree["nodes"]
            .as_object()
            .unwrap()
            .values()
            .filter(|n| n["aria"]["role"] == "Dialog")
            .map(|n| n["aria"]["modal"] == true)
            .collect()
    };
    let toggle = |vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.toggle_picker(window, cx))
        });
        vcx.run_until_parked();
    };
    toggle(vcx);
    assert_eq!(modal_dialogs(vcx), [true], "the open picker is not modal");
    // Its way out and everything in it (the search field, each model and
    // its Pin button) are inside the modal dialog.
    let tree = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree");
    let tree: Value = serde_json::from_str(&tree).unwrap();
    let nodes = tree["nodes"].as_object().unwrap();
    let (modal, _) = nodes
        .iter()
        .find(|(_, n)| n["aria"]["modal"] == true)
        .unwrap();
    let mut inside = std::collections::HashSet::new();
    let mut next = vec![modal.clone()];
    while let Some(id) = next.pop() {
        for c in nodes[&id]["children"].as_array().into_iter().flatten() {
            let c = c.as_str().unwrap().to_string();
            inside.insert(c.clone());
            next.push(c);
        }
    }
    let label = |n: &Value| n["aria"]["label"].as_str().unwrap_or("").to_string();
    let picker_controls: Vec<(&String, &Value)> = nodes
        .iter()
        .filter(|(_, n)| {
            let role = n["aria"]["role"].as_str().unwrap_or("");
            role == "ListBoxOption"
                || (role == "TextInput" && label(n) == "Search models")
                || (role == "Button" && label(n).starts_with("Pin "))
        })
        .collect();
    assert!(!picker_controls.is_empty(), "the picker drew no controls");
    let outside: Vec<String> = picker_controls
        .iter()
        .filter(|(k, _)| !inside.contains(*k))
        .map(|(_, n)| label(n))
        .collect();
    assert!(
        outside.is_empty(),
        "outside the picker's modal dialog: {outside:?}"
    );
    toggle(vcx);
    assert_eq!(
        modal_dialogs(vcx),
        Vec::<bool>::new(),
        "a dialog stayed after the picker closed"
    );
}

/// An answer with the same picture and the same diagram twice, and with two
/// formulas of one length: a screen reader finds each of them.
#[gpui_kit::test]
fn what_an_answer_shows_twice_is_read_twice(cx: &mut TestAppContext) {
    let (daemon, stores, _, vcx) = bench(cx);
    let picture = "![Tide](https://example.com/tide.png)";
    let diagram = "```mermaid\ngraph TD\n  A --> B\n```";
    let markdown = format!(
        "{picture} {picture}\n\n{picture}\n\n{diagram}\n\n{diagram}\n\n\
         $$\na^2\n$$\n\n$$\nb^2\n$$"
    );
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Show me the tide", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": markdown, "timestampMs": 2, "model": "k",
            "blocks": [{"kind": "text", "markdown": markdown}]}
    ])));
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1200.), gpui_kit::px(2000.)));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.update(|window, _| window.simulate_a11y_activation());
    vcx.run_until_parked();
    let tree = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree: accessibility is off");
    let tree: Value = serde_json::from_str(&tree).unwrap();
    let labels: Vec<_> = tree["nodes"]
        .as_object()
        .unwrap()
        .values()
        .filter(|node| matches!(node["aria"]["role"].as_str(), Some("Group" | "Math")))
        .filter_map(|node| node["aria"]["label"].as_str())
        .collect();
    let count = |word: &str| labels.iter().filter(|l| l.contains(word)).count();
    assert_eq!((count("Tide"), count("Diagram")), (3, 2), "{labels:?}");
    assert_eq!((count("a^2"), count("b^2")), (1, 1), "{labels:?}");
}

/// Two messages of a chat with a line for the time above them: a screen reader
/// finds both lines.
#[gpui_kit::test]
fn each_line_with_the_time_is_read(cx: &mut TestAppContext) {
    let (daemon, stores, _, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1,
            "timeLineMs": 1},
        {"id": "a1", "role": "assistant", "content": "Broad beans.", "timestampMs": 2,
            "model": "k"},
        {"id": "u2", "role": "user", "content": "And now?", "timestampMs": 90_000_000,
            "timeLineMs": 90_000_000}
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    vcx.update(|window, _| window.simulate_a11y_activation());
    vcx.run_until_parked();
    let order = reading_order(vcx);
    let lines = order.iter().filter(|role| *role == "Label").count();
    assert_eq!(lines, 2, "{order:?}");
}

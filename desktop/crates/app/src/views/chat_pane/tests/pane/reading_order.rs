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

/// The Live Updates popover is information, not a modal dialog: it takes
/// no focus, and Escape closes it wherever the keyboard is (the message
/// field, or its toolbar toggle, where focus stays).
#[gpui_kit::test]
fn escape_closes_live_updates(cx: &mut TestAppContext) {
    let (_, stores, pane, vcx) = bench(cx);
    // The socket down, so the popover stays up until something closes it.
    stores.app_settings.update(vcx, |s, cx| {
        s.health = Some(
            serde_json::from_value(serde_json::json!({"available": true, "connected": false}))
                .unwrap(),
        );
        cx.notify();
    });
    pane.update_in(vcx, |p, window, cx| {
        p.live_anchor = Some(gpui_kit::point(gpui_kit::px(900.), gpui_kit::px(20.)));
        let input = p.composer.read(cx).input.clone();
        let focus = gpui_kit::Focusable::focus_handle(input.read(cx), cx);
        window.focus(&focus, cx);
        cx.notify();
    });
    vcx.run_until_parked();
    vcx.dispatch_action(crate::actions::StopGenerating);
    vcx.run_until_parked();
    assert!(
        pane.read_with(vcx, |p, _| p.live_anchor.is_none()),
        "Escape left Live Updates open"
    );
}

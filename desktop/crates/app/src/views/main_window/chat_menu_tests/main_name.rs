//! The content area's name in the accessibility tree.

use serde_json::Value;

use super::*;

/// The label of the window's Main node, drawn with accessibility on.
fn main_label(vcx: &mut VisualTestContext) -> String {
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    redraw(vcx);
    let json = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree: accessibility is off");
    let tree: Value = serde_json::from_str(&json).unwrap();
    let nodes = tree["nodes"].as_object().unwrap();
    let mains: Vec<&str> = nodes
        .values()
        .filter(|n| n["aria"]["role"] == "Main")
        .map(|n| n["aria"]["label"].as_str().unwrap_or(""))
        .collect();
    assert_eq!(mains.len(), 1, "{mains:?}");
    mains[0].to_string()
}

/// VoiceOver names the content area for what it shows: "Chat" on a chat,
/// "Notes" on Notes (not "Chat" everywhere).
#[gpui_kit::test]
fn the_content_area_is_named_for_what_it_shows(cx: &mut TestAppContext) {
    let daemon = chats();
    let (stores, _view, vcx) = chat_then_notes(&daemon, cx);
    assert_eq!(main_label(vcx), "Notes");
    stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
    vcx.run_until_parked();
    assert_eq!(main_label(vcx), "Chat");
}

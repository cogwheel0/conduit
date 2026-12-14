//! A row's name in Select Chats.

use serde_json::Value;

use super::*;

/// In Select Chats a row's checkbox says what the row shows (its title,
/// date and pin) inside "Select …", so two chats with the same title can
/// be told apart.
#[gpui_kit::test]
fn two_chats_with_one_title_are_told_apart_in_select_chats(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let day = 24 * 60 * 60 * 1000;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "chat-a", "title": "Seed order", "updatedAtMs": now},
                {"id": "chat-b", "title": "Seed order", "updatedAtMs": now - 40 * day},
            ],
            "folders": [],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon, cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    view.update(vcx, |s, cx| s.toggle_selected("chat-a", cx));
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    vcx.run_until_parked();
    let json = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree");
    let tree: Value = serde_json::from_str(&json).unwrap();
    let names: Vec<String> = tree["nodes"]
        .as_object()
        .unwrap()
        .values()
        .filter(|n| n["aria"]["role"] == "CheckBox")
        .filter_map(|n| n["aria"]["label"].as_str().map(String::from))
        .filter(|l| l.contains("Seed order"))
        .collect();
    assert_eq!(names.len(), 2, "{names:?}");
    assert_ne!(names[0], names[1], "the two checkboxes say the same");
}

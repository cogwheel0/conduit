//! A pinned chat's two rows (under Pinned and in its open folder) drawn.

use serde_json::Value;

use super::*;

/// With the list focused on a pinned chat whose folder is open, only the
/// row the cursor stands on is the spoken focus (two claims panic in a
/// debug build), and renaming it draws one field, in its Pinned row.
#[gpui_kit::test]
fn a_pinned_chats_two_rows_claim_one_focus_and_one_field(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "p", "title": "Kite plans", "updatedAtMs": now, "pinned": true, "folderId": "f"},
                {"id": "a", "title": "Rope knots", "updatedAtMs": now - 1, "folderId": "f"},
            ],
            "folders": [{"id": "f", "name": "Treehouse", "expanded": true}],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon, cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    let rows = view.read_with(vcx, |s, _| {
        s.rows.iter().filter(|r| r.chat_id() == Some("p")).count()
    });
    assert_eq!(rows, 2, "both rows drawn");
    let tree = |vcx: &mut VisualTestContext| -> Value {
        vcx.update(|window, _| {
            window.simulate_a11y_activation();
            window.refresh();
        });
        vcx.run_until_parked();
        let json = vcx
            .update(|window, _| window.debug_a11y_tree_json())
            .expect("no tree");
        serde_json::from_str(&json).unwrap()
    };
    for row in [KeyRow::Chat("p".into()), KeyRow::PinnedInFolder("p".into())] {
        view.update_in(vcx, |s, window, cx| {
            s.list_focus.focus(window, cx);
            s.cursor = Some(row.clone());
            cx.notify();
        });
        tree(vcx);
        assert_eq!(view.read_with(vcx, |s, _| s.cursor.clone()), Some(row));
    }
    view.update_in(vcx, |s, window, cx| s.start_rename("p", window, cx));
    let fields = tree(vcx)["nodes"]
        .as_object()
        .unwrap()
        .values()
        .filter(|n| n["aria"]["role"] == "TextInput" && n["aria"]["label"] == "New title")
        .count();
    assert_eq!(fields, 1, "one rename field");
}

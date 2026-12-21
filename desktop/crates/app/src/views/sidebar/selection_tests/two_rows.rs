//! A pinned chat's two rows (under Pinned and in its open folder) drawn.

use serde_json::Value;

use super::*;

/// Pinned: p, q / Treehouse (open): p, a.
fn two_rows(cx: &mut TestAppContext) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(
        serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "p", "title": "Kite plans", "updatedAtMs": now, "pinned": true, "folderId": "f"},
                {"id": "a", "title": "Rope knots", "updatedAtMs": now - 1, "folderId": "f"},
                {"id": "q", "title": "Sail repair", "updatedAtMs": now - 2, "pinned": true},
            ],
            "folders": [{"id": "f", "name": "Treehouse", "expanded": true}],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon, cx);
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    (stores, view, vcx)
}

/// A chat opened from its folder row keeps the cursor and the selection
/// there (↓ goes on from it); opened from elsewhere, its Pinned row.
#[gpui_kit::test]
fn a_chat_opened_from_its_folder_row_stays_on_it(cx: &mut TestAppContext) {
    let (stores, view, vcx) = two_rows(cx);
    let copy = KeyRow::PinnedInFolder("p".into());
    for (from, want) in [
        (copy.clone(), copy.clone()),
        (KeyRow::Chat("a".into()), KeyRow::Chat("p".into())),
    ] {
        stores.navigation.update(vcx, |n, cx| n.open("a", cx));
        vcx.run_until_parked();
        view.update(vcx, |s, _| s.cursor = Some(from.clone()));
        stores.navigation.update(vcx, |n, cx| n.open("p", cx));
        vcx.run_until_parked();
        let (cursor, selected) = view.read_with(vcx, |s, cx| (s.cursor.clone(), s.selection(cx)));
        assert_eq!(cursor.as_ref(), Some(&want), "from {from:?}");
        assert_eq!(selected.as_ref(), Some(&want), "from {from:?}");
    }
}

/// With the list focused on a pinned chat whose folder is open, only the
/// row the cursor stands on is the spoken focus (two claims panic in a
/// debug build), and renaming it draws one field, in its Pinned row.
#[gpui_kit::test]
fn a_pinned_chats_two_rows_claim_one_focus_and_one_field(cx: &mut TestAppContext) {
    let (_, view, vcx) = two_rows(cx);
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

/// A plain click on a pinned chat's folder row, then a ⇧-click below it:
/// the range starts at the folder row the chat was opened from, not at its
/// Pinned row (which would take in q too).
#[gpui_kit::test]
fn a_range_from_a_chat_opened_on_its_folder_row_starts_there(cx: &mut TestAppContext) {
    let (_, view, vcx) = two_rows(cx);
    view.update(vcx, |s, cx| {
        s.cursor = Some(KeyRow::PinnedInFolder("p".into()));
        s.pick_chat("p", Pick::Only, cx);
    });
    vcx.run_until_parked();
    view.update(vcx, |s, cx| {
        s.cursor = Some(KeyRow::Chat("a".into()));
        s.pick_chat("a", Pick::Range, cx);
    });
    let chosen = view.read_with(vcx, |s, _| s.selecting.clone());
    assert_eq!(
        chosen,
        Some(BTreeSet::from(["a".to_string(), "p".to_string()]))
    );
}

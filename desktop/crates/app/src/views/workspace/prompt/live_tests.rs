//! A prompt's versions while one is made the live one, or deleted.

use std::sync::{Arc, Mutex};

use super::*;

/// A version made the live one is marked at the press, over a history read meanwhile,
/// and the one before is again where that is refused.
#[gpui_kit::test]
fn a_version_is_live_at_once(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::workspace::editor::bench;
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    daemon.returns::<methods::WorkspaceGet>(bench::detail(
        WorkspaceKind::Prompts,
        serde_json::json!({"id": "p1", "command": "trail", "name": "Trail",
                           "content": "Plan a hike", "tags": [], "active": true,
                           "production": true}),
    ));
    daemon.on::<methods::WorkspacePromptHistory>(|_| {
        Ok(serde_json::json!({"promptId": "p1", "versions": [
            {"id": "v3", "production": true}, {"id": "v2"}, {"id": "v1"},
        ]}))
    });
    daemon.once::<methods::WorkspacePromptSetVersion>(Err(conduit_daemon::protocol::error(
        "server.error",
        "no",
    )));
    let editor = vcx.update(|window, cx| {
        let parent = WeakEntity::new_invalid();
        let id = Some("p1".into());
        cx.new(|cx| PromptEditor::new(stores, parent, id, bench::manage(), window, cx))
    });
    vcx.run_until_parked();
    let live = |vcx: &mut gpui_kit::VisualTestContext| {
        editor.read_with(vcx, |e, _| e.production_version().map(|v| v.id))
    };
    let held = daemon.hold::<methods::WorkspacePromptSetVersion>();
    vcx.update(|window, cx| {
        editor.update(cx, |e, cx| {
            e.version_command("production", "v1", window, cx)
        })
    });
    assert_eq!(live(vcx).as_deref(), Some("v1"));
    editor.update(vcx, |e, cx| e.load_history(cx));
    vcx.run_until_parked();
    assert_eq!(live(vcx).as_deref(), Some("v1"), "a history read meanwhile");
    drop(held);
    vcx.run_until_parked();
    assert_eq!(live(vcx).as_deref(), Some("v3"), "refused");
    editor.read_with(vcx, |e, _| assert!(e.failure.is_some()));
}

/// Two versions asked for one after the other, the later one answered first: a refusal
/// takes back its own mark alone, and what the server took is the live one.
#[gpui_kit::test]
fn a_late_answer_leaves_the_live_mark_right(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::workspace::editor::bench;
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let detail = bench::detail(
        WorkspaceKind::Prompts,
        serde_json::json!({"id": "p1", "command": "trail", "name": "Trail",
                           "content": "Plan a hike", "tags": [], "active": true,
                           "production": true}),
    );
    daemon.returns::<methods::WorkspaceGet>(detail.clone());
    for (taken, expected) in [(vec![], "v3"), (vec!["v2"], "v2"), (vec!["v1"], "v1")] {
        let server = Arc::new(Mutex::new("v3".to_string()));
        let has = server.clone();
        daemon.on::<methods::WorkspacePromptHistory>(move |_| {
            let live = has.lock().unwrap().clone();
            let versions = ["v3", "v2", "v1"]
                .map(|id| serde_json::json!({"id": id, "production": id == live}));
            Ok(serde_json::json!({"promptId": "p1", "versions": versions}))
        });
        let (answer, takes) = (serde_json::to_value(&detail).unwrap(), taken.clone());
        daemon.on::<methods::WorkspacePromptSetVersion>(move |asked| {
            let id = asked["versionId"].as_str().unwrap();
            if !takes.contains(&id) {
                return Err(conduit_daemon::protocol::error("server.error", "no"));
            }
            *server.lock().unwrap() = id.to_string();
            Ok(answer.clone())
        });
        let editor = vcx.update(|window, cx| {
            let (parent, stores) = (WeakEntity::new_invalid(), stores.clone());
            let id = Some("p1".into());
            cx.new(|cx| PromptEditor::new(stores, parent, id, bench::manage(), window, cx))
        });
        vcx.run_until_parked();
        let held = daemon.hold::<methods::WorkspacePromptSetVersion>();
        for id in ["v1", "v2"] {
            vcx.update(|window, cx| {
                editor.update(cx, |e, cx| e.version_command("production", id, window, cx))
            });
        }
        held.release_newest();
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        let live = editor.read_with(vcx, |e, _| e.production_version().map(|v| v.id));
        assert_eq!(live.as_deref(), Some(expected), "the server took {taken:?}");
    }
}

/// A version deleted is gone with the yes, over a history read meanwhile, and back
/// in its place where that is refused.
#[gpui_kit::test]
fn a_deleted_version_is_gone_at_once(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::workspace::editor::bench;
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    daemon.returns::<methods::WorkspaceGet>(bench::detail(
        WorkspaceKind::Prompts,
        serde_json::json!({"id": "p1", "command": "trail", "name": "Trail",
                           "content": "Plan a hike", "tags": [], "active": true,
                           "production": true}),
    ));
    daemon.on::<methods::WorkspacePromptHistory>(|_| {
        Ok(serde_json::json!({"promptId": "p1", "versions": [
            {"id": "v3", "production": true}, {"id": "v2"}, {"id": "v1"},
        ]}))
    });
    daemon.once::<methods::WorkspacePromptDeleteVersion>(Err(conduit_daemon::protocol::error(
        "server.error",
        "no",
    )));
    let editor = vcx.update(|window, cx| {
        cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
        let parent = WeakEntity::new_invalid();
        let id = Some("p1".into());
        cx.new(|cx| PromptEditor::new(stores, parent, id, bench::manage(), window, cx))
    });
    vcx.run_until_parked();
    let shown = |vcx: &mut gpui_kit::VisualTestContext| {
        editor.read_with(vcx, |e, _| {
            let versions = e.history.iter().flat_map(|h| &h.versions);
            versions
                .map(|v| v.id.as_str())
                .collect::<Vec<_>>()
                .join(" ")
        })
    };
    assert_eq!(shown(vcx), "v3 v2 v1");
    let held = daemon.hold::<methods::WorkspacePromptDeleteVersion>();
    vcx.update(|window, cx| {
        editor.update(cx, |e, cx| e.version_command("delete", "v2", window, cx))
    });
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "v3 v1");
    editor.update(vcx, |e, cx| e.load_history(cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "v3 v1");
    held.release();
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "v3 v2 v1");
    editor.read_with(vcx, |e, _| assert!(e.failure.is_some()));
}

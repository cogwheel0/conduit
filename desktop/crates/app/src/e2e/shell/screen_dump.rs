//! `screen-dump <path>`, a `--probe` command: the front window's AccessKit
//! tree as the screen dump `tool/screen_check.dart` judges (its header
//! describes the shape), written to `<path>` and nowhere else.
//!
//! GPUI's tree carries roles, labels, bounds and the disabled and hidden
//! states, not how text is drawn: a Mac dump has no colours, fonts or
//! truncation, so the check's text and contrast rules have nothing to judge.

use std::path::PathBuf;

use gpui_kit::component::ActiveTheme as _;
use serde_json::{Map, Value, json};

use super::*;

/// Roles that scroll or hold a scrolling list.
const SCROLL_ROLES: &[&str] = &["ScrollView", "List", "ListBox", "Tree", "Table", "Grid"];
/// Roles that are words on the screen.
const TEXT_ROLES: &[&str] = &["Label", "Paragraph", "Heading", "TextRun"];

pub(super) async fn write(path: PathBuf, cx: &mut AsyncApp) {
    let handle = cx.update(|cx| {
        cx.active_window()
            .or_else(|| main_window(cx).map(|(h, _)| h))
    });
    let Some(handle) = handle else {
        log::warn!("probe: screen-dump: no window");
        return;
    };
    crate::capture::drive::activate(handle, cx);
    let mut tree = None;
    for _ in 0..12 {
        settle(cx, 150).await;
        tree = cx.update(|cx| {
            handle
                .update(cx, |_, window, _| {
                    window.refresh();
                    window.debug_a11y_tree_json()
                })
                .ok()
                .flatten()
        });
        if tree.as_ref().is_some_and(|t| t.contains("\"bounds\"")) {
            break;
        }
    }
    let dark = cx.update(|cx| cx.theme().is_dark());
    let Some(tree) = tree.and_then(|t| serde_json::from_str::<Value>(&t).ok()) else {
        log::warn!("probe: screen-dump: no accessibility tree");
        return;
    };
    let dump = dump(&tree, dark);
    if write_whole(&path, &serde_json::to_vec(&dump).unwrap_or_default()) {
        log::info!("probe: screen-dump written");
    } else {
        log::warn!("probe: screen-dump: could not write {}", path.display());
    }
}

/// The dump of GPUI's debug tree (`Window::debug_a11y_tree_json`): its
/// nodes in document order, which is the order they are drawn.
pub(super) fn dump(tree: &Value, dark: bool) -> Value {
    let scale = tree
        .pointer("/frame/scale_factor")
        .and_then(Value::as_f64)
        .unwrap_or(2.)
        .max(1.);
    // The viewport is in points already; only AccessKit's bounds are scaled.
    let size = |k: &str| {
        tree.pointer(&format!("/frame/viewport_size/{k}"))
            .and_then(Value::as_f64)
            .unwrap_or(0.)
    };
    let mut out = vec![];
    if let (Some(nodes), Some(root)) = (
        tree.get("nodes").and_then(Value::as_object),
        tree.get("root").and_then(Value::as_str),
    ) {
        let mut stack = vec![(root.to_string(), None::<String>, false)];
        while let Some((id, parent, secret)) = stack.pop() {
            let Some(node) = nodes.get(&id) else { continue };
            // Nothing under a password field gives its words, even if a
            // future input exposes them.
            let secret = secret || node.pointer("/aria/role") == Some(&json!("PasswordInput"));
            out.push(entry(&id, parent, node, scale, secret));
            if let Some(children) = node.get("children").and_then(Value::as_array) {
                for c in children.iter().rev().filter_map(Value::as_str) {
                    stack.push((c.to_string(), Some(id.clone()), secret));
                }
            }
        }
    }
    json!({
        "platform": "mac",
        "source": "gpui",
        "screen": {"w": size("width"), "h": size("height")},
        "safeArea": {"top": 0, "left": 0, "bottom": 0, "right": 0},
        "keyboard": null,
        "scheme": if dark { "dark" } else { "light" },
        "nodes": out,
    })
}

fn entry(id: &str, parent: Option<String>, node: &Value, scale: f64, secret: bool) -> Value {
    let aria = node.get("aria").cloned().unwrap_or(Value::Null);
    let s = |k: &str| aria.get(k).and_then(Value::as_str).unwrap_or_default();
    let flag = |k: &str| aria.get(k).and_then(Value::as_bool).unwrap_or(false);
    let role = s("role");
    let clicks = aria
        .get("on_action")
        .and_then(Value::as_array)
        .is_some_and(|a| a.iter().any(|v| v.as_str() == Some("Click")));
    let kind = if CONTROL_ROLES.contains(&role) || clicks {
        "control"
    } else if SCROLL_ROLES.contains(&role) {
        "scroll"
    } else if TEXT_ROLES.contains(&role) {
        "text"
    } else {
        "container"
    };
    // VoiceOver reads a field's placeholder when it has no label.
    let label = [s("label"), s("placeholder")]
        .into_iter()
        .find(|l| !l.trim().is_empty())
        .unwrap_or_default();
    let mut out = Map::new();
    out.insert("id".into(), json!(id));
    out.insert("parent".into(), json!(parent));
    out.insert("kind".into(), json!(kind));
    if let Some(b) = node.get("bounds").and_then(Value::as_array) {
        let v: Vec<f64> = b
            .iter()
            .filter_map(Value::as_f64)
            .map(|v| v / scale)
            .collect();
        if v.len() == 4 {
            out.insert(
                "frame".into(),
                json!({"x": v[0], "y": v[1], "w": v[2] - v[0], "h": v[3] - v[1]}),
            );
        }
    }
    if kind == "text" && !secret {
        let words = if s("label").is_empty() {
            s("value")
        } else {
            s("label")
        };
        out.insert("text".into(), json!(words));
    }
    out.insert("enabled".into(), json!(!flag("disabled")));
    if flag("hidden") {
        out.insert("hidden".into(), json!(true));
    }
    out.insert(
        "a11y".into(),
        json!({"label": label, "role": role, "exposed": !flag("hidden")}),
    );
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tree_becomes_a_dump_in_points() {
        let tree = json!({
            "root": "a",
            "frame": {"scale_factor": 2.0, "viewport_size": {"width": 800.0, "height": 500.0}},
            "nodes": {
                "a": {"children": ["b", "c", "d"], "aria": {"role": "Window"}},
                "b": {"bounds": [20.0, 40.0, 76.0, 96.0],
                      "aria": {"role": "Button", "label": "Send", "disabled": true}},
                "c": {"bounds": [0.0, 0.0, 200.0, 40.0],
                      "aria": {"role": "TextInput", "placeholder": "Message"}},
                "d": {"children": ["e"], "bounds": [0.0, 40.0, 200.0, 80.0],
                      "aria": {"role": "PasswordInput", "label": "Password"}},
                "e": {"bounds": [8.0, 48.0, 100.0, 72.0],
                      "aria": {"role": "TextRun", "value": "hunter2-invented"}},
            }
        });
        let dump = dump(&tree, true);
        assert_eq!(dump["screen"], json!({"w": 800.0, "h": 500.0}));
        assert_eq!(dump["scheme"], "dark");
        let nodes = dump["nodes"].as_array().unwrap();
        assert_eq!(nodes.len(), 5);
        assert_eq!(nodes[1]["parent"], "a");
        assert_eq!(nodes[1]["kind"], "control");
        assert_eq!(
            nodes[1]["frame"],
            json!({"x": 10.0, "y": 20.0, "w": 28.0, "h": 28.0})
        );
        assert_eq!(nodes[1]["enabled"], false);
        assert_eq!(nodes[2]["a11y"]["label"], "Message");
        assert_eq!(nodes[4]["kind"], "text");
        assert!(nodes[4].get("text").is_none());
        assert!(!serde_json::to_string(&dump).unwrap().contains("hunter2"));
    }
}

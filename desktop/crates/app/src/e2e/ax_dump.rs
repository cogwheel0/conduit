//! The AccessKit dump the E2E and fixture checks read, moved out of
//! `e2e.rs` whole.

use super::*;

/// Roles a VoiceOver user operates (as in the gallery's check).
pub(crate) const CONTROL_ROLES: &[&str] = &[
    "Button",
    "CheckBox",
    "Switch",
    "RadioButton",
    "TextInput",
    "MultilineTextInput",
    "SearchInput",
    "PasswordInput",
    "ComboBox",
    "Link",
    "MenuItem",
    "Tab",
    "ListBoxOption",
    "TreeItem",
    "Slider",
];

/// Activates accessibility on `handle`, reads GPUI's AccessKit tree, and
/// checks every control has a label; writes `<dir>/ax/<name>.json`.
/// Returns the labelled controls, and the labelled headings, as
/// `role:label`, followed by their states in brackets when they have any
/// (`TreeItem:Garden [selected, expanded, focused]`).
/// Controls without a label any [`ax`] check has found in this run.
static UNLABELLED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// How many controls without a label this run's [`ax`] checks found.
pub(crate) fn unlabelled_seen() -> usize {
    UNLABELLED.load(std::sync::atomic::Ordering::Relaxed)
}

pub(crate) async fn ax(
    handle: AnyWindowHandle,
    name: &str,
    dir: &Path,
    cx: &mut AsyncApp,
) -> Vec<String> {
    let ptr = cx.update(|cx| {
        handle
            .update(cx, |_, window, _| cw::macos::ns_window_ptr(window))
            .ok()
            .flatten()
    });
    if let Some(ptr) = ptr {
        // SAFETY: this process's live NSWindow, on the main thread.
        unsafe { capture::activate_accessibility(ptr) };
    }
    let mut tree = None;
    for _ in 0..20 {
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
        if tree.as_ref().is_some_and(|t| t.contains("\"Button\"")) {
            break;
        }
    }
    let parsed = tree.as_deref().map(serde_json::from_str::<Value>);
    let Some(Ok(tree)) = parsed else {
        // Say why, and keep what came, for the next look.
        let why = match &parsed {
            None => "no tree".to_string(),
            Some(Err(e)) => e.to_string(),
            Some(Ok(_)) => String::new(),
        };
        if let Some(raw) = &tree {
            let out = dir.join("ax");
            std::fs::create_dir_all(&out).ok();
            std::fs::write(out.join(format!("{name}.raw.json")), raw).ok();
        }
        ok(&format!("ax {name}: tree ({why})"), false);
        return vec![];
    };
    let mut controls = vec![];
    let mut failures = vec![];
    // The node VoiceOver hears as focused: a list's or group's current row
    // or option when it names one, else the focused element.
    let focused = tree
        .get("active_descendant_focus")
        .and_then(Value::as_str)
        .or_else(|| tree.get("gpui_focus").and_then(Value::as_str))
        .map(str::to_string);
    if let Some(nodes) = tree.get("nodes").and_then(Value::as_object) {
        for (key, node) in nodes {
            let aria = node.get("aria").cloned().unwrap_or(Value::Null);
            let role = aria.get("role").and_then(Value::as_str).unwrap_or("");
            let label = aria
                .get("label")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let control = CONTROL_ROLES.contains(&role);
            // A message nobody hears: GPUI's text is no node of its own.
            let mute = matches!(role, "Status" | "Alert") && label.is_empty();
            // Named headings, outlines (a sidebar group's name), lists and
            // regions (Notes' list and the note beside it) are reported
            // too, beside the controls.
            let named_group =
                matches!(role, "Heading" | "Tree" | "ListBox" | "Group") && !label.is_empty();
            if !control && !named_group && !mute {
                continue;
            }
            if mute || (control && label.is_empty()) {
                let id = node
                    .get("element_id")
                    .and_then(Value::as_str)
                    .unwrap_or(key);
                failures.push(format!("{role} {id} has no label"));
            }
            if mute {
                continue;
            }
            let mut states = vec![];
            if aria.get("selected").and_then(Value::as_bool) == Some(true) {
                states.push("selected");
            }
            match aria.get("expanded").and_then(Value::as_bool) {
                Some(true) => states.push("expanded"),
                Some(false) => states.push("collapsed"),
                None => {}
            }
            if focused.as_deref() == Some(key.as_str()) {
                states.push("focused");
            }
            if states.is_empty() {
                controls.push(format!("{role}:{label}"));
            } else {
                controls.push(format!("{role}:{label} [{}]", states.join(", ")));
            }
            // What VoiceOver says after the name, as its own entry (so a
            // count of controls by role is unchanged).
            if let Some(description) = aria
                .get("description")
                .and_then(Value::as_str)
                .filter(|d| !d.trim().is_empty())
            {
                controls.push(format!("described:{role}:{label}:{}", description.trim()));
            }
            // Its keyboard shortcut, the same way.
            if let Some(keys) = aria
                .get("keyboard_shortcut")
                .and_then(Value::as_str)
                .filter(|k| !k.trim().is_empty())
            {
                controls.push(format!("shortcut:{role}:{label}:{}", keys.trim()));
            }
        }
    }
    controls.sort();
    UNLABELLED.fetch_add(failures.len(), std::sync::atomic::Ordering::Relaxed);
    let out = dir.join("ax");
    std::fs::create_dir_all(&out).ok();
    let report = json!({"screen": name, "controls": controls, "failures": failures});
    std::fs::write(
        out.join(format!("{name}.json")),
        serde_json::to_vec_pretty(&report).unwrap_or_default(),
    )
    .ok();
    println!(
        "SMOKE ax {name}: {} controls, {} unlabelled",
        controls.len(),
        failures.len()
    );
    ok(
        &format!("ax {name} labelled"),
        failures.is_empty() && !controls.is_empty(),
    );
    controls
}

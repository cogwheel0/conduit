//! MCP Content's limit on the field, and a prompt's arguments.

use std::sync::Arc;

use super::*;
use crate::views::chat::composer_panels::insertion::{MAX_ARGUMENT, MAX_INSERTION};
use conduit_protocol::methods::{McpContent, McpGetPrompt, McpList};

/// MCP Content open over one server with a prompt that takes two arguments.
fn open(cx: &mut TestAppContext) -> (Entity<ChatComposer>, &mut VisualTestContext, FakeDaemon) {
    let arguments = serde_json::json!([
        {"name": "harbour", "label": "Harbour", "required": true},
        {"name": "note", "label": "Note"}
    ]);
    open_with(arguments, cx)
}

fn open_with(
    arguments: serde_json::Value,
    cx: &mut TestAppContext,
) -> (Entity<ChatComposer>, &mut VisualTestContext, FakeDaemon) {
    let daemon = FakeDaemon::new();
    let json = |value| serde_json::from_value(value).unwrap();
    daemon.returns::<McpList>(json(serde_json::json!({"servers": [
        {"id": "s1", "name": "Tide server", "endpoint": "https://mcp.example.com", "enabled": true}
    ]})));
    daemon.returns::<McpContent>(
        serde_json::from_value(serde_json::json!({
            "serverId": "s1", "serverName": "Tide server",
            "prompts": [{"name": "summary", "displayName": "Summary", "arguments": arguments}]
        }))
        .unwrap(),
    );
    daemon.on::<McpGetPrompt>(|_| {
        Ok(serde_json::json!({"messages": [{"role": "user", "text": "High water at 06:10."}]}))
    });
    let (view, cx, _) = composer_on(daemon.clone(), cx);
    // A window in the back has no focus to tell of.
    cx.update(|window, _| window.activate_window());
    view.update_in(cx, |c, window, cx| c.open_mcp(window, cx));
    cx.run_until_parked();
    (view, cx, daemon)
}

fn panel<R>(
    view: &Entity<ChatComposer>,
    cx: &mut VisualTestContext,
    read: impl FnOnce(&super::super::super::composer_panels::McpPanel) -> R,
) -> R {
    view.read_with(cx, |c, _| match &c.panel {
        Some(Panel::Mcp(p)) => read(p),
        _ => panic!("no MCP panel"),
    })
}

#[gpui_kit::test]
fn a_prompt_is_asked_for_with_the_values_typed_once_they_pass(cx: &mut TestAppContext) {
    let (view, cx, daemon) = open(cx);
    cx.simulate_keystrokes("enter");
    let long = "é".repeat(MAX_ARGUMENT / 2 + 1);
    let note = panel(&view, cx, |p| p.form.as_ref().unwrap().fields[1].1.clone());
    note.update_in(cx, |s, window, cx| s.set_value(long, window, cx));
    cx.simulate_keystrokes("enter");
    cx.run_until_parked();
    let l10n = L10n::new("en");
    assert_eq!(
        panel(&view, cx, |p| p.form.as_ref().unwrap().problems.clone()),
        [
            ("harbour".to_string(), l10n.required_field_helper()),
            ("note".to_string(), l10n.direct_mcp_content_too_large()),
        ]
        .into()
    );
    assert!(daemon.calls::<McpGetPrompt>().is_empty());

    // The first that is wrong has the focus. One left empty isn't sent.
    cx.simulate_input("Harbour Point");
    note.update_in(cx, |s, window, cx| s.set_value("", window, cx));
    cx.simulate_keystrokes("enter");
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<McpGetPrompt>(),
        [serde_json::json!({
            "serverId": "s1", "name": "summary", "arguments": {"harbour": "Harbour Point"}
        })]
    );
    // Back from the preview the values are there still, then the list is.
    assert!(panel(&view, cx, |p| p.preview.is_some()));
    cx.simulate_keystrokes("escape");
    assert!(panel(&view, cx, |p| p.preview.is_none()));
    let harbour = panel(&view, cx, |p| p.form.as_ref().unwrap().fields[0].1.clone());
    assert_eq!(
        harbour.read_with(cx, |s, _| s.value().to_string()),
        "Harbour Point"
    );
    cx.simulate_keystrokes("escape");
    assert!(panel(&view, cx, |p| p.form.is_none()));
    cx.simulate_keystrokes("escape");
    assert!(view.read_with(cx, |c, _| c.panel.is_none()));
}

/// The preview has the keyboard, not the message field behind it: Esc goes
/// back to the list, whose field is typed in again, and Enter inserts.
#[gpui_kit::test]
fn an_open_preview_takes_the_keys(cx: &mut TestAppContext) {
    let (view, cx, _) = open_with(serde_json::json!([]), cx);
    cx.simulate_keystrokes("enter");
    cx.run_until_parked();
    assert!(panel(&view, cx, |p| p.preview.is_some()));
    cx.simulate_keystrokes("escape");
    cx.run_until_parked();
    assert!(panel(&view, cx, |p| p.preview.is_none()));
    cx.simulate_input("sum");
    let search = panel(&view, cx, |p| p.search.clone());
    assert_eq!(search.read_with(cx, |s, _| s.value().to_string()), "sum");
    cx.simulate_keystrokes("enter");
    cx.run_until_parked();
    cx.simulate_keystrokes("enter");
    assert!(view.read_with(cx, |c, _| c.panel.is_none()));
    assert!(value(&view, cx).contains("High water at 06:10."));
}

#[gpui_kit::test]
fn an_item_the_field_has_no_room_for_is_not_inserted(cx: &mut TestAppContext) {
    let (view, cx, _) = open(cx);
    let words = "a".repeat(MAX_INSERTION - 5);
    view.update_in(cx, |c, window, cx| {
        c.set_text(&words, window, cx);
        c.insert_text("123456", window, cx);
    });
    assert_eq!(value(&view, cx), words);
    assert_eq!(
        panel(&view, cx, |p| p.error.clone()),
        Some(L10n::new("en").direct_mcp_content_composer_too_large())
    );
    view.update_in(cx, |c, window, cx| c.insert_text("12345", window, cx));
    assert_eq!(value(&view, cx).len(), MAX_INSERTION);
    assert!(view.read_with(cx, |c, _| c.panel.is_none()));
}

/// A draft read after Insert can leave no room: its words stay as they are, and
/// that is said.
#[gpui_kit::test]
fn an_item_the_draft_read_meanwhile_has_no_room_for_is_given_up(cx: &mut TestAppContext) {
    let (view, cx, read) = reading_composer(cx);
    let told = Arc::new(std::sync::Mutex::new(vec![]));
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let heard = told.clone();
    let _told = cx.update(|_, cx| {
        cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
            heard.lock().unwrap().push(e.clone())
        })
    });
    let content = "b".repeat(MAX_INSERTION);
    view.update_in(cx, |c, window, cx| c.insert_text(&content, window, cx));
    read.release();
    cx.run_until_parked();
    assert_eq!(value(&view, cx), "Old unsent words ");
    assert!(
        told.lock()
            .unwrap()
            .contains(&ComposerEvent::ContentTooLarge)
    );
}

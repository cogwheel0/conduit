//! The + menu of a chat whose MCP servers rest.

use conduit_protocol::{ToolSummary, methods};

use super::*;

/// The server reads as off, with why under it, and a press has it on and the search off.
#[gpui_kit::test]
fn a_server_that_rests_says_why(cx: &mut TestAppContext) {
    const OWLS: &str = "local_mcp:owls";
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ComposerOptions>(ComposerOptions {
        web_search: true,
        mcp_tools: vec![ToolSummary {
            id: OWLS.into(),
            name: "Owls".into(),
            description: None,
            device: false,
            needs_sign_in: false,
            signed_in: false,
        }],
        mcp_rests_beside: vec!["webSearch".into()],
        ..Default::default()
    });
    let (view, cx, _) = composer_on(daemon, cx);
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let server = |cx: &mut VisualTestContext| {
        let rows = cx.update(|window, cx| view.read(cx).plus_rows(window, cx));
        let at = rows
            .iter()
            .position(|row| matches!(row, PlusRow::Item { label, .. } if label == "Owls"));
        let at = at.expect("the server");
        let on = match &rows[at] {
            PlusRow::Item { checked, .. } => *checked,
            _ => None,
        };
        let under = match rows.get(at + 1) {
            Some(PlusRow::Item { label, .. }) => Some(label.clone()),
            _ => None,
        };
        (on, under.filter(|label| label.starts_with("Off while")))
    };
    store.update(cx, |s, cx| s.toggle_tool(OWLS, cx));
    assert_eq!(server(cx), (Some(true), None));
    store.update(cx, |s, cx| s.toggle_web_search(cx));
    let why = Some("Off while Web Search is on".to_string());
    assert_eq!(server(cx), (Some(false), why));
    store.update(cx, |s, cx| s.toggle_tool(OWLS, cx));
    assert_eq!(server(cx), (Some(true), None));
    assert!(!store.read_with(cx, |s, _| s.web_search));
}

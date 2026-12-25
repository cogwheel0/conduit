//! What each way into a terminal asks the daemon to attach.

use conduit_protocol::methods;
use gpui_kit::{TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::*;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;

/// The main window over a daemon with one terminal, `box`, selected.
fn window<'a>(
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (Stores, &'a mut VisualTestContext) {
    daemon.returns::<methods::TerminalServers>(
        serde_json::from_value(json!({
            "servers": [{"id": "box", "name": "Workbench", "kind": "system"}],
            "selectedId": "box",
        }))
        .unwrap(),
    );
    daemon.returns::<methods::TerminalAttach>(
        serde_json::from_value(json!({
            "handle": "handle-avery", "cwd": "/", "supported": false, "portsOpenIn": "preview",
        }))
        .unwrap(),
    );
    let (stores, _, vcx) = super::chat_menu_tests::bench(daemon, cx);
    (stores, vcx)
}

/// `params` as sent, with what is null left out.
fn sent(params: &Value) -> Value {
    let mut params = params.clone();
    params.as_object_mut().unwrap().retain(|_, v| !v.is_null());
    params
}

/// The terminal's page belongs to no chat and no model.
#[gpui_kit::test]
fn the_terminals_page_attaches_outside_any_chat(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, vcx) = window(&daemon, cx);
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(AreaItem::Terminal("box".into()), cx)
    });
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::TerminalAttach>();
    assert!(!calls.is_empty(), "nothing was attached");
    for call in calls {
        assert_eq!(
            sent(&call),
            json!({"serverId": "box", "scopeId": "", "accountId": "a"})
        );
    }
}

/// A file a chat's tool shows is read in that chat's own session, once
/// attached for all of them.
#[gpui_kit::test]
fn a_file_shown_in_a_chat_attaches_in_that_chat(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, vcx) = window(&daemon, cx);
    for path in ["/home/demo/tides.txt", "/home/demo/pier.txt"] {
        let request = serde_json::from_value(json!({
            "chatId": "chat-lighthouse", "path": path, "modelId": "nova",
        }))
        .unwrap();
        let stores = stores.clone();
        vcx.update(|window, cx| {
            crate::views::terminal::chat::display_file(stores, window.window_handle(), request, cx)
        });
        vcx.run_until_parked();
    }
    let calls = daemon.calls::<methods::TerminalAttach>();
    assert_eq!(calls.len(), 1);
    assert_eq!(
        sent(&calls[0]),
        json!({"serverId": "box", "scopeId": "chat-lighthouse", "modelId": "nova", "accountId": "a"})
    );
    let reads = daemon.calls::<methods::TerminalRead>();
    assert_eq!(reads.len(), 2);
    assert_eq!(reads[0]["handle"], "handle-avery");
}

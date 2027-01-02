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
) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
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
    super::chat_menu_tests::bench(daemon, cx)
}

/// The server menu in the toolbar opens another server, whatever had the keyboard, with
/// the console shown and with the files.
#[gpui_kit::test]
fn the_server_menu_is_heard_from_the_sidebar(cx: &mut TestAppContext) {
    use crate::stores::navigation::Selection;
    use crate::views::terminal::pane::{Mode, SwitchServer};
    for mode in [Mode::Console, Mode::Files] {
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = window(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::Terminal("box".into()), cx)
        });
        vcx.run_until_parked();
        let area = view.read_with(vcx, |v, _| v.area_pane.clone());
        let pane = area.update_in(vcx, |a, window, cx| a.terminal("box", window, cx));
        pane.update_in(vcx, |p, window, cx| p.set_mode(mode, window, cx));
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        let pick = SwitchServer("barn".into());
        view.update_in(vcx, |v, window, cx| window.focus(&v.focus, cx));
        vcx.run_until_parked();
        assert!(!vcx.update(|window, cx| window.is_action_available(&pick, cx)));
        let title = vcx.debug_bounds("title-block").expect("the title");
        vcx.simulate_click(title.center(), gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        vcx.dispatch_action(pick);
        vcx.run_until_parked();
        let shown = stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone());
        let barn = Selection::Area(AreaItem::Terminal("barn".into()));
        assert_eq!(shown, barn, "{mode:?}");
    }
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
    let (stores, _, vcx) = window(&daemon, cx);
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
    let (stores, _, vcx) = window(&daemon, cx);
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

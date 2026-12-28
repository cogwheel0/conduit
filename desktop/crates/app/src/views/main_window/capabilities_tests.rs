use conduit_protocol::methods;
use gpui_kit::{Entity, Modifiers, TestAppContext, VisualTestContext};
use serde_json::json;

use super::*;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::panes::capabilities::CapTab;

/// A Desktop Gateway in use, with a catalog and one MCP server.
fn gateway() -> FakeDaemon {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesConnectionsList>(
        serde_json::from_value(json!({
            "enabled": true, "activeId": "h1",
            "connections": [{"id": "h1", "name": "Harbour Hermes", "mode": "desktop",
                             "baseUrl": "https://hermes.example.test",
                             "desktopAuthKind": "sessionToken", "active": true}],
        }))
        .expect("a synthetic list"),
    );
    daemon.returns::<methods::HermesCatalog>(
        serde_json::from_value(json!({
            "skills": [{"name": "tide-tables", "description": "Reads the tide table"}],
            "toolsets": [{"name": "web", "label": "Web Search", "enabled": true, "tools": ["search"]}],
            "commands": [],
        }))
        .expect("a synthetic catalog"),
    );
    daemon.returns::<methods::HermesMcpList>(
        serde_json::from_value(json!({
            "available": true, "canSetApiKey": true,
            "servers": [{"name": "harbour-notes", "description": "https://notes.example.test/mcp",
                         "enabled": true, "auth": "oauth", "tools": ["read_note"]}],
        }))
        .expect("synthetic servers"),
    );
    daemon.returns::<methods::HermesMcpCatalog>(
        serde_json::from_value(json!({"entries": []})).expect("an empty catalog"),
    );
    daemon
}

fn drawn(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    for _ in 0..3 {
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
    }
}

/// The main window on Capabilities, on `tab`.
fn page<'a>(
    daemon: &FakeDaemon,
    tab: CapTab,
    cx: &'a mut TestAppContext,
) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
    let (stores, view, vcx) = super::chat_menu_tests::bench(daemon, cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1280.), gpui_kit::px(860.)));
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.refresh_connections(cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::HermesCapabilities, cx));
    drawn(&view, vcx);
    view.update(vcx, |mw, cx| {
        let page = mw.area_pane.read(cx).capabilities.clone();
        page.expect("the page")
            .update(cx, |p, cx| p.show_tab(tab, cx));
    });
    drawn(&view, vcx);
    (stores, view, vcx)
}

fn click(selector: &'static str, view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    let at = vcx
        .debug_bounds(selector)
        .unwrap_or_else(|| panic!("{selector} not drawn"));
    vcx.simulate_click(at.center(), Modifiers::none());
    drawn(view, vcx);
}

/// Every control the page took from Settings › Hermes acts from the
/// main window, where the page lives.
#[gpui_kit::test]
fn every_moved_control_acts_from_the_main_window(cx: &mut TestAppContext) {
    let daemon = gateway();
    let (stores, view, vcx) = page(&daemon, CapTab::Mcp, cx);
    click("capability-mcp-test", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesMcpTest>().len(),
        1,
        "Test Connection"
    );
    click("capability-mcp-tools-switch", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesMcpSetEnabled>().len(),
        1,
        "Tools On"
    );
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.set_mcp_busy("harbour-notes", false, cx));
    drawn(&view, vcx);
    click("capability-mcp-sign-in", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesMcpAuthenticate>().len(),
        1,
        "Sign In…"
    );
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.set_mcp_busy("harbour-notes", false, cx));
    drawn(&view, vcx);
    click("capability-mcp-key", &view, vcx);
    assert!(
        vcx.update(
            |_, cx| crate::views::sheet::current::<crate::views::hermes_mcp::McpKeySheet>(cx)
        )
        .is_some(),
        "API Key's sheet"
    );
    vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
    drawn(&view, vcx);
    click("capability-mcp-remove", &view, vcx);
    assert!(
        vcx.update(|window, cx| crate::shell::sheet::question_up(window.window_handle(), cx)),
        "Remove… asks first"
    );
    click("capabilities-add-mcp", &view, vcx);
    click("capabilities-mcp-catalog", &view, vcx);
    assert!(
        !daemon.calls::<methods::HermesMcpCatalog>().is_empty(),
        "Add from Catalog reads the catalog"
    );
    // The toolsets' switch and Reload Skills.
    view.update(vcx, |mw, cx| {
        if let Some(p) = mw.area_pane.read(cx).capabilities.clone() {
            p.update(cx, |p, cx| p.show_tab(CapTab::Toolsets, cx));
        }
    });
    drawn(&view, vcx);
    click("capability-toolset-switch", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesToolsetsSet>().len(),
        1,
        "a toolset's switch"
    );
    view.update(vcx, |mw, cx| {
        if let Some(p) = mw.area_pane.read(cx).capabilities.clone() {
            p.update(cx, |p, cx| p.show_tab(CapTab::Skills, cx));
        }
    });
    drawn(&view, vcx);
    click("capabilities-reload-skills", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesSkillsReload>().len(),
        1,
        "Reload Skills"
    );
}

/// A Hermes without a catalog offers none, whether the page learns it
/// beside the servers or from opening it; another connection is asked anew.
#[gpui_kit::test]
fn a_hermes_without_a_catalog_offers_none(cx: &mut TestAppContext) {
    let daemon = gateway();
    let removed = || serde_json::from_value(json!({"entries": [], "removed": true})).unwrap();
    // The page's own read fails: still offered, and opening it says.
    daemon.once::<methods::HermesMcpCatalog>(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::Timeout,
    )));
    daemon.returns::<methods::HermesMcpCatalog>(removed());
    let (stores, view, vcx) = page(&daemon, CapTab::Mcp, cx);
    let said = |vcx: &mut VisualTestContext| -> Vec<String> {
        stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        })
    };
    let before = said(vcx);
    click("capabilities-mcp-catalog", &view, vcx);
    assert!(vcx.debug_bounds("capabilities-mcp-catalog").is_none());
    assert!(vcx.debug_bounds("capabilities-add-mcp").is_some());
    assert_eq!(said(vcx), before, "no \"Nothing more to add\"");
    // Once for a connection, however often the page is drawn.
    drawn(&view, vcx);
    assert_eq!(daemon.calls::<methods::HermesMcpCatalog>().len(), 2);

    stores.hermes_admin.update(vcx, |a, cx| a.reset(cx));
    drawn(&view, vcx);
    assert_eq!(daemon.calls::<methods::HermesMcpCatalog>().len(), 3);
    assert!(vcx.debug_bounds("capabilities-mcp-catalog").is_none());
}

/// Add from Catalog's menu is shown in the main window: its pick is
/// taken there (no Settings window handles it), and adds the server picked
/// under the connection in use.
#[gpui_kit::test]
fn a_catalog_pick_is_taken_in_the_main_window(cx: &mut TestAppContext) {
    let daemon = gateway();
    daemon.returns::<methods::HermesMcpAddFromCatalog>(
        serde_json::from_value(json!({"servers": {"servers": []}})).expect("an answer"),
    );
    let (stores, _view, vcx) = page(&daemon, CapTab::Mcp, cx);
    let connection = stores.hermes_admin.update(vcx, |a, _| {
        let ask = a.ask_catalog();
        let entry = serde_json::from_value(json!({"name": "tide_charts"})).expect("an entry");
        assert!(a.take_catalog(&ask, vec![entry]));
        a.connection()
    });
    vcx.dispatch_action(crate::actions::SettingsChoice {
        menu: crate::views::settings::hermes::CATALOG_MENU.into(),
        value: "tide_charts".into(),
    });
    vcx.run_until_parked();
    let added = daemon.calls::<methods::HermesMcpAddFromCatalog>();
    assert_eq!(added.len(), 1, "the pick went nowhere");
    assert_eq!(added[0]["name"], "tide_charts");
    assert_eq!(added[0]["connection"].as_str(), connection.as_deref());
}

/// A connection list that can't be read is asked again on showing the
/// page and on Retry, never on every redraw; the page says it failed.
#[gpui_kit::test]
fn a_failed_connection_list_is_not_asked_on_every_redraw(cx: &mut TestAppContext) {
    let daemon = gateway();
    daemon.on::<methods::HermesConnectionsList>(|_| {
        Err(conduit_daemon::protocol::error(
            "hermes.unreachable",
            "gateway down",
        ))
    });
    let (_stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1280.), gpui_kit::px(860.)));
    let (stores, _) = (view.read_with(vcx, |mw, _| mw.stores.clone()), ());
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::HermesCapabilities, cx));
    drawn(&view, vcx);
    let asked = daemon.calls::<methods::HermesConnectionsList>().len();
    drawn(&view, vcx);
    drawn(&view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesConnectionsList>().len(),
        asked,
        "asked again on a redraw"
    );
    assert!(asked <= 2, "asked {asked} times");
    click("capabilities-connections-retry", &view, vcx);
    assert_eq!(
        daemon.calls::<methods::HermesConnectionsList>().len(),
        asked + 1,
        "Retry"
    );
}

/// A server's action drawn for one connection does nothing once another
/// is in use (no request, no question).
#[gpui_kit::test]
fn an_action_drawn_for_another_connection_does_nothing(cx: &mut TestAppContext) {
    let daemon = gateway();
    let (stores, _view, vcx) = page(&daemon, CapTab::Mcp, cx);
    vcx.update(|window, cx| {
        crate::views::panes::capabilities::mcp_action(
            &stores,
            Some("another-connection"),
            "test",
            "harbour-notes",
            window,
            cx,
        )
    });
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::HermesMcpTest>().is_empty());
}

/// Leaving the page for a chat and coming back starts it afresh, as
/// leaving it for another page does.
#[gpui_kit::test]
fn leaving_the_page_starts_it_afresh(cx: &mut TestAppContext) {
    let daemon = gateway();
    let (stores, view, vcx) = page(&daemon, CapTab::Toolsets, cx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    drawn(&view, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::HermesCapabilities, cx));
    drawn(&view, vcx);
    let tab = view.read_with(vcx, |mw, cx| {
        mw.area_pane
            .read(cx)
            .capabilities
            .as_ref()
            .map(|p| p.read(cx).tab())
    });
    assert_eq!(tab, Some(CapTab::Skills));
}

/// While a server is busy its Sign In… and Test Connection do nothing:
/// one browser sign-in at a time.
#[gpui_kit::test]
fn a_busy_server_takes_no_second_sign_in(cx: &mut TestAppContext) {
    let daemon = gateway();
    let (stores, view, vcx) = page(&daemon, CapTab::Mcp, cx);
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.set_mcp_busy("harbour-notes", true, cx));
    drawn(&view, vcx);
    click("capability-mcp-sign-in", &view, vcx);
    click("capability-mcp-test", &view, vcx);
    assert!(
        daemon.calls::<methods::HermesMcpAuthenticate>().is_empty(),
        "a second sign-in started"
    );
    assert!(
        daemon.calls::<methods::HermesMcpTest>().is_empty(),
        "a test started"
    );
}

//! The switches of what an agent may use: its toolsets and MCP servers. The switch alone
//! goes over with the press; its commands and lists are what Hermes says.

use conduit_daemon::RpcError;
use conduit_protocol::{
    HermesCatalog, HermesMcpRef, HermesMcpServers, HermesMcpToggle, HermesToolsetToggle,
    NoticeLevel, methods,
};
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::follow::tell;
use super::{HermesAdminStore, Loaded};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;

/// Hermes has the change of a server, and open chats could not be told of it.
fn not_reloaded(e: &RpcError) -> bool {
    e.args.get("reason").is_some_and(|r| r == "mcpNotReloaded")
}

impl HermesAdminStore {
    pub(super) fn with_toolsets_pressed(&mut self, mut catalog: HermesCatalog) -> HermesCatalog {
        for toolset in &mut catalog.toolsets {
            toolset.enabled = (self.toolsets_pressed).shown(&toolset.name, toolset.enabled);
        }
        catalog
    }

    pub(super) fn with_servers_pressed(&mut self, mut mcp: HermesMcpServers) -> HermesMcpServers {
        self.mcp_leaving
            .hide(&mut mcp.servers, |server| &server.name);
        for server in &mut mcp.servers {
            server.enabled = self.mcp_pressed.shown(&server.name, server.enabled);
        }
        mcp
    }

    fn show_toolset(&mut self, name: &str, on: bool, cx: &mut Context<Self>) {
        if let Some(Loaded::Ready(catalog)) = &mut self.catalog
            && let Some(toolset) = catalog.toolsets.iter_mut().find(|t| t.name == name)
        {
            toolset.enabled = on;
        }
        self.changed(cx);
    }

    fn show_server(&mut self, name: &str, on: bool, cx: &mut Context<Self>) {
        if let Some(Loaded::Ready(mcp)) = &mut self.mcp
            && let Some(server) = mcp.servers.iter_mut().find(|s| s.name == name)
        {
            server.enabled = on;
        }
        if let Some(server) = self.mcp_leaving.saved(name) {
            server.enabled = on;
        }
        self.changed(cx);
    }

    /// Turns toolset `name` on or off for new sessions (a Desktop Gateway's): shown at
    /// once, and as it was again where that is refused.
    pub fn set_toolset(&mut self, stores: &Stores, name: &str, on: bool, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc() else { return };
        let number = self.toolsets_pressed.press(name, on, !on);
        self.show_toolset(name, on, cx);
        // Made on the connection in use now, or not at all; the catalog it
        // answers with follows the order catalogs were asked in.
        let call = rpc.call::<methods::HermesToolsetsSet>(&HermesToolsetToggle {
            name: name.to_string(),
            enabled: on,
            connection: self.connection(),
        });
        let seq = self.catalog_order.ask();
        let ticket = self.ticket(seq);
        let name = name.to_string();
        let (stores, opened) = (stores.clone(), self.opened());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another connection's toolsets now.
                if !s.is_current(ticket.generation) {
                    return;
                }
                let last = s.toolsets_pressed.answered(&name, number);
                match result {
                    Ok(catalog) => {
                        if s.answers(ticket, |s| &mut s.catalog_order) {
                            let catalog = s.with_toolsets_pressed(catalog);
                            s.catalog = Some(Loaded::Ready(catalog));
                        }
                        s.changed(cx);
                    }
                    Err(e) => {
                        log::info!("hermes.toolsets.set: {e}");
                        let Some(said) = last else { return };
                        s.show_toolset(&name, said, cx);
                        let text = cx.l10n().hermes_toolset_update_failed();
                        cx.defer(move |cx| tell(&stores, &opened, NoticeLevel::Error, text, cx));
                    }
                }
            });
        })
        .detach();
    }

    /// Removes MCP server `name`: gone at once, and back in its place where that is refused.
    pub fn remove_mcp(&mut self, stores: &Stores, name: &str, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc() else { return };
        if !self.mcp_leaving.leave(name) {
            return;
        }
        if let Some(Loaded::Ready(mcp)) = &mut self.mcp {
            (self.mcp_leaving).hide(&mut mcp.servers, |server| &server.name);
        }
        self.changed(cx);
        let call = rpc.call::<methods::HermesMcpRemove>(&HermesMcpRef {
            name: name.to_string(),
            connection: self.connection(),
        });
        let ticket = self.ask_mcp();
        let name = name.to_string();
        let (stores, opened) = (stores.clone(), self.opened());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another connection's servers now.
                if !s.is_current(ticket.generation) {
                    return;
                }
                let (level, text) = match result {
                    Ok(servers) => {
                        s.mcp_leaving.gone(&name);
                        s.answer_mcp(ticket, servers, cx);
                        return;
                    }
                    Err(e) if not_reloaded(&e) => {
                        s.mcp_leaving.gone(&name);
                        s.refresh_mcp(cx);
                        (NoticeLevel::Info, cx.l10n().hermes_mcp_not_reloaded())
                    }
                    Err(e) => {
                        log::info!("hermes.mcp.remove: {e}");
                        match &mut s.mcp {
                            Some(Loaded::Ready(mcp)) => {
                                (s.mcp_leaving)
                                    .back(&name, &mut mcp.servers, |server| &server.name);
                            }
                            _ => {
                                s.mcp_leaving.gone(&name);
                            }
                        }
                        s.changed(cx);
                        (NoticeLevel::Error, cx.l10n().delete_refused(&name))
                    }
                };
                cx.defer(move |cx| tell(&stores, &opened, level, text, cx));
            });
        })
        .detach();
    }

    /// Turns MCP server `name` on or off: shown at once, and as it was again where that
    /// is refused.
    pub fn set_mcp_enabled(
        &mut self,
        stores: &Stores,
        name: &str,
        on: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(rpc) = self.rpc() else { return };
        let number = self.mcp_pressed.press(name, on, !on);
        self.show_server(name, on, cx);
        let call = rpc.call::<methods::HermesMcpSetEnabled>(&HermesMcpToggle {
            name: name.to_string(),
            enabled: on,
            connection: self.connection(),
        });
        let ticket = self.ask_mcp();
        let name = name.to_string();
        let (stores, opened) = (stores.clone(), self.opened());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another connection's servers now.
                if !s.is_current(ticket.generation) {
                    return;
                }
                let last = s.mcp_pressed.answered(&name, number);
                match result {
                    Ok(servers) => _ = s.answer_mcp(ticket, servers, cx),
                    Err(e) => {
                        log::info!("hermes.mcp.setEnabled: {e}");
                        let Some(said) = last else { return };
                        let (level, text) = if not_reloaded(&e) {
                            s.refresh_mcp(cx);
                            (NoticeLevel::Info, cx.l10n().hermes_mcp_not_reloaded())
                        } else {
                            s.show_server(&name, said, cx);
                            let failed = cx.l10n().desktop_hermes_mcp_action_failed();
                            (NoticeLevel::Error, failed)
                        };
                        cx.defer(move |cx| tell(&stores, &opened, level, text, cx));
                    }
                }
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::HermesConnections;
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;

    /// Both switches show the side pressed last, over a list from before it too, and
    /// Hermes's where that is refused. A server's stays where only the open chats could
    /// not be told.
    #[gpui_kit::test]
    fn the_switches_go_over_with_the_press(cx: &mut TestAppContext) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        let catalog = |on: bool| -> HermesCatalog {
            let toolset = json!({"name": "web", "label": "Web", "enabled": on});
            serde_json::from_value(json!({"toolsets": [toolset]})).unwrap()
        };
        let servers = |on: bool| -> HermesMcpServers {
            let server = json!({"name": "tides", "description": "", "enabled": on});
            serde_json::from_value(json!({"available": true, "servers": [server]})).unwrap()
        };
        let shown = |cx: &mut TestAppContext| {
            stores.hermes_admin.read_with(cx, |a, _| {
                let catalog = a.catalog.as_ref().and_then(Loaded::ready).unwrap();
                let mcp = a.mcp.as_ref().and_then(Loaded::ready).unwrap();
                (catalog.toolsets[0].enabled, mcp.servers[0].enabled)
            })
        };
        let press = |on: bool, cx: &mut TestAppContext| {
            stores.hermes_admin.update(cx, |a, cx| {
                a.set_toolset(&stores, "web", on, cx);
                a.set_mcp_enabled(&stores, "tides", on, cx);
            });
        };
        let read = |cx: &mut TestAppContext| {
            stores.hermes_admin.update(cx, |a, cx| {
                a.refresh_catalog(cx);
                a.refresh_mcp(cx);
            });
            cx.run_until_parked();
        };
        let refused = |reason: Option<&str>| {
            let mut e = conduit_daemon::protocol::error("server.error", "refused");
            if let Some(reason) = reason {
                e.args.insert("reason".into(), reason.into());
            }
            e
        };
        let connections: HermesConnections = serde_json::from_value(json!({
            "enabled": true, "activeId": "a", "connection": "0a1b2c3d:a",
            "connections": [{"id": "a", "name": "Shed", "mode": "desktop", "active": true}],
        }))
        .unwrap();
        daemon.returns::<methods::HermesCatalog>(catalog(true));
        daemon.returns::<methods::HermesMcpList>(servers(true));
        (stores.hermes_admin).update(cx, |a, cx| a.adopt_connections(connections, cx));
        read(cx);
        assert_eq!(shown(cx), (true, true));

        daemon.returns::<methods::HermesToolsetsSet>(catalog(false));
        daemon.returns::<methods::HermesMcpSetEnabled>(servers(false));
        let held = (
            daemon.hold::<methods::HermesToolsetsSet>(),
            daemon.hold::<methods::HermesMcpSetEnabled>(),
        );
        for on in [false, true, false] {
            press(on, cx);
            assert_eq!(shown(cx), (on, on));
        }
        read(cx);
        assert_eq!(shown(cx), (false, false), "a read from before it");
        drop(held);
        cx.run_until_parked();
        assert_eq!(shown(cx), (false, false));

        daemon.once::<methods::HermesToolsetsSet>(Err(refused(None)));
        daemon.once::<methods::HermesMcpSetEnabled>(Err(refused(None)));
        press(true, cx);
        assert_eq!(shown(cx), (true, true));
        cx.run_until_parked();
        assert_eq!(shown(cx), (false, false), "refused");

        daemon.returns::<methods::HermesMcpList>(servers(true));
        daemon.once::<methods::HermesMcpSetEnabled>(Err(refused(Some("mcpNotReloaded"))));
        press(true, cx);
        cx.run_until_parked();
        assert!(shown(cx).1, "Hermes has it");
    }

    /// An MCP server removed is gone at the press, over a list read meanwhile too, and back
    /// in its place, told by name, where that is refused. It stays gone where only the open
    /// chats could not be told.
    #[gpui_kit::test]
    fn a_server_removed_is_gone_at_once(cx: &mut TestAppContext) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        let servers = |names: &[&str]| -> HermesMcpServers {
            let rows: Vec<_> = (names.iter())
                .map(|name| json!({"name": name, "description": "", "enabled": true}))
                .collect();
            serde_json::from_value(json!({"available": true, "servers": rows})).unwrap()
        };
        let shown = |cx: &mut TestAppContext| {
            stores.hermes_admin.read_with(cx, |a, _| {
                let mcp = a.mcp.as_ref().and_then(Loaded::ready).unwrap();
                let names = mcp.servers.iter().map(|s| s.name.clone());
                names.collect::<Vec<_>>().join(" ")
            })
        };
        let read = |cx: &mut TestAppContext| {
            stores.hermes_admin.update(cx, |a, cx| a.refresh_mcp(cx));
            cx.run_until_parked();
        };
        let remove = |cx: &mut TestAppContext| {
            stores
                .hermes_admin
                .update(cx, |a, cx| a.remove_mcp(&stores, "tides", cx));
        };
        let connections: HermesConnections = serde_json::from_value(json!({
            "enabled": true, "activeId": "a", "connection": "0a1b2c3d:a",
            "connections": [{"id": "a", "name": "Shed", "mode": "desktop", "active": true}],
        }))
        .unwrap();
        daemon.returns::<methods::HermesMcpList>(servers(&["tides", "winds"]));
        (stores.hermes_admin).update(cx, |a, cx| a.adopt_connections(connections, cx));
        read(cx);

        let refused = conduit_daemon::protocol::error("server.error", "refused");
        daemon.once::<methods::HermesMcpRemove>(Err(refused.clone()));
        let held = daemon.hold::<methods::HermesMcpRemove>();
        remove(cx);
        assert_eq!(shown(cx), "winds");
        read(cx);
        assert_eq!(shown(cx), "winds", "a list from before it");
        drop(held);
        cx.run_until_parked();
        assert_eq!(shown(cx), "tides winds", "refused");
        let said = stores
            .toasts
            .read_with(cx, |t, _| t.toasts[0].message.clone());
        assert!(said.contains("tides"), "{said}");

        // The switch before it is refused, too: the server is on, as it was.
        daemon.once::<methods::HermesMcpSetEnabled>(Err(refused.clone()));
        daemon.once::<methods::HermesMcpRemove>(Err(refused.clone()));
        let held = daemon.hold::<methods::HermesMcpRemove>();
        (stores.hermes_admin).update(cx, |a, cx| a.set_mcp_enabled(&stores, "tides", false, cx));
        remove(cx);
        cx.run_until_parked();
        drop(held);
        cx.run_until_parked();
        stores.hermes_admin.read_with(cx, |a, _| {
            let mcp = a.mcp.as_ref().and_then(Loaded::ready).unwrap();
            assert!(mcp.servers[0].name == "tides" && mcp.servers[0].enabled);
        });

        let mut told = refused;
        told.args.insert("reason".into(), "mcpNotReloaded".into());
        daemon.once::<methods::HermesMcpRemove>(Err(told));
        remove(cx);
        daemon.returns::<methods::HermesMcpList>(servers(&["winds"]));
        cx.run_until_parked();
        assert_eq!(shown(cx), "winds", "Hermes removed it");
    }
}

//! An MCP server's switch.

use conduit_protocol::{McpEnable, McpServerList, methods};
use gpui_kit::{AsyncWindowContext, Context, WeakEntity, Window};

use super::{DirectPane, Writes};
use crate::views::settings::connections::refresh_composer_tools;

impl DirectPane {
    /// The servers the daemon read out, each on the side pressed last while that is not
    /// answered. A list `asked` for before the latest press says nothing of the sides.
    pub(super) fn adopt_mcp(&mut self, mut list: McpServerList, asked: Writes) {
        let older = asked.mcp != self.writes.mcp;
        for server in &mut list.servers {
            let mut shown = self.mcp.iter().flat_map(|l| &l.servers);
            server.enabled = match shown.find(|s| older && s.id == server.id) {
                Some(shown) => shown.enabled,
                None => self.mcp_pressed.shown(&server.id, server.enabled),
            };
        }
        self.mcp = Some(list);
        self.mcp_failed = false;
    }

    /// Turns server `id` on or off: shown at once, and as it was again where that is
    /// refused, which is said.
    pub fn set_mcp_enabled(
        &mut self,
        id: String,
        on: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let number = self.mcp_pressed.press(&id, on, !on);
        self.show_mcp_enabled(&id, on);
        cx.notify();
        let call = self.rpc(cx).call::<methods::McpSetEnabled>(&McpEnable {
            id: id.clone(),
            enabled: on,
        });
        self.writes.mcp += 1;
        let asked = self.writes;
        let refusal = self.refusal_of_press(format!("mcp:{id}"), cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let refused = result.is_err();
                if !refused {
                    let _ = cx.update(|_, cx| refresh_composer_tools(cx));
                }
                if let Err(e) = &result {
                    log::warn!("mcp.setEnabled: {}", e.code);
                }
                let _ = this.update(cx, |s, cx| {
                    if let Ok(list) = &result
                        && let Some(server) = list.servers.iter().find(|m| m.id == id)
                    {
                        s.mcp_pressed.confirmed(&id, number, server.enabled);
                    }
                    let last = s.mcp_pressed.answered(&id, number);
                    s.writes.mcp += 1;
                    match result {
                        Ok(list) if last.is_some() => {
                            let mcp = s.writes.mcp;
                            s.adopt_mcp(list, Writes { mcp, ..asked });
                        }
                        Ok(list) => s.adopt_mcp(list, asked),
                        Err(_) => {
                            if let Some(said) = last {
                                s.show_mcp_enabled(&id, said);
                            }
                        }
                    }
                    // As with a connection's: what is so is read again.
                    if (refused || last.is_none()) && s.mcp_pressed.pressed(&id).is_none() {
                        s.refresh_quietly(cx);
                    }
                    cx.notify();
                });
                if refused {
                    refusal.tell(|l| l.direct_mcp_save_failed(), cx);
                }
            },
        )
        .detach();
    }

    fn show_mcp_enabled(&mut self, id: &str, on: bool) {
        let shown = self.mcp.iter_mut().flat_map(|l| &mut l.servers);
        for server in shown.filter(|s| s.id == id) {
            server.enabled = on;
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::settings::SettingsStore;

    fn list(on: bool) -> McpServerList {
        serde_json::from_value(json!({"servers": [{
            "id": "tides", "name": "Tides", "endpoint": "https://tides.example.test/mcp",
            "enabled": on,
        }]}))
        .unwrap()
    }

    /// It goes over with the press and stays over a list from before that. Refused, it is
    /// as it was again, and that is said.
    #[gpui_kit::test]
    fn a_servers_switch_goes_over_with_the_press(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::McpList>(list(true));
        daemon.on::<methods::McpSetEnabled>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "refused"))
        });
        let toasts = stores.toasts.clone();
        let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, _| p.mcp.as_ref().unwrap().servers[0].enabled)
        };
        let told = |vcx: &mut VisualTestContext| {
            toasts.read_with(vcx, |t, _| {
                t.toasts
                    .iter()
                    .map(|t| t.message.clone())
                    .collect::<Vec<_>>()
            })
        };
        let press_off = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| {
                p.set_mcp_enabled("tides".into(), false, window, cx)
            });
        };
        let held = daemon.hold::<methods::McpSetEnabled>();
        press_off(vcx);
        assert!(!shown(vcx), "with the press");
        pane.update(vcx, |p, cx| p.refresh_quietly(cx));
        vcx.run_until_parked();
        assert!(!shown(vcx), "over a list from before");
        assert!(told(vcx).is_empty());
        held.release();
        vcx.run_until_parked();
        assert!(shown(vcx), "refused");
        assert_eq!(told(vcx), ["Could not save this MCP server."]);

        // Taken, a list asked for before the press doesn't turn it back.
        daemon.returns::<methods::McpSetEnabled>(list(false));
        let read = daemon.hold::<methods::McpList>();
        pane.update(vcx, |p, cx| p.refresh_quietly(cx));
        vcx.run_until_parked();
        press_off(vcx);
        vcx.run_until_parked();
        read.release();
        vcx.run_until_parked();
        assert!(!shown(vcx), "a list asked for before the press");
        assert_eq!(told(vcx).len(), 1);
    }

    /// A server turned off, or changed in its sheet, goes from the message box at once, and
    /// from Quick Ask's.
    #[gpui_kit::test]
    fn the_message_boxes_read_their_servers_again(cx: &mut TestAppContext) {
        use crate::views::main_window::chat_menu_tests::bench_on_a_chat;
        use crate::views::quick_ask::QuickAskView;
        const TIDES: &str = "local_mcp:tides";
        let daemon = FakeDaemon::new();
        let (stores, main, vcx) = bench_on_a_chat(&daemon, cx);
        let composer = main.read_with(vcx, |m, cx| m.chat_pane.read(cx).composer_store.clone());
        let temp = crate::temp_dir_for_test();
        let prefs = temp.path().join("prefs.json");
        let settings = vcx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
        let of = stores.clone();
        let (quick, window) = vcx
            .cx
            .add_window_view(move |window, cx| QuickAskView::new(of, settings, window, cx));
        let handle = window.update(|window, _| window.window_handle());
        vcx.update(|_, cx| {
            crate::desktop::install_without_services(cx);
            cx.global_mut::<crate::desktop::Desktop>().quick_ask = Some((handle, quick.clone()));
        });
        let boxes = [
            composer,
            quick.read_with(vcx, |q, _| q.composer_store.clone()),
        ];
        let offer = |ids: &[&str]| {
            let tools: Vec<_> = ids.iter().map(|id| json!({"id": id, "name": id})).collect();
            daemon.returns::<methods::ComposerOptions>(
                serde_json::from_value(json!({"mcpTools": tools})).unwrap(),
            );
        };
        daemon.returns::<methods::McpList>(list(true));
        daemon.returns::<methods::McpSetEnabled>(list(false));
        let pane = vcx.update(|window, cx| cx.new(|cx| DirectPane::new(stores, window, cx)));
        for sheet in [false, true] {
            offer(&[TIDES]);
            for composer in &boxes {
                composer.update(vcx, |c, cx| c.refresh_options(cx));
                vcx.run_until_parked();
                composer.update(vcx, |c, cx| {
                    c.toggle_tool(TIDES, cx);
                    assert!(c.tools_on().contains(TIDES));
                });
            }
            offer(&[]);
            pane.update_in(vcx, |p, window, cx| {
                if sheet {
                    p.on_change(cx)(cx);
                } else {
                    p.set_mcp_enabled("tides".into(), false, window, cx);
                }
            });
            vcx.run_until_parked();
            for (at, composer) in boxes.iter().enumerate() {
                let gone = composer.read_with(vcx, |c, _| c.tool_ids.is_empty());
                assert!(gone, "sheet: {sheet}, box {at}");
            }
        }
    }
}

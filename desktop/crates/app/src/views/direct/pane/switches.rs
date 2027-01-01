//! A connection's switch.

use conduit_daemon::RpcError;
use conduit_protocol::{DirectEnable, ErrorCode, methods};
use gpui_kit::{AsyncWindowContext, Context, WeakEntity, Window};

use super::{DirectPane, Writes};
use crate::l10n::L10n;
use crate::views::direct::form::save_error;

/// Why a switch went back. Nobody typed an address here to check, and a server that
/// answered with an error was reached.
fn switch_error(e: &RpcError, l10n: &L10n) -> String {
    match e.code {
        ErrorCode::Unsupported
        | ErrorCode::Conflict
        | ErrorCode::ConnectionFailed
        | ErrorCode::Offline
        | ErrorCode::Timeout
        | ErrorCode::TlsUntrusted
        | ErrorCode::TailscaleNotConnected => save_error(e, l10n),
        _ => l10n.direct_connection_save_failed(),
    }
}

impl DirectPane {
    /// Turns connection `id` on or off: shown at once, and as it was again where that
    /// is refused, which is said.
    pub fn set_enabled(
        &mut self,
        id: String,
        on: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let number = self.enabled_pressed.press(&id, on, !on);
        self.show_enabled(&id, on);
        cx.notify();
        let call = self
            .rpc(cx)
            .call::<methods::DirectSetEnabled>(&DirectEnable {
                id: id.clone(),
                enabled: on,
            });
        self.writes.enabled += 1;
        let asked = self.writes;
        let session = self.stores.session.clone();
        let refusal = self.refusal_of_press(format!("connection:{id}"), cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                session.update(cx, |s, cx| s.refresh(cx));
                if let Err(e) = &result {
                    log::warn!("direct.setEnabled: {e}");
                }
                let _ = this.update(cx, |s, cx| {
                    if let Ok(list) = &result
                        && let Some(c) = list.connections.iter().find(|c| c.id == id)
                    {
                        s.enabled_pressed.confirmed(&id, number, c.enabled);
                    }
                    let last = s.enabled_pressed.answered(&id, number);
                    s.writes.enabled += 1;
                    match &result {
                        Ok(list) if last.is_some() => {
                            let enabled = s.writes.enabled;
                            s.adopt_list(list.clone(), Writes { enabled, ..asked });
                        }
                        Ok(list) => s.adopt_list(list.clone(), asked),
                        Err(_) => {
                            if let Some(said) = last {
                                s.show_enabled(&id, said);
                            }
                        }
                    }
                    // Refused, it may have gone through all the same; and which of two
                    // went through last is not said by the order of their answers.
                    if (result.is_err() || last.is_none())
                        && s.enabled_pressed.pressed(&id).is_none()
                    {
                        s.refresh_quietly(cx);
                    }
                    cx.notify();
                });
                if let Err(e) = result {
                    refusal.tell(|l| switch_error(&e, l), cx);
                }
            },
        )
        .detach();
    }

    fn show_enabled(&mut self, id: &str, on: bool) {
        let shown = self.list.iter_mut().flat_map(|l| &mut l.connections);
        for c in shown.filter(|c| c.id == id) {
            c.enabled = on;
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{DirectConnectionList, DirectConnectionSummary};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(on: bool) -> DirectConnectionList {
        let connection: DirectConnectionSummary = serde_json::from_value(json!({
            "id": "kiln", "name": "Kiln", "kind": "openai", "openWebUi": true, "enabled": on,
            "baseUrl": "https://kiln.example.test/v1", "compatible": true,
        }))
        .unwrap();
        DirectConnectionList {
            open_web_ui_available: true,
            connections: vec![connection],
            ..Default::default()
        }
    }

    /// What kept the switch from its server is said, such as Tailscale where that is to
    /// be used always. Any other refusal is of the save.
    #[test]
    fn a_refused_switch_says_why() {
        let l10n = L10n::new("en");
        let not_reached = l10n.desktop_couldnt_reach_server();
        let not_saved = l10n.direct_connection_save_failed();
        for (code, said) in [
            (ErrorCode::ConnectionFailed, &not_reached),
            (ErrorCode::Offline, &not_reached),
            (ErrorCode::Timeout, &l10n.connection_timed_out()),
            (
                ErrorCode::TlsUntrusted,
                &l10n.desktop_certificate_untrusted(),
            ),
            (ErrorCode::TailscaleNotConnected, &not_reached),
            (ErrorCode::ServerError, &not_saved),
            (ErrorCode::InvalidParams, &not_saved),
            (ErrorCode::Internal, &not_saved),
        ] {
            let refused = conduit_daemon::protocol::error(code.as_str(), "");
            assert_eq!(&switch_error(&refused, &l10n), said, "{code:?}");
        }
        let mut held_back = conduit_daemon::protocol::error("net.tailscaleNotConnected", "");
        held_back.args.insert("routing".into(), "always".into());
        let always = l10n.tailscale_always_not_connected();
        assert_eq!(switch_error(&held_back, &l10n), always);
    }

    /// It goes over with the press, over a list from before that, too. Refused, it is
    /// as it was again, and the notice says so.
    #[gpui_kit::test]
    fn a_connections_switch_goes_over_with_the_press(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::DirectReload>(list(true));
        daemon.returns::<methods::DirectList>(list(true));
        daemon.on::<methods::DirectSetEnabled>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "refused"))
        });
        let toasts = stores.toasts.clone();
        let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        let held = daemon.hold::<methods::DirectSetEnabled>();
        pane.update_in(vcx, |p, window, cx| {
            p.set_enabled("kiln".into(), false, window, cx)
        });
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.read_with(vcx, |p, _| p.list.as_ref().unwrap().connections[0].enabled)
        };
        assert!(!shown(vcx), "with the press");
        pane.update(vcx, |p, cx| p.refresh_quietly(cx));
        vcx.run_until_parked();
        assert!(!shown(vcx), "over a list from before");
        assert_eq!(toasts.read_with(vcx, |t, _| t.toasts.len()), 0);

        held.release();
        vcx.run_until_parked();
        assert!(shown(vcx), "refused");
        assert_eq!(toasts.read_with(vcx, |t, _| t.toasts.len()), 1);
    }

    /// Answered, it stays: an older press answered after it, or a list asked for before
    /// it, does not turn it back.
    #[gpui_kit::test]
    fn an_answered_switch_is_not_turned_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::DirectReload>(list(true));
        daemon.returns::<methods::DirectList>(list(true));
        daemon.on::<methods::DirectSetEnabled>(|sent| {
            Ok(serde_json::to_value(list(sent["enabled"] == true)).unwrap())
        });
        let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.read_with(vcx, |p, _| p.list.as_ref().unwrap().connections[0].enabled)
        };
        let press = |on: bool, vcx: &mut gpui_kit::VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| {
                p.set_enabled("kiln".into(), on, window, cx)
            });
        };
        let read = daemon.hold::<methods::DirectList>();
        pane.update(vcx, |p, cx| p.refresh_quietly(cx));
        vcx.run_until_parked();
        press(false, vcx);
        vcx.run_until_parked();
        assert!(!shown(vcx), "answered");
        read.release();
        vcx.run_until_parked();
        assert!(!shown(vcx), "a list asked for before the press");

        let held = daemon.hold::<methods::DirectSetEnabled>();
        let _read = daemon.hold::<methods::DirectList>();
        press(false, vcx);
        press(true, vcx);
        held.release_newest();
        vcx.run_until_parked();
        assert!(shown(vcx), "the newer press, answered first");
        held.release();
        vcx.run_until_parked();
        assert!(shown(vcx), "the older press's answer");

        // That answer comes late, with a third press out, which is refused.
        let held = daemon.hold::<methods::DirectSetEnabled>();
        press(false, vcx);
        press(true, vcx);
        vcx.run_until_parked();
        held.release_newest();
        vcx.run_until_parked();
        let refused = conduit_daemon::protocol::error("server.error", "refused");
        daemon.once::<methods::DirectSetEnabled>(Err(refused));
        press(false, vcx);
        vcx.run_until_parked();
        held.release_one();
        vcx.run_until_parked();
        assert!(!shown(vcx), "the third press");
        held.release();
        vcx.run_until_parked();
        assert!(shown(vcx), "as the second press was confirmed");
    }
}

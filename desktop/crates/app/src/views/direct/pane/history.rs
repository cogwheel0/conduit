//! Open WebUI History: whether new direct chats are saved to the account.

use conduit_components::assets::IconName;
use conduit_components::views::kit::{Switch, settings_row};
use conduit_components::views::settings::settings_section;
use conduit_protocol::DirectConnectionList;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context};

use super::{DirectPane, Writes};
use crate::l10n::L10n;

impl DirectPane {
    /// A list the daemon read out: where chats go, as it says, is what a
    /// refused history switch goes back to; a switch still out keeps
    /// showing its own setting until it is answered. One `asked` for before
    /// the latest switch ([`Writes`]) says nothing of it, nor of the connections'.
    pub(super) fn adopt_list(&mut self, mut list: DirectConnectionList, asked: Writes) {
        let older = asked.history != self.writes.history;
        if !older {
            self.history_confirmed = Some(list.local_history);
        }
        if (older || self.history_out > 0)
            && let Some(shown) = self.list.as_ref().map(|l| l.local_history)
        {
            list.local_history = shown;
        }
        let older = asked.enabled != self.writes.enabled;
        for c in &mut list.connections {
            let mut shown = self.list.iter().flat_map(|l| &l.connections);
            c.enabled = match shown.find(|s| older && s.id == c.id) {
                Some(shown) => shown.enabled,
                None => self.enabled_pressed.shown(&c.id, c.enabled),
            };
        }
        self.list = Some(list);
        self.list_failed = false;
    }

    /// The switch, `sync` while new direct chats are saved to the account.
    pub(super) fn history_section(
        &self,
        sync: bool,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        settings_section(
            "",
            Some(
                if sync {
                    l10n.sync_direct_history_subtitle()
                } else {
                    crate::l10n::mac_or_pc(
                        l10n.desktop_direct_history_local_help(),
                        l10n.desktop_direct_history_local_help_pc(),
                    )
                }
                .into(),
            ),
            vec![
                settings_row(
                    Some(IconName::Cloud),
                    l10n.sync_direct_history(),
                    None,
                    Switch::new("direct-history", l10n.sync_direct_history(), sync)
                        .on_click(self.listener(cx, move |s, w, cx| s.set_history(!sync, w, cx))),
                    cx,
                )
                .into_any_element(),
            ],
            cx,
        )
        .debug_selector(|| "direct-history".into())
        .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{Event, methods};
    use gpui_kit::{Entity, TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::Stores;
    use crate::stores::connection::{ConnectionEvent, ConnectionStore};
    use crate::stores::rpc::fake::FakeDaemon;

    /// An open pane whose first list is `list`.
    fn open<'a>(
        daemon: &FakeDaemon,
        list: DirectConnectionList,
        cx: &'a mut TestAppContext,
    ) -> (
        Entity<ConnectionStore>,
        Entity<DirectPane>,
        &'a mut VisualTestContext,
    ) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::DirectReload>(list);
        let connection = stores.connection.clone();
        let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        (connection, pane, vcx)
    }

    fn changed() -> ConnectionEvent {
        ConnectionEvent::Daemon(Box::new(Event::CapabilitiesChanged))
    }

    fn refused(_: &serde_json::Value) -> Result<serde_json::Value, conduit_daemon::RpcError> {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    }

    fn switch_shown(vcx: &mut VisualTestContext) -> bool {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.debug_bounds("direct-history").is_some()
    }

    fn comes_after(event: ConnectionEvent, cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (connection, _pane, vcx) = open(&daemon, DirectConnectionList::default(), cx);
        assert!(!switch_shown(vcx));

        daemon.returns::<methods::DirectList>(DirectConnectionList {
            history_offered: true,
            open_web_ui_available: false,
            ..Default::default()
        });
        connection.update(vcx, |_, cx| cx.emit(event));
        vcx.run_until_parked();
        assert!(switch_shown(vcx));
    }

    /// The switch follows `history_offered` alone, on a server that keeps no
    /// direct connections itself too, and an open pane hears of a change.
    #[gpui_kit::test]
    fn the_history_switch_is_there_while_chats_could_be_saved_to_the_account(
        cx: &mut TestAppContext,
    ) {
        comes_after(changed(), cx);
    }

    /// The change may have been said while events were lost.
    #[gpui_kit::test]
    fn the_history_switch_comes_after_events_were_lost(cx: &mut TestAppContext) {
        comes_after(ConnectionEvent::Gap, cx);
    }

    /// A list asked for before the switch was moved lands after its answer:
    /// the pane shows, and a refused switch goes back to, what was chosen.
    #[gpui_kit::test]
    fn a_list_from_before_the_history_switch_leaves_its_setting(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let syncing = DirectConnectionList {
            history_offered: true,
            local_history: false,
            ..Default::default()
        };
        let (connection, pane, vcx) = open(&daemon, syncing.clone(), cx);
        daemon.returns::<methods::DirectList>(DirectConnectionList {
            preferred: true,
            ..syncing.clone()
        });
        let read = daemon.hold::<methods::DirectList>();
        connection.update(vcx, |_, cx| cx.emit(changed()));
        vcx.run_until_parked();

        daemon.returns::<methods::DirectSetHistory>(DirectConnectionList {
            local_history: true,
            ..syncing
        });
        pane.update_in(vcx, |p, window, cx| p.set_history(false, window, cx));
        vcx.run_until_parked();
        read.release();
        vcx.run_until_parked();
        let shown = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, _| {
                p.list.as_ref().map(|l| (l.local_history, l.preferred))
            })
        };
        assert_eq!(
            shown(vcx),
            Some((true, true)),
            "all of the list but its setting"
        );

        // The same, with the next switch out and then refused.
        let read = daemon.hold::<methods::DirectList>();
        connection.update(vcx, |_, cx| cx.emit(changed()));
        vcx.run_until_parked();
        daemon.on::<methods::DirectList>(refused);
        pane.update_in(vcx, |p, window, cx| p.set_history(false, window, cx));
        vcx.run_until_parked();
        daemon.on::<methods::DirectSetHistory>(refused);
        let switch = daemon.hold::<methods::DirectSetHistory>();
        pane.update_in(vcx, |p, window, cx| p.set_history(true, window, cx));
        vcx.run_until_parked();
        read.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some((false, true)), "the switch still out");
        switch.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some((true, true)), "the setting before it");
    }
}

//! Open WebUI History: whether new direct chats are saved to the account.

use conduit_components::assets::IconName;
use conduit_components::views::kit::{Switch, settings_row};
use conduit_components::views::settings::settings_section;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context};

use super::DirectPane;
use crate::l10n::L10n;

impl DirectPane {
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
    use conduit_protocol::{DirectConnectionList, Event, methods};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::Stores;
    use crate::stores::connection::ConnectionEvent;
    use crate::stores::rpc::fake::FakeDaemon;

    /// The switch follows `history_offered` alone, on a server that keeps no
    /// direct connections itself too, and an open pane hears of a change.
    #[gpui_kit::test]
    fn the_history_switch_is_there_while_chats_could_be_saved_to_the_account(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::DirectReload>(DirectConnectionList::default());
        let connection = stores.connection.clone();
        let (_pane, vcx) =
            cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        assert!(vcx.debug_bounds("direct-history").is_none());

        daemon.returns::<methods::DirectList>(DirectConnectionList {
            history_offered: true,
            open_web_ui_available: false,
            ..Default::default()
        });
        connection.update(vcx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(
                Event::CapabilitiesChanged,
            )))
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        assert!(vcx.debug_bounds("direct-history").is_some());
    }
}

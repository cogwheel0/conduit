//! What a window knows of the network: whether it is there, and when what could
//! not be read is worth another try.

use conduit_daemon::rpc::ConnectionState;
use conduit_protocol::{NetworkReport, methods};
use gpui_kit::{AppContext as _, Context};

use super::{ConnectionEvent, ConnectionStore};

impl ConnectionStore {
    /// The window's view of the network changed. Online as before, it may still
    /// be another network, where another address of the server is the better one.
    pub fn set_online(&mut self, online: bool, cx: &mut Context<Self>) {
        if self.online == Some(online) {
            self.look_again(cx);
            return;
        }
        let back = online && self.online == Some(false);
        self.online = Some(online);
        if matches!(self.rpc, ConnectionState::Connected(_)) {
            self.push_network(online, cx);
        }
        if back {
            cx.emit(ConnectionEvent::Reachable);
        }
        cx.notify();
    }

    /// The machine woke from sleep. The network monitor may say nothing
    /// (the same network as before): unless it already says offline, what
    /// failed to load is read again now.
    pub fn woke(&mut self, cx: &mut Context<Self>) {
        log::info!("system woke (online={:?})", self.online);
        self.look_again(cx);
        self.reachable_again(cx);
    }

    /// Has the daemon look after its own connections, and for a better address of
    /// the server: unless offline, where the network's return does. The daemon
    /// paces that itself.
    pub fn look_again(&self, cx: &mut Context<Self>) {
        if self.online != Some(false) && matches!(self.rpc, ConnectionState::Connected(_)) {
            self.push_network(true, cx);
        }
    }

    /// Inbuilt Tailscale is up: servers behind it can be reached.
    pub fn tailnet_up(&mut self, cx: &mut Context<Self>) {
        self.reachable_again(cx);
    }

    fn reachable_again(&mut self, cx: &mut Context<Self>) {
        if self.online != Some(false) {
            cx.emit(ConnectionEvent::Reachable);
        }
    }

    #[cfg(test)]
    pub(crate) fn set_connected_for_test(&mut self) {
        self.rpc = super::tests::connected();
    }

    pub(super) fn push_network(&self, online: bool, cx: &mut Context<Self>) {
        log::info!("system.network online={online}");
        let call = self
            .rpc()
            .call::<methods::SystemNetwork>(&NetworkReport { online });
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::debug!("system.network: {e}");
            }
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::super::tests::connected;
    use super::*;
    use crate::stores::event_tests::over_network;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Another network is no news to the window, which stays online, but it is to
    /// the daemon.
    #[gpui_kit::test]
    fn another_network_tells_the_daemon(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.connection.update(cx, |c, cx| {
            c.rpc = connected();
            c.set_online(true, cx);
            c.set_online(true, cx);
            c.set_online(false, cx);
            c.set_online(false, cx);
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::SystemNetwork>(),
            [true, true, false].map(|online| json!({"online": online})),
        );
    }

    /// The daemon looks after its connections as the machine wakes, though the
    /// network never went, or nothing was said of it yet; not without one.
    #[gpui_kit::test]
    fn waking_tells_the_daemon_unless_offline(cx: &mut TestAppContext) {
        for (known, told) in [(Some(true), true), (None, true), (Some(false), false)] {
            let daemon = FakeDaemon::new();
            let (stores, _scratch) = over_network(&daemon, cx);
            stores.connection.update(cx, |c, cx| {
                c.rpc = connected();
                c.online = known;
                c.woke(cx);
            });
            cx.run_until_parked();
            let expected = if told {
                vec![json!({"online": true})]
            } else {
                vec![]
            };
            assert_eq!(
                daemon.calls::<methods::SystemNetwork>(),
                expected,
                "online={known:?}"
            );
        }
    }
}

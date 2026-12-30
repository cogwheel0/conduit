//! What a window knows of the network: whether it is there, and when what could
//! not be read is worth another try.

use conduit_daemon::rpc::ConnectionState;
use conduit_protocol::{NetworkReport, methods};
use gpui_kit::{AppContext as _, Context};

use super::{ConnectionEvent, ConnectionStore};

impl ConnectionStore {
    /// The window's view of the network changed.
    pub fn set_online(&mut self, online: bool, cx: &mut Context<Self>) {
        if self.online == Some(online) {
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
        // The daemon looks after its own connections then, too.
        if self.online == Some(true) && matches!(self.rpc, ConnectionState::Connected(_)) {
            self.push_network(true, cx);
        }
        self.reachable_again(cx);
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

    pub(super) fn push_network(&self, online: bool, cx: &mut Context<Self>) {
        log::info!("system.network online={online}");
        let call = self
            .client
            .call::<methods::SystemNetwork>(&NetworkReport { online });
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::debug!("system.network: {e}");
            }
        })
        .detach();
    }
}

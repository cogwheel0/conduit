//! Embedded userspace Tailscale (`tailscale.*`, kept current by
//! `tailscale.changed`) for Settings › Tailscale and the Tailscale device
//! picker in server/connection forms.

use conduit_daemon::RpcError;
use conduit_protocol::{
    NoParams, TailscaleConfigDto, TailscaleConfigPatchDto, TailscaleSnapshotDto,
    TailscaleStatusDto, TailscaleWebViewProxyDto, TailscaleWebViewProxyRequest, methods,
};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::rpc::Rpc;

/// How long a window waits for its proxy rule: past the daemon's own wait
/// for saved-server lists still loading (`kTailscaleNodeWait` in the core,
/// ten seconds) and its reply.
const WEBVIEW_PROXY_DEADLINE: std::time::Duration = std::time::Duration::from_secs(15);

/// The events this store follows.
pub const EVENTS: &[&str] = &[conduit_protocol::events::TAILSCALE_CHANGED];

pub struct TailscaleStore {
    rpc: Rpc,
    pub snapshot: TailscaleSnapshotDto,
    pub loaded: bool,
    pub busy: bool,
    pub error: Option<RpcError>,
    /// Bumped on each `tailscale.changed`, so a reply to a call sent before
    /// one never replaces it.
    changes: u64,
    _task: Option<Task<()>>,
}

impl TailscaleStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            snapshot: TailscaleSnapshotDto {
                config: TailscaleConfigDto::default(),
                status: TailscaleStatusDto::default(),
            },
            loaded: false,
            busy: false,
            error: None,
            changes: 0,
            _task: None,
        }
    }

    /// The proxy rule for an in-app window opening `target_url`, asked of
    /// the daemon in every Tailscale state: off or connecting, it is the rule
    /// that refuses what needs the node (#1860), so a window never goes
    /// without one on its own. `None` when the daemon names no proxy; the
    /// task fails when the rule cannot be read in time, so a page meant to go
    /// through the node is never loaded directly instead. `routing` is the
    /// routing of a server not saved yet (being added) that `target_url`
    /// belongs to: the rule counts it as saved with that routing.
    pub fn webview_proxy(
        &self,
        target_url: String,
        routing: Option<String>,
        cx: &App,
    ) -> Task<Result<Option<TailscaleWebViewProxyDto>, String>> {
        let call = self
            .rpc
            .call::<methods::TailscaleWebviewProxy>(&TailscaleWebViewProxyRequest {
                target_url: Some(target_url),
                routing,
            });
        let deadline = cx.background_executor().timer(WEBVIEW_PROXY_DEADLINE);
        cx.background_executor().spawn(async move {
            use futures::future::{Either, select};
            match select(Box::pin(call), Box::pin(deadline)).await {
                Either::Left((Ok(cfg), _)) if cfg.enabled && cfg.port > 0 => Ok(Some(cfg)),
                Either::Left((Ok(_), _)) => Ok(None),
                Either::Left((Err(e), _)) => {
                    log::warn!("tailscale.webviewProxy: {e}");
                    Err(format!("tailscale.webviewProxy: {e}"))
                }
                Either::Right(_) => Err("tailscale.webviewProxy: no answer in time".into()),
            }
        })
    }

    /// How many `tailscale.changed` events this store has taken.
    pub fn changes(&self) -> u64 {
        self.changes
    }

    /// Takes a reply to a call sent when [`Self::changes`] was `seen`. The
    /// daemon sends `tailscale.changed` for every change, so one that came
    /// since is at least as new as the reply.
    fn take_reply(&mut self, seen: u64, snapshot: TailscaleSnapshotDto) {
        if self.changes == seen {
            self.snapshot = snapshot;
        }
        self.loaded = true;
        self.error = None;
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::TailscaleGet>(&NoParams);
        let seen = self.changes;
        self._task = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    match result {
                        Ok(snapshot) => s.take_reply(seen, snapshot),
                        Err(e) => {
                            log::debug!("tailscale.get: {e}");
                            s.error = Some(e);
                        }
                    }
                    cx.notify();
                });
            }),
        );
    }

    pub fn refresh_live(&mut self, cx: &mut Context<Self>) {
        self.busy = true;
        cx.notify();
        let call = self.rpc.call::<methods::TailscaleRefresh>(&NoParams);
        let seen = self.changes;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match result {
                    Ok(snapshot) => s.take_reply(seen, snapshot),
                    Err(e) => {
                        log::warn!("tailscale.refresh: {e}");
                        s.error = Some(e);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub fn configure(
        &mut self,
        patch: TailscaleConfigPatchDto,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.busy = true;
        self.error = None;
        cx.notify();
        let call = self.rpc.call::<methods::TailscaleConfigure>(&patch);
        let seen = self.changes;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match &result {
                    Ok(snapshot) => s.take_reply(seen, snapshot.clone()),
                    Err(e) => {
                        log::warn!("tailscale.configure: {e}");
                        s.error = Some(e.clone());
                    }
                }
                cx.notify();
            });
            result.map(|_| ())
        })
    }

    pub fn logout(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Task<Result<TailscaleSnapshotDto, RpcError>> {
        self.busy = true;
        self.error = None;
        cx.notify();
        let call = self.rpc.call::<methods::TailscaleLogout>(&NoParams);
        let seen = self.changes;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match &result {
                    Ok(snapshot) => s.take_reply(seen, snapshot.clone()),
                    Err(e) => {
                        log::warn!("tailscale.logout: {e}");
                        s.error = Some(e.clone());
                    }
                }
                cx.notify();
            });
            result
        })
    }

    pub fn apply_event(&mut self, snapshot: TailscaleSnapshotDto, cx: &mut Context<Self>) {
        self.changes += 1;
        self.snapshot = snapshot;
        self.loaded = true;
        cx.notify();
    }
}

/// Wires [`TailscaleStore`] to the daemon connection and `tailscale.changed`.
pub fn wire(stores: &Stores, cx: &mut App) {
    stores
        .connection
        .update(cx, |c, _| c.subscribe("tailscale", EVENTS, vec![]));
    let store = stores.tailscale.clone();
    let connection = stores.connection.clone();
    let mut up = false;
    cx.observe(&store, move |store, cx| {
        let was = std::mem::replace(&mut up, store.read(cx).snapshot.status.state == "connected");
        if up && !was {
            connection.update(cx, |c, cx| c.tailnet_up(cx));
        }
    })
    .detach();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        use super::connection::ConnectionEvent;
        match event {
            ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => {
                store.update(cx, |s, cx| s.refresh(cx));
            }
            ConnectionEvent::Daemon(event) => {
                if let conduit_protocol::Event::TailscaleChanged(snapshot) = event.as_ref() {
                    let snapshot = snapshot.clone();
                    store.update(cx, |s, cx| s.apply_event(snapshot, cx));
                }
            }
            ConnectionEvent::LocalDataReset { .. } => {
                store.update(cx, |s, cx| s.refresh(cx));
            }
            // The node reports its own status; nothing here to read again.
            ConnectionEvent::Reachable => {}
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        TailscaleConfigDto, TailscaleSnapshotDto, TailscaleStatusDto, TailscaleWebViewProxyDto,
        methods,
    };
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::TailscaleStore;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A load that starts while Retry waits (the pane opening, a reconnect)
    /// leaves Retry to finish and the buttons it disabled usable again.
    #[gpui_kit::test]
    fn a_load_during_retry_does_not_leave_the_store_busy(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let snapshot = TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        };
        daemon.returns::<methods::TailscaleGet>(snapshot.clone());
        daemon.returns::<methods::TailscaleRefresh>(snapshot);
        let held = daemon.hold::<methods::TailscaleRefresh>();
        let store = cx.new(|_| TailscaleStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh_live(cx));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.busy && s.loaded));

        held.release();
        cx.run_until_parked();
        assert!(!store.read_with(cx, |s, _| s.busy));
    }

    /// A read or a Retry answered after a `tailscale.changed` does not undo
    /// it.
    #[gpui_kit::test]
    fn a_reply_does_not_undo_a_newer_change(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let off = TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        };
        let connected = TailscaleSnapshotDto {
            status: TailscaleStatusDto {
                state: "connected".into(),
                ..off.status.clone()
            },
            ..off.clone()
        };
        daemon.returns::<methods::TailscaleGet>(off.clone());
        daemon.returns::<methods::TailscaleRefresh>(off);
        let store = cx.new(|_| TailscaleStore::new(daemon.rpc()));

        let read = daemon.hold::<methods::TailscaleGet>();
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.apply_event(connected.clone(), cx));
        read.release();
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.loaded
            && s.snapshot.status.state == "connected"));

        let retry = daemon.hold::<methods::TailscaleRefresh>();
        store.update(cx, |s, cx| s.refresh_live(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.apply_event(connected, cx));
        retry.release();
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.busy && s.snapshot.status.state == "connected"));
    }

    /// The daemon answers a window's rule after waiting up to ten seconds
    /// for saved-server lists still loading.
    #[gpui_kit::test]
    fn a_rule_the_daemon_answers_after_its_wait_for_the_lists_is_taken(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let rule = TailscaleWebViewProxyDto {
            page_script: String::new(),
            servers_unread: false,
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            username: String::new(),
            password: String::new(),
            match_domains: vec!["ai.internal.lan".into()],
            excluded_domains: vec![],
        };
        daemon.returns::<methods::TailscaleWebviewProxy>(rule.clone());
        let store = cx.new(|_| TailscaleStore::new(daemon.rpc()));
        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        let asked = cx.update(|cx| {
            store
                .read(cx)
                .webview_proxy("https://ai.internal.lan/".into(), None, cx)
        });
        cx.run_until_parked();
        cx.executor()
            .advance_clock(std::time::Duration::from_secs(11));
        held.release();
        cx.run_until_parked();
        let answer = cx.foreground_executor().block_test(asked);
        assert!(answer == Ok(Some(rule)));
    }
}

//! Embedded userspace Tailscale (`tailscale.*`, kept current by
//! `tailscale.changed`) for Settings › Tailscale and the Tailscale device
//! picker in server/connection forms.

use conduit_daemon::RpcError;
use conduit_protocol::{
    NoParams, TailscaleConfigDto, TailscaleConfigPatchDto, TailscaleSnapshotDto,
    TailscaleStatusDto, methods,
};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::rpc::Rpc;

/// The events this store follows.
pub const EVENTS: &[&str] = &[conduit_protocol::events::TAILSCALE_CHANGED];

pub struct TailscaleStore {
    rpc: Rpc,
    pub snapshot: TailscaleSnapshotDto,
    pub loaded: bool,
    pub busy: bool,
    pub error: Option<RpcError>,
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
            _task: None,
        }
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::TailscaleGet>(&NoParams);
        self._task = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    match result {
                        Ok(snapshot) => {
                            s.snapshot = snapshot;
                            s.loaded = true;
                            s.error = None;
                        }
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
        self._task = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.busy = false;
                    match result {
                        Ok(snapshot) => {
                            s.snapshot = snapshot;
                            s.loaded = true;
                            s.error = None;
                        }
                        Err(e) => {
                            log::warn!("tailscale.refresh: {e}");
                            s.error = Some(e);
                        }
                    }
                    cx.notify();
                });
            }),
        );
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
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match &result {
                    Ok(snapshot) => {
                        s.snapshot = snapshot.clone();
                        s.loaded = true;
                        s.error = None;
                    }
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

    pub fn logout(&mut self, cx: &mut Context<Self>) {
        self.busy = true;
        self.error = None;
        cx.notify();
        let call = self.rpc.call::<methods::TailscaleLogout>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match result {
                    Ok(snapshot) => {
                        s.snapshot = snapshot;
                        s.loaded = true;
                        s.error = None;
                    }
                    Err(e) => {
                        log::warn!("tailscale.logout: {e}");
                        s.error = Some(e);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub fn apply_event(&mut self, snapshot: TailscaleSnapshotDto, cx: &mut Context<Self>) {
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
        }
    })
    .detach();
}

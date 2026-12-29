//! When a Desktop Gateway's agent asks before it acts (`hermes.approvalMode.*`).

use conduit_daemon::RpcError;
use conduit_protocol::{NoParams, methods};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ComposerEvent, ComposerStore};

/// One change of the approval mode still out: counted from when it is sent
/// until it is answered, or dropped unanswered.
struct ApprovalSetOut(std::rc::Rc<std::cell::Cell<u32>>);

impl ApprovalSetOut {
    fn begin(count: &std::rc::Rc<std::cell::Cell<u32>>) -> Self {
        count.set(count.get() + 1);
        Self(count.clone())
    }
}

impl Drop for ApprovalSetOut {
    fn drop(&mut self) {
        self.0.set(self.0.get().saturating_sub(1));
    }
}

impl ComposerStore {
    pub(super) fn forget_approval_mode(&mut self) {
        self.approval_mode = None;
        self.approval_answered = self.ask_approval();
        self._approval = None;
    }

    fn ask_approval(&mut self) -> u64 {
        self.approval_asked += 1;
        self.approval_asked
    }

    /// Reads the gateway's approval mode again (the model menu opens): the
    /// mode is the gateway's, and another window, or Hermes itself, may have
    /// changed it since this composer read it.
    pub fn refresh_approval_mode(&mut self, cx: &mut Context<Self>) {
        if self.options.hermes_paths
            && self._approval.is_none()
            && self.approval_sets_out.get() == 0
        {
            self.load_approval_mode(cx);
        }
    }

    /// `hermes.approvalMode.get`: when a Desktop Gateway composer first
    /// shows, and each time its model menu opens.
    pub(super) fn load_approval_mode(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::HermesApprovalModeGet>(&NoParams);
        let scope = self.scope;
        let asked = self.ask_approval();
        self._approval = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.scope != scope || asked < s.approval_answered {
                        return;
                    }
                    // Done: a failed read is asked again with the next options.
                    s._approval = None;
                    match result {
                        Ok(mode) => {
                            s.approval_answered = asked;
                            s.approval_mode = Some(mode);
                        }
                        Err(e) => log::info!("hermes.approvalMode.get: {e}"),
                    }
                    cx.notify();
                });
            }),
        );
    }

    /// Sets when the agent asks before acting, on `connection` (the Hermes
    /// connection in use). Shown once the gateway confirms it. After a failure
    /// the gateway is asked what it has, as an answer that was lost doesn't say
    /// whether the change was made.
    pub fn set_approval_mode(
        &mut self,
        mode: &str,
        connection: Option<String>,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        let asked = self.ask_approval();
        cx.emit(ComposerEvent::ApprovalModeChangeBegun);
        // A read still out would answer for the mode before this change.
        self._approval = None;
        let mode = mode.to_string();
        let rpc = self.rpc.clone();
        let call =
            rpc.call::<methods::HermesApprovalModeSet>(&conduit_protocol::HermesApprovalModeSet {
                mode: mode.clone(),
                connection,
            });
        let scope = self.scope;
        let out = ApprovalSetOut::begin(&self.approval_sets_out);
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let again = match &result {
                Err(_) => this.update(cx, |s, _| {
                    (s.scope == scope && s.approval_asked == asked).then(|| s.ask_approval())
                }),
                Ok(_) => Ok(None),
            };
            let now = match again.ok().flatten() {
                Some(again) => loop {
                    let ended = this.read_with(cx, |s, _| s.approval_sets_ended).ok();
                    let now = rpc.call::<methods::HermesApprovalModeGet>(&NoParams).await;
                    // An earlier change that ended meanwhile: the answer can be
                    // of before it.
                    if this.read_with(cx, |s, _| s.approval_sets_ended).ok() == ended {
                        break Some((again, now.ok()));
                    }
                },
                None => None,
            };
            // Counted until it is answered, or dropped unanswered.
            drop(out);
            let _ = this.update(cx, |s, cx| {
                cx.notify();
                s.approval_sets_ended += 1;
                if s.scope != scope {
                    return;
                }
                let answers = now.as_ref().map_or(asked, |(again, _)| *again);
                if answers < s.approval_answered {
                    // Answers may come out of order, and which the gateway
                    // took last isn't known here: it is asked.
                    s.refresh_approval_mode(cx);
                    return;
                }
                if let Ok(kept) = &result {
                    s.approval_mode = Some(kept.clone());
                    s.approval_answered = asked;
                }
                let Some((again, now)) = now else {
                    return;
                };
                s.approval_answered = again;
                let kept = now.as_ref().and_then(|m| m.mode.clone());
                match (now, &mut s.approval_mode) {
                    (Some(now), shown) => *shown = Some(now),
                    (None, Some(shown)) => shown.mode = None,
                    (None, None) => {}
                }
                // A later change tells how it ended itself.
                if s.approval_asked == again && kept.as_deref() != Some(mode.as_str()) {
                    cx.emit(ComposerEvent::ApprovalModeNotChanged { kept });
                }
            });
            result.map(|_| ())
        })
    }

    /// Whether a change of the approval mode waits for the gateway's answer.
    pub fn approval_mode_changing(&self) -> bool {
        self.approval_sets_out.get() > 0
    }
}

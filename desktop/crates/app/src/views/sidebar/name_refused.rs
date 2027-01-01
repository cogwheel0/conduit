//! A folder's name that only the server knows is taken.

use conduit_daemon::RpcError;
use gpui_kit::{Context, Task, WeakEntity, Window};

use super::{NameTarget, SidebarView};
use crate::stores::accounts::InSession;

pub(super) fn taken(error: &RpcError) -> bool {
    error.code.as_str() == "resource.conflict"
}

impl SidebarView {
    /// Runs `done` once `task` has given the folder `field` its name. Where another one has
    /// it, that is said and the field is back with the name as typed, as for one that is
    /// listed here.
    pub(super) fn field_again_if_taken<T: 'static>(
        &mut self,
        task: Task<Result<T, RpcError>>,
        field: (NameTarget, String),
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let began = InSession::now(&self.stores.accounts, cx);
        cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
            let result = task.await;
            let _ = this.update_in(cx, |s, window, cx| match result {
                Ok(made) => {
                    done(s, made, cx);
                    cx.notify();
                }
                Err(e) if taken(&e) && began.lasts(cx) => {
                    let (target, name) = field;
                    s.name_taken(target, name, window, cx);
                }
                Err(_) => {}
            });
        })
        .detach();
    }
}

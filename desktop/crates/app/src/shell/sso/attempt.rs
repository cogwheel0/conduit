//! One sign-in's say over its browser window, for whoever started it.

#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::cell::Cell;
use std::cell::RefCell;
use std::rc::Rc;

#[cfg(any(target_os = "macos", target_os = "linux"))]
use conduit_protocol::TailscaleWebViewProxyDto;
#[cfg(any(target_os = "macos", target_os = "linux"))]
use gpui_kit::Task;
use gpui_kit::{AnyWindowHandle, App};

use crate::stores::accounts::AccountsStore;

/// A sign-in under way. Its window opens only after a lookup, so leaving it
/// closes the window or keeps it from opening.
#[derive(Clone, Default)]
pub struct Attempt(Rc<RefCell<State>>);

#[derive(Default)]
struct State {
    ended: bool,
    /// The daemon has its callback.
    answered: bool,
    window: Option<AnyWindowHandle>,
}

impl Attempt {
    /// Whether it was left: nothing opens for it, and nothing it hears counts.
    pub fn ended(&self) -> bool {
        self.0.borrow().ended
    }

    /// Runs `open` with the Tailscale rule for `url`
    /// ([`with_current_rule`](super::tailscale_proxy::with_current_rule)),
    /// unless it was left while that was asked for: then it ends as `left`.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn open<T: 'static>(
        &self,
        url: String,
        routing: Option<String>,
        left: T,
        cx: &mut App,
        open: impl FnOnce(Option<TailscaleWebViewProxyDto>, &mut App) -> Task<T> + 'static,
        failed: impl FnOnce(super::NoPage) -> T + 'static,
    ) -> Task<T> {
        let attempt = self.clone();
        let left = Rc::new(Cell::new(Some(left)));
        let if_left = move || attempt.ended().then(|| left.take()).flatten();
        let fails = if_left.clone();
        let open = move |rule, cx: &mut App| match if_left() {
            Some(left) => Task::ready(left),
            None => open(rule, cx),
        };
        let failed = move |why| fails().unwrap_or_else(|| failed(why));
        #[cfg(target_os = "macos")]
        {
            super::tailscale_proxy::with_current_rule(url, routing, cx, open, failed)
        }
        #[cfg(target_os = "linux")]
        {
            // Linux has no inbuilt Tailscale: the window has no rule.
            let _ = (url, routing, failed);
            open(None, cx)
        }
    }

    /// `window` is its window, for [`Self::end`] to close.
    pub fn opened(&self, window: AnyWindowHandle) {
        self.0.borrow_mut().window = Some(window);
    }

    /// The page called back, and the daemon finishes the sign-in: its window
    /// closes with the answer.
    pub fn answered(&self) {
        self.0.borrow_mut().answered = true;
    }

    /// Its form is gone, and with it whoever would leave it. One the daemon
    /// finishes goes on: signing in is what closes the form then.
    pub fn form_gone(&self, cx: &mut App) {
        if !self.0.borrow().answered {
            self.end(cx);
        }
    }

    /// Leaves it. A window that closes cancels the sign-in, on the server too.
    pub fn end(&self, cx: &mut App) {
        let window = {
            let mut state = self.0.borrow_mut();
            state.ended = true;
            state.window.take()
        };
        if let Some(window) = window {
            let _ = window.update(cx, |_, window, _| window.remove_window());
        }
    }
}

/// The account in charge of the chats as a sign-in's form last knew it.
pub struct InCharge(Option<Option<String>>);

impl InCharge {
    pub fn new(accounts: &AccountsStore) -> Self {
        Self(accounts.known_scope())
    }

    /// Whether another one is in charge now, or none any more: the switch that
    /// leaves the sign-in behind. A list not read yet, or read for the first
    /// time, says nothing of one.
    pub fn changed(&mut self, accounts: &AccountsStore) -> bool {
        let Some(now) = accounts.known_scope() else {
            return false;
        };
        let was = self.0.replace(now);
        was.is_some() && was != self.0
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// The form's end closes the window, but not one whose sign-in the daemon
    /// is finishing: that would cancel it. A switch closes it even then.
    #[gpui_kit::test]
    fn a_form_gone_leaves_what_the_daemon_finishes(cx: &mut TestAppContext) {
        for answered in [false, true] {
            let attempt = Attempt::default();
            cx.update(|cx| {
                let window =
                    cx.open_window(Default::default(), |_, cx| cx.new(|_| gpui_kit::Empty));
                attempt.opened(window.unwrap().into());
                if answered {
                    attempt.answered();
                }
                attempt.form_gone(cx);
            });
            cx.run_until_parked();
            assert_eq!(cx.windows().len(), usize::from(answered));
            cx.update(|cx| attempt.end(cx));
            cx.run_until_parked();
            assert!(cx.windows().is_empty());
        }
    }

    /// The lookup a window waits for answers before or after the sign-in is
    /// left: either way no window stays. Left first, it ends as that, also
    /// where the answer shows no page or the lookup fails.
    #[gpui_kit::test]
    fn a_left_sign_in_keeps_no_window(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let none = TailscaleWebViewProxyDto::default();
        let unread = TailscaleWebViewProxyDto {
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            servers_unread: true,
            ..none.clone()
        };
        let lost = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
        let temp = crate::temp_dir_for_test();
        cx.update(|cx| {
            let stores = crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx);
            crate::install_state_for_test(stores, cx)
        });
        for (answered_first, answer) in [
            (true, Ok(none.clone())),
            (false, Ok(none)),
            (false, Ok(unread)),
            (false, Err(lost)),
        ] {
            daemon.once::<methods::TailscaleWebviewProxy>(answer);
            let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
            let attempt = Attempt::default();
            let before = cx.update(|cx| cx.windows().len());
            let page = attempt.clone();
            let task = cx.update(|cx| {
                let open = move |_, cx: &mut App| {
                    let window =
                        cx.open_window(Default::default(), |_, cx| cx.new(|_| gpui_kit::Empty));
                    page.opened(window.unwrap().into());
                    Task::ready("opened")
                };
                let url = "https://ai.example/".into();
                attempt.open(url, None, "left", cx, open, |_| "failed")
            });
            cx.run_until_parked();
            if answered_first {
                held.release();
                cx.run_until_parked();
                assert_eq!(cx.update(|cx| cx.windows().len()), before + 1);
                cx.update(|cx| attempt.end(cx));
            } else {
                cx.update(|cx| attempt.end(cx));
                held.release();
            }
            cx.run_until_parked();
            let ended = cx.foreground_executor().block_test(task);
            assert_eq!(ended, if answered_first { "opened" } else { "left" });
            assert_eq!(
                cx.update(|cx| cx.windows().len()),
                before,
                "{answered_first}"
            );
        }
    }
}

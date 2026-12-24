//! One sign-in's say over its browser window, for whoever started it.

use std::cell::RefCell;
use std::rc::Rc;

use gpui_kit::{AnyWindowHandle, App};

/// A sign-in under way. Its window opens only after a lookup, so leaving it
/// closes the window or keeps it from opening.
#[derive(Clone, Default)]
pub struct Attempt(Rc<RefCell<State>>);

#[derive(Default)]
struct State {
    ended: bool,
    window: Option<AnyWindowHandle>,
}

impl Attempt {
    /// Whether it was left: nothing opens for it, and nothing it hears counts.
    pub fn ended(&self) -> bool {
        self.0.borrow().ended
    }

    /// `window` is its window, for [`Self::end`] to close.
    pub fn opened(&self, window: AnyWindowHandle) {
        self.0.borrow_mut().window = Some(window);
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

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use conduit_protocol::{TailscaleWebViewProxyDto, methods};
    use gpui_kit::{AppContext as _, Task, TestAppContext};

    use super::*;
    use crate::shell::sso::tailscale_proxy::with_current_rule;
    use crate::stores::rpc::fake::FakeDaemon;

    /// The lookup a window waits for answers before or after the sign-in is
    /// left: either way no window stays.
    #[gpui_kit::test]
    fn a_left_sign_in_keeps_no_window(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let none = TailscaleWebViewProxyDto {
            enabled: false,
            host: String::new(),
            port: 0,
            username: String::new(),
            password: String::new(),
            match_domains: vec![],
            excluded_domains: vec![],
        };
        daemon.returns::<methods::TailscaleWebviewProxy>(none);
        let temp = crate::temp_dir_for_test();
        cx.update(|cx| {
            let stores = crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx);
            crate::install_state_for_test(stores, cx)
        });
        for answered_first in [true, false] {
            let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
            let attempt = Attempt::default();
            let before = cx.update(|cx| cx.windows().len());
            let page = attempt.clone();
            let task = cx.update(|cx| {
                let open = move |_, cx: &mut App| {
                    if !page.ended() {
                        let window =
                            cx.open_window(Default::default(), |_, cx| cx.new(|_| gpui_kit::Empty));
                        page.opened(window.unwrap().into());
                    }
                    Task::ready(())
                };
                with_current_rule("https://ai.example/".into(), None, cx, open, |_| ())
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
            cx.foreground_executor().block_test(task);
            assert_eq!(
                cx.update(|cx| cx.windows().len()),
                before,
                "{answered_first}"
            );
        }
    }
}

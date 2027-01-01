//! What a refused setting of this page says.

use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

use conduit_protocol::NoticeLevel;
use gpui_kit::{App, AsyncApp, Entity};

use super::DirectPane;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::accounts::InSession;
use crate::stores::toasts::ToastStore;

/// Who is told that what was asked now is refused: the account session in charge, also
/// once the page is gone, and the Settings window with it.
pub(super) struct Refusal {
    toasts: Entity<ToastStore>,
    asked_in: InSession,
    press: Option<Press>,
}

/// How often each switch was pressed: the page's, and each refusal's that is still
/// to come, as the page can be gone by then.
#[derive(Clone, Default)]
pub(super) struct Presses(Rc<RefCell<HashMap<String, u64>>>);

/// One press of a switch.
struct Press {
    of: Presses,
    switch: String,
    number: u64,
}

impl Press {
    fn is_last(&self) -> bool {
        self.of.0.borrow().get(&self.switch) == Some(&self.number)
    }
}

impl DirectPane {
    pub(super) fn refusal(&self, cx: &App) -> Refusal {
        Refusal {
            toasts: self.stores.toasts.clone(),
            asked_in: InSession::now(&self.stores.accounts, cx),
            press: None,
        }
    }

    /// [`Self::refusal`] of `switch`, pressed now: told only while it isn't pressed
    /// again.
    pub(super) fn refusal_of_press(&self, switch: String, cx: &App) -> Refusal {
        let number = {
            let mut presses = self.presses.0.borrow_mut();
            let count = presses.entry(switch.clone()).or_default();
            *count += 1;
            *count
        };
        Refusal {
            press: Some(Press {
                of: self.presses.clone(),
                switch,
                number,
            }),
            ..self.refusal(cx)
        }
    }
}

impl Refusal {
    pub(super) fn tell(&self, words: impl FnOnce(&L10n) -> String, cx: &AsyncApp) {
        cx.update(|cx| {
            if self.press.as_ref().is_none_or(Press::is_last) && self.asked_in.lasts(cx) {
                let text = words(cx.l10n());
                (self.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{DirectConnectionList, methods};
    use gpui_kit::{Context, TestAppContext, Window};

    use super::super::{MENU_CONTEXT, MENU_IMAGES, MENU_SAFE};
    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    type Pick = fn(&mut DirectPane, &mut Window, &mut Context<DirectPane>);
    type Says = fn(&L10n) -> String;

    /// Each setting of the page, and what it says where it isn't saved.
    const PICKS: [(Pick, Says); 6] = [
        (
            |p, w, cx| p.choose(MENU_IMAGES, "4", w, cx),
            |l| l.direct_images_per_request_save_failed(),
        ),
        (
            |p, w, cx| p.choose(&format!("{MENU_CONTEXT}wren"), "4096", w, cx),
            |l| l.desktop_model_control_not_saved(),
        ),
        (
            |p, w, cx| p.choose(MENU_SAFE, "off", w, cx),
            |l| l.desktop_model_control_not_saved(),
        ),
        (
            |p, w, cx| p.set_history(false, w, cx),
            |l| l.desktop_model_control_not_saved(),
        ),
        (
            |p, w, cx| p.set_mcp_enabled("tides".into(), false, w, cx),
            |l| l.direct_mcp_save_failed(),
        ),
        (
            |p, w, cx| p.set_enabled("kiln".into(), false, w, cx),
            |l| l.direct_connection_save_failed(),
        ),
    ];

    fn refusing(cx: &mut TestAppContext) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let refused =
            |_: &serde_json::Value| Err(conduit_daemon::protocol::error("server.error", "refused"));
        daemon.on::<methods::DirectSetImagesPerRequest>(refused);
        daemon.on::<methods::DirectSetContextLimit>(refused);
        daemon.on::<methods::WebSearchSet>(refused);
        daemon.on::<methods::DirectSetHistory>(refused);
        daemon.on::<methods::McpSetEnabled>(refused);
        daemon.on::<methods::DirectSetEnabled>(refused);
        (daemon, stores)
    }

    fn told(stores: &Stores, cx: &mut TestAppContext) -> Vec<String> {
        stores.toasts.update(cx, |t, _| {
            let messages = t.toasts.iter().map(|t| t.message.clone()).collect();
            t.toasts.clear();
            messages
        })
    }

    /// A setting picked here that is not saved says so, also once Settings is closed.
    #[gpui_kit::test]
    fn a_refused_setting_is_told(cx: &mut TestAppContext) {
        let (daemon, stores) = refusing(cx);
        for (i, (pick, said)) in PICKS.into_iter().enumerate() {
            for closed in [false, true] {
                let held = [
                    daemon.hold::<methods::DirectSetImagesPerRequest>(),
                    daemon.hold::<methods::DirectSetContextLimit>(),
                    daemon.hold::<methods::WebSearchSet>(),
                    daemon.hold::<methods::DirectSetHistory>(),
                    daemon.hold::<methods::McpSetEnabled>(),
                    daemon.hold::<methods::DirectSetEnabled>(),
                ];
                let s = stores.clone();
                let (pane, vcx) =
                    cx.add_window_view(move |window, cx| DirectPane::new(s, window, cx));
                vcx.run_until_parked();
                pane.update_in(vcx, pick);
                vcx.run_until_parked();
                if closed {
                    vcx.update(|window, _| window.remove_window());
                    let gone = pane.downgrade();
                    drop(pane);
                    vcx.run_until_parked();
                    assert!(gone.upgrade().is_none());
                }
                drop(held);
                cx.run_until_parked();
                let said = said(&L10n::new("en"));
                assert_eq!(told(&stores, cx), [said], "pick {i}, closed: {closed}");
            }
        }
    }

    /// Pressed twice, and Settings closed before either is answered: only the newer
    /// press's refusal is told, of each switch.
    #[gpui_kit::test]
    fn with_settings_closed_only_the_last_press_is_told(cx: &mut TestAppContext) {
        let (daemon, stores) = refusing(cx);
        let error = || conduit_daemon::protocol::error("server.error", "refused");
        for (i, (press, said)) in PICKS.into_iter().enumerate().skip(3) {
            for newer_taken in [true, false] {
                // The older one is answered first, with the other answer.
                let taken = DirectConnectionList::default;
                match (i, newer_taken) {
                    (3, true) => {
                        daemon.once::<methods::DirectSetHistory>(Err(error()));
                        daemon.once::<methods::DirectSetHistory>(Ok(taken()));
                    }
                    (3, false) => {
                        daemon.once::<methods::DirectSetHistory>(Ok(taken()));
                    }
                    (4, true) => {
                        daemon.once::<methods::McpSetEnabled>(Err(error()));
                        daemon.once::<methods::McpSetEnabled>(Ok(Default::default()));
                    }
                    (4, false) => {
                        daemon.once::<methods::McpSetEnabled>(Ok(Default::default()));
                    }
                    (_, true) => {
                        daemon.once::<methods::DirectSetEnabled>(Err(error()));
                        daemon.once::<methods::DirectSetEnabled>(Ok(taken()));
                    }
                    (_, false) => {
                        daemon.once::<methods::DirectSetEnabled>(Ok(taken()));
                    }
                }
                let held = [
                    daemon.hold::<methods::DirectSetHistory>(),
                    daemon.hold::<methods::McpSetEnabled>(),
                    daemon.hold::<methods::DirectSetEnabled>(),
                ];
                let s = stores.clone();
                let (pane, vcx) =
                    cx.add_window_view(move |window, cx| DirectPane::new(s, window, cx));
                vcx.run_until_parked();
                pane.update_in(vcx, press);
                pane.update_in(vcx, press);
                vcx.update(|window, _| window.remove_window());
                let gone = pane.downgrade();
                drop(pane);
                vcx.run_until_parked();
                assert!(gone.upgrade().is_none());
                drop(held);
                cx.run_until_parked();
                let expected = match newer_taken {
                    true => vec![],
                    false => vec![said(&L10n::new("en"))],
                };
                let case = format!("pick {i}, newer taken: {newer_taken}");
                assert_eq!(told(&stores, cx), expected, "{case}");
            }
        }
    }

    /// Ordering: of two presses of the history switch the newer is refused while the
    /// older is out, or after it. That is told once, and the older one's refusal not.
    #[gpui_kit::test]
    fn the_last_history_switch_is_the_one_told(cx: &mut TestAppContext) {
        let (daemon, stores) = refusing(cx);
        let s = stores.clone();
        let (pane, _) = cx.add_window_view(move |window, cx| DirectPane::new(s, window, cx));
        cx.run_until_parked();
        let setting = L10n::new("en").desktop_model_control_not_saved();
        for (older_taken, newer_first) in
            [(true, true), (true, false), (false, true), (false, false)]
        {
            let case = format!("older taken: {older_taken}, newer first: {newer_first}");
            if older_taken {
                daemon.once::<methods::DirectSetHistory>(Ok(DirectConnectionList::default()));
            }
            let held = daemon.hold::<methods::DirectSetHistory>();
            let window = cx.windows()[0];
            for sync in [false, true] {
                window
                    .update(cx, |_, window, cx| {
                        pane.update(cx, |p, cx| p.set_history(sync, window, cx))
                    })
                    .unwrap();
            }
            cx.run_until_parked();
            match newer_first {
                true => held.release_newest(),
                false => held.release_one(),
            }
            cx.run_until_parked();
            let first = told(&stores, cx);
            assert_eq!(first.len(), usize::from(newer_first), "{case}");
            held.release();
            cx.run_until_parked();
            let all = [first, told(&stores, cx)].concat();
            assert_eq!(all, std::slice::from_ref(&setting), "{case}");
        }
    }
}

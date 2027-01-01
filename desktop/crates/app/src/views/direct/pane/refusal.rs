//! What a refused setting of this page says.

use conduit_protocol::NoticeLevel;
use gpui_kit::{App, Entity};

use super::DirectPane;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::accounts::InSession;
use crate::stores::toasts::ToastStore;

/// Who is told that what was asked now is refused: the account session in charge, also
/// once the page is gone.
pub(super) struct Refusal {
    toasts: Entity<ToastStore>,
    asked_in: InSession,
}

impl DirectPane {
    pub(super) fn refusal(&self, cx: &App) -> Refusal {
        Refusal {
            toasts: self.stores.toasts.clone(),
            asked_in: InSession::now(&self.stores.accounts, cx),
        }
    }
}

impl Refusal {
    pub(super) fn tell(&self, words: impl FnOnce(&L10n) -> String, cx: &mut App) {
        if self.asked_in.lasts(cx) {
            let text = words(cx.l10n());
            (self.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;
    use gpui_kit::{TestAppContext, VisualTestContext, Window};

    use super::super::{MENU_CONTEXT, MENU_IMAGES, MENU_SAFE};
    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A setting picked here that is not saved says so.
    #[gpui_kit::test]
    fn a_refused_setting_is_told(cx: &mut TestAppContext) {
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
        let toasts = stores.toasts.clone();
        let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
        vcx.run_until_parked();
        type Pick = fn(&mut DirectPane, &mut Window, &mut gpui_kit::Context<DirectPane>);
        let setting = "That setting couldn't be saved.";
        let picks: [(Pick, &str); 4] = [
            (
                |p, w, cx| p.choose(MENU_IMAGES, "4", w, cx),
                "Images per request could not be saved. Try again.",
            ),
            (
                |p, w, cx| p.choose(&format!("{MENU_CONTEXT}wren"), "4096", w, cx),
                setting,
            ),
            (|p, w, cx| p.choose(MENU_SAFE, "off", w, cx), setting),
            (|p, w, cx| p.set_history(false, w, cx), setting),
        ];
        let told = |vcx: &mut VisualTestContext| {
            toasts.update(vcx, |t, _| {
                let messages: Vec<_> = t.toasts.iter().map(|t| t.message.clone()).collect();
                t.toasts.clear();
                messages
            })
        };
        for (i, (pick, said)) in picks.into_iter().enumerate() {
            pane.update_in(vcx, pick);
            vcx.run_until_parked();
            assert_eq!(told(vcx), [said], "pick {i}");
        }
    }
}

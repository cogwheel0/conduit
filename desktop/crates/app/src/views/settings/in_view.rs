//! Which page of Settings is in view. The others are kept as they are: what becomes of a
//! save is said there too, but not seen.

use gpui_kit::App;

use super::Tab;
use crate::stores::Stores;

pub fn told(stores: &Stores, tab: Tab, cx: &mut App) {
    stores.prompts.update(cx, |p, _| {
        p.away = [tab != Tab::Personalization, tab != Tab::Chats];
    });
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::settings::SettingsStore;
    use crate::views::settings::SettingsView;

    /// A prompt refused is said by its page, or by a notice where another one is open by
    /// then.
    #[gpui_kit::test]
    fn a_page_out_of_view_says_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let refusal = || conduit_daemon::protocol::error("server.error", "no");
        daemon.on::<methods::SettingsSetAccount>(move |_| Err(refusal()));
        daemon.on::<methods::SettingsSetModelPrompt>(move |_| Err(refusal()));
        daemon.on::<methods::SettingsModelPrompt>(|p| {
            Ok(serde_json::json!({
                "modelId": p["modelId"], "editable": true, "writable": true, "prompt": "Old",
            }))
        });
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::stores::prompts::wire(&stores, cx);
            stores
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Personalization, window, cx)
        });
        let mut told = 0;
        for (page, own) in [(Tab::Personalization, true), (Tab::Chats, false)] {
            for now in [page, Tab::Language] {
                let held = (
                    daemon.hold::<methods::SettingsSetAccount>(),
                    daemon.hold::<methods::SettingsSetModelPrompt>(),
                );
                view.update_in(vcx, |v, window, cx| {
                    v.show_tab(page, cx);
                    if own {
                        let pane = v.personalization_pane(window, cx);
                        pane.update(cx, |p, cx| p.save_system_prompt(cx));
                    } else {
                        let pane = v.chats_pane(window, cx);
                        pane.update(cx, |p, cx| {
                            p.edit_prompt("m".into(), "m".into(), window, cx);
                            p.save_prompt(cx);
                        });
                    }
                });
                vcx.run_until_parked();
                view.update(vcx, |v, cx| v.show_tab(now, cx));
                drop(held);
                vcx.run_until_parked();
                told += usize::from(now != page);
                let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
                assert_eq!(said, told, "{page:?}, {now:?}");
            }
        }
    }
}

//! Which page of Settings is in view. The others are kept as they are: what becomes of a
//! save is said there too, but not seen.

use gpui_kit::App;

use super::Tab;
use crate::stores::Stores;

pub fn told(stores: &Stores, tab: Tab, cx: &mut App) {
    stores.prompts.update(cx, |p, _| {
        p.away = [tab != Tab::Personalization, tab != Tab::Chats];
    });
    (stores.profile).update(cx, |p, _| p.away = tab != Tab::Profile);
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ErrorCode, methods};
    use gpui_kit::{AppContext as _, Focusable as _, TestAppContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::profile::Photo;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::settings::SettingsStore;
    use crate::views::settings::SettingsView;

    /// What is refused is said by its page, or by a notice where another one is open by
    /// then.
    #[gpui_kit::test]
    fn a_page_out_of_view_says_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let refusal = || conduit_daemon::protocol::error("server.error", "no");
        daemon.on::<methods::SettingsSetAccount>(move |_| Err(refusal()));
        daemon.on::<methods::SettingsSetModelPrompt>(move |_| Err(refusal()));
        daemon.on::<methods::ProfileSetImage>(move |_| Err(refusal()));
        daemon.on::<methods::ProfileVariables>(|_| Ok(serde_json::json!({"variables": []})));
        daemon.on::<methods::ProfileVariablesUpdate>(|_| {
            let mut at_fault = conduit_daemon::RpcError::new(ErrorCode::InvalidParams);
            at_fault.args.insert("reason".into(), "name".into());
            at_fault.args.insert("row".into(), "0".into());
            Err(at_fault)
        });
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
            crate::stores::profile::wire(&stores, cx);
            // Without an account there is no Profile.
            let signed_in = list(vec![account("a", "Avery", true, true)]);
            stores.accounts.update(cx, |a, cx| a.adopt(signed_in, cx));
            stores
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Personalization, window, cx)
        });
        for (page, variables) in [
            (Tab::Personalization, false),
            (Tab::Chats, false),
            (Tab::Profile, false),
            (Tab::Profile, true),
        ] {
            for now in [page, Tab::Language] {
                let held = (
                    daemon.hold::<methods::SettingsSetAccount>(),
                    daemon.hold::<methods::SettingsSetModelPrompt>(),
                    daemon.hold::<methods::ProfileSetImage>(),
                    daemon.hold::<methods::ProfileVariablesUpdate>(),
                );
                let rows = view.update_in(vcx, |v, window, cx| {
                    v.show_tab(page, cx);
                    v.profile_pane(window, cx)
                });
                vcx.run_until_parked();
                view.update_in(vcx, |v, window, cx| {
                    match page {
                        Tab::Personalization => {
                            let pane = v.personalization_pane(window, cx);
                            pane.update(cx, |p, cx| p.save_system_prompt(cx));
                        }
                        Tab::Chats => {
                            let pane = v.chats_pane(window, cx);
                            pane.update(cx, |p, cx| {
                                p.edit_prompt("m".into(), "m".into(), window, cx);
                                p.save_prompt(cx);
                            });
                        }
                        _ if variables => rows.update(cx, |p, cx| {
                            if p.variables.rows.is_empty() {
                                p.add_variable(window, cx);
                            }
                            p.save_with_variables(None, window, cx);
                        }),
                        _ => rows.update(cx, |p, cx| p.set_photo(Photo::Initials, cx)),
                    }
                    v.rest_focus(window, cx);
                });
                vcx.run_until_parked();
                view.update(vcx, |v, cx| v.show_tab(now, cx));
                drop(held);
                vcx.run_until_parked();
                let said = (stores.toasts).update(vcx, |t, _| std::mem::take(&mut t.toasts).len());
                assert_eq!(said, usize::from(now != page), "{page:?}, {now:?}");
                let focused = rows.update_in(vcx, |p, window, cx| {
                    let row = p.variables.rows.first();
                    row.is_some_and(|row| row.name.read(cx).focus_handle(cx).is_focused(window))
                });
                assert_eq!(focused, variables && now == page, "the keyboard, {now:?}");
            }
        }
    }
}

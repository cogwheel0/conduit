//! The Dock icon's menu: the phone's home-screen quick actions (New Chat,
//! Voice Call) and Quick Ask, each the way the app's own link of that kind
//! goes ([`open_request`]): a new chat in the main window; a voice call in a
//! new chat (never the toggling Voice Call action); the Quick Ask panel.
//!
//! Voice Call is left out while the account may not call from a new chat,
//! as the phone leaves it out of the app icon's menu.

use conduit_protocol::{ComposerOptionsQuery, Event, methods};
use gpui_kit::{App, Global, MenuItem, Task};

use super::{OpenRequest, open_request};
use crate::AppState;
use crate::actions::{DockNewChat, DockQuickAsk, DockVoiceCall};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::connection::ConnectionEvent;

/// Whether a new chat's calls are switched off, as last read.
#[derive(Default)]
struct Calls {
    off: bool,
    /// Who was in charge then, in the daemon's words.
    account: String,
    _read: Option<Task<()>>,
}

impl Calls {
    /// The answer for `account` is in: calls are `off`, or None where the read
    /// failed. Another account's answer doesn't stand then: what this one may
    /// do is not known, and a call it may not make is refused with the reason.
    /// Whether the menu changes.
    fn said(&mut self, account: String, off: Option<bool>) -> bool {
        let same = self.account == account;
        let off = off.unwrap_or(same && self.off);
        self.account = account;
        std::mem::replace(&mut self.off, off) != off
    }
}

impl Global for Calls {}

/// The menu, and what its items do.
pub fn install(cx: &mut App) {
    cx.on_action(|_: &DockNewChat, cx| {
        log::info!("dock menu: new chat");
        cx.defer(|cx| {
            open_request(
                OpenRequest::NewChat {
                    text: None,
                    files: vec![],
                },
                cx,
            )
        });
    });
    cx.on_action(|_: &DockVoiceCall, cx| {
        log::info!("dock menu: voice call");
        cx.defer(|cx| open_request(OpenRequest::VoiceCall, cx));
    });
    cx.on_action(|_: &DockQuickAsk, cx| {
        log::info!("dock menu: quick ask");
        cx.defer(|cx| open_request(OpenRequest::QuickAsk { text: None }, cx));
    });
    set_menu(cx);
    let Some(connection) = cx.try_global::<AppState>().map(|s| s.connection.clone()) else {
        return;
    };
    cx.subscribe(&connection, |_, event, cx| {
        let again = match event {
            ConnectionEvent::Connected { .. } => true,
            ConnectionEvent::Daemon(event) => {
                matches!(
                    event.as_ref(),
                    Event::ModelsChanged | Event::AccountsChanged(_)
                )
            }
            _ => false,
        };
        if again {
            read_calls(cx);
        }
    })
    .detach();
}

/// Asks whether a new chat may be called from. The newest read is the one
/// that counts: it drops the one before.
fn read_calls(cx: &mut App) {
    let Some(connection) = cx.try_global::<AppState>().map(|s| s.connection.clone()) else {
        return;
    };
    // As the events say it: the list of accounts can be older than they are.
    let account = (cx.global::<AppState>().stores.interface.read(cx))
        .in_charge()
        .to_string();
    let rpc = connection.read(cx).rpc();
    let call = rpc.call::<methods::ComposerOptions>(&ComposerOptionsQuery::default());
    let read = cx.spawn(async move |cx| {
        let off = call.await.ok().map(|o| !o.voice_call_allowed);
        cx.update(|cx| {
            if cx.default_global::<Calls>().said(account, off) {
                set_menu(cx);
            }
        });
    });
    cx.default_global::<Calls>()._read = Some(read);
}

/// The Dock menu's items, in the app's language (again when it changes).
pub fn set_menu(cx: &mut App) {
    let (l10n, calls) = (cx.l10n().clone(), !cx.default_global::<Calls>().off);
    cx.set_dock_menu(items(&l10n, calls));
    super::relabel_tray(cx);
}

/// Whether the menus have Voice Call.
#[cfg(target_os = "macos")]
pub(super) fn calls(cx: &App) -> bool {
    cx.try_global::<Calls>().is_none_or(|calls| !calls.off)
}

/// The Dock menu's titles and actions, in order; `calls`: with Voice Call.
fn items(l10n: &L10n, calls: bool) -> Vec<MenuItem> {
    let mut items = vec![MenuItem::action(l10n.new_chat(), DockNewChat)];
    if calls {
        items.push(MenuItem::action(l10n.voice_call_title(), DockVoiceCall));
    }
    items.push(MenuItem::action(
        l10n.desktop_tray_quick_ask(),
        DockQuickAsk,
    ));
    items
}

#[cfg(test)]
mod tests {
    use conduit_protocol::AccountsChanged;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn titles(locale: &str, calls: bool) -> Vec<String> {
        items(&L10n::new(locale), calls)
            .into_iter()
            .map(|item| match item {
                MenuItem::Action { name, .. } => name.to_string(),
                _ => String::new(),
            })
            .collect()
    }

    /// Voice Call left out for one account is not left out for the next one
    /// when what that one may do can't be read.
    #[test]
    fn a_failed_read_keeps_only_the_same_accounts_answer() {
        let mut calls = Calls::default();
        assert!(calls.said("harbour".into(), Some(true)));
        assert!(!calls.said("harbour".into(), None));
        assert!(calls.off);
        assert!(calls.said("orchard".into(), None));
        assert!(!calls.off);
    }

    /// The event comes before the list that names the new account: what is
    /// read then, and later on, is that account's.
    #[gpui_kit::test]
    fn an_account_change_counts_before_the_list_says_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::stores::interface::wire(&stores, cx);
            crate::install_state_for_test(stores.clone(), cx);
            install(cx);
            stores
        });
        stores.accounts.update(cx, |a, cx| {
            a.list = Some(conduit_protocol::AccountList {
                in_charge: "harbour".into(),
                ..list(vec![account("harbour", "Avery", true, true)])
            });
            cx.notify();
        });
        // What the server says of calls, or that it can't be read.
        let left_out_after = |event: Event, allowed: Option<bool>, cx: &mut TestAppContext| {
            match allowed {
                Some(voice_call_allowed) => {
                    daemon.returns::<methods::ComposerOptions>(conduit_protocol::ComposerOptions {
                        voice_call_allowed,
                        ..Default::default()
                    })
                }
                None => daemon.on::<methods::ComposerOptions>(|_| {
                    Err(conduit_daemon::protocol::error(
                        conduit_daemon::protocol::codes::INVALID_PARAMS,
                        "no",
                    ))
                }),
            };
            let event = ConnectionEvent::Daemon(Box::new(event));
            (stores.connection).update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
            cx.update(|cx| cx.default_global::<Calls>().off)
        };
        assert!(left_out_after(Event::ModelsChanged, Some(false), cx));
        assert!(left_out_after(Event::ModelsChanged, None, cx));

        let changed = Event::AccountsChanged(AccountsChanged {
            active_account_id: Some("orchard".into()),
            in_charge: "orchard".into(),
        });
        assert!(!left_out_after(changed, None, cx));
        let listed = (stores.accounts).read_with(cx, |a, _| a.active().map(|a| a.id.clone()));
        assert_eq!(listed.as_deref(), Some("harbour"));

        assert!(left_out_after(Event::ModelsChanged, Some(false), cx));
        assert!(left_out_after(Event::ModelsChanged, None, cx));
    }

    #[test]
    fn the_dock_menu_has_the_phones_quick_actions_and_quick_ask_in_every_language() {
        assert_eq!(titles("en", true), ["New Chat", "Voice Call", "Quick Ask"]);
        assert_eq!(titles("en", false), ["New Chat", "Quick Ask"]);
        for locale in crate::l10n::LOCALES {
            let words = titles(locale, true);
            assert_eq!(words.len(), 3, "{locale}");
            assert!(words.iter().all(|w| !w.is_empty()), "{locale}: {words:?}");
        }
    }
}

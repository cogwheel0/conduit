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
    _read: Option<Task<()>>,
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
    let rpc = connection.read(cx).rpc();
    let call = rpc.call::<methods::ComposerOptions>(&ComposerOptionsQuery::default());
    let read = cx.spawn(async move |cx| {
        let Ok(options) = call.await else {
            return;
        };
        cx.update(|cx| {
            let off = !options.voice_call_allowed;
            if std::mem::replace(&mut cx.default_global::<Calls>().off, off) != off {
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
    use super::*;

    fn titles(locale: &str, calls: bool) -> Vec<String> {
        items(&L10n::new(locale), calls)
            .into_iter()
            .map(|item| match item {
                MenuItem::Action { name, .. } => name.to_string(),
                _ => String::new(),
            })
            .collect()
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

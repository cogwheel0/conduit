//! What the card of an answer that waits to go out says and offers: Retry and Remove, or
//! in place of Retry what it waits for: Use https where its server, saved with
//! `http`, takes messages at its `https` address only, and the sign-in of the
//! proxy in front of it, or the server's settings where that has no window.

use std::collections::BTreeMap;

use conduit_protocol::{NoticeLevel, ServerUseHttpsRequest};
use futures::channel::oneshot;
use gpui_kit::{App, AsyncApp, Entity, WeakEntity, Window};

use crate::l10n::ActiveL10n as _;
use crate::stores::accounts::AccountsStore;
use crate::stores::chat::{ChatStore, QueuedState};
use crate::views::https_address::{Moved, is_http, use_https};
use crate::views::proxy_sign_in_again::{self, Way};

/// What a queued answer's button does.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum QueuedAction {
    Retry,
    RetryWithout,
    /// Moves the server's saved address to `https`, which sends the answer's
    /// request, in place of a Retry that `http` would only send on again.
    UseHttps,
    /// Opens the sign-in of the proxy in front of the server, which lets the
    /// answer's request through.
    SignInToProxy,
    /// Opens the server's settings, where the proxy's page has no window.
    ServerSettings,
    Remove,
}

/// The buttons an answer waiting to go out offers, in order: Retry (and
/// Retry Without Reasoning Effort, when the provider refused the effort),
/// then Remove; Use https in place of Retry where the server takes messages
/// only there, and the `way` through its proxy where that asks; only Remove
/// when its parent is gone, where Retry would be refused again.
pub fn queued_actions(
    state: QueuedState,
    reasoning_effort_rejected: bool,
    way: Way,
) -> Vec<QueuedAction> {
    if state == QueuedState::ParentGone {
        return vec![QueuedAction::Remove];
    }
    let mut actions = vec![match state {
        QueuedState::HttpsOnly => QueuedAction::UseHttps,
        QueuedState::ProxySignIn if way == Way::Header => QueuedAction::ServerSettings,
        QueuedState::ProxySignIn => QueuedAction::SignInToProxy,
        _ => QueuedAction::Retry,
    }];
    if reasoning_effort_rejected {
        actions.push(QueuedAction::RetryWithout);
    }
    actions.push(QueuedAction::Remove);
    actions
}

/// `action` was pressed on the card of answer `message`.
pub(super) fn press(
    action: QueuedAction,
    store: &WeakEntity<ChatStore>,
    message: &str,
    window: &mut Window,
    cx: &mut App,
) {
    let _ = match action {
        QueuedAction::UseHttps => return start(store, window, cx),
        QueuedAction::SignInToProxy => return proxy_sign_in_again::ask(cx),
        QueuedAction::ServerSettings => return proxy_sign_in_again::open_server_settings(cx),
        QueuedAction::Retry => store.update(cx, |s, cx| s.retry_queued(message, false, cx)),
        QueuedAction::RetryWithout => store.update(cx, |s, cx| s.retry_queued(message, true, cx)),
        QueuedAction::Remove => store.update(cx, |s, cx| s.remove_queued(message, cx)),
    };
}

/// In [`ChatStore::queued_busy`] while the address moves: once for all the
/// cards of the chat, as they wait for the same address.
const MOVING: &str = "use-https";

/// Whether the address is on its way.
pub(in crate::views::chat) fn moving(store: &WeakEntity<ChatStore>, cx: &App) -> bool {
    (store.upgrade()).is_some_and(|s| s.read(cx).queued_busy.contains(MOVING))
}

/// Whether what failed because of the `http` address of the account's server can
/// be helped: that address is in use still. An answer says why it failed for good.
pub fn https_can_help(cx: &App) -> bool {
    https_helps(cx).is_some()
}

/// The account in charge, where [`https_can_help`] it.
pub fn https_helps(cx: &App) -> Option<String> {
    let accounts = cx.try_global::<crate::AppState>()?.stores.accounts.read(cx);
    let active = accounts.active()?;
    (!accounts.libre_chat_in_charge() && is_http(&active.connection.url)).then(|| active.id.clone())
}

/// Whether the account in charge is at its server's `https` address: what failed
/// for the `http` one is helped already.
pub fn https_in_use(cx: &App) -> bool {
    let Some(state) = cx.try_global::<crate::AppState>() else {
        return false;
    };
    let accounts = state.stores.accounts.read(cx);
    !accounts.libre_chat_in_charge()
        && (accounts.active()).is_some_and(|a| !is_http(&a.connection.url))
}

/// Whether a refusal with `args` was for that address.
pub fn refused_for_https(args: &BTreeMap<String, String>) -> bool {
    let is = |key: &str, value: &str| args.get(key).is_some_and(|v| v == value);
    is("reason", "httpsOnly") || is("reason", "answerFailure") && is("failure", "httpsOnly")
}

/// [`start`] from the card of an answer of `store`, once for the whole chat. The
/// message goes out by itself once the address is there; one that failed is asked
/// again by hand.
pub(in crate::views::chat) fn start(
    store: &WeakEntity<ChatStore>,
    window: &mut Window,
    cx: &mut App,
) {
    let began = store.update(cx, |s, cx| {
        cx.notify();
        s.queued_busy.insert(MOVING.to_string())
    });
    if !began.unwrap_or(false) {
        return;
    }
    let store = store.clone();
    use_https_address(window, cx, move |cx| {
        let _ = store.update(cx, |s, cx| {
            s.queued_busy.remove(MOVING);
            cx.notify();
        });
    });
}

/// Moves the address in use of the account's server to its `https` one, asking
/// what the core asks, and tells `ended`: once moved, not before
/// [`address_known`], or the old address would be offered to be moved again. What
/// went wrong is said, also when what it was pressed on is gone by then.
pub fn use_https_address(
    window: &mut Window,
    cx: &mut App,
    ended: impl FnOnce(&mut App) + 'static,
) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return ended(cx);
    };
    let Some(account_id) = stores.accounts.read(cx).active().map(|a| a.id.clone()) else {
        return ended(cx);
    };
    let l10n = cx.l10n().clone();
    let rpc = stores.connection.read(cx).rpc();
    let request = ServerUseHttpsRequest {
        account_id: Some(account_id.clone()),
        server: None,
        address: None,
        confirmation_id: None,
        send_session_confirmed: false,
        stop_replies: false,
    };
    let asked = stores.accounts.read(cx).scope_key();
    window
        .spawn(cx, async move |cx| {
            let moved = use_https(&rpc, request, &l10n, cx).await;
            stores.accounts.update(cx, |a, cx| a.refresh(cx));
            if matches!(moved, Moved::Done) {
                address_known(&stores.accounts, account_id, cx).await;
            }
            // Also once the window is gone.
            gpui_kit::AsyncApp::update(cx, ended);
            if let Moved::Failed(why) = moved {
                gpui_kit::AsyncApp::update(cx, |cx| {
                    if !stores.accounts.read(cx).is_another(&asked) {
                        (stores.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, why, cx));
                    }
                });
            }
        })
        .detach();
}

/// Waits until `account`, just moved, is no longer in charge at an `http` address.
/// A list that couldn't be read ends it, too: nothing else is on its way.
async fn address_known(accounts: &Entity<AccountsStore>, account: String, cx: &mut AsyncApp) {
    let (tell, told) = oneshot::channel();
    let mut tell = Some(tell);
    let heard = cx.update(|cx| {
        (https_helps(cx).as_ref() == Some(&account)).then(|| {
            cx.observe(accounts, move |accounts, cx| {
                let old = https_helps(cx).as_ref() == Some(&account);
                if (!old || accounts.read(cx).load_error.is_some())
                    && let Some(tell) = tell.take()
                {
                    let _ = tell.send(());
                }
            })
        })
    });
    if heard.is_some() {
        let _ = told.await;
    }
}

/// What an answer waiting to go out says, title and message, as its banner
/// shows them and screen readers hear them.
pub fn queued_words(
    state: crate::stores::chat::QueuedState,
    l10n: &crate::l10n::L10n,
    way: Way,
) -> (String, String) {
    use crate::stores::chat::QueuedState as Q;
    use crate::views::words::{queued_always as always_words, queued_failed};
    match state {
        Q::Failed {
            settings_unread,
            not_allowed,
        } => queued_failed(settings_unread, not_allowed, l10n),
        // Its message names Retry, which is not offered: the title alone.
        Q::ParentGone => (l10n.chat_queued_failed_title(), String::new()),
        Q::Offline => (
            l10n.chat_queued_offline_title(),
            l10n.chat_queued_offline_message(),
        ),
        Q::Pending => (
            l10n.chat_queued_pending_title(),
            l10n.chat_queued_pending_message(),
        ),
        Q::SettingsUnread => (l10n.chat_queued_pending_title(), l10n.settings_unread()),
        Q::HttpsOnly => (l10n.chat_queued_pending_title(), l10n.queued_needs_https()),
        Q::ProxySignIn => (l10n.chat_queued_pending_title(), way.asks(l10n)),
        Q::Always { offline, reason } => always_words(offline, reason, l10n),
    }
}

/// [`queued_words`] as one announcement, and how urgently it is heard: a
/// failure interrupts, as an answer's does.
pub fn queued_announcement(
    state: crate::stores::chat::QueuedState,
    l10n: &crate::l10n::L10n,
    way: Way,
) -> (String, conduit_components::announce::Priority) {
    use conduit_components::announce::Priority;
    let (title, message) = queued_words(state, l10n, way);
    let priority = match state {
        crate::stores::chat::QueuedState::Failed { .. }
        | crate::stores::chat::QueuedState::ParentGone => Priority::High,
        _ => Priority::Medium,
    };
    (queued_said(&title, &message), priority)
}

/// A queued answer's title and message as one sentence each.
pub(super) fn queued_said(title: &str, message: &str) -> String {
    if message.is_empty() {
        format!("{title}.")
    } else {
        format!("{title}. {message}")
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::shell::sheet::AutoAnswer;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// The active account's address moves, one move at a time, once the user
    /// has agreed to what is asked; a failure is said, a no is not.
    #[gpui_kit::test]
    fn the_cards_button_moves_the_address_in_use(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::install_state_for_test(stores.clone(), cx);
            stores
        });
        stores.accounts.update(cx, |a, cx| {
            let two = vec![
                account("b", "Blake", false, true),
                account("a", "Avery", true, true),
            ];
            a.adopt(list(two), cx)
        });
        let store = cx.new(|cx| {
            ChatStore::new(
                daemon.rpc(),
                std::rc::Rc::new(|_, _| {}),
                "chat-1".into(),
                cx,
            )
        });
        let weak = store.downgrade();
        let vcx = cx.add_empty_window();
        for (yes, answer, sent, said) in [
            (false, json!({"outcome": "done"}), 1, 0),
            (true, json!({"outcome": "done"}), 2, 0),
            (
                true,
                json!({"outcome": "notSaved", "problem": "unreachable"}),
                2,
                1,
            ),
        ] {
            let before = daemon.calls::<methods::ServersUseHttps>().len();
            daemon.on::<methods::ServersUseHttps>(move |asked| {
                Ok(if asked["sendSessionConfirmed"] == true {
                    answer.clone()
                } else {
                    json!({"outcome": "needsConfirmation", "confirmation": "sendSession", "host": "chat.example"})
                })
            });
            vcx.update(|window, cx| {
                cx.set_global(AutoAnswer(Some(yes)));
                start(&weak, window, cx);
                start(&weak, window, cx);
                assert!(moving(&weak, cx));
            });
            vcx.run_until_parked();
            let calls = daemon.calls::<methods::ServersUseHttps>();
            assert_eq!(calls.len() - before, sent, "{yes}");
            assert_eq!(calls[before]["accountId"], "a");
            assert!(calls[before].get("address").is_none());
            vcx.update(|_, cx| assert!(!moving(&weak, cx)));
            stores
                .toasts
                .read_with(vcx, |t, _| assert_eq!(t.toasts.len(), said));
        }
    }

    /// A request refused because the message it follows is gone offers only
    /// Remove, and says nothing of a Retry; any other failure keeps Retry.
    #[test]
    fn a_request_whose_parent_is_gone_offers_only_remove() {
        use crate::stores::chat::QueuedState as Q;
        let l10n = crate::l10n::L10n::new("en");
        let gone = conduit_protocol::QueuedCompletionDto {
            failed: true,
            parent_gone: true,
            ..Default::default()
        };
        assert_eq!(Q::of(&gone), Q::ParentGone);
        assert_eq!(
            queued_actions(Q::ParentGone, true, Way::Again),
            vec![QueuedAction::Remove]
        );
        let (title, message) = queued_words(Q::ParentGone, &l10n, Way::Again);
        assert_eq!(title, l10n.chat_queued_failed_title());
        assert!(message.is_empty());
        assert_eq!(
            queued_announcement(Q::ParentGone, &l10n, Way::Again).0,
            format!("{title}.")
        );
        // Without a window for the proxy's page, the way through is a header.
        for (way, action, words) in [
            (
                Way::Again,
                QueuedAction::SignInToProxy,
                l10n.proxy_sign_in_ended(),
            ),
            (
                Way::First,
                QueuedAction::SignInToProxy,
                l10n.proxy_auth_required(),
            ),
            (
                Way::Header,
                QueuedAction::ServerSettings,
                l10n.desktop_proxy_needs_header(),
            ),
        ] {
            assert_eq!(
                queued_actions(Q::ProxySignIn, false, way),
                vec![action, QueuedAction::Remove]
            );
            assert_eq!(queued_words(Q::ProxySignIn, &l10n, way).1, words);
        }
        let failed = Q::Failed {
            settings_unread: false,
            not_allowed: false,
        };
        assert_eq!(
            queued_actions(failed, true, Way::Again),
            vec![
                QueuedAction::Retry,
                QueuedAction::RetryWithout,
                QueuedAction::Remove
            ]
        );
    }
}

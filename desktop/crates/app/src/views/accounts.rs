//! The Accounts page (Settings › Accounts) and the account changes other
//! views start: switch, sign out (hand-over to the next account), remove,
//! each confirmed with a native sheet where it loses something, and asked
//! again when a reply is still being written (`blockedByActiveReply`).

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, ClickHandler, grouped, setting_row};
use conduit_components::views::model::{Account, Backend};
use conduit_components::views::settings::{AccountActions, accounts_list_with};
use conduit_protocol::{
    AccountChangeOutcome, AccountSummary, LibreChatAccountSummary, LibreChatUnreadAccountSummary,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, Div, Role, SharedString, Window, div, px};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::accounts::{AccountChange, display_name, libre_chat_display_name};
use crate::views::privacy;

/// The sheet that asks before stopping a reply for `change`.
fn reply_sheet(change: &AccountChange, l10n: &L10n) -> SheetSpec {
    let (body, confirm) = if change.signs_out() {
        (
            l10n.accounts_sign_out_stops_reply(),
            l10n.desktop_sign_out_anyway(),
        )
    } else {
        (
            l10n.accounts_switch_stops_reply(),
            l10n.desktop_switch_anyway(),
        )
    };
    SheetSpec::new(
        l10n.desktop_reply_in_progress(),
        body,
        confirm,
        l10n.cancel(),
    )
}

/// Runs `change`; when the daemon refuses it because a reply is being
/// written, asks with a sheet and repeats it with `force`.
pub fn change_account(stores: &Stores, change: AccountChange, window: &mut Window, cx: &mut App) {
    let accounts = stores.accounts.clone();
    let task = accounts.update(cx, |a, cx| a.change(change.clone(), false, cx));
    let handle = window.window_handle();
    let l10n = cx.l10n().clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let Ok(result) = task.await else { return };
        if result.outcome != AccountChangeOutcome::BlockedByActiveReply {
            return;
        }
        let spec = reply_sheet(&change, &l10n);
        let Ok(ask) = handle.update(cx, |_, window, cx| present_sheet(window, spec, cx)) else {
            return;
        };
        if ask.await {
            if let Some(task) = accounts.update(cx, |a, cx| a.confirm_blocked(cx)) {
                task.detach();
            }
        } else {
            accounts.update(cx, |a, cx| a.dismiss_blocked(cx));
        }
    })
    .detach();
}

/// Asks with `spec` first, then [`change_account`].
pub fn confirm_change(
    stores: &Stores,
    spec: SheetSpec,
    change: AccountChange,
    window: &mut Window,
    cx: &mut App,
) {
    let ask = present_sheet(window, spec, cx);
    let handle = window.window_handle();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        let _ = handle.update(cx, |_, window, cx| {
            change_account(&stores, change, window, cx)
        });
    })
    .detach();
}

/// The sheet for signing out of (and removing) `name`.
pub fn sign_out_sheet(name: &str, l10n: &L10n) -> SheetSpec {
    SheetSpec::new(
        l10n.accounts_sign_out_confirm_title(name),
        l10n.accounts_sign_out_confirm_message_here(),
        l10n.desktop_sign_out(),
        l10n.cancel(),
    )
    .destructive()
}

/// Sign out of the active account; the next one takes over.
pub fn sign_out_active(stores: &Stores, window: &mut Window, cx: &mut App) {
    let name = {
        let store = stores.accounts.read(cx);
        if store.libre_chat_in_charge() {
            store.libre_chat_active().map(libre_chat_display_name)
        } else {
            store.active().map(display_name)
        }
    };
    let Some(name) = name else {
        return;
    };
    let name = privacy::name(&name, cx);
    let spec = sign_out_sheet(&name, cx.l10n());
    confirm_change(stores, spec, AccountChange::SignOut, window, cx);
}

/// Sign out of `account_id` and remove it with its local data.
pub fn remove_account(stores: &Stores, account_id: &str, window: &mut Window, cx: &mut App) {
    let name = {
        let store = stores.accounts.read(cx);
        store
            .accounts()
            .iter()
            .find(|a| a.id == account_id)
            .map(display_name)
            .or_else(|| {
                store
                    .libre_chat_accounts()
                    .iter()
                    .find(|a| a.id == account_id)
                    .map(libre_chat_display_name)
            })
    };
    let Some(name) = name else {
        return;
    };
    let name = privacy::name(&name, cx);
    let spec = sign_out_sheet(&name, cx.l10n());
    confirm_change(
        stores,
        spec,
        AccountChange::Remove {
            account_id: account_id.to_string(),
        },
        window,
        cx,
    );
}

/// Forget the saved LibreChat account `entry` that can't be read, asking first.
fn remove_unread(
    stores: &Stores,
    entry: &LibreChatUnreadAccountSummary,
    window: &mut Window,
    cx: &mut App,
) {
    let l10n = cx.l10n();
    let message = l10n.accounts_sign_out_confirm_message_here();
    let host = entry.host.as_ref().map(|h| privacy::host(h, cx));
    let spec = SheetSpec::new(
        l10n.libre_chat_account_unread(),
        host.map_or(message.clone(), |host| format!("{host}\n\n{message}")),
        l10n.browser_sign_in_remove(),
        l10n.cancel(),
    )
    .destructive();
    let account_id = entry.id.clone();
    confirm_change(
        stores,
        spec,
        AccountChange::Remove { account_id },
        window,
        cx,
    );
}

/// The saved LibreChat accounts that can't be read, each with Remove.
fn unread_accounts(stores: &Stores, cx: &App) -> Option<Div> {
    let l10n = cx.l10n().clone();
    let store = stores.accounts.read(cx);
    let list = store.list.as_ref()?;
    let rows: Vec<AnyElement> = list
        .unread_libre_chat_accounts
        .iter()
        .map(|entry| {
            let (stores, unread) = (stores.clone(), entry.clone());
            let id = &entry.id;
            let remove = Button::new(
                SharedString::from(format!("remove-{id}")),
                l10n.browser_sign_in_remove(),
            )
            .disabled(store.busy.is_some())
            .on_click(Rc::new(move |_, window, cx| {
                remove_unread(&stores, &unread, window, cx);
            }));
            let title = l10n.libre_chat_account_unread();
            let host = entry.host.as_ref().map(|h| privacy::host(h, cx));
            let spoken = [Some(title.clone()), host.clone()].into_iter().flatten();
            setting_row(title, host.map(SharedString::from), remove, cx)
                .id(SharedString::from(format!("unread-{id}")))
                .role(Role::Group)
                .aria_label(SharedString::from(spoken.collect::<Vec<_>>().join(", ")))
                .into_any_element()
        })
        .collect();
    (!rows.is_empty()).then(|| grouped(rows, cx))
}

/// An account as the components draw it (names masked in `--shots`).
pub fn account_row(a: &AccountSummary, cx: &App) -> Account {
    let email = a
        .user
        .as_ref()
        .and_then(|u| u.email.clone())
        .unwrap_or_default();
    Account {
        id: a.id.clone().into(),
        name: privacy::name(&display_name(a), cx).into(),
        email: privacy::email(&email, cx).into(),
        server: privacy::host(&a.connection.name, cx).into(),
        backend: Backend::OpenWebUi,
        active: a.is_active,
        needs_sign_in: !a.has_session,
    }
}

/// A LibreChat account as the components draw it (names masked in
/// `--shots`).
pub fn libre_chat_account_row(a: &LibreChatAccountSummary, cx: &App) -> Account {
    let email = a
        .user
        .as_ref()
        .and_then(|u| u.email.clone())
        .unwrap_or_default();
    Account {
        id: a.id.clone().into(),
        name: privacy::name(&libre_chat_display_name(a), cx).into(),
        email: privacy::email(&email, cx).into(),
        server: privacy::host(&a.title, cx).into(),
        backend: Backend::LibreChat,
        active: a.is_active,
        needs_sign_in: !a.has_session,
    }
}

/// The accounts on this device: Open WebUI's, then LibreChat's, as the
/// phone lists them; the one marked active is the account in charge of the
/// chats (Settings › Accounts and the sidebar's account menu).
pub fn device_accounts(stores: &Stores, cx: &App) -> Vec<Account> {
    let store = stores.accounts.read(cx);
    let libre_chat = store.libre_chat_in_charge();
    store
        .accounts()
        .iter()
        .map(|a| {
            let mut row = account_row(a, cx);
            row.active &= !libre_chat;
            row
        })
        .chain(store.libre_chat_accounts().iter().map(|a| {
            let mut row = libre_chat_account_row(a, cx);
            row.active &= libre_chat;
            row
        }))
        .collect()
}

/// Switch to account `id` (an account row's Switch).
pub fn switch_to(stores: &Stores, id: &str, window: &mut Window, cx: &mut App) {
    change_account(
        stores,
        AccountChange::Switch {
            account_id: id.to_string(),
        },
        window,
        cx,
    );
}

/// Switch to account `id`, whose session is gone; its sign-in follows in
/// the setup window (an account row's Sign In).
pub fn sign_in_to(stores: &Stores, id: &str, window: &mut Window, cx: &mut App) {
    switch_to(stores, id, window, cx);
    crate::open_main_window(cx);
}

/// The Accounts tab's sections. `on_add` opens Add Account's sheet;
/// `on_more` opens the row's menu.
pub fn accounts_sections(
    stores: &Stores,
    on_add: ClickHandler,
    on_more: conduit_components::views::settings::AccountHandler,
    cx: &App,
) -> Vec<AnyElement> {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let store = stores.accounts.read(cx);
    let rows = device_accounts(stores, cx);
    let changing = signing_in_id(store.busy.as_ref());
    let adding = store.adding();
    let signing = store
        .accounts()
        .iter()
        .find(|a| signing_in(&a.id, a.is_active, a.has_session, changing, adding))
        .map(|a| SharedString::from(a.id.clone()));
    // Any change running on an account holds its buttons (a removal too).
    let busy = store
        .busy
        .as_ref()
        .and_then(|c| c.account_id())
        .map(|id| SharedString::from(id.to_string()))
        .or_else(|| signing.clone());
    let switch = {
        let stores = stores.clone();
        Rc::new(move |id: &str, window: &mut Window, cx: &mut App| {
            switch_to(&stores, id, window, cx)
        })
    };
    let sign_in = {
        let stores = stores.clone();
        Rc::new(move |id: &str, window: &mut Window, cx: &mut App| {
            sign_in_to(&stores, id, window, cx)
        })
    };
    let actions = AccountActions {
        on_switch: Some(switch),
        on_sign_in: Some(sign_in),
        on_more: Some(on_more),
        busy,
        signing_in: signing,
    };
    let list: AnyElement = if rows.is_empty() {
        grouped(
            vec![
                setting_row(l10n.desktop_settings_no_servers(), None, div(), cx).into_any_element(),
            ],
            cx,
        )
        .into_any_element()
    } else {
        accounts_list_with(&rows, &actions, cx).into_any_element()
    };
    let footer: Div = div()
        .flex()
        .items_center()
        .justify_between()
        .gap(px(8.))
        .child(
            div()
                // Wraps before it pushes the button out of a narrow window.
                .flex_1()
                .min_w_0()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(l10n.accounts_add_account_message()),
        )
        .child(
            Button::new("add-account", l10n.desktop_add_account_ellipsis())
                .icon(IconName::UserPlus)
                .disabled(store.busy.is_some())
                .on_click(on_add),
        );
    let unread = unread_accounts(stores, cx).map(|card| card.into_any_element());
    let mut out = vec![list];
    out.extend(unread);
    out.push(footer.into_any_element());
    out
}

/// The account a running change signs in to: a switch's (a removal or a
/// sign-out signs out, so it never reads "Signing in…").
pub fn signing_in_id(change: Option<&crate::stores::accounts::AccountChange>) -> Option<&str> {
    match change {
        Some(crate::stores::accounts::AccountChange::Switch { account_id }) => Some(account_id),
        _ => None,
    }
}

/// Whether account `id` is signing in: a change runs on it, or an account
/// being added is the active one and its first session isn't there yet
/// (its sign-in runs in the setup window). Such a row says "Signing in…",
/// never "Sign In Again…".
pub fn signing_in(
    id: &str,
    is_active: bool,
    has_session: bool,
    changing: Option<&str>,
    adding: bool,
) -> bool {
    changing == Some(id) || (adding && is_active && !has_session)
}

#[cfg(test)]
mod signing_in_tests {
    use super::signing_in;

    #[test]
    fn removing_an_account_is_not_signing_in_to_it() {
        use super::signing_in_id;
        use crate::stores::accounts::AccountChange;
        let remove = AccountChange::Remove {
            account_id: "a".into(),
        };
        let switch = AccountChange::Switch {
            account_id: "a".into(),
        };
        assert_eq!(signing_in_id(Some(&remove)), None);
        assert_eq!(signing_in_id(Some(&switch)), Some("a"));
        assert_eq!(signing_in_id(None), None);
    }

    #[test]
    fn an_account_being_added_signs_in_rather_than_asking_again() {
        assert!(
            signing_in("a", true, false, None, true),
            "first sign-in under way"
        );
        assert!(!signing_in("a", true, false, None, false), "a session gone");
        assert!(
            !signing_in("b", false, false, None, true),
            "not the one being added"
        );
        assert!(
            signing_in("b", false, true, Some("b"), false),
            "a switch running"
        );
        assert!(
            !signing_in("a", true, true, None, true),
            "already signed in"
        );
    }
}

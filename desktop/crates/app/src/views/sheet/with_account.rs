//! A sheet closes as the account it belongs to is in charge no longer.

use gpui_kit::{Context, Subscription};

use super::{Ending, OpenSheet, current, end_sheet};
use crate::stores::Stores;
use crate::stores::accounts::AccountsStore;

/// Closes the sheet whose body `cx` is once another account is in charge (a switch in
/// Settings, which has its own window), one of LibreChat's too, or none: what it shows
/// and would save belongs to the account it opened for, never to the next one. Edits go
/// with it, and nothing it was to reopen ([`super::after_dismiss`]) opens.
pub fn close_with_account<V: 'static>(stores: &Stores, cx: &mut Context<V>) -> Subscription {
    let opened = stores.accounts.read(cx).scope_in_session();
    close_once(stores, move |accounts| accounts.is_another(&opened), cx)
}

/// [`close_with_account`] for a sheet of Hermes's rooms. Their store starts over with
/// the Open WebUI account in use, and is the same under one LibreChat account after
/// another.
pub fn close_with_open_web_ui<V: 'static>(stores: &Stores, cx: &mut Context<V>) -> Subscription {
    let mut opened = None;
    let mut another = move |accounts: &AccountsStore| {
        // Not known, it is no other.
        let Some(list) = &accounts.list else {
            return false;
        };
        let now = list.active_account_id.clone();
        *opened.get_or_insert_with(|| now.clone()) != now
    };
    another(stores.accounts.read(cx));
    close_once(stores, another, cx)
}

fn close_once<V: 'static>(
    stores: &Stores,
    mut another: impl FnMut(&AccountsStore) -> bool + 'static,
    cx: &mut Context<V>,
) -> Subscription {
    cx.observe(&stores.accounts, move |_, accounts, cx| {
        if another(accounts.read(cx)) && current::<V>(cx).is_some_and(|body| body == cx.entity()) {
            // Closed for the switch, not by the user: nothing reopens, and a Quit
            // waiting on it is dropped.
            cx.default_global::<OpenSheet>().after = None;
            end_sheet(cx, Ending::ClosedForIt);
        }
    })
}

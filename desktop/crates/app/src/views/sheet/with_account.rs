//! A sheet closes as the account it belongs to is in charge no longer.

use gpui_kit::{AnyWindowHandle, App, Context, EntityId, Global, Subscription};

use super::{Ending, OpenSheet, current, end_sheet, once_sheet_window_gone};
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
    let body = Some(cx.entity_id());
    cx.set_global(Belongs {
        body,
        follows: true,
    });
    cx.observe(&stores.accounts, move |_, accounts, cx| {
        if another(accounts.read(cx)) && current::<V>(cx).is_some_and(|body| body == cx.entity()) {
            close_for_it(cx);
        }
    })
}

/// Closed for the switch, not by the user: nothing reopens, and a Quit waiting on it is
/// dropped.
fn close_for_it(cx: &mut App) {
    cx.default_global::<OpenSheet>().after = None;
    end_sheet(cx, Ending::ClosedForIt);
}

/// [`close_for_it`] from outside the sheet: what is typed in it stays for who typed it.
fn goes(cx: &mut App) {
    super::typed::goes_with_its_window(cx);
    close_for_it(cx);
}

/// The last sheet body that said it belongs to an account.
#[derive(Default)]
struct Belongs {
    body: Option<EntityId>,
    /// It closes itself with another one ([`close_once`]).
    follows: bool,
}

impl Global for Belongs {}

/// The sheet whose body `body` is shows an account's things: it closes with that
/// ([`account_changed`]).
pub fn belongs_to_account(body: EntityId, cx: &mut App) {
    cx.set_global(Belongs {
        body: Some(body),
        follows: false,
    });
}

/// The sheet down now, if it belongs to an account: whether it closes itself with another one.
fn belongs(cx: &App) -> Option<bool> {
    let (_, body) = cx.try_global::<OpenSheet>()?.current.as_ref()?;
    let belongs = cx.try_global::<Belongs>()?;
    (belongs.body == Some(body.entity_id())).then_some(belongs.follows)
}

/// Another account is in charge.
pub fn account_changed(cx: &mut App) {
    if belongs(cx) == Some(false) {
        goes(cx);
    }
}

/// The session in charge ended, and the app asks for a sign-in: a sheet that belongs to the
/// account closes, also on a window that stays.
pub fn session_ended(cx: &mut App) {
    if belongs(cx).is_some() {
        goes(cx);
    }
}

/// `window` is about to go, and `then` takes it. AppKit would only hide a sheet of its.
pub fn goes_before(window: AnyWindowHandle, cx: &mut App, then: impl FnOnce(&mut App) + 'static) {
    let open = cx.default_global::<OpenSheet>();
    // One that was just ended can have its window still, and is waited for, too.
    if open.parent != Some(window) {
        return then(cx);
    }
    goes(cx);
    once_sheet_window_gone(cx, then);
}

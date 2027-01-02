//! The Accounts page (Settings › Accounts) and the account changes other
//! views start: switch, sign out (hand-over to the next account), remove,
//! each confirmed with a native sheet where it loses something, and asked
//! again when a reply is still being written (`blockedByActiveReply`).

use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, ClickHandler, grouped, setting_row};
use conduit_components::views::model::{Account, Backend};
use conduit_components::views::settings::{AccountActions, accounts_list_with};
use conduit_protocol::methods::{AccountsKeptOnlyHere, AuthSetReviewerMode};
use conduit_protocol::{
    AccountChangeOutcome, AccountLeaving, AccountList, AccountSummary, KeptOnlyHereDto,
    KeptOnlyHereQuery, LibreChatAccountSummary, LibreChatUnreadAccountSummary, ReviewerMode,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, Div, Entity, Role, SharedString, Window, div, px};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::accounts::{
    AccountChange, AccountsStore, display_name, libre_chat_display_name,
};
use crate::stores::rpc::Rpc;
use crate::stores::unsaved;
use crate::views::privacy;
use crate::views::workspace::{discards, has_edits, kept};

/// What the question over `blockedByActiveReply` is about: the reply that stops,
/// or only messages that are lost. None is the app's own chat's reply.
fn leaving_title(leaving: Option<&AccountLeaving>, l10n: &L10n) -> String {
    if leaving.is_none_or(|leaving| leaving.answering) {
        l10n.desktop_reply_in_progress()
    } else {
        l10n.accounts_queued_lost_title()
    }
}

/// The sheet that asks before the account is left, or signed out of, with what
/// that takes along.
pub fn leaving_sheet(signs_out: bool, leaving: Option<&AccountLeaving>, l10n: &L10n) -> SheetSpec {
    let answering = leaving.is_none_or(|leaving| leaving.answering);
    let keeps = leaving.is_some_and(|leaving| leaving.keeps_queued);
    let loses = leaving.is_some_and(|leaving| leaving.loses_queued);
    let mut body = vec![];
    if signs_out {
        if answering {
            body.extend(sign_out_ends(leaving, l10n));
        } else {
            body.push(l10n.accounts_sign_out_confirm_message_here());
        }
    } else {
        body.extend(answering.then(|| l10n.accounts_switch_stops_reply()));
        body.extend(keeps.then(|| l10n.accounts_switch_keeps_queued()));
        body.extend(loses.then(|| l10n.accounts_switch_loses_queued()));
    }
    let confirm = if signs_out {
        l10n.desktop_sign_out_anyway()
    } else {
        l10n.desktop_switch_anyway()
    };
    SheetSpec::new(
        leaving_title(leaving, l10n),
        body.join("\n\n"),
        confirm,
        l10n.cancel(),
    )
}

/// What signing out ends, but for what [`leaving_title`] says already.
fn sign_out_ends(leaving: Option<&AccountLeaving>, l10n: &L10n) -> Vec<String> {
    if leaving.is_some_and(|leaving| !leaving.answering) {
        return vec![];
    }
    let loses = leaving.is_some_and(|leaving| leaving.loses_queued);
    let mut ends = vec![l10n.accounts_sign_out_stops_reply()];
    ends.extend(loses.then(|| l10n.accounts_sign_out_loses_queued()));
    ends
}

/// [`leaving_sheet`] for every account at once; `removes` says what goes with
/// them.
pub fn leaving_all_sheet(
    leaving: Option<&AccountLeaving>,
    removes: String,
    l10n: &L10n,
) -> SheetSpec {
    let mut body = sign_out_ends(leaving, l10n);
    body.push(removes);
    SheetSpec::new(
        leaving_title(leaving, l10n),
        body.join("\n\n"),
        l10n.desktop_sign_out_anyway(),
        l10n.cancel(),
    )
    .destructive()
}

/// Runs `change`; when the daemon refuses it because a reply is being
/// written or a queued message would be lost, asks with a sheet and repeats it
/// with `force`.
///
/// Leaving the workspace's unsaved edits behind is asked about first.
pub fn change_account(stores: &Stores, change: AccountChange, window: &mut Window, cx: &mut App) {
    change_account_then(stores, change, |_| {}, window, cx);
}

/// [`change_account`], and `then` as the change goes out: not where the question about
/// those edits is cancelled.
pub(crate) fn change_account_then(
    stores: &Stores,
    change: AccountChange,
    then: impl FnOnce(&mut App) + 'static,
    window: &mut Window,
    cx: &mut App,
) {
    let Some(loses) = kept::lost_by(stores, &change, cx) else {
        change_now(stores, change, None, window, cx);
        return then(cx);
    };
    let (stores, handle) = (stores.clone(), window.window_handle());
    cx.spawn(async move |cx: &mut AsyncApp| {
        if discards(handle, Some(loses.clone()), cx).await {
            let _ = handle.update(cx, |_, window, cx| {
                change_now(&stores, change, Some(loses), window, cx)
            });
            cx.update(then);
        }
    })
    .detach();
}

/// The workspace's edits of account `loses` go with `change`, if that goes through.
fn change_now(
    stores: &Stores,
    change: AccountChange,
    loses: Option<String>,
    window: &mut Window,
    cx: &mut App,
) {
    let accounts = stores.accounts.clone();
    let mut task = accounts.update(cx, |a, cx| a.change(change.clone(), false, cx));
    let handle = window.window_handle();
    let l10n = cx.l10n().clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        // Refused after a yes, too: another reply began while the daemon was away.
        while let Ok(result) = task.await {
            if result.outcome != AccountChangeOutcome::BlockedByActiveReply {
                use AccountChangeOutcome::{AlreadyActive, Done, NeedsSignIn};
                // Already there: somebody switched while it was asked.
                if matches!(result.outcome, Done | NeedsSignIn | AlreadyActive)
                    && let Some(account) = &loses
                {
                    cx.update(|cx| {
                        kept::forget(|id| id == account, cx);
                        // After a switch the rest waits for its account.
                        if change.signs_out() {
                            unsaved::forget(Some(account), cx);
                        }
                    });
                }
                return;
            }
            let spec = leaving_sheet(change.signs_out(), result.leaving.as_ref(), &l10n);
            let Ok(ask) = handle.update(cx, |_, window, cx| present_sheet(window, spec, cx)) else {
                return;
            };
            if !ask.await {
                return accounts.update(cx, |a, cx| a.dismiss_blocked(cx));
            }
            let Some(again) = accounts.update(cx, |a, cx| a.confirm_blocked(cx)) else {
                return;
            };
            task = again;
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

/// Asks whether signing out of `account_id`, or of every account, deletes
/// chats and notes that no server has. No answer within three seconds is taken
/// as if there were some: the user can still look.
pub fn kept_only_here(
    rpc: &Rpc,
    account_id: Option<String>,
) -> impl Future<Output = KeptOnlyHereDto> + 'static + use<> {
    let answer = rpc.call_with_timeout::<AccountsKeptOnlyHere>(
        &KeptOnlyHereQuery { account_id },
        Duration::from_secs(3),
    );
    async move {
        answer.await.unwrap_or(KeptOnlyHereDto {
            chats: true,
            notes: true,
        })
    }
}

/// `message`, after what signing out of `account`, or of all, loses for good: the
/// workspace's unsaved edits are asked about with it.
pub fn sign_out_message(
    found: &KeptOnlyHereDto,
    account: Option<&str>,
    message: String,
    cx: &App,
) -> String {
    sign_out_loses(found, has_edits(account, cx), message, cx.l10n())
}

fn sign_out_loses(found: &KeptOnlyHereDto, edits: bool, message: String, l10n: &L10n) -> String {
    let deletes = match (found.chats, found.notes) {
        (true, true) => Some(l10n.sign_out_deletes_chats_and_notes_from_here()),
        (true, false) => Some(l10n.sign_out_deletes_chats_from_here()),
        (false, true) => Some(l10n.sign_out_deletes_notes_from_here()),
        (false, false) => None,
    };
    let edits = edits.then(|| l10n.desktop_discard_changes_message());
    let all: Vec<_> = edits.into_iter().chain(deletes).chain([message]).collect();
    all.join("\n\n")
}

/// Sign out of `account_id` and remove it with its local data, asking first.
/// The question names that account, whoever has the chats by then.
pub fn remove_account(stores: &Stores, account_id: &str, window: &mut Window, cx: &mut App) {
    let Some(leave) = stores.accounts.update(cx, |a, _| a.ask_once()) else {
        return;
    };
    let rpc = stores.connection.read(cx).rpc();
    let account_id = account_id.to_string();
    let found = kept_only_here(&rpc, Some(account_id.clone()));
    let handle = window.window_handle();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let found = found.await;
        let ask = handle.update(cx, |_, window, cx| {
            let (name, _) = stores.accounts.read(cx).named(&account_id)?;
            let spec = sign_out_sheet(&privacy::name(&name, cx), &found, &account_id, cx);
            Some(present_sheet(window, spec, cx))
        });
        let Ok(Some(ask)) = ask else { return };
        let yes = ask.await;
        drop(leave);
        if yes {
            let loses = Some(account_id.clone());
            let change = AccountChange::Remove { account_id };
            let _ = handle.update(cx, |_, window, cx| {
                change_now(&stores, change, loses, window, cx)
            });
        }
    })
    .detach();
}

/// Every account was signed out of but those `left`, whose edits stay as they do.
pub fn signed_out_of_all(accounts: &Entity<AccountsStore>, left: AccountList, cx: &mut App) {
    let there = left.accounts.iter().map(|a| a.id.clone());
    let there: Vec<_> = there
        .chain(left.libre_chat_accounts.iter().map(|a| a.id.clone()))
        .collect();
    kept::forget(|id| !there.iter().any(|there| there == id), cx);
    unsaved::forget_all_but(&there, accounts, cx);
    accounts.update(cx, |a, cx| a.signed_out_of_all(left, cx));
}

/// The sheet for signing out of (and removing) account `id`, `name`'s.
fn sign_out_sheet(name: &str, found: &KeptOnlyHereDto, id: &str, cx: &App) -> SheetSpec {
    let l10n = cx.l10n();
    let message = l10n.accounts_sign_out_confirm_message_here();
    SheetSpec::new(
        l10n.accounts_sign_out_confirm_title(name),
        sign_out_message(found, Some(id), message, cx),
        l10n.desktop_sign_out(),
        l10n.cancel(),
    )
    .destructive()
}

/// What Settings offers to sign out of: every account, once there is more than
/// one of either kind, and the one in charge of the chats, by its id and name.
pub fn sign_outs(accounts: &AccountsStore) -> (bool, Option<(String, String)>) {
    let in_charge = accounts.in_charge_id().and_then(|id| {
        let (name, _) = accounts.named(&id)?;
        Some((id, name))
    });
    (accounts.count() > 1, in_charge)
}

/// Sign out of the demo: nothing of it is kept, so nothing is asked.
pub fn leave_demo(stores: &Stores, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<AuthSetReviewerMode>(&ReviewerMode { enabled: false });
    let session = stores.session.clone();
    cx.spawn(async move |cx: &mut AsyncApp| match call.await {
        Ok(snapshot) => cx.update(|cx| session.update(cx, |s, cx| s.adopt_auth(snapshot, cx))),
        Err(e) => log::warn!("auth.setReviewerMode: {e}"),
    })
    .detach();
}

/// Sign out of the account in charge; the next one takes over.
pub fn sign_out_active(stores: &Stores, window: &mut Window, cx: &mut App) {
    if let Some(id) = stores.accounts.read(cx).in_charge_id() {
        remove_account(stores, &id, window, cx);
    }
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
    let change = AccountChange::Switch {
        account_id: id.to_string(),
    };
    change_account_then(stores, change, crate::open_main_window, window, cx);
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

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_protocol::{AccountChangeResult, AccountList, ErrorCode, PrimaryAccount, methods};
    use futures::executor::block_on;
    use gpui_kit::{TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::*;
    use crate::shell::sheet::HeldAnswers;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sheet::bench::{bench, comes_back, switch_account};

    /// Switch Anyway is about the reply that ran then. The daemon ended under that
    /// switch, and another reply began: it is asked about, and a No keeps it.
    #[gpui_kit::test]
    fn a_reply_begun_while_the_daemon_was_away_is_asked_about(cx: &mut TestAppContext) {
        use crate::shell::sheet::AutoAnswer;
        for stops_it in [false, true] {
            let (daemon, stores, vcx) = bench(cx);
            let both = list(vec![
                account("a", "Avery", true, true),
                account("b", "Blake", false, true),
            ]);
            daemon.returns::<methods::AccountsList>(both.clone());
            let forced = std::sync::atomic::AtomicUsize::new(0);
            daemon.on::<methods::AccountsSwitch>(move |asked| {
                use std::sync::atomic::Ordering;
                if asked["force"] != json!(true) {
                    return Ok(json!({"outcome": "blockedByActiveReply", "accounts": both}));
                }
                if forced.fetch_add(1, Ordering::Relaxed) == 0 {
                    use conduit_daemon::protocol::{codes, error};
                    return Err(error(codes::DISCONNECTED, "gone"));
                }
                Ok(json!({"outcome": "done", "accounts": both}))
            });
            comes_back(&stores, vcx);
            vcx.update(|window, cx| {
                cx.set_global(AutoAnswer(Some(true)));
                switch_to(&stores, "b", window, cx);
            });
            vcx.run_until_parked();
            vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(stops_it))));
            comes_back(&stores, vcx);
            let sent: Vec<_> = (daemon.calls::<methods::AccountsSwitch>().iter())
                .map(|asked| (asked["force"] == json!(true), asked["askedOver"].clone()))
                .collect();
            let mut want = vec![
                (false, json!(null)),
                (true, json!("a")),
                (false, json!(null)),
            ];
            want.extend(stops_it.then(|| (true, json!("a"))));
            assert_eq!(sent, want);
            assert!(vcx.update(|_, cx| stores.accounts.read(cx).blocked.is_none()));
        }
    }

    #[test]
    fn a_sign_out_says_first_what_no_server_has() {
        let l10n = L10n::new("en");
        let daemon = FakeDaemon::new();
        daemon.on::<AccountsKeptOnlyHere>(|asked| {
            let id = asked["accountId"].as_str();
            if id == Some("unknown") {
                return Err(RpcError::new(ErrorCode::ServerError));
            }
            Ok(json!({
                "chats": matches!(id, None | Some("ada")),
                "notes": matches!(id, None | Some("bo")),
            }))
        });
        let says = |id: Option<&str>| {
            let found = block_on(kept_only_here(&daemon.rpc(), id.map(Into::into)));
            sign_out_loses(&found, id == Some("bo"), "The rest.".into(), &l10n)
        };
        let chats = format!("{}\n\nThe rest.", l10n.sign_out_deletes_chats_from_here());
        let both = format!(
            "{}\n\nThe rest.",
            l10n.sign_out_deletes_chats_and_notes_from_here()
        );
        assert_eq!(says(Some("nothing")), "The rest.");
        assert_eq!(says(Some("ada")), chats);
        let notes = l10n.sign_out_deletes_notes_from_here();
        let edits = l10n.desktop_discard_changes_message();
        let notes = format!("{edits}\n\n{notes}\n\nThe rest.");
        assert_eq!(says(Some("bo")), notes);
        assert_eq!(says(None), both);
        assert_eq!(says(Some("unknown")), both, "not known is said, too");
    }

    /// Whichever kind has the chats, it is the one named, and every account is
    /// offered beside it.
    #[gpui_kit::test]
    fn settings_offers_the_one_in_charge_and_all_of_them(cx: &mut TestAppContext) {
        let (_, stores, vcx) = bench(cx);
        let mut accounts = list(vec![account("a", "Avery", true, true)]);
        let mut offered = |accounts: &AccountList| {
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(accounts.clone(), cx));
            stores.accounts.read_with(vcx, |a, _| sign_outs(a))
        };
        let avery = Some(("a".to_string(), "Avery".to_string()));
        assert_eq!(offered(&accounts), (false, avery.clone()));

        accounts.libre_chat_accounts = serde_json::from_value(json!([{
            "id": "tide", "baseUrl": "https://tide.example.org", "title": "Tide",
            "user": {"name": "Bo"}, "isActive": true, "hasSession": true,
        }]))
        .unwrap();
        assert_eq!(offered(&accounts), (true, avery));

        // As the daemon lists them with LibreChat in charge.
        accounts.primary = PrimaryAccount::LibreChat;
        accounts.active_libre_chat_account_id = Some("tide".into());
        accounts.active_account_id = None;
        let bo = Some(("tide".to_string(), "Bo".to_string()));
        assert_eq!(offered(&accounts), (true, bo.clone()));
        accounts.accounts.clear();
        assert_eq!(offered(&accounts), (false, bo));
    }

    /// Pressed again before the answer is here, it asks once; and the question
    /// is about the account it was pressed for, whoever has the chats by then.
    #[gpui_kit::test]
    fn a_sign_out_asks_once_and_means_the_account_it_names(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<AccountsKeptOnlyHere>(|_| Ok(json!({"chats": false, "notes": false})));
        daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![account("b", "Blake", true, true)]),
            leaving: None,
        });
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        let press = |vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| sign_out_active(&stores, window, cx));
            vcx.run_until_parked();
        };
        let take = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0))
        };

        let answer = daemon.hold::<AccountsKeptOnlyHere>();
        press(vcx);
        press(vcx);
        assert_eq!(take(vcx).len(), 0, "asked before the answer");
        answer.release();
        vcx.run_until_parked();
        press(vcx);
        let mut asked = take(vcx);
        assert_eq!(asked.len(), 1);
        let _ = asked.remove(0).send(false);
        vcx.run_until_parked();
        assert_eq!(take(vcx).len(), 0, "asked again after Cancel");

        let answer = daemon.hold::<AccountsKeptOnlyHere>();
        press(vcx);
        switch_account(&stores, vcx);
        answer.release();
        vcx.run_until_parked();
        let mut asked = take(vcx);
        assert_eq!(asked.len(), 1);
        let _ = asked.remove(0).send(true);
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::AccountsRemove>(),
            [json!({"accountId": "a", "force": false})]
        );
    }

    /// The question names a reply only where one runs, and says what becomes of
    /// the messages that wait.
    #[test]
    fn the_question_says_what_is_left_and_lost() {
        let l10n = L10n::new("en");
        let of = |signs_out, (answering, keeps_queued, loses_queued)| {
            let leaving = AccountLeaving {
                answering,
                keeps_queued,
                loses_queued,
            };
            let sheet = leaving_sheet(signs_out, Some(&leaving), &l10n);
            (sheet.title, sheet.message)
        };
        let running = l10n.desktop_reply_in_progress();
        let lost = l10n.accounts_queued_lost_title();
        assert_eq!(
            of(false, (true, true, true)),
            (
                running.clone(),
                [
                    l10n.accounts_switch_stops_reply(),
                    l10n.accounts_switch_keeps_queued(),
                    l10n.accounts_switch_loses_queued(),
                ]
                .join("\n\n")
            )
        );
        assert_eq!(
            of(false, (false, false, true)),
            (lost.clone(), l10n.accounts_switch_loses_queued())
        );
        assert_eq!(
            of(true, (true, false, true)),
            (
                running.clone(),
                [
                    l10n.accounts_sign_out_stops_reply(),
                    l10n.accounts_sign_out_loses_queued(),
                ]
                .join("\n\n")
            )
        );
        assert_eq!(of(true, (false, false, true)).0, lost.clone());
        // Every account at once says the same, and what goes with them.
        for (answering, loses_queued, title, ends) in [
            (
                true,
                true,
                &running,
                vec![
                    l10n.accounts_sign_out_stops_reply(),
                    l10n.accounts_sign_out_loses_queued(),
                ],
            ),
            (
                true,
                false,
                &running,
                vec![l10n.accounts_sign_out_stops_reply()],
            ),
            (false, true, &lost, vec![]),
        ] {
            let leaving = AccountLeaving {
                answering,
                keeps_queued: false,
                loses_queued,
            };
            let sheet = leaving_all_sheet(Some(&leaving), "All of it.".into(), &l10n);
            let said = [ends, vec!["All of it.".to_string()]].concat();
            assert_eq!(sheet.title, *title);
            assert_eq!(sheet.message, said.join("\n\n"));
        }
        // The app's own chat is in the way.
        assert_eq!(leaving_sheet(false, None, &l10n).title, running.clone());
    }

    /// Signed out of, the demo leaves the first page, with nothing of it listed;
    /// and a connection saved in it, which no account tells, a list of its own.
    #[gpui_kit::test]
    fn the_demo_is_left_with_nothing_of_it_listed(cx: &mut TestAppContext) {
        use crate::stores::session::{Backend as Shown, Route};
        use conduit_protocol::ChatList;
        use std::sync::atomic::Ordering::Relaxed;
        let (daemon, stores, vcx) = bench(cx);
        let auth = |demo: bool| {
            json!({
                "phase": "unauthenticated", "isAuthenticated": false, "hasToken": false,
                "isLoading": false, "isReviewerMode": demo,
            })
        };
        daemon.returns::<methods::AccountsList>(list(vec![]));
        let on = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
        let now = on.clone();
        daemon.on::<methods::AuthStatus>(move |_| Ok(auth(now.load(Relaxed))));
        let now = on.clone();
        daemon.on::<methods::AuthSetReviewerMode>(move |p| {
            now.store(p["enabled"].as_bool().unwrap(), Relaxed);
            Ok(auth(now.load(Relaxed)))
        });
        vcx.update(|_, cx| crate::stores::chat_list::wire(&stores, cx));
        for with_connection in [false, true] {
            on.store(true, Relaxed);
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
            stores.session.update(vcx, |s, cx| {
                s.needs_onboarding = Some(!with_connection);
                s.auth = Some(serde_json::from_value(auth(true)).unwrap());
                cx.notify();
            });
            vcx.run_until_parked();
            stores
                .session
                .read_with(vcx, |s, cx| assert_eq!(s.backend(cx), Some(Shown::Demo)));
            let demo: ChatList = serde_json::from_value(json!({
                "chats": [{"id": "demo-conv-1", "title": "Welcome", "updatedAtMs": 1}],
                "folders": [], "hasMore": false,
            }))
            .unwrap();
            stores.chat_list.update(vcx, |c, _| c.list = Some(demo));
            if with_connection {
                on.store(false, Relaxed);
                stores.session.update(vcx, |s, cx| s.refresh(cx));
            } else {
                vcx.update(|_, cx| leave_demo(&stores, cx));
            }
            vcx.run_until_parked();
            stores.session.read_with(vcx, |s, cx| {
                assert_ne!(s.backend(cx), Some(Shown::Demo));
                assert_eq!(s.route(cx) == Route::Onboarding, !with_connection);
            });
            let left = stores.chat_list.read_with(vcx, |c, _| c.list.is_some());
            assert!(
                !left,
                "the demo's chats stay, with a connection: {with_connection}"
            );
        }
        let calls = daemon.calls::<methods::AuthSetReviewerMode>();
        assert_eq!(calls, [json!({"enabled": false})]);
    }
}

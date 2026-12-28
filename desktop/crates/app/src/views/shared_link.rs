//! A shared chat's link (`https://server/s/{id}`, Open WebUI's): opened
//! read-only in the main window when its server is the account in charge's,
//! wherever it comes from (a link clicked in a chat, `conduit://shared`).
//!
//! The daemon decides (`chats.openShared`) and fetches nothing from a server
//! no account of the user's is on; this only says what it found. A link to
//! such a server offers the browser; one to another account's server says
//! which, and offers the browser too.

use conduit_protocol::{
    ChatRef, ErrorCode, NoticeLevel, SharedLinkOpened, SharedLinkOutcome, SharedLinkRef, methods,
};
use gpui_kit::{App, AsyncApp};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::views::channels::link::Click;

/// Whether `url` is a shared chat's link: http(s), a host, and a path that
/// ends in `/s/{id}` (the core's `parseSharedChatLink` decides the rest).
pub fn is_shared_chat_link(url: &str) -> bool {
    let Ok(parsed) = url::Url::parse(url) else {
        return false;
    };
    if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none() {
        return false;
    }
    let segments: Vec<&str> = parsed
        .path_segments()
        .map(|s| s.filter(|s| !s.is_empty()).collect())
        .unwrap_or_default();
    match segments.as_slice() {
        [.., "s", id] => {
            (1..=128).contains(&id.len())
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        }
        _ => false,
    }
}

/// What the window does with the daemon's answer for a link.
#[derive(Clone, Debug, PartialEq)]
pub enum Plan {
    /// Opens this chat (the shared one, read-only, or the account's own).
    Open(String),
    /// Asks whether to open the link in the browser instead. `no_account`:
    /// no account of the user's is on its server.
    Browser {
        title: String,
        message: String,
        no_account: bool,
    },
    /// The server refused it: deleted, or not shared with this account.
    Unavailable,
    /// The server refused the account's session: it says nothing of the chat.
    SignedOut,
    /// Anything else went wrong (offline, the server failed).
    Failed,
    /// Straight to the browser, as any link clicked in a chat goes.
    Web,
}

/// [`plan`] for a link clicked in a chat (`clicked`): one for a server no
/// account is on, or one whose lookup failed, goes to the browser as any
/// link does (any site may have an `/s/` path); the rest as [`plan`] says.
pub fn clicked_plan(plan: Plan, clicked: bool) -> Plan {
    match plan {
        Plan::Browser {
            no_account: true, ..
        }
        | Plan::Failed
            if clicked =>
        {
            Plan::Web
        }
        other => other,
    }
}

/// The plan for `result`, the daemon's answer for a link.
pub fn plan(result: Result<SharedLinkOpened, conduit_daemon::RpcError>, l: &L10n) -> Plan {
    let opened = match result {
        Ok(opened) => opened,
        Err(e) if e.code == ErrorCode::NotFound => {
            let signed_out = e.args.get("reason").is_some_and(|r| r == "signedOut");
            return if signed_out {
                Plan::SignedOut
            } else {
                Plan::Unavailable
            };
        }
        Err(_) => return Plan::Failed,
    };
    let server = opened.server.clone().unwrap_or_default();
    match opened.outcome {
        SharedLinkOutcome::Opened | SharedLinkOutcome::OwnChat => match opened.chat_id {
            Some(id) => Plan::Open(id),
            None => Plan::Failed,
        },
        SharedLinkOutcome::OtherAccount => Plan::Browser {
            title: l.desktop_shared_link_other_account_title(),
            message: l.desktop_shared_link_other_account_message(&server),
            no_account: false,
        },
        SharedLinkOutcome::NoAccount => Plan::Browser {
            title: l.desktop_shared_link_no_account_title(&server),
            message: l.desktop_shared_link_no_account_message(),
            no_account: true,
        },
        // A newer daemon's answer this window doesn't know.
        SharedLinkOutcome::Unknown => Plan::Failed,
    }
}

/// Opens `url`, a shared chat's link, as [`plan`] says. `clicked`: a link
/// clicked in a chat, which goes to the browser as any link does when no
/// account of the user's is on its server, or when the lookup itself fails
/// ([`clicked_plan`]), and does nothing once another link was clicked.
pub fn open(url: String, clicked: bool, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let target = url.clone();
    let click = clicked.then(|| Click::new(cx));
    resolve(
        &stores,
        url,
        clicked,
        move |plan, cx| {
            if let Some(plan) = plan
                && click.is_none_or(|c| c.is_last(cx))
            {
                apply(plan, target, cx);
            }
        },
        cx,
    );
}

/// Carries out `plan` for the link `url`: opens the chat, asks whether to
/// open the browser, tells of a refusal or a failure, or opens the browser.
pub fn apply(plan: Plan, url: String, cx: &mut App) {
    let l = cx.l10n().clone();
    match plan {
        Plan::Open(id) => {
            crate::desktop::open_request(crate::shell::deep_link::OpenRequest::Chat { id }, cx);
        }
        Plan::Browser { title, message, .. } => {
            ask_browser(url, title, message, &l, cx);
        }
        Plan::Unavailable => {
            let spec = SheetSpec::notice(
                l.desktop_shared_link_unavailable_title(),
                l.desktop_shared_link_unavailable_message(),
                l.ok(),
            );
            crate::with_main_view(cx, move |_, window, cx| {
                present_sheet(window, spec, cx).detach();
            });
        }
        Plan::SignedOut => {
            let server = url::Url::parse(&url).ok();
            let server = server.as_ref().and_then(|u| u.host_str());
            if let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) {
                let text = l.answer_error_signed_out(server.unwrap_or_default());
                toast(&stores, text, cx);
            }
        }
        Plan::Failed => {
            if let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) {
                toast(&stores, l.desktop_action_failed(), cx);
            }
        }
        Plan::Web => crate::views::chat::markdown::open_web_link(&url, cx),
    }
}

/// Asks the daemon about `url` and hands `done` what to do with its answer
/// ([`clicked_plan`]): none once another account is in charge than the one
/// the link was opened under, whose chat, sheet or notice it would be.
pub fn resolve(
    stores: &Stores,
    url: String,
    clicked: bool,
    done: impl FnOnce(Option<Plan>, &mut App) + 'static,
    cx: &mut App,
) {
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::ChatsOpenShared>(&SharedLinkRef { url });
    let stores = stores.clone();
    let asked = stores.accounts.read(cx).scope_key();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        if let Err(e) = &result {
            log::warn!("chats.openShared: {e}");
        }
        cx.update(|cx| {
            if stores.accounts.read(cx).scope_key() != asked {
                done(None, cx);
                return;
            }
            let l = cx.l10n().clone();
            done(Some(clicked_plan(plan(result, &l), clicked)), cx);
        });
    })
    .detach();
}

/// Open in Browser, or Cancel: the link goes to the browser only if asked.
fn ask_browser(url: String, title: String, message: String, l: &L10n, cx: &mut App) {
    let spec = SheetSpec::new(
        title,
        message,
        l.desktop_preview_open_in_browser(),
        l.cancel(),
    );
    crate::with_main_view(cx, move |_, window, cx| {
        let asked = present_sheet(window, spec, cx);
        cx.spawn(async move |_, cx| {
            if asked.await {
                cx.update(|cx| crate::views::chat::markdown::open_web_link(&url, cx));
            }
        })
        .detach();
    });
}

/// Clone Chat on the shared chat `chat_id`: a copy in the account's own
/// chats. `done` runs once the daemon has answered, with the copy to open:
/// none after a failure (told in a toast), or once another account is in
/// charge (the copy is the asking account's).
pub fn clone(
    stores: &Stores,
    chat_id: &str,
    done: impl FnOnce(Option<String>, &mut App) + 'static,
    cx: &mut App,
) {
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::ChatsCloneShared>(&ChatRef {
            id: chat_id.to_string(),
        });
    let stores = stores.clone();
    // The copy is the account's that asked: opened only while that account
    // is still the one in charge.
    let asked = stores.accounts.read(cx).scope_key();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(_) if stores.accounts.read(cx).scope_key() != asked => done(None, cx),
            Ok(copy) => done(Some(copy.chat_id), cx),
            Err(e) => {
                done(None, cx);
                log::warn!("chats.cloneShared: {e}");
                toast(&stores, clone_failure_text(&e, cx.l10n()), cx);
            }
        });
    })
    .detach();
}

fn clone_failure_text(e: &conduit_daemon::RpcError, l10n: &L10n) -> String {
    use crate::stores::chat::{ChatAction, copy_refusal};
    crate::views::chat_pane::failure_text(ChatAction::Fork, copy_refusal(e), l10n)
}

fn toast(stores: &Stores, text: String, cx: &mut App) {
    stores
        .toasts
        .update(cx, |t, cx| t.show(NoticeLevel::Warning, text, cx));
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Clone Chat names a server that wasn't reached, and keeps the reason of
    /// one that refused.
    #[test]
    fn a_failed_clone_says_whether_the_server_was_reached() {
        let l10n = L10n::new("en");
        for (code, reason, said) in [
            (
                "net.connectionFailed",
                "forkFailed",
                l10n.desktop_couldnt_reach_server(),
            ),
            ("net.serverError", "forkFailed", l10n.chat_fork_failed()),
            ("net.offline", "offline", l10n.chat_fork_offline()),
        ] {
            let mut e = conduit_daemon::protocol::error(code, "x");
            e.args.insert("reason".into(), reason.into());
            assert_eq!(clone_failure_text(&e, &l10n), said, "{code}");
        }
    }

    #[test]
    fn a_shared_chat_link_is_http_with_s_and_an_id() {
        for (url, is) in [
            ("https://chat.example.com/s/5b1e0c2d-pond", true),
            ("http://10.0.0.4:8080/s/abc_123", true),
            ("https://example.com/owui/s/abc", true),
            ("https://chat.example.com/c/5b1e0c2d", false),
            ("https://chat.example.com/s/", false),
            ("https://chat.example.com/s/a/b", false),
            ("conduit://chat/s/abc", false),
            ("file:///s/abc", false),
            ("https://chat.example.com/s/a%2Fb", false),
        ] {
            assert_eq!(is_shared_chat_link(url), is, "{url}");
        }
    }

    fn opened(outcome: SharedLinkOutcome, chat: Option<&str>) -> SharedLinkOpened {
        SharedLinkOpened {
            outcome,
            chat_id: chat.map(str::to_string),
            account_id: None,
            server: Some("glaze.example.org".into()),
        }
    }

    #[test]
    fn the_window_opens_what_the_daemon_opened_and_offers_the_browser_otherwise() {
        let l = L10n::new("en");
        assert_eq!(
            plan(Ok(opened(SharedLinkOutcome::Opened, Some("shared:p1"))), &l),
            Plan::Open("shared:p1".into())
        );
        assert_eq!(
            plan(Ok(opened(SharedLinkOutcome::OwnChat, Some("chat-9"))), &l),
            Plan::Open("chat-9".into())
        );
        assert!(matches!(
            plan(Ok(opened(SharedLinkOutcome::NoAccount, None)), &l),
            Plan::Browser {
                no_account: true,
                ..
            }
        ));
        assert!(matches!(
            plan(Ok(opened(SharedLinkOutcome::OtherAccount, None)), &l),
            Plan::Browser {
                no_account: false,
                ..
            }
        ));
        let gone = conduit_daemon::RpcError::new(ErrorCode::NotFound);
        assert_eq!(plan(Err(gone), &l), Plan::Unavailable);
        let mut ended = conduit_daemon::RpcError::new(ErrorCode::NotFound);
        ended.args.insert("reason".into(), "signedOut".into());
        assert_eq!(plan(Err(ended), &l), Plan::SignedOut);
        let offline = conduit_daemon::RpcError::new(ErrorCode::Offline);
        assert_eq!(plan(Err(offline), &l), Plan::Failed);
    }

    /// Clone Chat's copy opens only while the account that asked is still
    /// the one in charge: answered after a change, nothing opens.
    #[gpui_kit::test]
    fn a_clone_answered_after_an_account_change_opens_nothing(cx: &mut gpui_kit::TestAppContext) {
        use std::{cell::RefCell, rc::Rc};

        use crate::stores::accounts::tests::{account, list};
        use crate::stores::rpc::fake::FakeDaemon;

        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsCloneShared>(conduit_protocol::ChatForked {
            chat_id: "c9".into(),
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let opened: Rc<RefCell<Vec<Option<String>>>> = Rc::default();
        let start = |cx: &mut gpui_kit::TestAppContext| {
            let opened = opened.clone();
            cx.update(|cx| {
                clone(
                    &stores,
                    "shared:p1",
                    move |copy, _| opened.borrow_mut().push(copy),
                    cx,
                )
            });
        };

        start(cx);
        cx.run_until_parked();
        let held = daemon.hold::<methods::ChatsCloneShared>();
        start(cx);
        cx.run_until_parked();
        stores.accounts.update(cx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blair", true, true),
                ]),
                cx,
            )
        });
        held.release();
        cx.run_until_parked();
        assert_eq!(*opened.borrow(), vec![Some("c9".to_string()), None]);
    }

    /// A shared link's answer that comes once another account is in charge
    /// is that account's no more: nothing opens and no sheet shows.
    #[gpui_kit::test]
    fn a_link_answered_after_an_account_change_does_nothing(cx: &mut gpui_kit::TestAppContext) {
        use std::{cell::RefCell, rc::Rc};

        use crate::stores::accounts::tests::{account, list};
        use crate::stores::rpc::fake::FakeDaemon;

        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsOpenShared>(SharedLinkOpened {
            outcome: SharedLinkOutcome::Opened,
            chat_id: Some("shared:p1".into()),
            account_id: None,
            server: Some("chat.example.com".into()),
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let plans: Rc<RefCell<Vec<Option<Plan>>>> = Rc::default();
        let start = |cx: &mut gpui_kit::TestAppContext| {
            let plans = plans.clone();
            cx.update(|cx| {
                resolve(
                    &stores,
                    "https://chat.example.com/s/p1".into(),
                    false,
                    move |plan, _| plans.borrow_mut().push(plan),
                    cx,
                )
            });
        };

        start(cx);
        cx.run_until_parked();
        let held = daemon.hold::<methods::ChatsOpenShared>();
        start(cx);
        cx.run_until_parked();
        stores.accounts.update(cx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blair", true, true),
                ]),
                cx,
            )
        });
        held.release();
        cx.run_until_parked();
        assert_eq!(
            *plans.borrow(),
            vec![Some(Plan::Open("shared:p1".into())), None]
        );
    }

    /// A link clicked in a chat still opens when nothing here can show it:
    /// a server no account is on, or a lookup that failed. One for another
    /// account's server, or one the server refused, still says why.
    #[test]
    fn a_clicked_link_opens_in_the_browser_when_it_cannot_open_here() {
        let l = L10n::new("en");
        let no_account = plan(Ok(opened(SharedLinkOutcome::NoAccount, None)), &l);
        let other = plan(Ok(opened(SharedLinkOutcome::OtherAccount, None)), &l);
        assert_eq!(clicked_plan(Plan::Failed, true), Plan::Web);
        assert_eq!(clicked_plan(no_account.clone(), true), Plan::Web);
        assert_eq!(clicked_plan(Plan::Failed, false), Plan::Failed);
        assert_eq!(clicked_plan(no_account.clone(), false), no_account);
        assert_eq!(clicked_plan(other.clone(), true), other);
        assert_eq!(clicked_plan(Plan::Unavailable, true), Plan::Unavailable);
        assert_eq!(clicked_plan(Plan::SignedOut, true), Plan::SignedOut);
    }
}

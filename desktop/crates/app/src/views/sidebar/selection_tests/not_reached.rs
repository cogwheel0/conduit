//! What a change that failed says in the sidebar.

use conduit_protocol::methods;

use super::*;

/// A change to a chat or a folder that never reached the server says so; one
/// the server refused says only that it failed, a link that was not made in its
/// own words. Try Again stays on either.
#[gpui_kit::test]
fn a_failed_change_says_whether_the_server_was_reached(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = hermes_body(daemon.clone(), cx);
    let l10n = L10n::new("en");
    let last = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        stores.toasts.read_with(vcx, |t, _| {
            let toast = t.toasts.last().expect("a toast");
            (toast.message.clone(), toast.retry.is_some())
        })
    };
    let unread: conduit_protocol::HermesSessions = serde_json::from_value(serde_json::json!({
        "sessions": [{"id": "t1", "chatId": "local:hermes_t1", "title": "Ferry times",
                      "unread": true}],
    }))
    .unwrap();
    let away = l10n.desktop_couldnt_reach_server();
    for (code, said, link) in [
        ("net.connectionFailed", away.clone(), away),
        (
            "net.serverError",
            l10n.desktop_chat_change_failed(),
            l10n.desktop_share_failed(),
        ),
    ] {
        let error = conduit_daemon::protocol::error(code, "x");
        for (action, said) in [
            (ChatAction::Pin, &said),
            (ChatAction::Move, &said),
            (ChatAction::NewFolder, &said),
            (ChatAction::Share, &link),
        ] {
            for retry in [None, Some(crate::stores::toasts::Retry::new(|_| {}))] {
                let offered = retry.is_some();
                let failed = ChatListEvent::Failed {
                    action: action.clone(),
                    error: error.clone(),
                    retry,
                };
                stores.toasts.update(vcx, |t, _| t.toasts.clear());
                stores.chat_list.update(vcx, |_, cx| cx.emit(failed));
                assert_eq!(last(vcx), (said.clone(), offered), "{code} {action:?}");
            }
        }
        // Hermes's Mark All as Read.
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        daemon.once::<methods::HermesMarkAllRead>(Err(error));
        stores
            .areas
            .update(vcx, |a, cx| a.adopt_hermes(unread.clone(), cx));
        view.update(vcx, |s, cx| s.mark_all_hermes_read(cx));
        assert_eq!(last(vcx), (said, false), "{code}, Hermes");
    }
}

/// Duplicate says so too, for a chat of either server. A copy held back because
/// a change of the chat was refused (`net.offline`) blames no connection.
#[gpui_kit::test]
fn a_failed_duplicate_says_whether_the_server_was_reached(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let l10n = L10n::new("en");
    let words = l10n.answer_error_server_says("Harbour", "No copies here.");
    let refused = format!("{}\n{words}", l10n.hermes_continue_in_copy_failed());
    for (code, reason, said) in [
        (
            "net.connectionFailed",
            "forkFailed",
            l10n.desktop_couldnt_reach_server(),
        ),
        (
            "net.connectionFailed",
            "offline",
            l10n.desktop_couldnt_reach_server(),
        ),
        (
            "net.connectionFailed",
            "",
            l10n.desktop_couldnt_reach_server(),
        ),
        (
            "net.offline",
            "offline",
            l10n.hermes_continue_in_copy_failed(),
        ),
        ("net.serverError", "", l10n.hermes_continue_in_copy_failed()),
        ("net.serverError", "forkFailed", refused),
        (
            "rpc.unauthorized",
            "forkForbidden",
            l10n.chat_duplicate_forbidden(),
        ),
        (
            "resource.conflict",
            "responseRunning",
            l10n.chat_branch_wait_for_response(),
        ),
    ] {
        let mut error = conduit_daemon::protocol::error(code, "x");
        if !reason.is_empty() {
            error.args.insert("reason".into(), reason.into());
        }
        if (code, reason) == ("net.serverError", "forkFailed") {
            error.args.insert("name".into(), "Harbour".into());
            error.args.insert("detail".into(), "No copies here.".into());
        }
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        daemon.once::<methods::ChatsClone>(Err(error));
        view.update(vcx, |s, cx| s.duplicate("chat-a", cx));
        vcx.run_until_parked();
        let toasts = stores.toasts.read_with(vcx, |t, _| {
            t.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        });
        assert_eq!(toasts, [said], "{code} {reason}");
    }
}

/// What became of a copy or of a title, heard once another account is in charge, is
/// not told to that one: it would speak of a chat that account never had.
#[gpui_kit::test]
fn what_became_of_a_listed_chat_is_told_to_its_own_account_alone(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let refused = || conduit_daemon::protocol::error("net.serverError", "x");
    let mut wrong = vec![];
    for asked in ["duplicate", "title", "title, none"] {
        for switched in [false, true] {
            let daemon = FakeDaemon::new();
            let (stores, view, vcx) = bench_on(daemon.clone(), cx);
            let answer = if asked == "duplicate" {
                daemon.once::<methods::ChatsClone>(Err(refused()));
                let answer = daemon.hold::<methods::ChatsClone>();
                view.update(vcx, |s, cx| s.duplicate("chat-a", cx));
                answer
            } else {
                let none = || serde_json::from_value(serde_json::json!({"outcome": "none"}));
                daemon.once::<methods::ChatsGenerateTitle>(if asked == "title" {
                    Err(refused())
                } else {
                    Ok(none().unwrap())
                });
                let answer = daemon.hold::<methods::ChatsGenerateTitle>();
                view.update(vcx, |s, cx| s.generate_title("chat-a", cx));
                answer
            };
            vcx.run_until_parked();
            let calls = daemon.calls::<methods::ChatsClone>().len()
                + daemon.calls::<methods::ChatsGenerateTitle>().len();
            assert_eq!(calls, 1, "{asked}: not asked");
            if switched {
                let other = list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]);
                stores.accounts.update(vcx, |a, cx| a.adopt(other, cx));
                vcx.run_until_parked();
            }
            answer.release();
            vcx.run_until_parked();
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            if told != usize::from(!switched) {
                wrong.push(format!("{asked}, switched {switched}: {told} told"));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// Hermes's Mark All as Read refused is told under its own connection.
#[gpui_kit::test]
fn a_refused_mark_all_is_told_under_its_own_connection(cx: &mut TestAppContext) {
    use crate::views::sheet::bench::{LEAVING, wrongly_told};
    let mut wrong = vec![];
    for leaving in LEAVING {
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = hermes_body(daemon.clone(), cx);
        let unread: conduit_protocol::HermesSessions = serde_json::from_value(serde_json::json!({
            "sessions": [{"id": "t1", "chatId": "local:hermes_t1", "title": "Ferry times",
                          "unread": true}],
        }))
        .unwrap();
        wrong.extend(wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
            (stores.areas).update(vcx, |a, cx| a.adopt_hermes(unread, cx));
            let answer = daemon.hold::<methods::HermesMarkAllRead>();
            view.update(vcx, |s, cx| s.mark_all_hermes_read(cx));
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::HermesMarkAllRead>().len(), 1);
            answer
        }));
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// A link that could not be deleted is the asking account's: the next one never had it.
#[gpui_kit::test]
fn a_link_that_stayed_is_told_to_its_own_account_alone(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    for switched in [false, true] {
        let daemon = FakeDaemon::new();
        let (stores, _view, vcx) = bench_on(daemon.clone(), cx);
        // As in the app, the list starts over with another account.
        vcx.update(|_, cx| crate::stores::chat_list::wire(&stores, cx));
        stores.accounts.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        let refused = conduit_daemon::protocol::error("net.serverError", "x");
        daemon.once::<methods::ChatsUnshare>(Err(refused));
        let answer = daemon.hold::<methods::ChatsUnshare>();
        (stores.chat_list).update(vcx, |c, cx| c.unshare("chat-a", true, cx).detach());
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsUnshare>().len(), 1);
        if switched {
            let other = list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]);
            stores.accounts.update(vcx, |a, cx| a.adopt(other, cx));
            vcx.run_until_parked();
        }
        answer.release();
        vcx.run_until_parked();
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, usize::from(!switched), "switched {switched}");
    }
}

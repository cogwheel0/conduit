//! An answer that comes after the form moved on.

use super::*;

/// Switch Anyway read after another account took charge (the question
/// had closed with a yes) sends no forced switch: it would stop the
/// new account's reply without asking.
#[gpui_kit::test]
fn a_yes_read_after_another_account_took_charge_switches_nothing(cx: &mut TestAppContext) {
    use crate::views::sheet::bench::{bench, switch_account};
    let (daemon, stores, vcx) = bench(cx);
    let asked_under = vcx.update(|_, cx| stores.accounts.read(cx).scope_key());
    let asked_over = vcx.update(|_, cx| stores.accounts.read(cx).in_charge_id());
    switch_account(&stores, vcx);
    let sent = vcx.update(|_, cx| {
        switch_while_in_charge(&stores, &asked_under, asked_over, "lc-harbour".into(), cx).is_some()
    });
    vcx.run_until_parked();
    assert!(!sent, "a switch was sent for the account before");
    assert!(
        daemon.calls::<methods::AccountsSwitch>().is_empty(),
        "the forced switch went out under another account"
    );
    let now = vcx.update(|_, cx| stores.accounts.read(cx).scope_key());
    let over = vcx.update(|_, cx| stores.accounts.read(cx).in_charge_id());
    assert!(over.is_some());
    // No account recorded when the question opened (the list was not
    // there): nothing is sent, whatever the list says now.
    let sent = vcx.update(|_, cx| {
        switch_while_in_charge(&stores, &now, None, "lc-harbour".into(), cx).is_some()
    });
    assert!(
        !sent,
        "a forced switch went out with no account it was asked over"
    );
    let sent = vcx.update(|_, cx| {
        switch_while_in_charge(&stores, &now, over.clone(), "lc-harbour".into(), cx).is_some()
    });
    assert!(sent, "the account still in charge can switch");
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::AccountsSwitch>();
    assert_eq!(calls.len(), 1);
    assert_eq!(
        calls[0]["askedOver"].as_str(),
        over.as_deref(),
        "conduitd is told which account the question was asked over"
    );
}

/// Switch Anyway whose switch lands after the form started over tells
/// that newer form nothing: the switch stands, the form is not done.
#[gpui_kit::test]
fn a_switch_landing_after_the_form_started_over_signs_nothing_in(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    daemon.returns::<methods::AccountsSwitch>(
        serde_json::from_value::<AccountChangeResult>(serde_json::json!({
            "outcome": "done",
            "accounts": {"accounts": []},
        }))
        .unwrap(),
    );
    let held = daemon.hold::<methods::AccountsSwitch>();
    let view =
        vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores.clone(), window, cx)));
    let signed_in = std::rc::Rc::new(std::cell::Cell::new(false));
    let seen = signed_in.clone();
    let _watch = vcx.update(|_, cx| {
        cx.subscribe(&view, move |_, e: &LibreChatSignInEvent, _| {
            if matches!(e, LibreChatSignInEvent::SignedIn) {
                seen.set(true);
            }
        })
    });
    let blocked: LibreChatSignInResult = serde_json::from_value(serde_json::json!({
        "outcome": "blockedByActiveReply",
        "accountId": "lc-harbour",
    }))
    .unwrap();
    view.update_in(vcx, |v, window, cx| v.finish(Ok(blocked), window, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::AccountsSwitch>().len(), 1);
    view.update_in(vcx, |v, window, cx| v.reset(window, cx));
    held.release();
    vcx.run_until_parked();
    assert!(!signed_in.get(), "the newer form was told it signed in");
}

/// The daemon ended under Switch Anyway, and another reply began: the form asks
/// about that one too, and a No sends no more.
#[gpui_kit::test]
fn a_reply_begun_while_the_daemon_was_away_is_asked_about(cx: &mut TestAppContext) {
    use crate::shell::sheet::AutoAnswer;
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let mut accounts = list(vec![account("a", "Avery", true, true)]);
    accounts.libre_chat_accounts = vec![
        serde_json::from_value(serde_json::json!({
            "id": "lc-harbour",
            "title": "Harbour",
            "baseUrl": "https://harbour.example.org",
            "isActive": false,
            "hasSession": true,
        }))
        .unwrap(),
    ];
    daemon.returns::<methods::AccountsList>(accounts.clone());
    daemon.on::<methods::AccountsSwitch>(move |asked| {
        if asked["force"] == serde_json::json!(true) {
            use conduit_daemon::protocol::{codes, error};
            return Err(error(codes::DISCONNECTED, "gone"));
        }
        Ok(serde_json::json!({"outcome": "blockedByActiveReply", "accounts": accounts}))
    });
    crate::views::sheet::bench::comes_back(&stores, vcx);
    vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
    let view =
        vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores.clone(), window, cx)));
    let blocked: LibreChatSignInResult = serde_json::from_value(serde_json::json!({
        "outcome": "blockedByActiveReply",
        "accountId": "lc-harbour",
    }))
    .unwrap();
    view.update_in(vcx, |v, window, cx| v.finish(Ok(blocked), window, cx));
    vcx.run_until_parked();
    let forced = |daemon: &FakeDaemon| -> Vec<bool> {
        (daemon.calls::<methods::AccountsSwitch>().iter())
            .map(|asked| asked["force"] == serde_json::json!(true))
            .collect()
    };
    crate::views::sheet::bench::comes_back(&stores, vcx);
    assert_eq!(forced(&daemon), [true, false, true], "a second yes");
    vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
    // Another switch is refused before the form hears of its own.
    let another = AccountChange::Switch {
        account_id: "b".into(),
    };
    let refused = another.clone();
    let _another = vcx.update(|_, cx| {
        cx.subscribe(&stores.accounts, move |accounts, e, cx| {
            if matches!(e, crate::stores::accounts::AccountsEvent::Blocked(_)) {
                accounts.update(cx, |a, _| a.blocked = Some(refused.clone()));
            }
        })
    });
    crate::views::sheet::bench::comes_back(&stores, vcx);
    assert_eq!(forced(&daemon), [true, false, true, false], "a no");
    let blocked = stores.accounts.read_with(vcx, |a, _| a.blocked.clone());
    assert_eq!(blocked, Some(another), "not the form's to forget");
}

/// A probe of the last address, answered after the form started over
/// at another, never puts its server under the new address: the
/// password goes only to the server the form now shows.
#[gpui_kit::test]
fn an_earlier_probe_never_replaces_the_server_signed_in_to(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::LibrechatProbe>(|params| {
        let url = params["url"].as_str().unwrap_or_default().to_string();
        Ok(
            serde_json::to_value(conduit_protocol::LibreChatProbeResult {
                outcome: LibreChatProbeOutcome::Found,
                server: Some(LibreChatServerDto {
                    base_url: url,
                    title: "Harbour".into(),
                    password_sign_in: true,
                    ldap: false,
                    ldap_uses_username: false,
                    sso_providers: vec![],
                }),
                https_address: None,
            })
            .unwrap(),
        )
    });
    let held = daemon.hold_one::<methods::LibrechatProbe>(0);
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (view, vcx) =
        cx.add_window_view(move |window, cx| LibreChatSignInView::new(stores, window, cx));
    view.update_in(vcx, |v, window, cx| {
        v.start_at("https://old.example.org", None, window, cx)
    });
    vcx.run_until_parked();
    view.update_in(vcx, |v, window, cx| {
        v.start_at("https://new.example.org", None, window, cx)
    });
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(
            v.server.as_ref().map(|s| s.base_url.as_str()),
            Some("https://new.example.org"),
            "the form signs in to the address it started over from"
        );
    });

    // The address changes while it is checked: the server found is not
    // the one now typed, so the form stays at the address.
    let held = daemon.hold::<methods::LibrechatProbe>();
    view.update_in(vcx, |v, window, cx| {
        v.reset(window, cx);
        v.address.update(cx, |i, cx| {
            i.set_value("https://typed.example.org", window, cx)
        });
        v.submit(window, cx);
        v.address.update(cx, |i, cx| {
            i.set_value("https://other.example.org", window, cx)
        });
    });
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(v.server.is_none(), "the form took the address typed before");
        assert!(matches!(v.step, Step::Server) && !v.busy);
    });
}

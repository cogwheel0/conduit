//! Which routing the sign-in's calls, and a single sign-on window's Tailscale
//! rule, name.

use super::*;

/// The form named the routing picked for a server not saved yet; saved
/// elsewhere while conduitd resolved the start, the server is reached as it
/// is saved, by the window as by conduitd.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn a_server_saved_as_the_window_opens_names_no_draft(cx: &mut TestAppContext) {
    let url = "https://tide.example.org";
    let saved = serde_json::json!({"libreChatAccounts": [{
        "id": "librechat:wren",
        "baseUrl": url,
        "title": "Tide",
        "tailscaleRouting": "never",
    }]});
    let lost =
        || conduit_daemon::protocol::error(conduit_daemon::protocol::codes::DISCONNECTED, "lost");
    for (accounts, named) in [
        (Ok(saved), None),
        (
            Ok(serde_json::json!({"libreChatAccounts": []})),
            Some("always"),
        ),
        (Err(lost()), Some("always")),
    ] {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        let view =
            vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores, window, cx)));
        daemon.returns::<methods::LibrechatSsoStart>(conduit_protocol::LibreChatSsoPlan {
            start_url: format!("{url}/oauth/openid"),
            cookie_url: url.into(),
            server_origins: vec![url.into()],
            base_path: String::new(),
            start_id: Some("sso-start-1".into()),
        });
        let now = accounts.clone();
        daemon.on::<methods::AccountsList>(move |_| now.clone());
        // No rule, so no window opens.
        daemon.once::<methods::TailscaleWebviewProxy>(Err(lost()));
        view.update_in(vcx, |v, window, cx| {
            v.address.update(cx, |i, cx| i.set_value(url, window, cx));
            v.routing = Some("always".into());
            v.server = Some(
                serde_json::from_value(serde_json::json!({"baseUrl": url, "title": "Tide"}))
                    .unwrap(),
            );
            v.start_sso("openid".into(), window, cx);
        });
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::TailscaleWebviewProxy>();
        assert_eq!(asked.len(), 1);
        assert_eq!(asked[0]["routing"].as_str(), named, "{accounts:?}");
    }
}

/// A server saved at https and found at http: the window's rule knows it by
/// neither address, so it is told the saved routing, whatever the form showed
/// or had picked.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn the_window_goes_by_the_routing_saved_at_https(cx: &mut TestAppContext) {
    let url = "http://tide.example.org";
    let saved = serde_json::json!({"libreChatAccounts": [{
        "id": "librechat:wren",
        "baseUrl": "https://tide.example.org",
        "title": "Tide",
        "tailscaleRouting": "always",
    }]});
    let lost =
        || conduit_daemon::protocol::error(conduit_daemon::protocol::codes::DISCONNECTED, "lost");
    for (picked, shown, accounts) in [
        // Saved elsewhere since the form's own list was read.
        (Some("never"), false, Ok(saved.clone())),
        (None, true, Ok(saved.clone())),
        (None, true, Err(lost())),
    ] {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        if shown {
            let list = serde_json::from_value(saved.clone()).unwrap();
            stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        }
        let view =
            vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores, window, cx)));
        daemon.returns::<methods::LibrechatSsoStart>(conduit_protocol::LibreChatSsoPlan {
            start_url: format!("{url}/oauth/openid"),
            cookie_url: url.into(),
            server_origins: vec![url.into()],
            base_path: String::new(),
            start_id: Some("sso-start-1".into()),
        });
        let now = accounts.clone();
        daemon.on::<methods::AccountsList>(move |_| now.clone());
        // No rule, so no window opens.
        daemon.once::<methods::TailscaleWebviewProxy>(Err(lost()));
        view.update_in(vcx, |v, window, cx| {
            v.address.update(cx, |i, cx| i.set_value(url, window, cx));
            v.routing = picked.map(str::to_string);
            v.server = Some(
                serde_json::from_value(serde_json::json!({"baseUrl": url, "title": "Tide"}))
                    .unwrap(),
            );
            v.start_sso("openid".into(), window, cx);
        });
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::TailscaleWebviewProxy>();
        assert_eq!(asked.len(), 1);
        assert_eq!(
            asked[0]["routing"].as_str(),
            Some("always"),
            "{picked:?}, {accounts:?}"
        );
    }
}

/// The accounts can arrive while the address is on screen: the setting saved
/// for it shows then, and is locked.
#[gpui_kit::test]
fn the_form_is_drawn_again_as_the_accounts_arrive(cx: &mut TestAppContext) {
    let (_, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let view =
        vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores.clone(), window, cx)));
    view.update_in(vcx, |v, window, cx| {
        v.address
            .update(cx, |i, cx| i.set_value("tide.example.org", window, cx));
    });
    vcx.run_until_parked();
    let drawn = std::rc::Rc::new(std::cell::Cell::new(0));
    let count = drawn.clone();
    let _told = vcx.update(|_, cx| cx.observe(&view, move |_, _| count.set(count.get() + 1)));
    let list = serde_json::from_value(serde_json::json!({"libreChatAccounts": [{
        "id": "librechat:wren",
        "baseUrl": "https://tide.example.org",
        "title": "Tide",
        "tailscaleRouting": "always",
    }]}))
    .unwrap();
    stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
    vcx.run_until_parked();
    assert!(drawn.get() > 0, "it was not drawn again");
    view.read_with(vcx, |v, cx| {
        assert_eq!(v.saved_routing(cx).as_deref(), Some("always"));
    });
}

/// A routing picked goes with every step of a sign-in to a server not
/// saved yet; a saved one shows its own, and none is named for it.
#[gpui_kit::test]
fn a_routing_picked_is_named_for_a_new_server_only(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let list = serde_json::from_value(serde_json::json!({"libreChatAccounts": [{
        "id": "librechat:wren",
        "baseUrl": "https://reef.example.org",
        "title": "Reef",
        "tailscaleRouting": "always",
    }]}))
    .unwrap();
    stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
    let view =
        vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores.clone(), window, cx)));
    view.update(vcx, |v, _| v.routing = Some("never".into()));
    for (typed, saved, named) in [
        ("https://reef.example.org/c/6f1d", Some("always"), None),
        ("tide.example.org", None, Some("never")),
    ] {
        let server: LibreChatServerDto = serde_json::from_value(serde_json::json!({
            "baseUrl": libre_chat_base_url(typed).unwrap(),
            "title": "Reef",
        }))
        .unwrap();
        daemon.once::<methods::LibrechatProbe>(Ok(conduit_protocol::LibreChatProbeResult {
            outcome: LibreChatProbeOutcome::Found,
            server: Some(server),
            https_address: None,
        }));
        view.update_in(vcx, |v, window, cx| {
            v.step = Step::Server;
            v.address.update(cx, |i, cx| i.set_value(typed, window, cx));
            assert_eq!(v.saved_routing(cx).as_deref(), saved, "{typed}");
            v.submit(window, cx);
        });
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.email.update(cx, |i, cx| i.set_value("wren", window, cx));
            v.password.update(cx, |i, cx| i.set_value("pw", window, cx));
            v.sign_in(window, cx);
            v.busy = false;
            v.start_sso("openid".into(), window, cx);
        });
        vcx.run_until_parked();
        for calls in [
            daemon.calls::<methods::LibrechatProbe>(),
            daemon.calls::<methods::LibrechatSignIn>(),
            daemon.calls::<methods::LibrechatSsoStart>(),
        ] {
            let sent = calls.last().unwrap();
            assert_eq!(sent["tailscaleRouting"].as_str(), named, "{typed}: {sent}");
        }
        view.update(vcx, |v, _| v.busy = false);
    }
    view.update_in(vcx, |v, window, cx| v.reset(window, cx));
    view.read_with(vcx, |v, _| assert!(v.routing.is_none()));
}

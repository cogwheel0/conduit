//! LibreChat's and Hermes' sign-in windows are left with the account in
//! charge, and with their form. Their Tailscale lookup is held here, so none
//! has opened yet; `shell/sso/attempt.rs` tests one that has.

use conduit_protocol::{TailscaleWebViewProxyDto, methods};
use gpui_kit::{AppContext as _, TestAppContext, VisualTestContext};
use serde_json::json;

use crate::stores::rpc::fake::FakeDaemon;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::librechat_sign_in::LibreChatSignInView;
use crate::views::sheet::{
    self,
    bench::{bench, switch_account},
};

/// How a sign-in is left before its window opens.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Left {
    Switch,
    FormGone,
}

fn no_tailscale(daemon: &FakeDaemon) {
    daemon.returns::<methods::TailscaleWebviewProxy>(TailscaleWebViewProxyDto {
        enabled: false,
        host: String::new(),
        port: 0,
        username: String::new(),
        password: String::new(),
        match_domains: vec![],
        excluded_domains: vec![],
    });
}

fn windows(vcx: &mut VisualTestContext) -> usize {
    vcx.run_until_parked();
    vcx.windows().len()
}

#[gpui_kit::test]
fn librechats_window_does_not_outlive_the_account_or_the_form(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    no_tailscale(&daemon);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    daemon.on::<methods::LibrechatSsoStart>(|_| {
        Ok(json!({
            "startUrl": "https://harbour.example.org/oauth/openid",
            "cookieUrl": "https://harbour.example.org/",
            "serverOrigins": ["https://harbour.example.org"],
            "basePath": "",
            "startId": "sso-start-1",
        }))
    });
    for left in [Left::Switch, Left::FormGone] {
        let view = vcx
            .update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores.clone(), window, cx)));
        view.update(vcx, |v, _| {
            v.server = Some(
                serde_json::from_value(json!({
                    "baseUrl": "https://harbour.example.org", "title": "Harbour",
                    "passwordSignIn": true, "ldap": false, "ldapUsesUsername": false,
                    "ssoProviders": [{"kind": "openid", "label": "Harbour ID"}],
                }))
                .unwrap(),
            )
        });
        let before = windows(vcx);
        let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
        view.update_in(vcx, |v, window, cx| {
            v.start_sso("openid".into(), window, cx)
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| assert!(v.busy && v.sso, "{left:?}"));
        if left == Left::Switch {
            switch_account(&stores, vcx);
            held.release();
            assert_eq!(windows(vcx), before, "{left:?}");
            view.read_with(vcx, |v, _| {
                assert!(!v.busy && !v.sso && v.error.is_none(), "{left:?}")
            });
        } else {
            drop(view);
            vcx.update(|_, _| {});
            held.release();
            assert_eq!(windows(vcx), before, "{left:?}");
        }
    }
    assert!(daemon.calls::<methods::LibrechatCompleteSso>().is_empty());
}

#[gpui_kit::test]
fn hermes_window_does_not_outlive_the_account_or_the_form(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    no_tailscale(&daemon);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    let list = || -> conduit_protocol::HermesConnections {
        serde_json::from_value(json!({
            "enabled": true, "activeId": "b", "connection": "0a1b2c3d:b", "savedId": "b",
            "connections": [{"id": "b", "name": "Greenhouse",
                "baseUrl": "http://192.168.20.40:20402", "mode": "desktop",
                "desktopAuthKind": "dashboardCookie", "active": true}],
        }))
        .unwrap()
    };
    daemon.returns::<methods::HermesConnectionsSave>(list());
    daemon.returns::<methods::HermesConnectionsList>(list());
    daemon.on::<methods::HermesDashboardStart>(|_| {
        Ok(json!({"loginUrl": "http://192.168.20.40:20402/login",
                  "origin": "http://192.168.20.40:20402", "supported": true}))
    });
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(list(), cx));
    for left in [Left::Switch, Left::FormGone] {
        let s = stores.clone();
        vcx.update(|window, cx| hermes_connection::open(&s, Some("b".into()), window, cx));
        vcx.run_until_parked();
        let sheet = vcx
            .update(|_, cx| sheet::current::<HermesConnectionSheet>(cx))
            .expect("the editor opens");
        let held = daemon.hold_one::<methods::TailscaleWebviewProxy>(0);
        vcx.update(|_, cx| {
            let window = sheet::current_window(cx).expect("the sheet's window");
            let _ = window.update(cx, |_, window, cx| {
                sheet.update(cx, |s, cx| s.sign_in_dashboard(window, cx))
            });
        });
        let before = windows(vcx);
        sheet.read_with(vcx, |s, _| assert!(s.busy, "{left:?}"));
        if left == Left::Switch {
            switch_account(&stores, vcx);
            held.release();
            assert_eq!(windows(vcx), before, "{left:?}");
            sheet.read_with(vcx, |s, _| {
                assert!(!s.busy && s.error.is_none(), "{left:?}")
            });
            vcx.update(|_, cx| sheet::dismiss(cx));
        } else {
            drop(sheet);
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
            let closed = windows(vcx);
            held.release();
            assert_eq!(windows(vcx), closed, "{left:?}");
        }
        vcx.run_until_parked();
    }
}

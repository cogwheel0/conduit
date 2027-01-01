use serde_json::json;

use super::*;

/// Only a page that signed in counts; one closed says nothing.
#[gpui_kit::test]
fn a_dashboard_page_that_did_not_sign_in_is_no_sign_in(cx: &mut gpui_kit::TestAppContext) {
    cx.update(crate::views::test_globals);
    let ended =
        |outcome, cx: &mut gpui_kit::TestAppContext| cx.update(|cx| dashboard_ended(outcome, cx));
    assert_eq!(ended(DashboardOutcome::SignedIn(None), cx), Ok(()));
    assert_eq!(ended(DashboardOutcome::Cancelled, cx), Err(None));
    for outcome in [
        DashboardOutcome::TimedOut,
        DashboardOutcome::ServersUnread,
        DashboardOutcome::Failed("refused".into()),
    ] {
        assert!(matches!(ended(outcome, cx), Err(Some(_))));
    }
    let said = cx.update(|cx| cx.l10n().desktop_sign_in_page_blocked("login.example"));
    let blocked = DashboardOutcome::Blocked("login.example".into());
    assert_eq!(ended(blocked, cx), Err(Some(said)));
}

#[test]
fn only_a_way_that_works_from_here_is_offered() {
    let mac = cfg!(target_os = "macos").then_some(Auth::Dashboard);
    for (mode, kind, headers, offered) in [
        ("desktop", "nativePkce", json!([]), Some(Auth::Native)),
        ("desktop", "dashboardCookie", json!([]), mac),
        ("desktop", "legacyToken", json!([]), None),
        ("desktop", "nativePkce", json!(["X-Gate"]), None),
        ("api", "nativePkce", json!([]), None),
    ] {
        let mut admin = HermesAdminStore::default();
        admin.connections = Some(
            serde_json::from_value(json!({
                "enabled": true, "activeId": "a", "connection": "0a1b2c3d:1",
                "connections": [{
                    "id": "a", "name": "Quay", "baseUrl": "http://127.0.0.1:20402",
                    "mode": mode, "desktopAuthKind": kind, "active": true,
                    "accessHeaderNames": headers,
                }]
            }))
            .unwrap(),
        );
        assert_eq!(way(&admin), offered, "{mode} {kind} {headers}");
    }
}

/// A list that says the sign-in has ended has the connection read again, once, and
/// its status with it, once; so has one that says it holds again; Hermes out of
/// reach, the connection.
#[gpui_kit::test]
fn settings_follow_an_ended_sign_in(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::rpc::fake::FakeDaemon;

    let daemon = FakeDaemon::new();
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        let stores = Stores::for_test(daemon.rpc(), temp.path(), cx);
        wire(&stores, cx);
        stores
    });
    let quay = |signed_in: bool| {
        json!({
            "enabled": true, "activeId": "a", "connection": "0a1b2c3d:1",
            "connections": [{
                "id": "a", "name": "Quay", "baseUrl": "http://127.0.0.1:20402",
                "mode": "desktop", "desktopAuthKind": "dashboardCookie", "active": true,
                "dashboardSignedIn": signed_in,
            }]
        })
    };
    let status = |reachable: bool| {
        daemon.on::<methods::HermesStatus>(move |_| {
            Ok(json!({"configured": true, "reachable": reachable}))
        });
    };
    stores.hermes_admin.update(cx, |a, cx| {
        a.adopt_connections(serde_json::from_value(quay(true)).unwrap(), cx)
    });
    let gone = quay(false);
    daemon.on::<methods::HermesConnectionsList>(move |_| Ok(gone.clone()));
    let read = || {
        (
            daemon.calls::<methods::HermesConnectionsList>().len(),
            daemon.calls::<methods::HermesStatus>().len(),
        )
    };
    status(true);
    stores.hermes_admin.update(cx, |a, cx| a.refresh_status(cx));
    cx.run_until_parked();
    assert_eq!(read(), (0, 1));
    let ended = |cx: &mut gpui_kit::TestAppContext| {
        stores.areas.update(cx, |a, cx| {
            a.hermes_signed_out = true;
            a.failed.insert(Area::Hermes);
            cx.notify();
        });
        cx.run_until_parked();
    };
    ended(cx);
    assert_eq!(read(), (1, 2));
    ended(cx);
    assert_eq!(read(), (1, 2), "read again though nothing changed");

    // Hermes renewed it by itself.
    let back = quay(true);
    daemon.on::<methods::HermesConnectionsList>(move |_| Ok(back.clone()));
    stores.areas.update(cx, |a, cx| {
        a.hermes_signed_out = false;
        a.failed.remove(&Area::Hermes);
        cx.notify();
    });
    cx.run_until_parked();
    assert_eq!(read(), (2, 3));
    stores.hermes_admin.read_with(cx, |a, _| {
        assert!(a.active().is_some_and(|c| c.dashboard_signed_in));
    });

    status(false);
    stores.hermes_admin.update(cx, |a, cx| a.refresh_status(cx));
    cx.run_until_parked();
    assert_eq!(read(), (3, 4));
}

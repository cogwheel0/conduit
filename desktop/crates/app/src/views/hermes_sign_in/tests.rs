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

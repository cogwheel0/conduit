//! Hermes's conversations by project.

use conduit_protocol::{HermesSessions, methods};

use super::*;

/// The list of [`hermes_body`], by project, `t2` unread.
fn by_project(stores: &Stores, vcx: &mut VisualTestContext) {
    let mut listed = stores
        .areas
        .read_with(vcx, |a, _| a.hermes.clone())
        .unwrap();
    let grouped: HermesSessions = serde_json::from_value(serde_json::json!({
        "canGroupByProject": true,
        "projects": [
            {"id": "p_pier", "name": "Pier", "color": "#2f7a5f", "unread": true,
             "sessionIds": ["t1", "t2"]},
            {"sessionIds": ["y1"]},
        ],
    }))
    .unwrap();
    listed.projects = grouped.projects;
    listed.can_group_by_project = true;
    for session in &mut listed.sessions {
        session.unread = Some(session.id == "t2");
    }
    stores.areas.update(vcx, |a, cx| a.adopt_hermes(listed, cx));
}

/// Closed, a project leaves its rows out and keeps its unread dot; it stays
/// closed for its connection, and a conversation opened in it opens it.
#[gpui_kit::test]
fn a_project_closes_and_opens_for_what_it_holds(cx: &mut TestAppContext) {
    let (stores, view, vcx) = hermes_body(FakeDaemon::new(), cx);
    by_project(&stores, vcx);
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2", "y1"]);
    view.update(vcx, |s, cx| s.toggle_hermes_project(Some("p_pier"), cx));
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "y1"]);
    view.read_with(vcx, |s, cx| {
        assert!(s.hermes_project_unread(Some("p_pier"), cx));
        assert!(!s.hermes_project_unread(None, cx), "nothing there is");
    });
    view.update(vcx, |s, cx| s.toggle_hermes_project(None, cx));
    assert_eq!(sessions_drawn(&view, vcx), ["p1"]);
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(AreaItem::HermesSession("t2".into()), cx)
    });
    vcx.run_until_parked();
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2"]);
    stores.sections.read_with(vcx, |s, _| {
        assert_eq!(s.closed_projects("shed").map(|c| c.len()), Some(1));
        assert_eq!(s.closed_projects("lab"), None, "another connection's");
    });
}

/// Group by Project is in the menu where the gateway can, ticked while on, and
/// sets the app's setting.
#[gpui_kit::test]
fn the_menu_groups_by_project_where_the_gateway_can(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::SettingsSet>(|p| {
        Ok(serde_json::json!({"hermesGroupByProject": p["hermesGroupByProject"]}))
    });
    let (stores, view, vcx) = hermes_body(daemon.clone(), cx);
    let offered = |vcx: &mut VisualTestContext| {
        view.read_with(vcx, |s, cx| {
            s.hermes_filters(cx)
                .into_iter()
                .find(|(filter, _)| *filter == HermesFilter::Projects)
                .map(|(_, on)| on)
        })
    };
    assert_eq!(offered(vcx), None);
    by_project(&stores, vcx);
    assert_eq!(offered(vcx), Some(false));
    view.update(vcx, |s, cx| {
        s.set_hermes_filter(HermesFilter::Projects, true, cx)
    });
    vcx.run_until_parked();
    assert_eq!(offered(vcx), Some(true));
    let calls = daemon.calls::<methods::SettingsSet>();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["hermesGroupByProject"], serde_json::json!(true));
}

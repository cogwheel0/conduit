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

/// The conversation on screen turns out to be in a closed project, or Hermes
/// moves it to one: that opens for it, and closed after that it stays closed.
#[gpui_kit::test]
fn the_open_conversations_project_opens_once_as_its_place_is_known(cx: &mut TestAppContext) {
    let (stores, view, vcx) = hermes_body(FakeDaemon::new(), cx);
    by_project(&stores, vcx);
    let place = |pier: &[&str], none: &[&str], vcx: &mut VisualTestContext| {
        let mut listed = stores
            .areas
            .read_with(vcx, |a, _| a.hermes.clone())
            .unwrap();
        let ids = |ids: &[&str]| ids.iter().map(|id| id.to_string()).collect::<Vec<_>>();
        let projects = listed.projects.as_mut().unwrap();
        projects[0].session_ids = ids(pier);
        projects[1].session_ids = ids(none);
        stores.areas.update(vcx, |a, cx| a.adopt_hermes(listed, cx));
        vcx.run_until_parked();
    };
    place(&["t1"], &["y1"], vcx);
    view.update(vcx, |s, cx| {
        s.toggle_hermes_project(Some("p_pier"), cx);
        s.toggle_hermes_project(None, cx);
    });
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(AreaItem::HermesSession("t2".into()), cx)
    });
    vcx.run_until_parked();
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "t2"], "no place yet");
    place(&["t1", "t2"], &["y1"], vcx);
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2"]);

    view.update(vcx, |s, cx| s.toggle_hermes_project(Some("p_pier"), cx));
    place(&["t2", "t1"], &["y1"], vcx);
    assert_eq!(sessions_drawn(&view, vcx), ["p1"], "closed by hand");
    place(&["t1"], &["y1", "t2"], vcx);
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "y1", "t2"], "moved");

    // Closed over it, left and opened again, also as its place isn't known.
    for known in [true, false] {
        view.update(vcx, |s, cx| s.toggle_hermes_project(None, cx));
        place(&["t1"], if known { &["y1", "t2"] } else { &["y1"] }, vcx);
        for session in ["p1", "t2"] {
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(AreaItem::HermesSession(session.into()), cx)
            });
            vcx.run_until_parked();
        }
        place(&["t1"], &["y1", "t2"], vcx);
        assert_eq!(sessions_drawn(&view, vcx), ["p1", "y1", "t2"], "{known}");
    }

    // Closed over it, it stays closed as another one is renamed, whose own opens.
    view.update(vcx, |s, cx| s.toggle_hermes_project(None, cx));
    view.update_in(vcx, |s, window, cx| s.start_rename_hermes("t1", window, cx));
    place(&["t1"], &["t2", "y1"], vcx);
    assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1"], "renaming");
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

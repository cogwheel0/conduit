//! The Hermes-alone caption's tests, moved out of `sidebar.rs` whole.

use super::*;

/// With Hermes alone the bottom bar names the connection and says
/// whether it answers: connected, can't connect, or not known yet.
#[test]
fn hermes_alone_names_its_connection_and_whether_it_answers() {
    let l = L10n::new("en");
    for (reach, detail) in [
        (Some(true), "Harbour Hermes · connected"),
        (Some(false), "Harbour Hermes · can't connect"),
        (None, "Harbour Hermes"),
    ] {
        assert_eq!(
            hermes_caption("Harbour Hermes", reach, &l),
            SyncState::Connection {
                detail: detail.into(),
                reachable: reach
            },
        );
    }
}

/// After an outage the caption follows the reads that come back: the
/// conversations read again bring a fresh status, and "can't connect"
/// gives way to "connected".
#[gpui_kit::test]
fn hermes_alone_recovers_its_caption(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
    stores.session.update(vcx, |s, cx| {
        s.hermes = Some(
            serde_json::from_value(serde_json::json!({
                "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
            }))
            .unwrap(),
        );
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        });
        s.preview_route(Some(crate::stores::session::Route::Main), cx)
    });
    // The gateway is down: the status and the conversations fail.
    let down = || conduit_daemon::protocol::error("hermes.unreachable", "gateway down");
    daemon.once::<methods::HermesStatus>(Err(down()));
    daemon.once::<methods::HermesSessions>(Err(down()));
    stores.hermes_admin.update(vcx, |a, cx| {
        a.connections = Some(
            serde_json::from_value(serde_json::json!({
                "enabled": true, "activeId": "shed", "connection": "c:shed",
                "connections": [{"id": "shed", "name": "Shed gateway", "active": true}],
            }))
            .unwrap(),
        );
        cx.notify();
    });
    stores.areas.update(vcx, |a, cx| {
        a.set_wanted(&[Area::Hermes], cx);
        a.refresh(Area::Hermes, cx);
    });
    vcx.run_until_parked();
    let reach = |vcx: &mut VisualTestContext| {
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| s.hermes_reach(cx))
    };
    assert_eq!(reach(vcx), Some(false), "down");
    // It is back: the conversations read again come in, so it answers,
    // whatever the last status said.
    daemon.returns::<methods::HermesSessions>(
        serde_json::from_value(serde_json::json!({"sessions": []})).unwrap(),
    );
    stores
        .areas
        .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
    vcx.run_until_parked();
    assert_eq!(reach(vcx), Some(true), "the conversations came back");
    // The main window reopened: the failed status is older than the
    // conversations read, so a new sidebar says what the newer one said.
    let reopened =
        vcx.update(|window, cx| cx.new(|cx| SidebarView::new(stores.clone(), window, cx)));
    vcx.run_until_parked();
    assert_eq!(
        reopened.update(vcx, |s, cx| {
            s.follow_hermes_reads(cx);
            s.hermes_reach(cx)
        }),
        Some(true),
        "a new sidebar took the older status over the newer conversations read"
    );
    // Down again; a retry under way says nothing yet.
    daemon.once::<methods::HermesSessions>(Err(down()));
    stores
        .areas
        .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
    vcx.run_until_parked();
    assert_eq!(reach(vcx), Some(false), "down again");
    let held = daemon.hold::<methods::HermesSessions>();
    stores
        .areas
        .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
    vcx.run_until_parked();
    assert_eq!(reach(vcx), Some(false), "a retry under way is no recovery");
    // A later status read that reaches it: the latest answer wins.
    daemon.returns::<methods::HermesStatus>(
        serde_json::from_value(serde_json::json!({"configured": true, "reachable": true})).unwrap(),
    );
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.refresh_status(cx));
    vcx.run_until_parked();
    assert_eq!(reach(vcx), Some(true), "the newer status");
    held.release();
    vcx.run_until_parked();
}

/// The caption's status is read however Hermes alone comes about: its
/// connections may be read before the session says Hermes is alone
/// (setup's first connection).
#[gpui_kit::test]
fn hermes_alone_after_its_connections_reads_the_status(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, _view, vcx) = bench_on(daemon.clone(), cx);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
    stores.hermes_admin.update(vcx, |a, cx| {
        a.connections = Some(
            serde_json::from_value(serde_json::json!({
                "enabled": true, "activeId": "shed",
                "connections": [{"id": "shed", "name": "Shed gateway", "active": true}],
            }))
            .unwrap(),
        );
        cx.notify();
    });
    vcx.run_until_parked();
    stores.session.update(vcx, |s, cx| {
        s.hermes = Some(
            serde_json::from_value(serde_json::json!({
                "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
            }))
            .unwrap(),
        );
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        });
        s.preview_route(Some(crate::stores::session::Route::Main), cx)
    });
    vcx.run_until_parked();
    assert_eq!(
        daemon
            .calls::<conduit_protocol::methods::HermesStatus>()
            .len(),
        1,
        "the caption's status"
    );
}

/// Another connection in use: the last one's answer is not this one's,
/// so the caption knows nothing until this one's checks finish.
#[gpui_kit::test]
fn another_connection_forgets_the_last_ones_reach(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
    stores.session.update(vcx, |s, cx| {
        s.hermes = Some(
            serde_json::from_value(serde_json::json!({
                "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
            }))
            .unwrap(),
        );
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        });
        s.preview_route(Some(crate::stores::session::Route::Main), cx)
    });
    let on = |active: &str| -> conduit_protocol::HermesConnections {
        serde_json::from_value(serde_json::json!({
            "enabled": true, "activeId": active, "connection": format!("c:{active}"),
            "connections": [
                {"id": "shed", "name": "Shed gateway", "active": active == "shed"},
                {"id": "lab", "name": "Lab agent", "active": active == "lab"},
            ],
        }))
        .unwrap()
    };
    daemon.returns::<methods::HermesStatus>(
        serde_json::from_value(serde_json::json!({"configured": true, "reachable": true})).unwrap(),
    );
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(on("shed"), cx));
    vcx.run_until_parked();
    let reach = |vcx: &mut VisualTestContext| {
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| s.hermes_reach(cx))
    };
    assert_eq!(reach(vcx), Some(true), "the first connection answers");
    // The main window reopened: a new sidebar over the same stores reads
    // what they already know, without asking again.
    let reopened =
        vcx.update(|window, cx| cx.new(|cx| SidebarView::new(stores.clone(), window, cx)));
    vcx.run_until_parked();
    assert_eq!(
        reopened.update(vcx, |s, cx| {
            s.follow_hermes_reads(cx);
            s.hermes_reach(cx)
        }),
        Some(true),
        "a new sidebar forgot what the stores know"
    );
    // The first connection's conversations answer too.
    daemon.returns::<methods::HermesSessions>(
        serde_json::from_value(serde_json::json!({"sessions": []})).unwrap(),
    );
    stores.areas.update(vcx, |a, cx| {
        a.set_wanted(&[Area::Hermes], cx);
        a.refresh(Area::Hermes, cx);
    });
    vcx.run_until_parked();
    // Another connection, its checks still under way.
    let held = daemon.hold::<methods::HermesStatus>();
    let held_list = daemon.hold::<methods::HermesSessions>();
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(on("lab"), cx));
    vcx.run_until_parked();
    assert_eq!(reach(vcx), None, "the last connection's answer stayed");
    // Nor does a sidebar made now take the last connection's reads.
    let made_now =
        vcx.update(|window, cx| cx.new(|cx| SidebarView::new(stores.clone(), window, cx)));
    vcx.run_until_parked();
    assert_eq!(
        made_now.update(vcx, |s, cx| {
            s.follow_hermes_reads(cx);
            s.hermes_reach(cx)
        }),
        None,
        "a new sidebar took the last connection's conversations read"
    );
    held.release();
    held_list.release();
    vcx.run_until_parked();
}

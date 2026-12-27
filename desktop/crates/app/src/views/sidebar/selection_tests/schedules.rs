//! The line under Scheduled Agents.

use conduit_protocol::{HermesJobs, methods};

use super::*;

/// Drawing the row reads the schedules once for a connection; a change of
/// Hermes's reads them again though their page is not open, and a read that
/// fails is tried again with the rest once the daemon is back.
#[gpui_kit::test]
fn the_row_says_how_many_schedules_are_on(cx: &mut TestAppContext) {
    let jobs = |on: &[bool]| -> HermesJobs {
        let jobs: Vec<_> = (on.iter().enumerate())
            .map(|(i, on)| {
                serde_json::json!({"id": format!("j{i}"), "name": "Watering", "enabled": on})
            })
            .collect();
        serde_json::from_value(serde_json::json!({"jobs": jobs})).unwrap()
    };
    let daemon = FakeDaemon::new();
    daemon.once::<methods::HermesJobs>(Err(conduit_daemon::protocol::error(
        "hermes.unreachable",
        "gateway down",
    )));
    daemon.returns::<methods::HermesJobs>(jobs(&[true, false, true]));
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let line = |vcx: &mut VisualTestContext| {
        let draw = |vcx: &mut VisualTestContext| {
            view.update(vcx, |s, cx| {
                let l = cx.l10n().clone();
                s.schedules_line(&l, cx).to_string()
            })
        };
        draw(vcx);
        vcx.run_until_parked();
        draw(vcx)
    };
    assert_eq!(line(vcx), "Schedules unavailable");
    line(vcx);
    assert_eq!(
        daemon.calls::<methods::HermesJobs>().len(),
        1,
        "read on every draw"
    );
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.read_failed_again(cx));
    vcx.run_until_parked();
    assert_eq!(line(vcx), "2 active · 3 schedules");

    daemon.returns::<methods::HermesJobs>(jobs(&[false]));
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.hermes_changed(None, cx));
    vcx.run_until_parked();
    assert_eq!(line(vcx), "0 active · 1 schedule");
}

/// Hermes goes on to another connection while the schedules are first read,
/// and the connections can't be read: the row says so instead of loading for
/// ever, and a look at Hermes's side reads them, then the schedules.
#[gpui_kit::test]
fn the_row_recovers_when_the_next_connection_could_not_be_read(cx: &mut TestAppContext) {
    let connections = |active: &str| -> conduit_protocol::HermesConnections {
        serde_json::from_value(serde_json::json!({
            "enabled": true, "activeId": active, "connection": format!("run:{active}"),
            "connections": [{"id": active, "name": "Shed", "active": true}],
        }))
        .unwrap()
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesJobs>(
        serde_json::from_value(serde_json::json!({
            "jobs": [{"id": "j1", "name": "Watering", "enabled": true}],
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let admin = stores.hermes_admin.clone();
    admin.update(vcx, |a, cx| a.adopt_connections(connections("a"), cx));
    let line = |vcx: &mut VisualTestContext| {
        view.update(vcx, |s, cx| {
            let l = cx.l10n().clone();
            s.schedules_line(&l, cx).to_string()
        })
    };
    let first = daemon.hold::<methods::HermesJobs>();
    line(vcx);
    vcx.run_until_parked();
    daemon.once::<methods::HermesConnectionsList>(Err(conduit_daemon::protocol::error(
        "rpc.timeout",
        "slow",
    )));
    admin.update(vcx, |a, cx| a.hermes_changed(Some("run:b"), cx));
    drop(first);
    vcx.run_until_parked();
    assert_eq!(line(vcx), "Schedules unavailable");

    daemon.returns::<methods::HermesConnectionsList>(connections("b"));
    vcx.update(|_, cx| stores.look_at_hermes(cx));
    vcx.run_until_parked();
    line(vcx);
    vcx.run_until_parked();
    assert_eq!(line(vcx), "1 active · 1 schedule");
}

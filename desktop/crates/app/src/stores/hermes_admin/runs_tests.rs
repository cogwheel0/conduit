//! The jobs and their run histories as their reads come and go.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use gpui_kit::{AppContext as _, TestAppContext};
use serde_json::json;

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

fn connection() -> HermesConnections {
    serde_json::from_value(json!({
        "enabled": true,
        "activeId": "a",
        "connection": "0a1b2c3d:a",
        "connections": [{"id": "a", "name": "Potting shed", "baseUrl": "http://127.0.0.1:20401",
             "mode": "desktop", "active": true}],
    }))
    .unwrap()
}

fn jobs() -> HermesJobs {
    serde_json::from_value(json!({"jobs": [{"id": "j1", "name": "Morning watering",
        "prompt": "Water the seedlings", "schedule": "0 9 * * *"}]}))
    .unwrap()
}

/// The service answers a failed read without rows when the list it kept is
/// empty. A window that has none yet says so, one that shows the empty list
/// keeps it, and both ask again.
#[gpui_kit::test]
fn a_failed_read_without_rows_is_asked_again(cx: &mut TestAppContext) {
    for shown in [None, Some(HermesJobs::default())] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesJobs>(HermesJobs {
            list_failed: true,
            ..HermesJobs::default()
        });
        let store = cx.new(|_| HermesAdminStore::new(daemon.rpc()));
        store.update(cx, |s, cx| {
            s.adopt_connections(connection(), cx);
            if let Some(list) = shown.clone() {
                s.adopt_jobs(list, cx);
            }
            s.watch_jobs(true, cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| match &shown {
            None => assert!(matches!(s.jobs, Some(Loaded::Failed(_)))),
            Some(list) => assert_eq!(s.jobs, Some(Loaded::Ready(list.clone()))),
        });

        daemon.returns::<methods::HermesJobs>(jobs());
        cx.executor().advance_clock(IDLE_POLL);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.jobs, Some(Loaded::Ready(jobs())), "never asked again");
        });
        store.update(cx, |s, cx| s.watch_jobs(false, cx));
    }
}

/// An open history that could not be read is read again with the list, and
/// not while a read of it is still out. A closed one, or one that was read,
/// is left alone.
#[gpui_kit::test]
fn an_open_history_that_failed_is_read_again_with_the_list(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = cx.new(|_| HermesAdminStore::new(daemon.rpc()));
    daemon.once::<methods::HermesJobsRuns>(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::ConnectionFailed,
    )));
    store.update(cx, |s, cx| {
        s.adopt_connections(connection(), cx);
        s.adopt_jobs(jobs(), cx);
        s.toggle_runs("j1", cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(matches!(s.runs.get("j1"), Some(Loaded::Failed(_))));
    });

    daemon.returns::<methods::HermesJobsRuns>(
        serde_json::from_value(json!({"sessions": []})).unwrap(),
    );
    let asked = || daemon.calls::<methods::HermesJobsRuns>().len();
    let before = asked();
    // A poll that failed answers with the rows it kept: the gateway is not
    // there, and the next poll asks again.
    daemon.returns::<methods::HermesJobs>(HermesJobs {
        list_failed: true,
        ..jobs()
    });
    store.update(cx, |s, cx| s.refresh_jobs(cx));
    cx.run_until_parked();
    assert_eq!(asked(), before, "asked though the list was not read");
    assert_eq!(daemon.calls::<methods::HermesJobs>().len(), 1);

    let held = daemon.hold::<methods::HermesJobsRuns>();
    for _ in 0..2 {
        store.update(cx, |s, cx| s.adopt_jobs(jobs(), cx));
        cx.run_until_parked();
    }
    assert_eq!(asked(), before + 1, "read once, while it is out");
    drop(held);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.runs.get("j1"), Some(&Loaded::Ready(vec![])));
    });

    store.update(cx, |s, cx| s.adopt_jobs(jobs(), cx));
    cx.run_until_parked();
    assert_eq!(asked(), before + 1, "one that was read is left alone");
}

/// A job's history read answered after a newer one (the run ended
/// while the first was out) does not put its older history back.
#[gpui_kit::test]
fn an_older_history_read_does_not_replace_a_newer_one(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let n = Arc::new(AtomicUsize::new(0));
    let count = n.clone();
    daemon.on::<methods::HermesJobsRuns>(move |_| {
        let older = count.fetch_add(1, Ordering::SeqCst) == 0;
        let sessions: Vec<_> = if older {
            vec![]
        } else {
            vec![json!({"id": "run-2", "chatId": "local:hermes_run-2", "title": "Watered at dusk"})]
        };
        Ok(json!({ "sessions": sessions }))
    });
    let older = daemon.hold_one::<methods::HermesJobsRuns>(0);
    let store = cx.new(|_| HermesAdminStore::new(daemon.rpc()));
    store.update(cx, |s, cx| {
        s.adopt_connections(connection(), cx);
        s.load_runs("j1", cx);
        s.load_runs("j1", cx);
    });
    cx.run_until_parked();
    drop(older);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        let titles: Vec<String> = s
            .runs
            .get("j1")
            .and_then(Loaded::ready)
            .map(|r| r.iter().map(|r| r.title.clone()).collect())
            .unwrap_or_default();
        assert_eq!(
            titles,
            vec!["Watered at dusk".to_string()],
            "the older history came back"
        );
    });
}

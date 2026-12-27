//! The store as Hermes changes, and as what could not be read can be again.

use gpui_kit::Context;

use super::{HermesAdminStore, Loaded};

impl HermesAdminStore {
    /// The daemon said Hermes changed (another window's action, a run that
    /// ended), and which connection is in use `now`, where it names one: what
    /// is shown, or being read, is read again.
    pub fn hermes_changed(&mut self, now: Option<&str>, cx: &mut Context<Self>) {
        self.refresh_connections(cx);
        // Shown, or still being read (a read from before the change could
        // answer last otherwise): read again, the newer read taken.
        if matches!(self.mcp, Some(Loaded::Ready(_) | Loaded::Loading)) {
            self.refresh_mcp(cx);
        }
        let known = self.connection();
        if known.is_some() && now.is_some() && known.as_deref() != now {
            // Another connection's jobs from here on, which an answer doesn't
            // say: none is taken until the connections, read above, name it.
            self.jobs_order.forget();
        } else if self.jobs.is_some() {
            // The sidebar says how many are on, also while their page is closed.
            self.refresh_jobs(cx);
        }
        if self.agent.section.is_some() {
            self.refresh_agent_settings(cx);
        }
    }

    /// Reads the jobs again if their last read failed and none is out. A list
    /// read before that stays shown meanwhile.
    pub fn read_failed_jobs_again(&mut self, cx: &mut Context<Self>) {
        let generation = self.generation;
        if self.jobs_unread && self.reads_out.of(generation).jobs == 0 {
            self.refresh_jobs(cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{Event, HermesConnections, HermesJobs, methods};
    use gpui_kit::{Entity, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::Stores;
    use crate::stores::connection::ConnectionEvent;
    use crate::stores::rpc::fake::FakeDaemon;

    fn connections(active: &str) -> HermesConnections {
        serde_json::from_value(json!({
            "enabled": true, "activeId": active, "connection": format!("run:{active}"),
            "connections": [{"id": active, "name": "Potting shed", "active": true}],
        }))
        .unwrap()
    }

    fn jobs(name: &str) -> HermesJobs {
        serde_json::from_value(json!({"jobs": [{"id": "j1", "name": name, "enabled": true}]}))
            .unwrap()
    }

    fn shown(store: &Entity<HermesAdminStore>, cx: &mut TestAppContext) -> Option<String> {
        store.read_with(cx, |s, _| {
            let jobs = s.jobs.as_ref()?.ready()?;
            jobs.jobs.first()?.name.clone()
        })
    }

    /// The jobs could not be read, the first time or after a list was, and
    /// their page is closed: a look at Hermes's side reads them again, as the
    /// network's return does, once. What was read stays shown until then.
    #[gpui_kit::test]
    fn jobs_that_failed_are_read_again_with_their_page_closed(cx: &mut TestAppContext) {
        let down = || Err(conduit_daemon::protocol::error("hermes.unreachable", "x"));
        let kept = || {
            Ok(HermesJobs {
                list_failed: true,
                ..jobs("Watering")
            })
        };
        let recoveries: [fn(&Stores, &mut gpui_kit::App); 2] = [
            |stores, cx| stores.look_at_hermes(cx),
            |stores, cx| {
                stores
                    .hermes_admin
                    .update(cx, |s, cx| s.read_failed_again(cx))
            },
        ];
        for recover in recoveries {
            for (before, failure) in [
                (None, down()),
                (Some("Watering"), down()),
                (Some("Watering"), kept()),
            ] {
                let daemon = FakeDaemon::new();
                let dir = crate::temp_dir_for_test();
                let stores = cx.update(|cx| {
                    crate::views::test_globals(cx);
                    Stores::for_test(daemon.rpc(), dir.path(), cx)
                });
                let store = stores.hermes_admin.clone();
                store.update(cx, |s, cx| {
                    s.adopt_connections(connections("a"), cx);
                    if let Some(name) = before {
                        s.adopt_jobs(jobs(name), cx);
                    }
                });
                daemon.once::<methods::HermesJobs>(failure);
                store.update(cx, |s, cx| s.refresh_jobs(cx));
                cx.run_until_parked();
                assert_eq!(shown(&store, cx).as_deref(), before);

                daemon.returns::<methods::HermesJobs>(jobs("Pruning"));
                cx.update(|cx| recover(&stores, cx));
                cx.run_until_parked();
                assert_eq!(shown(&store, cx).as_deref(), Some("Pruning"));
                let read = daemon.calls::<methods::HermesJobs>().len();
                cx.update(|cx| recover(&stores, cx));
                cx.run_until_parked();
                assert_eq!(
                    daemon.calls::<methods::HermesJobs>().len(),
                    read,
                    "read again though it was read"
                );
            }
        }
    }

    /// The daemon went on to another connection, which its event names. The
    /// jobs it answers with are never taken for those of the one before,
    /// whichever answer comes first.
    #[gpui_kit::test]
    fn the_jobs_of_the_next_connection_wait_for_its_name(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let dir = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), dir.path(), cx);
            super::super::wire(&stores, cx);
            stores
        });
        let store = stores.hermes_admin.clone();
        store.update(cx, |s, cx| {
            s.adopt_connections(connections("a"), cx);
            s.adopt_jobs(jobs("Watering"), cx);
        });
        let changed = |now: &str, cx: &mut TestAppContext| {
            let event = Event::HermesChanged(conduit_protocol::HermesChanged {
                connection: Some(now.into()),
            });
            stores.connection.update(cx, |_, cx| {
                cx.emit(ConnectionEvent::Daemon(Box::new(event)))
            });
        };
        // The same connection's change is read at once.
        daemon.returns::<methods::HermesConnectionsList>(connections("a"));
        daemon.returns::<methods::HermesJobs>(jobs("Watering, twice"));
        changed("run:a", cx);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("Watering, twice"));

        daemon.returns::<methods::HermesConnectionsList>(connections("b"));
        daemon.returns::<methods::HermesJobs>(jobs("Baking"));
        let list = daemon.hold::<methods::HermesConnectionsList>();
        let out = daemon.hold::<methods::HermesJobs>();
        store.update(cx, |s, cx| s.refresh_jobs(cx));
        changed("run:b", cx);
        drop(out);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("Watering, twice"));
        drop(list);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.jobs.is_none(), "for the row to read"));
    }
}

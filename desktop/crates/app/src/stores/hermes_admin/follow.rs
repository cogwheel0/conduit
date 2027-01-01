//! The store as Hermes changes, and as what could not be read can be again.

use conduit_protocol::NoticeLevel;
use gpui_kit::{App, Context};

use super::{HermesAdminStore, Loaded, Opened};
use crate::stores::Stores;

/// Says what came of something asked while `opened` was in use. Not once another
/// connection is: the daemon refuses its late answer then, also where it went
/// through, and Hermes's words or a name in it are the last one's.
///
/// While a switch to another is on its way it waits for that to end: the switch cuts
/// the last one's socket, and with it what was asked there, before it is through.
pub fn tell(stores: &Stores, opened: &Opened, level: NoticeLevel, text: String, cx: &mut App) {
    let (admin, toasts) = (stores.hermes_admin.clone(), stores.toasts.clone());
    let asked = opened.clone();
    let say = move |cx: &mut App| {
        if !admin.read(cx).is_another(&asked) {
            toasts.update(cx, |t, cx| t.show(level, text, cx));
        }
    };
    unless_left(stores, opened, say, cx);
}

/// [`tell`] for what `say` says in its own way. The daemon's name for a connection isn't
/// asked about: that changes as it starts anew.
pub fn unless_left(
    stores: &Stores,
    opened: &Opened,
    say: impl FnOnce(&mut App) + 'static,
    cx: &mut App,
) {
    let admin = &stores.hermes_admin;
    if admin.read(cx).leaves(opened) {
        admin.update(cx, |a, _| a.tell_later(opened.clone(), Box::new(say)));
    } else if !admin.read(cx).is_another_saved(opened) {
        say(cx);
    }
}

impl HermesAdminStore {
    /// Whether another connection than `opened` is in use now. Not while that isn't
    /// known, as a daemon starts again.
    pub fn is_another(&self, opened: &Opened) -> bool {
        self.is_another_saved(opened)
            || (self.connections.as_ref())
                .is_some_and(|l| opened.active_id.is_some() && l.connection != opened.connection)
    }

    fn is_another_saved(&self, opened: &Opened) -> bool {
        (self.connections.as_ref())
            .is_some_and(|l| opened.active_id.is_some() && l.active_id != opened.active_id)
    }

    /// The daemon said Hermes changed (another window's action, a run that
    /// ended), and which connection is in use `now`, where it names one: what
    /// is shown, or being read, is read again.
    pub fn hermes_changed(&mut self, now: Option<&str>, cx: &mut Context<Self>) {
        self.named = now.map(Into::into);
        self.refresh_connections(cx);
        // Shown, or still being read (a read from before the change could
        // answer last otherwise): read again, the newer read taken.
        if matches!(self.mcp, Some(Loaded::Ready(_) | Loaded::Loading)) {
            self.refresh_mcp(cx);
        }
        // The sidebar says how many are on, also while their page is closed.
        if self.jobs.is_some() {
            self.refresh_jobs(cx);
        }
        if self.agent.section.is_some() {
            self.refresh_agent_settings(cx);
        }
    }

    /// Whether the connections, as read, have the one Hermes last said is in
    /// use. While they don't, jobs are neither read nor taken: an answer
    /// doesn't say whose they are.
    pub fn in_use_known(&self) -> bool {
        let known = self.connection();
        known.is_none() || self.named.is_none() || known == self.named
    }

    /// Whether [`Self::read_failed_jobs_again`] has something to read.
    pub fn jobs_failed(&self) -> bool {
        self.jobs_unread || !self.in_use_known()
    }

    /// Reads the jobs again if their last read failed and none is out. A list
    /// read before that stays shown meanwhile. Not known whose they would be,
    /// the connections are read instead, and the jobs follow from those.
    pub fn read_failed_jobs_again(&mut self, cx: &mut Context<Self>) {
        let (generation, known) = (self.generation, self.in_use_known());
        let out = self.reads_out.of(generation);
        if !known && out.connections == 0 {
            self.refresh_connections(cx);
        } else if self.jobs_unread && out.jobs == 0 {
            self.refresh_jobs(cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{Event, HermesConnections, HermesJobs, methods};
    use gpui_kit::{AppContext as _, Entity, TestAppContext};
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

    /// The page opened while the connection in use isn't known, as its read
    /// failed: that is read again, and the jobs of the one it names show.
    #[gpui_kit::test]
    fn opening_the_page_finds_out_the_connection_first(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| HermesAdminStore::new(daemon.rpc()));
        daemon.once::<methods::HermesConnectionsList>(Err(conduit_daemon::protocol::error(
            "rpc.timeout",
            "slow",
        )));
        store.update(cx, |s, cx| {
            s.adopt_connections(connections("a"), cx);
            s.hermes_changed(Some("run:b"), cx);
        });
        cx.run_until_parked();

        daemon.returns::<methods::HermesConnectionsList>(connections("b"));
        daemon.returns::<methods::HermesJobs>(jobs("Baking"));
        store.update(cx, |s, cx| s.watch_jobs(true, cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesConnectionsList>().len(), 2);
        assert_eq!(daemon.calls::<methods::HermesJobs>().len(), 1);
        assert_eq!(shown(&store, cx).as_deref(), Some("Baking"));
        store.update(cx, |s, cx| s.watch_jobs(false, cx));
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
        let read = daemon.calls::<methods::HermesJobs>().len();
        cx.update(|cx| stores.look_at_hermes(cx));
        store.update(cx, |s, cx| {
            s.jobs_unread = true;
            s.read_failed_again(cx);
            s.refresh_jobs(cx);
        });
        drop(out);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("Watering, twice"));
        assert_eq!(daemon.calls::<methods::HermesJobs>().len(), read, "read");
        drop(list);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.jobs.is_none(), "for the row to read"));
        // A switch made here is known by its own answer.
        store.update(cx, |s, cx| {
            s.adopt_connections(connections("c"), cx);
            assert!(s.in_use_known());
        });
    }

    /// The daemon names a connection anew as it starts again. What says so itself is
    /// told then too, and nothing under another saved one.
    #[gpui_kit::test]
    fn a_connection_named_anew_is_the_same_saved_one(cx: &mut TestAppContext) {
        let (_daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let uses = |id: &str, run: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let list = HermesConnections {
                connection: Some(format!("{run}:{id}")),
                ..connections(id)
            };
            (stores.hermes_admin).update(vcx, |s, cx| s.adopt_connections(list, cx));
        };
        uses("a", "run1", vcx);
        let opened = stores.hermes_admin.read_with(vcx, |s, _| s.opened());
        for (id, run, said) in [
            ("a", "run1", true),
            ("a", "run2", true),
            ("b", "run2", false),
        ] {
            uses(id, run, vcx);
            let told = std::rc::Rc::new(std::cell::Cell::new(false));
            let tells = told.clone();
            vcx.update(|_, cx| unless_left(&stores, &opened, move |_| tells.set(true), cx));
            assert_eq!(told.get(), said, "{run}:{id}");
        }
    }
}

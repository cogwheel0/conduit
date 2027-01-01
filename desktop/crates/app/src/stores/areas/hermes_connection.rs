//! Whose Hermes chats the lists hold. They are the connection's in use: once
//! another one is, those of the last one go at once, whether or not the new one
//! can be read. A list that fails to be read again on the same one stays.
//!
//! The daemon names the connection in its events and with the saved
//! connections, never with a list. After a reconnect or lost events the name is
//! not known until the next of those. A daemon that has just started names them all
//! anew; the saved connections say then whether it is the same one.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use conduit_protocol::Event;
use gpui_kit::{App, Context, Entity};

use super::AreasStore;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;
use crate::stores::navigation::Area;

/// A list read longer ago than this is read again when somebody looks at it anew.
const FRESH: Duration = Duration::from_secs(60);

/// The connection in use, and the ones the lists were read from, each `None`
/// while not known.
#[derive(Default)]
pub(super) struct Whose {
    pub(super) now: Option<String>,
    list: Option<String>,
    hidden: Option<String>,
    /// Which of the saved connections that is.
    saved: Option<String>,
    /// When the list was last read.
    read_at: Option<Instant>,
    /// The saved connections could not be read: the next to name the one in use
    /// may do so because it changed.
    missed: bool,
}

/// Runs `then` once no read of Hermes's list is out, however that ended.
pub fn once_hermes_read(
    areas: &Entity<AreasStore>,
    then: impl FnOnce(&mut App) + 'static,
    cx: &mut App,
) {
    if !areas.read(cx).hermes_out {
        return then(cx);
    }
    let mut then = Some(then);
    let watch = Rc::new(RefCell::new(None));
    let kept = watch.clone();
    let observed = cx.observe(areas, move |areas, cx| {
        if areas.read(cx).hermes_out {
            return;
        }
        if let Some(then) = then.take() {
            then(cx);
        }
        drop(kept.take());
    });
    *watch.borrow_mut() = Some(observed);
}

impl Whose {
    pub(super) fn listed(&mut self, at: Instant) {
        self.list = self.now.clone();
        self.read_at = Some(at);
    }

    pub(super) fn hidden_listed(&mut self) {
        self.hidden = self.now.clone();
    }

    /// Whether `now` is a name of another daemon's than the lists', which alone doesn't
    /// say whether the connection is another one.
    fn is_named_anew(&self, now: &str) -> bool {
        let run = |name: &str| name.split(':').next().map(str::to_string);
        let known = self.list.as_ref().or(self.hidden.as_ref());
        known.is_some_and(|known| run(known) != run(now))
    }
}

impl AreasStore {
    /// Somebody looks at Hermes's side anew: a list read a while ago is read
    /// again. The API server tells nothing of chats begun elsewhere, and the
    /// gateway only while the daemon has a socket open.
    pub fn read_old_hermes_again(&mut self, cx: &mut Context<Self>) {
        let now = cx.background_executor().now();
        let old = |at: Instant| now.saturating_duration_since(at) >= FRESH;
        if !self.hermes_out && self.hermes_whose.read_at.is_some_and(old) {
            self.read_list(Area::Hermes, cx);
        }
    }

    /// Hermes changed, on the connection the daemon names `now`.
    fn follow_hermes(&mut self, now: Option<&str>, cx: &mut Context<Self>) {
        let whose = &self.hermes_whose;
        // The saved connections, which are being read, say it then.
        let wait = |now: &&str| {
            whose.now.is_none()
                && !whose.missed
                && whose.saved.is_some()
                && whose.is_named_anew(now)
        };
        if let Some(now) = now.filter(|now| !wait(now)) {
            self.name_hermes(now, None, true, cx);
        }
        self.refresh(Area::Hermes, cx);
    }

    /// The connection in use is `now`; `changed`: said as Hermes changed. Lists
    /// that are not its own go, and whether they did. Nobody knows whose one
    /// read before any name is: `now`'s, unless there may have been a change.
    /// `saved`: which of the saved ones it is, if they say so.
    fn name_hermes(
        &mut self,
        now: &str,
        saved: Option<String>,
        changed: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        let whose = &self.hermes_whose;
        if whose.now.as_deref() == Some(now) {
            return false;
        }
        let same = saved.is_some() && saved == whose.saved && whose.is_named_anew(now);
        let others = |of: &Option<String>| match of {
            Some(of) => of != now && !same,
            None => changed || whose.missed,
        };
        let forget = whose.now.is_some()
            || (self.hermes.is_some() && others(&whose.list))
            || (!self.hermes_hidden_known.is_empty() && others(&whose.hidden));
        // It may run with no list held: rooms are marked with it.
        let mark = self.hermes_mark_all.as_ref();
        let mark_goes = mark.is_some_and(|m| others(&m.of));
        let now = Some(now.to_string());
        self.hermes_whose = Whose {
            now: now.clone(),
            list: now.clone(),
            hidden: now.clone(),
            saved,
            read_at: self.hermes_whose.read_at,
            missed: false,
        };
        if mark_goes {
            self.hermes_mark_all = None;
            self.hermes_unread_here.clear();
        } else if let Some(mark) = &mut self.hermes_mark_all {
            mark.of = now;
        }
        if forget {
            self.forget_hermes(cx);
        }
        forget
    }

    fn forget_hermes(&mut self, cx: &mut Context<Self>) {
        // Asked of the last one, or about its chats.
        self.fetches.remove(&Area::Hermes);
        self.hermes_signed_out = false;
        // Its pane is open: it asks for them only as it opens.
        let hidden_asked = self.hermes_hidden.is_some() || self.hidden_out;
        self.hidden_fetch = None;
        self.clear(Area::Hermes);
        self.hidden_out = hidden_asked;
        self.changed(cx);
    }
}

/// Follows the connection in use.
pub(super) fn wire(stores: &Stores, cx: &mut App) {
    let areas = stores.areas.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| match event {
        ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => {
            areas.update(cx, |a, _| {
                a.hermes_whose.now = None;
                a.hermes_whose.missed = false;
            });
        }
        ConnectionEvent::Daemon(event) => {
            if let Event::HermesChanged(changed) = event.as_ref() {
                let now = changed.connection.as_deref();
                areas.update(cx, |a, cx| a.follow_hermes(now, cx));
            }
        }
        _ => {}
    })
    .detach();
    let areas = stores.areas.clone();
    cx.observe(&stores.hermes_admin, move |admin, cx| {
        let admin = admin.read(cx);
        let (name, failed) = (admin.connection(), admin.connections_failed());
        let saved = admin.active().map(|c| c.id.clone());
        let whose = &areas.read(cx).hermes_whose;
        if whose.now.is_some() {
            if whose.now == name && whose.saved != saved {
                areas.update(cx, |a, _| a.hermes_whose.saved = saved);
            }
            return;
        }
        areas.update(cx, |a, cx| match name {
            Some(name) => {
                if a.name_hermes(&name, saved, false, cx) {
                    a.refresh(Area::Hermes, cx);
                }
            }
            None => a.hermes_whose.missed |= failed,
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        HermesChanged, HermesConnections, HermesMarkedAllRead, HermesSessions, methods,
    };
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::event_tests::{over_network, unreachable};
    use crate::stores::rpc::fake::FakeDaemon;

    fn connections(active: &str) -> HermesConnections {
        serde_json::from_value(serde_json::json!({
            "enabled": true,
            "activeId": active,
            "connection": format!("run:{active}"),
            "connections": [
                {"id": "skerry", "name": "Skerry", "baseUrl": "https://skerry.example"},
                {"id": "lantern", "name": "Lantern", "baseUrl": "https://lantern.example"},
            ],
        }))
        .unwrap()
    }

    /// [`connections`] as the next daemon names them.
    fn named_anew(active: &str) -> HermesConnections {
        HermesConnections {
            connection: Some(format!("next:{active}")),
            ..connections(active)
        }
    }

    fn list(title: &str) -> HermesSessions {
        serde_json::from_value(serde_json::json!({
            "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": title}],
        }))
        .unwrap()
    }

    fn changed(stores: &Stores, now: &str, cx: &mut TestAppContext) {
        let event = Event::HermesChanged(HermesChanged {
            connection: Some(format!("run:{now}")),
        });
        stores.connection.update(cx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(event)))
        });
    }

    fn shown(stores: &Stores, cx: &mut TestAppContext) -> Option<String> {
        stores.areas.read_with(cx, |a, _| {
            let hermes = a.hermes.as_ref()?;
            Some(hermes.sessions.first()?.title.clone())
        })
    }

    /// Skerry's chats are not shown as Lantern's: not while that is read, nor
    /// once it can't be, whichever the window hears first, the change or whom it
    /// is now. A read that fails on the same connection takes nothing away.
    #[gpui_kit::test]
    fn another_connections_chats_are_not_shown(cx: &mut TestAppContext) {
        for told_first in [true, false] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::HermesSessions>(list("Of Skerry"));
            daemon.returns::<methods::HermesHiddenList>(list("Hidden at Skerry"));
            let (stores, _scratch) = over_network(&daemon, cx);
            cx.update(|cx| wire(&stores, cx));
            stores
                .hermes_admin
                .update(cx, |a, cx| a.adopt_connections(connections("skerry"), cx));
            stores.areas.update(cx, |a, cx| {
                a.set_wanted(&[Area::Hermes], cx);
                a.refresh_hermes_hidden(cx);
            });
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx).as_deref(), Some("Of Skerry"));

            daemon.on::<methods::HermesSessions>(|_| Err(unreachable()));
            daemon.on::<methods::HermesHiddenList>(|_| Err(unreachable()));
            changed(&stores, "skerry", cx);
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx).as_deref(), Some("Of Skerry"), "kept");

            daemon.returns::<methods::HermesConnectionsList>(connections("lantern"));
            let held = daemon.hold::<methods::HermesSessions>();
            if !told_first {
                stores
                    .hermes_admin
                    .update(cx, |a, cx| a.adopt_connections(connections("lantern"), cx));
            }
            changed(&stores, "lantern", cx);
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx), None, "while it is read");
            held.release();
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx), None, "as it failed");
            stores.areas.read_with(cx, |a, _| {
                assert!(a.failed.contains(&Area::Hermes));
                assert!(a.hermes_session("s1").is_none(), "nor a hidden one");
                assert!(matches!(a.hermes_hidden, Some(Err(_))), "its pane says so");
            });

            daemon.returns::<methods::HermesSessions>(list("Of Lantern"));
            changed(&stores, "lantern", cx);
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx).as_deref(), Some("Of Lantern"));
        }
    }

    /// A window that has read Skerry's chats, and the saved connections if it
    /// `knows` whose they are.
    fn at_skerry(
        daemon: &FakeDaemon,
        knows: bool,
        cx: &mut TestAppContext,
    ) -> (Stores, tempfile::TempDir) {
        daemon.returns::<methods::HermesSessions>(list("Of Skerry"));
        match knows {
            true => daemon.returns::<methods::HermesConnectionsList>(connections("skerry")),
            false => daemon.on::<methods::HermesConnectionsList>(|_| Err(unreachable())),
        };
        let (stores, scratch) = over_network(daemon, cx);
        cx.update(|cx| {
            wire(&stores, cx);
            crate::stores::hermes_admin::wire(&stores, cx);
        });
        // The list first: whose it is is learned after it.
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_connections(cx));
        cx.run_until_parked();
        assert_eq!(shown(&stores, cx).as_deref(), Some("Of Skerry"));
        daemon.on::<methods::HermesSessions>(|_| Err(unreachable()));
        (stores, scratch)
    }

    /// The connection in use isn't known, as the saved ones could not be read
    /// or events were lost, and then it is named, by a change or by the saved
    /// ones. Skerry's chats stay if it is Skerry after a gap, and go at once if
    /// it is another or if nobody knows whose they are.
    #[gpui_kit::test]
    fn a_list_from_before_the_name_is_known_goes_unless_it_is_its_own(cx: &mut TestAppContext) {
        for (gap, now, stays) in [
            (false, "lantern", false),
            (true, "lantern", false),
            (true, "skerry", true),
        ] {
            for by_event in [true, false] {
                let case = format!("gap {gap}, {now}, by event {by_event}");
                let daemon = FakeDaemon::new();
                let (stores, _scratch) = at_skerry(&daemon, gap, cx);
                if gap {
                    daemon.on::<methods::HermesConnectionsList>(|_| Err(unreachable()));
                    stores
                        .connection
                        .update(cx, |_, cx| cx.emit(ConnectionEvent::Gap));
                    stores.areas.update(cx, |a, cx| a.refresh_all(cx));
                    cx.run_until_parked();
                    assert_eq!(shown(&stores, cx).as_deref(), Some("Of Skerry"), "{case}");
                }

                daemon.returns::<methods::HermesConnectionsList>(connections(now));
                let held = daemon.hold::<methods::HermesSessions>();
                match by_event {
                    true => changed(&stores, now, cx),
                    false => stores
                        .hermes_admin
                        .update(cx, |a, cx| a.refresh_connections(cx)),
                }
                cx.run_until_parked();
                let kept = stays.then_some("Of Skerry");
                assert_eq!(shown(&stores, cx).as_deref(), kept, "{case}, being read");
                held.release();
                cx.run_until_parked();
                assert_eq!(shown(&stores, cx).as_deref(), kept, "{case}, failed");
            }
        }
    }

    /// Another daemon runs, which names every connection anew. Skerry's chats stay while
    /// they can't be read if it is Skerry still, whichever comes first, a change or the
    /// saved connections, and go if it is Lantern.
    #[gpui_kit::test]
    fn the_chats_stay_as_the_next_daemon_names_their_connection(cx: &mut TestAppContext) {
        for (now, stays) in [("skerry", true), ("lantern", false)] {
            for by_event in [true, false] {
                let daemon = FakeDaemon::new();
                let (stores, _scratch) = at_skerry(&daemon, true, cx);
                daemon.returns::<methods::HermesConnectionsList>(named_anew(now));
                let names = daemon.hold::<methods::HermesConnectionsList>();
                stores
                    .connection
                    .update(cx, |_, cx| cx.emit(ConnectionEvent::Gap));
                stores.areas.update(cx, |a, cx| a.refresh_all(cx));
                cx.run_until_parked();
                if by_event {
                    let event = Event::HermesChanged(HermesChanged {
                        connection: named_anew(now).connection,
                    });
                    stores.connection.update(cx, |_, cx| {
                        cx.emit(ConnectionEvent::Daemon(Box::new(event)))
                    });
                    cx.run_until_parked();
                }
                names.release();
                cx.run_until_parked();
                let kept = stays.then_some("Of Skerry");
                assert_eq!(
                    shown(&stores, cx).as_deref(),
                    kept,
                    "{now}, by event {by_event}"
                );
            }
        }
    }

    /// Hidden Chats opened just before the switch, still being read: they are
    /// asked for again, of the connection now in use, once.
    #[gpui_kit::test]
    fn hidden_chats_being_read_at_a_switch_are_asked_for_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (stores, _scratch) = at_skerry(&daemon, true, cx);
        daemon.returns::<methods::HermesHiddenList>(list("Hidden at Lantern"));
        let held = daemon.hold::<methods::HermesHiddenList>();
        stores.areas.update(cx, |a, cx| a.refresh_hermes_hidden(cx));
        cx.run_until_parked();

        daemon.returns::<methods::HermesConnectionsList>(connections("lantern"));
        changed(&stores, "lantern", cx);
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesHiddenList>().len(), 2);
        held.release();
        cx.run_until_parked();
        stores.areas.read_with(cx, |a, _| {
            let hidden = a.hermes_hidden.as_ref().and_then(|h| h.as_ref().ok());
            let titles: Vec<_> = hidden.into_iter().flatten().map(|s| &s.title).collect();
            assert_eq!(titles, ["Hidden at Lantern"]);
        });
    }

    /// Mark All as Read on Skerry, then on Lantern, before Skerry has answered:
    /// its answer, a list or a refusal, is told and changes nothing of Lantern's.
    #[gpui_kit::test]
    fn a_late_mark_all_of_another_connection_changes_nothing(cx: &mut TestAppContext) {
        let marked = |title, not_marked| HermesMarkedAllRead {
            sessions: list(title),
            not_marked,
        };
        for late in [Ok(marked("Late from Skerry", 2)), Err(unreachable())] {
            let case = format!("refused {}", late.is_err());
            let said = late.as_ref().ok().map(|m| m.not_marked);
            let daemon = FakeDaemon::new();
            let (stores, _scratch) = at_skerry(&daemon, true, cx);
            daemon.returns::<methods::HermesConnectionsList>(connections("lantern"));
            daemon.returns::<methods::HermesSessions>(list("Of Lantern"));
            daemon.once::<methods::HermesMarkAllRead>(late);
            daemon.once::<methods::HermesMarkAllRead>(Ok(marked("Marked at Lantern", 0)));
            let held = daemon.hold::<methods::HermesMarkAllRead>();
            let mark_all = |cx: &mut TestAppContext| {
                let task = stores.areas.update(cx, |a, cx| a.mark_all_hermes_read(cx));
                cx.run_until_parked();
                task.expect("a call")
            };

            let skerrys = mark_all(cx);
            changed(&stores, "lantern", cx);
            cx.run_until_parked();
            let _lanterns = mark_all(cx);
            let reads = daemon.calls::<methods::HermesSessions>().len();

            held.release_one();
            cx.run_until_parked();
            let answer = cx.foreground_executor().block_test(skerrys);
            assert_eq!(answer.ok().map(|m| m.not_marked), said, "{case}: told");
            assert_eq!(shown(&stores, cx).as_deref(), Some("Of Lantern"), "{case}");
            assert_eq!(
                daemon.calls::<methods::HermesSessions>().len(),
                reads,
                "{case}"
            );
            assert!(
                stores.areas.read_with(cx, |a, _| a.marking_all_hermes()),
                "{case}: Lantern's is still out"
            );

            held.release();
            cx.run_until_parked();
            let after = shown(&stores, cx);
            assert_eq!(after.as_deref(), Some("Marked at Lantern"), "{case}");
        }
    }

    /// Mark All as Read on Skerry with no list held (its rooms were unread), and
    /// events are lost before it answers. It ends as Lantern is named, also with
    /// Lantern's list read by then, and leaves nothing there. Named Skerry again,
    /// it runs on. `early`: it began before Skerry's name was known.
    #[gpui_kit::test]
    fn a_mark_all_without_a_list_ends_with_its_connection(cx: &mut TestAppContext) {
        let each = [true, false];
        let cases = ["skerry", "lantern"].into_iter().flat_map(|now| {
            each.into_iter().flat_map(move |listed| {
                each.into_iter().flat_map(move |by_event| {
                    [false, true].map(|early| (now, listed, by_event, early))
                })
            })
        });
        for (now, listed, by_event, early) in cases {
            let case = format!("{now}, listed {listed}, by event {by_event}, early {early}");
            let daemon = FakeDaemon::new();
            daemon.on::<methods::HermesSessions>(|_| Err(unreachable()));
            daemon.on::<methods::HermesMarkAllRead>(|_| Err(unreachable()));
            daemon.returns::<methods::HermesConnectionsList>(connections("skerry"));
            let (stores, _scratch) = over_network(&daemon, cx);
            cx.update(|cx| {
                wire(&stores, cx);
                crate::stores::hermes_admin::wire(&stores, cx);
            });
            let name = |cx: &mut TestAppContext| {
                stores
                    .hermes_admin
                    .update(cx, |a, cx| a.refresh_connections(cx));
                cx.run_until_parked();
            };
            if !early {
                name(cx);
            }
            let mark = daemon.hold::<methods::HermesMarkAllRead>();
            let _task = stores.areas.update(cx, |a, cx| {
                a.set_wanted(&[Area::Hermes], cx);
                a.hermes_marked_unread_here("s1", true);
                a.mark_all_hermes_read(cx).expect("a call")
            });
            cx.run_until_parked();
            if early {
                name(cx);
            }
            assert_eq!(daemon.calls::<methods::HermesMarkAllRead>().len(), 1);

            let names = daemon.hold::<methods::HermesConnectionsList>();
            daemon.returns::<methods::HermesConnectionsList>(connections(now));
            if listed {
                daemon.returns::<methods::HermesSessions>(list("Read since"));
            }
            stores
                .connection
                .update(cx, |_, cx| cx.emit(ConnectionEvent::Gap));
            stores.areas.update(cx, |a, cx| a.refresh_all(cx));
            cx.run_until_parked();
            assert_eq!(shown(&stores, cx).is_some(), listed, "{case}");
            if by_event {
                changed(&stores, now, cx);
                cx.run_until_parked();
            }
            names.release();
            cx.run_until_parked();
            let same = now == "skerry";
            stores.areas.read_with(cx, |a, _| {
                assert_eq!(a.marking_all_hermes(), same, "{case}, before it answers");
            });
            mark.release();
            cx.run_until_parked();
            stores.areas.read_with(cx, |a, _| {
                assert!(!a.marking_all_hermes(), "{case}");
                assert_eq!(a.hermes_unread_while_open("s1"), same, "{case}");
            });
        }
    }
}

//! The connection picked, marked and named at once: the switch to it can take
//! seconds.

use conduit_protocol::{HermesConnectionDto, HermesRef, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp, Context};

use super::follow::unless_left;
use super::{HermesAdminStore, Opened, close_other_connections_page};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;

pub(super) type Say = Box<dyn FnOnce(&mut App)>;

/// The connection picked last, while the switch to it is on its way.
#[derive(Default)]
pub(super) struct Picked {
    id: Option<String>,
    presses: u64,
    /// What came meanwhile, of things asked of a connection being left or, with none,
    /// whatever comes of the switch.
    to_tell: Vec<(Option<Opened>, Say)>,
}

impl HermesAdminStore {
    /// The connection to mark and name as the one in use: the one picked last until
    /// the switch to it has ended, then the one that is.
    pub fn marked(&self) -> Option<&HermesConnectionDto> {
        let saved = &self.connections.as_ref()?.connections;
        let picked = self.picked.id.as_ref();
        picked
            .and_then(|id| saved.iter().find(|c| c.id == *id))
            .or_else(|| self.active())
    }

    pub fn is_marked(&self, id: &str) -> bool {
        self.marked().is_some_and(|c| c.id == id)
    }

    fn pick(&mut self, id: &str, cx: &mut Context<Self>) -> u64 {
        self.picked.id = Some(id.to_string());
        self.picked.presses += 1;
        self.changed(cx);
        self.picked.presses
    }

    /// The daemon starts anew: the pick with it. An older one that ends later takes
    /// no newer one's mark.
    pub(super) fn forget_pick(&mut self) {
        self.picked.id = None;
        self.picked.to_tell.clear();
    }

    /// Whether a switch from `opened` to another connection is on its way.
    pub(super) fn leaves(&self, opened: &Opened) -> bool {
        self.picked.id.is_some() && self.picked.id != opened.active_id
    }

    /// Told once the switch on its way has ended, if `opened` is in use then.
    pub(super) fn tell_later(&mut self, opened: Opened, say: Say) {
        self.picked.to_tell.push((Some(opened), say));
    }

    /// Whether a switch to another connection is on its way.
    pub fn switching(&self) -> bool {
        self.leaves(&self.opened())
    }

    /// Runs `say` once the switch on its way has ended, whatever came of it.
    pub fn once_switched(&mut self, say: Say) {
        self.picked.to_tell.push((None, say));
    }

    /// Another picked since stays marked. Returns whether none was.
    fn pick_ended(&mut self, press: u64, cx: &mut Context<Self>) -> bool {
        let newest = self.picked.presses == press;
        if newest {
            self.picked.id = None;
            self.changed(cx);
        }
        newest
    }
}

/// Puts connection `id` in use: Hermes's sessions, bots and rooms follow.
/// A Hermes chat, room or bot of the connection left behind cannot stay
/// open: a new chat takes its place.
pub fn activate(stores: &Stores, id: &str, cx: &mut App) {
    switch_to(stores, id, None, cx);
}

/// [`activate`], for a press on the connection `name`: that it is in use is said once
/// it is. The press is answered by the mark.
pub fn use_connection(stores: &Stores, id: &str, name: &str, cx: &mut App) {
    let done = cx.l10n().desktop_hermes_using_connection(name);
    switch_to(stores, id, Some(done), cx);
}

fn switch_to(stores: &Stores, id: &str, done: Option<String>, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::HermesConnectionsActivate>(&HermesRef { id: id.to_string() });
    let failure = cx.l10n().hermes_switch_connection_failed();
    let (ticket, press) = (stores.hermes_admin).update(cx, |a, cx| (a.ask_list(), a.pick(id, cx)));
    let navigation = stores.navigation.downgrade();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        let refused = result.is_err();
        if let Err(e) = &result {
            log::info!("hermes admin: {e}");
        }
        let (newest, to_tell) = stores.hermes_admin.update(cx, |a, cx| {
            if let Ok(list) = result {
                // The list follows the order lists were asked in. The clean-up
                // goes by whose page is shown: a Hermes chat, room or bot that
                // opened under another connection than the one in use now
                // closes; one of the connection in use stays, however late this
                // answer comes.
                a.answer_list(ticket, list, cx);
                close_other_connections_page(a, &navigation, cx);
            }
            let newest = a.pick_ended(press, cx);
            let ended = a.picked.id.is_none();
            let to_tell = ended.then(|| std::mem::take(&mut a.picked.to_tell));
            (newest, to_tell.unwrap_or_default())
        });
        cx.update(|cx| {
            for (opened, say) in to_tell {
                match opened {
                    Some(opened) => unless_left(&stores, &opened, say, cx),
                    None => say(cx),
                }
            }
            // Another one picked since says what comes of it itself.
            let (level, text) = match refused {
                true => (NoticeLevel::Error, Some(failure)),
                false => (NoticeLevel::Success, done),
            };
            if let Some(text) = text.filter(|_| newest) {
                (stores.toasts).update(cx, |t, cx| t.show(level, text, cx));
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::HermesConnections;
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(active: &str) -> HermesConnections {
        let one = |id: &str, name: &str| {
            json!({"id": id, "name": name, "baseUrl": "http://127.0.0.1:20401",
                   "mode": "desktop", "active": active == id})
        };
        serde_json::from_value(json!({
            "enabled": true, "activeId": active, "connection": format!("0a1b2c3d:{active}"),
            "connections": [one("a", "Potting shed"), one("b", "Greenhouse"), one("c", "Orchard")],
        }))
        .unwrap()
    }

    /// The one pressed last is marked at once, also the one still in use, until its own
    /// switch has ended; one that fails leaves the mark with the one in use.
    #[gpui_kit::test]
    fn the_connection_picked_last_is_marked_until_its_switch_ends(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), scratch.path(), cx)
        });
        (stores.hermes_admin).update(cx, |a, cx| a.adopt_connections(list("a"), cx));
        daemon.on::<methods::HermesConnectionsActivate>(|p| match p["id"].as_str() {
            Some("c") => Err(conduit_daemon::protocol::error("x", "no")),
            id => Ok(serde_json::to_value(list(id.unwrap_or_default())).unwrap()),
        });
        // Whom the pickers mark, and who is in use.
        let now = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            stores.hermes_admin.read_with(cx, |a, _| {
                let id =
                    |c: Option<&HermesConnectionDto>| c.map(|c| c.id.clone()).unwrap_or_default();
                (id(a.marked()), id(a.active()))
            })
        };
        let is = |marked: &str, active: &str| (marked.to_string(), active.to_string());
        let press = |id: &str, cx: &mut TestAppContext| cx.update(|cx| activate(&stores, id, cx));
        assert_eq!(now(cx), is("a", "a"));

        let switches = daemon.hold::<methods::HermesConnectionsActivate>();
        press("b", cx);
        assert_eq!(now(cx), is("b", "a"), "on its way");
        press("a", cx);
        assert_eq!(now(cx), is("a", "a"), "back to the one in use");
        press("c", cx);
        switches.release_one();
        assert_eq!(now(cx), is("c", "b"), "the first is through, the last not");
        switches.release();
        assert_eq!(now(cx), is("a", "a"), "the last failed");
        let told = |cx: &mut TestAppContext| stores.toasts.read_with(cx, |t, _| t.toasts.len());
        assert_eq!(told(cx), 1);
        // One that fails once another was picked says nothing over that one.
        stores.toasts.update(cx, |t, _| t.toasts.clear());
        let switches = daemon.hold::<methods::HermesConnectionsActivate>();
        press("c", cx);
        press("a", cx);
        switches.release();
        assert_eq!(now(cx), is("a", "a"));
        assert_eq!(told(cx), 0);

        // What is drawn from the store is drawn again with the mark.
        let revision =
            |cx: &mut TestAppContext| stores.hermes_admin.read_with(cx, |a, _| a.revision);
        let _never = daemon.hold::<methods::HermesConnectionsActivate>();
        let before = revision(cx);
        press("b", cx);
        assert!(revision(cx) > before);
        assert_eq!(now(cx), is("b", "a"));
        // The daemon starts anew meanwhile: nothing is picked any more.
        stores.hermes_admin.update(cx, |a, cx| {
            a.reset(cx);
            a.adopt_connections(list("a"), cx);
        });
        assert_eq!(now(cx), is("a", "a"));
    }

    /// That a connection is in use is said once it is, of the one pressed last; of one
    /// that failed only that.
    #[gpui_kit::test]
    fn the_connection_in_use_is_told_once_it_is(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), scratch.path(), cx)
        });
        (stores.hermes_admin).update(cx, |a, cx| a.adopt_connections(list("a"), cx));
        daemon.on::<methods::HermesConnectionsActivate>(|p| match p["id"].as_str() {
            Some("c") => Err(conduit_daemon::protocol::error("x", "no")),
            id => Ok(serde_json::to_value(list(id.unwrap_or_default())).unwrap()),
        });
        let l10n = crate::l10n::L10n::new("en");
        for (pressed, said) in [
            (
                vec![("b", "Greenhouse")],
                l10n.desktop_hermes_using_connection("Greenhouse"),
            ),
            (
                vec![("c", "Orchard")],
                l10n.hermes_switch_connection_failed(),
            ),
            (
                vec![("c", "Orchard"), ("a", "Potting shed")],
                l10n.desktop_hermes_using_connection("Potting shed"),
            ),
        ] {
            stores.toasts.update(cx, |t, _| t.toasts.clear());
            let switches = daemon.hold::<methods::HermesConnectionsActivate>();
            for (id, name) in pressed {
                cx.update(|cx| use_connection(&stores, id, name, cx));
            }
            cx.run_until_parked();
            let told = |cx: &mut TestAppContext| -> Vec<String> {
                let toasts = stores.toasts.read_with(cx, |t, _| t.toasts.clone());
                toasts.into_iter().map(|t| t.message).collect()
            };
            assert!(told(cx).is_empty(), "on its way");
            switches.release();
            cx.run_until_parked();
            assert_eq!(told(cx), [said]);
        }
    }

    /// A switch cuts the last connection's socket before it is through: what that
    /// refuses isn't told under the next one, and is where the switch failed.
    #[gpui_kit::test]
    fn what_a_switch_cuts_is_told_only_where_it_failed(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let cut = || conduit_daemon::protocol::error("resource.conflict", "cut");
        for (to, told) in [("b", 0), ("c", 3)] {
            (stores.hermes_admin).update(vcx, |a, cx| a.adopt_connections(list("a"), cx));
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            daemon.once::<methods::HermesRenameSession>(Err(cut()));
            daemon.once::<methods::HermesRoomsStop>(Err(cut()));
            daemon.once::<methods::HermesConnectionsActivate>(match to {
                "c" => Err(conduit_daemon::protocol::error("x", "no")),
                _ => Ok(list(to)),
            });
            let asked = (
                daemon.hold::<methods::HermesRenameSession>(),
                daemon.hold::<methods::HermesRoomsStop>(),
            );
            let switch = daemon.hold::<methods::HermesConnectionsActivate>();
            let session = conduit_protocol::HermesSessionRef {
                id: "s1".into(),
                connection: Some("0a1b2c3d:a".into()),
            };
            vcx.update(|_, cx| {
                crate::views::hermes_sessions::rename(&stores, &session, "Seeds", cx);
                crate::views::hermes_rooms::stop(&stores, "r1", cx);
                activate(&stores, to, cx);
            });
            vcx.run_until_parked();
            let notices = |vcx: &mut gpui_kit::VisualTestContext| {
                vcx.run_until_parked();
                stores.toasts.read_with(vcx, |t, _| t.toasts.len())
            };
            drop(asked);
            assert_eq!(notices(vcx), 0, "to {to}, on its way");
            drop(switch);
            assert_eq!(notices(vcx), told, "to {to}");
        }
        assert_eq!(daemon.calls::<methods::HermesRoomsStop>().len(), 2);
    }
}

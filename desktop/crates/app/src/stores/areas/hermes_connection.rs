//! Whose Hermes chats the lists hold. They are the connection's in use: once
//! another one is, those of the last one go at once, whether or not the new one
//! can be read. A list that fails to be read again on the same one stays.

use conduit_protocol::Event;
use gpui_kit::{App, Context};

use super::AreasStore;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;
use crate::stores::navigation::Area;

impl AreasStore {
    /// Hermes changed, on the connection the daemon names `now`.
    pub(super) fn follow_hermes(&mut self, now: Option<&str>, cx: &mut Context<Self>) {
        if let Some(now) = now
            && let Some(last) = self.hermes_connection.replace(now.to_string())
            && last != now
        {
            self.forget_hermes(cx);
        }
        self.refresh(Area::Hermes, cx);
    }

    fn forget_hermes(&mut self, cx: &mut Context<Self>) {
        let hidden_shown = self.hermes_hidden.is_some();
        // Asked of the last one, or about its chats.
        self.fetches.remove(&Area::Hermes);
        self.hidden_fetch = None;
        self.hidden_out = false;
        self.hermes_mark_all = None;
        self.hermes_signed_out = false;
        self.clear(Area::Hermes);
        // Its pane is open: it reads them only as it opens.
        if hidden_shown {
            self.refresh_hermes_hidden(cx);
        }
        self.changed(cx);
    }
}

/// Follows the connection in use. What it is called has to be known before it
/// first changes.
pub(super) fn wire(stores: &Stores, cx: &mut App) {
    let areas = stores.areas.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| match event {
        // Another daemon names it anew.
        ConnectionEvent::Connected { .. } => {
            areas.update(cx, |a, _| a.hermes_connection = None);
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
        if areas.read(cx).hermes_connection.is_none()
            && let Some(name) = admin.read(cx).connection()
        {
            areas.update(cx, |a, _| a.hermes_connection = Some(name));
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{HermesChanged, HermesConnections, HermesSessions, methods};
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
}

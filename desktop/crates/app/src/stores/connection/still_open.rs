//! What the daemon waits on the user for: questions (`ui.request`), handoffs
//! and waiting Open WebUI chats. An end lost in a gap is told once the
//! daemon has put again all that still waits, as if it had come.

use std::collections::BTreeMap;

use conduit_protocol::{Event, HandoffSettled, UiSettled, WaitingNotice};

struct Open {
    /// The event that ends it.
    end: Event,
    /// Put by the daemon since the last gap.
    put: bool,
}

/// By event kind and id.
#[derive(Default)]
pub(super) struct StillOpen(BTreeMap<(&'static str, String), Open>);

impl StillOpen {
    /// Another daemon session puts its own questions.
    pub(super) fn clear(&mut self) {
        self.0.clear();
    }

    pub(super) fn heard(&mut self, event: &Event) {
        let (kind, id, end) = match event {
            Event::UiRequest(r) => {
                let request_id = r.request_id.clone();
                let end = Event::UiSettled(UiSettled { request_id });
                ("ui", &r.request_id, Some(end))
            }
            Event::UiSettled(s) => ("ui", &s.request_id, None),
            Event::HandoffRequested(r) => {
                let request_id = r.request_id.clone();
                let end = Event::HandoffSettled(HandoffSettled { request_id });
                ("handoff", &r.request_id, Some(end))
            }
            Event::HandoffSettled(s) => ("handoff", &s.request_id, None),
            Event::NotificationsWaiting(n) => {
                let end = n.open.then(|| {
                    Event::NotificationsWaiting(WaitingNotice {
                        open: false,
                        ..n.clone()
                    })
                });
                ("waiting", &n.key, end)
            }
            _ => return,
        };
        let key = (kind, id.clone());
        match end {
            Some(end) => {
                self.0.insert(key, Open { end, put: true });
            }
            None => {
                self.0.remove(&key);
            }
        }
    }

    /// Events were lost, an end among them maybe.
    pub(super) fn lost(&mut self) {
        for open in self.0.values_mut() {
            open.put = false;
        }
    }

    /// The daemon has put again all that still waits: the ends of the rest.
    pub(super) fn caught_up(&mut self) -> Vec<Event> {
        let over = self.0.extract_if(.., |_, open| !open.put);
        over.map(|(_, open)| open.end).collect()
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_daemon::protocol::EventEnvelope;
    use conduit_daemon::rpc::{ClientEvent, ConnectionState, Handshake};
    use gpui_kit::TestAppContext;
    use serde_json::{Value, json};

    use super::super::ConnectionEvent;
    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    /// What ends in a gap is told once, for a card, a handoff's sheet and a
    /// waiting chat's alert alike; what the daemon puts again stays.
    #[gpui_kit::test]
    fn an_end_lost_in_a_gap_is_told_once_the_daemon_caught_up(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let connection = Stores::for_test(daemon.rpc(), &scratch, cx).connection;
            Stores::install(connection, cx)
        });
        cx.run_until_parked();
        let ends = Rc::new(RefCell::new(Vec::new()));
        let _watch = cx.update(|cx| {
            let ends = ends.clone();
            cx.subscribe(&stores.connection, move |_, event, _| {
                let ConnectionEvent::Daemon(event) = event else {
                    return;
                };
                match event.as_ref() {
                    Event::UiSettled(s) => ends.borrow_mut().push(s.request_id.clone()),
                    Event::HandoffSettled(s) => ends.borrow_mut().push(s.request_id.clone()),
                    Event::NotificationsWaiting(n) if !n.open => {
                        ends.borrow_mut().push(n.key.clone())
                    }
                    _ => {}
                }
            })
        });
        let mut tell = |event: ClientEvent| {
            stores.connection.update(cx, |c, cx| c.on_client(event, cx));
            cx.run_until_parked();
            let cards = stores.ui_requests.read_with(cx, |u, _| {
                u.queue
                    .iter()
                    .map(|r| r.request_id.clone())
                    .collect::<Vec<_>>()
            });
            (cards, std::mem::take(&mut *ends.borrow_mut()))
        };
        let event = |name: &str, payload: Value| {
            let envelope = json!({"event": name, "seq": 1, "payload": payload});
            ClientEvent::Event(serde_json::from_value::<EventEnvelope>(envelope).unwrap())
        };
        let question = |id: &str| {
            let payload = json!({"requestId": id, "kind": "toolApproval", "messageCode": "x"});
            event("ui.request", payload)
        };
        let handoff = |id: &str| {
            let payload = json!({
                "requestId": id, "chatId": "c1", "modelId": "m", "modelName": "M",
                "prompt": "Go on"
            });
            event("handoff.requested", payload)
        };
        let waiting = |key: &str| {
            let payload = json!({"key": key, "chatId": "c1", "open": true});
            event("notifications.waiting", payload)
        };
        let gap = || ClientEvent::Gap {
            expected: 2,
            got: 3,
        };

        for e in ["q1", "q2"].map(question) {
            tell(e);
        }
        for e in [handoff("h1"), handoff("h2"), waiting("w1"), waiting("w2")] {
            tell(e);
        }
        assert_eq!(tell(gap()), (vec!["q1".into(), "q2".into()], vec![]));
        for e in [question("q2"), handoff("h2"), waiting("w2")] {
            tell(e);
        }
        let (cards, mut told) = tell(ClientEvent::CaughtUp);
        told.sort();
        assert_eq!(cards, ["q2"]);
        assert_eq!(told, ["h1", "q1", "w1"]);
        // An end that came is not told again.
        tell(event("ui.settled", json!({"requestId": "q2"})));
        tell(handoff("h3"));
        tell(gap());
        // Another session's daemon puts its own.
        tell(ClientEvent::State(ConnectionState::Connected(
            Handshake::from_value(json!({})),
        )));
        assert_eq!(tell(ClientEvent::CaughtUp), (vec![], vec![]));
    }
}

use gpui_kit::{AppContext as _, Entity, TestAppContext};
use serde_json::json;

use super::*;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;

fn view(room_id: &str, name: &str, items: usize) -> HermesRoomView {
    let items: Vec<_> = (1..=items)
        .map(|seq| json!({"kind": "message", "key": format!("message:{seq}"), "seq": seq, "text": "hello"}))
        .collect();
    serde_json::from_value(json!({
        "roomId": room_id, "loaded": true,
        "room": {"id": room_id, "name": name},
        "items": items,
    }))
    .unwrap()
}

#[gpui_kit::test]
fn the_shown_room_is_watched_and_its_changes_kept(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(
        serde_json::from_value::<HermesBots>(json!({
            "available": true,
            "bots": [{"name": "fern", "title": "Fern", "sessionId": "bc-1"}],
        }))
        .unwrap(),
    );
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value::<HermesRooms>(json!({
            "available": true, "canCreate": true,
            "rooms": [{"id": "r1", "name": "Greenhouse crew"}],
        }))
        .unwrap(),
    );
    daemon.returns::<methods::HermesRoomsWatch>(view("r1", "Greenhouse crew", 0));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.bot_list().len(), 1);
        assert_eq!(s.bot_of_session("bc-1").unwrap().title, "Fern");
        assert!(s.can_create());
        assert_eq!(
            s.view("r1").unwrap().room.as_ref().unwrap().name,
            "Greenhouse crew"
        );
    });
    // A change for the shown room is kept; one for another is not.
    store.update(cx, |s, cx| {
        s.on_event(&Event::HermesRoomsChanged(view("r1", "Seed swap", 1)), cx);
        s.on_event(&Event::HermesRoomsChanged(view("r2", "Other", 3)), cx);
    });
    store.read_with(cx, |s, _| {
        assert_eq!(s.view("r1").unwrap().items.len(), 1);
        assert_eq!(s.room("r1").unwrap().name, "Seed swap");
    });
    // Nothing shown: the room is no longer watched.
    store.update(cx, |s, cx| s.show(None, cx));
    assert_eq!(daemon.calls::<methods::HermesRoomsUnwatch>().len(), 1);
    store.update(cx, |s, cx| s.reset(cx));
    store.read_with(cx, |s, _| assert!(s.bots.is_none() && s.rooms.is_none()));
}

fn view_on(room_id: &str, name: &str, items: usize, connection: &str) -> HermesRoomView {
    HermesRoomView {
        connection: Some(connection.into()),
        ..view(room_id, name, items)
    }
}

fn changed_to(connection: &str) -> Event {
    Event::HermesChanged(conduit_protocol::HermesChanged {
        connection: Some(connection.into()),
    })
}

fn lists(daemon: &FakeDaemon) {
    daemon.returns::<methods::HermesBotsList>(HermesBots::default());
    daemon.returns::<methods::HermesRoomsList>(HermesRooms::default());
}

#[gpui_kit::test]
fn a_connection_edit_drops_the_open_room_and_watches_it_on_the_next(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    lists(&daemon);
    daemon.once::<methods::HermesRoomsWatch>(Ok(view_on("r1", "Greenhouse crew", 3, "c1")));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.view("r1").unwrap().items.len(), 3));

    // The edit: what the last connection showed goes at once (no Send
    // against the next one on the last one's transcript), and the room
    // is watched again, asked under the next connection.
    let hold = daemon.hold::<methods::HermesRoomsWatch>();
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Greenhouse crew", 0, "c2"));
    store.update(cx, |s, cx| s.on_event(&changed_to("c2"), cx));
    store.read_with(cx, |s, _| assert!(s.view("r1").is_none()));
    let watches = daemon.calls::<methods::HermesRoomsWatch>();
    assert_eq!(watches.len(), 2);
    assert_eq!(watches[1]["connection"], "c2");
    drop(hold);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        let view = s.view("r1").unwrap();
        assert_eq!(view.connection.as_deref(), Some("c2"));
        assert!(view.items.is_empty());
    });

    // Requests go out under the connection in use.
    store.update(cx, |s, cx| s.show(None, cx));
    assert_eq!(
        daemon.calls::<methods::HermesRoomsUnwatch>()[0]["connection"],
        "c2"
    );
}

#[gpui_kit::test]
fn a_watch_answered_after_an_account_change_is_not_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    lists(&daemon);
    daemon.once::<methods::HermesRoomsWatch>(Ok(view_on("r1", "Last account", 2, "c1")));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "This account", 0, "c1"));
    let first = daemon.hold_one::<methods::HermesRoomsWatch>(0);
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.show(Some("r1"), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.reset(cx));
    cx.run_until_parked();
    drop(first);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.view("r1").unwrap().room.as_ref().unwrap().name,
            "This account"
        )
    });
}

#[gpui_kit::test]
fn a_bot_chat_opened_before_an_account_change_is_not_opened_after(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    let before = store
        .update(cx, |s, cx| s.begin_opening_bot("fern", cx))
        .unwrap();
    store.update(cx, |s, cx| s.reset(cx));
    let after = store
        .update(cx, |s, cx| s.begin_opening_bot("fern", cx))
        .unwrap();
    // The first open's answer neither records its session nor clears the
    // second open's spinner.
    let took = store.update(cx, |s, cx| s.finish_opening_bot(before, Some("bc-old"), cx));
    assert!(!took);
    store.read_with(cx, |s, _| {
        assert_eq!(s.opening_bot.as_deref(), Some("fern"));
        assert!(s.bot_of_session("bc-old").is_none());
    });
    assert!(store.update(cx, |s, cx| s.finish_opening_bot(after, Some("bc-new"), cx)));
    store.read_with(cx, |s, _| {
        assert!(s.opening_bot.is_none());
        assert_eq!(
            s.bot_sessions.get("bc-new").map(String::as_str),
            Some("fern")
        );
    });
}

fn bots_on(connection: &str) -> HermesBots {
    serde_json::from_value(json!({
        "available": true, "connection": connection,
        "bots": [{"name": "fern", "title": "Fern", "sessionId": "bc-1"}],
    }))
    .unwrap()
}

/// Mark All as Read's hold: a room's dot goes at once and stays gone
/// through a list that lands meanwhile. When it ends, answered or refused,
/// the list is read again and shows what the daemon keeps: news said while
/// it ran shows as new.
#[gpui_kit::test]
fn held_rooms_stay_read_until_mark_all_answers(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let unread = || {
        let mut rooms = rooms_on("c1", "Tide desk");
        rooms.rooms[0].unread = true;
        rooms
    };
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(unread());
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    let dot = |store: &Entity<HermesRoomsStore>, cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| s.room_list()[0].unread)
    };
    assert!(dot(&store, cx));

    let hold = store.update(cx, |s, cx| s.hold_read(cx));
    assert!(!dot(&store, cx), "at once");
    store.update(cx, |s, cx| {
        s.on_event(&Event::HermesRoomsListChanged(unread()), cx)
    });
    assert!(!dot(&store, cx), "a list meanwhile");

    // Answered, with news said since: the list as the daemon keeps it.
    let asked = daemon.calls::<methods::HermesRoomsList>().len();
    store.update(cx, |s, cx| s.release_read_hold(hold, cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), asked + 1);
    assert!(dot(&store, cx), "news said while it ran");
}

/// A Mark All as Read that answers after another account came into use
/// (whose own Mark All as Read now holds) releases nothing of that one's.
#[gpui_kit::test]
fn a_late_answer_releases_only_its_own_hold(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let unread = || {
        let mut rooms = rooms_on("c1", "Tide desk");
        rooms.rooms[0].unread = true;
        rooms
    };
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(unread());
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    let first = store.update(cx, |s, cx| s.hold_read(cx));
    store.update(cx, |s, cx| {
        s.reset(cx);
        s.refresh(cx);
    });
    cx.run_until_parked();
    let _second = store.update(cx, |s, cx| s.hold_read(cx));

    let asked = daemon.calls::<methods::HermesRoomsList>().len();
    store.update(cx, |s, cx| s.release_read_hold(first, cx));
    store.update(cx, |s, cx| {
        s.on_event(&Event::HermesRoomsListChanged(unread()), cx)
    });
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), asked);
    assert!(
        store.read_with(cx, |s, _| !s.room_list()[0].unread),
        "the second one's hold"
    );
}

fn rooms_on(connection: &str, name: &str) -> HermesRooms {
    serde_json::from_value(json!({
        "available": true, "canCreate": true, "connection": connection,
        "rooms": [{"id": "r1", "name": name}],
    }))
    .unwrap()
}

/// The connection is lost (`connected`: a reconnect, else an event gap)
/// while room r1 and the bots read on c1 show; the next list, read on
/// c2, comes before the room's own watch.
fn connection_lost(cx: &mut TestAppContext, connected: bool) {
    use crate::stores::connection::ConnectionEvent;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Greenhouse crew", 3, "c1"));
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
        wire(&stores, cx);
        stores
    });
    let store = stores.hermes_rooms.clone();
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.view("r1").unwrap().items.len(), 3);
        assert_eq!(s.bot_list().len(), 1);
    });

    // The replacement reads are slow; c2's list event comes first.
    let watches = daemon.hold::<methods::HermesRoomsWatch>();
    let bots = daemon.hold::<methods::HermesBotsList>();
    let lists = daemon.hold::<methods::HermesRoomsList>();
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Seed swap", 0, "c2"));
    daemon.returns::<methods::HermesBotsList>(bots_on("c2"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c2", "Seed swap"));
    stores.connection.update(cx, |_, cx| {
        if connected {
            cx.emit(ConnectionEvent::Connected {
                handshake: Box::new(conduit_daemon::rpc::Handshake::from_value(json!({}))),
                request: serde_json::from_value(json!({
                    "protocolVersion": "1", "clientName": "test", "clientVersion": "1",
                    "windowKind": "main", "locale": "en"
                }))
                .unwrap(),
            })
        } else {
            cx.emit(ConnectionEvent::Gap)
        }
    });
    let gone = |s: &HermesRoomsStore| {
        s.view("r1").is_none()
            && s.bots.is_none()
            && s.room("r1").is_none_or(|r| r.name != "Greenhouse crew")
    };
    store.read_with(cx, |s, _| {
        assert!(gone(s), "c1's room and bots stay actionable")
    });
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::HermesRoomsListChanged(rooms_on("c2", "Seed swap")),
            cx,
        );
        s.on_event(&changed_to("c2"), cx);
    });
    store.read_with(cx, |s, _| {
        assert!(gone(s), "c1's room shows under c2");
        assert_eq!(s.connection().as_deref(), Some("c2"));
    });
    drop((watches, bots, lists));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.view("r1").unwrap().connection.as_deref(), Some("c2"));
        assert_eq!(s.bots.as_ref().unwrap().connection.as_deref(), Some("c2"));
    });
    // The requests went out after the loss under no stale name.
    let last = daemon.calls::<methods::HermesRoomsWatch>();
    assert_ne!(last.last().unwrap()["connection"], "c1");
}

#[gpui_kit::test]
fn a_reconnect_drops_everything_the_last_connection_showed(cx: &mut TestAppContext) {
    connection_lost(cx, true);
}

#[gpui_kit::test]
fn an_event_gap_drops_everything_the_last_connection_showed(cx: &mut TestAppContext) {
    connection_lost(cx, false);
}

#[gpui_kit::test]
fn a_connection_edit_drops_the_last_connections_lists(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    let _held = (
        daemon.hold::<methods::HermesBotsList>(),
        daemon.hold::<methods::HermesRoomsList>(),
    );
    store.update(cx, |s, cx| s.on_event(&changed_to("c2"), cx));
    store.read_with(cx, |s, _| {
        assert!(s.bots.is_none() && s.rooms.is_none() && !s.can_create());
    });
}

#[gpui_kit::test]
fn an_answer_read_on_a_newer_connection_wins_over_the_one_named_before(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    // Two reads in flight; the connection changes between their answers
    // and nothing else says so (no hermes.changed).
    daemon.once::<methods::HermesBotsList>(Ok(bots_on("c1")));
    daemon.once::<methods::HermesRoomsList>(Ok(rooms_on("c2", "Seed swap")));
    daemon.returns::<methods::HermesBotsList>(bots_on("c2"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c2", "Seed swap"));
    let rooms = daemon.hold_one::<methods::HermesRoomsList>(0);
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.connection().as_deref(), Some("c1")));
    drop(rooms);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.connection().as_deref(),
            Some("c2"),
            "the newer answer was dropped"
        );
        assert_eq!(s.room("r1").unwrap().name, "Seed swap");
        assert_eq!(s.bots.as_ref().unwrap().connection.as_deref(), Some("c2"));
    });
}

#[gpui_kit::test]
fn a_room_saved_before_an_account_change_is_not_listed_after(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    // A rename asked under the last account answers after the next
    // account's list is in.
    let asked = store.read_with(cx, |s, _| s.generation());
    store.update(cx, |s, cx| s.reset(cx));
    cx.run_until_parked();
    let renamed: HermesRoomDto =
        serde_json::from_value(json!({"id": "r9", "name": "Last account's room"})).unwrap();
    store.update(cx, |s, cx| s.patch_listed(renamed, asked, cx));
    store.read_with(cx, |s, _| assert!(s.listed_room("r9").is_none()));
}

/// A rename answered while its room is being disbanded doesn't list the room again. Where
/// it isn't disbanded after all, it is back in its place with the new name.
#[gpui_kit::test]
fn a_room_renamed_while_it_leaves_stays_away(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let room = |id: &str, name: &str| -> HermesRoomDto {
        serde_json::from_value(json!({"id": id, "name": name})).unwrap()
    };
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    let listed = |cx: &TestAppContext| -> Vec<String> {
        store.read_with(cx, |s, _| {
            s.room_list().iter().map(|r| r.name.clone()).collect()
        })
    };
    store.update(cx, |s, cx| {
        let mut rooms = rooms_on("c1", "Greenhouse crew");
        rooms.rooms.push(room("r2", "Seed swap"));
        s.adopt_rooms(rooms, cx);
        assert!(s.room_leaves("r2", cx));
        s.patch_listed(room("r2", "Seed exchange"), s.generation(), cx);
    });
    assert_eq!(listed(cx), ["Greenhouse crew"]);
    store.update(cx, |s, cx| s.room_stays("r2", cx));
    assert_eq!(listed(cx), ["Greenhouse crew", "Seed exchange"]);
}

/// The bots and the open room could not be read (the gateway was out of
/// reach); the rooms could. When the network comes back the bots and
/// the room are read once more and show; the rooms are not read again.
#[gpui_kit::test]
fn failed_bots_and_room_are_read_again_when_the_network_returns(cx: &mut TestAppContext) {
    use crate::stores::event_tests::{offline_then_online, over_network, unreachable};
    let daemon = FakeDaemon::new();
    daemon.once::<methods::HermesBotsList>(Err(unreachable()));
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    daemon.once::<methods::HermesRoomsWatch>(Err(unreachable()));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Greenhouse crew", 2, "c1"));
    let (stores, _scratch) = over_network(&daemon, cx);
    let store = stores.hermes_rooms.clone();
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(s.bots.is_none());
        assert_eq!(s.room.as_ref().unwrap().failed, Some(Failure::Other));
    });

    offline_then_online(&stores, cx);
    assert_eq!(daemon.calls::<methods::HermesBotsList>().len(), 2);
    assert_eq!(daemon.calls::<methods::HermesRoomsWatch>().len(), 2);
    assert_eq!(
        daemon.calls::<methods::HermesRoomsList>().len(),
        1,
        "the rooms, which had not failed, were read again"
    );
    store.read_with(cx, |s, _| {
        assert_eq!(s.bot_list().len(), 1);
        assert_eq!(s.view("r1").unwrap().items.len(), 2);
    });
}

/// The rooms failed on one Hermes connection, then another came into
/// use (its lists read fine): the network's return reads nothing of
/// the last connection's.
#[gpui_kit::test]
fn another_connection_before_the_network_returns_reads_none_of_the_last(cx: &mut TestAppContext) {
    use crate::stores::event_tests::{offline_then_online, over_network, unreachable};
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
    let (stores, _scratch) = over_network(&daemon, cx);
    let store = stores.hermes_rooms.clone();
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), 1);

    daemon.returns::<methods::HermesBotsList>(bots_on("c2"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c2", "Seed swap"));
    store.update(cx, |s, cx| s.on_event(&changed_to("c2"), cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), 2);

    offline_then_online(&stores, cx);
    assert_eq!(
        daemon.calls::<methods::HermesRoomsList>().len(),
        2,
        "the last connection's failed rooms were read again"
    );
    store.read_with(cx, |s, _| {
        assert_eq!(s.room("r1").unwrap().name, "Seed swap");
    });
}

/// The open room's watch is out when the Hermes area stops being wanted
/// for a moment (the route is unknown while the daemon reconnects) and
/// is wanted again: the watch still answers, and the room shows.
#[gpui_kit::test]
fn the_lists_going_and_coming_leave_the_open_rooms_watch_alone(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Greenhouse crew", 2, "c1"));
    let watch = daemon.hold::<methods::HermesRoomsWatch>();
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.set_wanted(false, cx);
        s.set_wanted(true, cx);
    });
    cx.run_until_parked();
    drop(watch);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.view("r1").map(|v| v.items.len()),
            Some(2),
            "the open room's watch was dropped with the lists"
        )
    });
}

/// Out of reach, the daemon answers the rooms list and the open room
/// with what it had, marked failed: on the network's return both are
/// read again, once.
#[gpui_kit::test]
fn rooms_and_a_room_the_daemon_could_not_read_are_read_again(cx: &mut TestAppContext) {
    use crate::stores::event_tests::{offline_then_online, over_network};
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.once::<methods::HermesRoomsList>(Ok(HermesRooms {
        failed: true,
        ..rooms_on("c1", "Greenhouse crew")
    }));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Seed swap"));
    daemon.once::<methods::HermesRoomsWatch>(Ok(HermesRoomView {
        read_failed: true,
        ..view_on("r1", "Greenhouse crew", 0, "c1")
    }));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Seed swap", 2, "c1"));
    let (stores, _scratch) = over_network(&daemon, cx);
    let store = stores.hermes_rooms.clone();
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();

    offline_then_online(&stores, cx);
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), 2);
    assert_eq!(daemon.calls::<methods::HermesRoomsWatch>().len(), 2);
    assert_eq!(daemon.calls::<methods::HermesBotsList>().len(), 1);
    store.read_with(cx, |s, _| {
        assert_eq!(s.room("r1").unwrap().name, "Seed swap");
        assert_eq!(s.view("r1").unwrap().items.len(), 2);
    });
    stores.connection.update(cx, |c, cx| c.woke(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesRoomsList>().len(), 2);
}

fn signed_out() -> conduit_daemon::RpcError {
    let mut e = conduit_daemon::protocol::error("rpc.unauthorized", "");
    e.args.insert("reason".into(), "signedOut".into());
    e
}

/// A list refused as the sign-in at Hermes has ended says so until it fails for
/// another reason.
#[gpui_kit::test]
fn a_list_that_fails_otherwise_since_is_not_signed_out(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.once::<methods::HermesRoomsList>(Err(signed_out()));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.set_wanted(true, cx));
    cx.run_until_parked();
    assert!(store.read_with(cx, |s, _| s.signed_out()));
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::HermesRoomsListChanged(HermesRooms {
                failed: true,
                ..rooms_on("c1", "Greenhouse crew")
            }),
            cx,
        );
    });
    store.read_with(cx, |s, _| {
        assert!(s.rooms_missing());
        assert!(!s.signed_out());
    });
}

/// An open room that can't be read any more has the list read, once, which says
/// why; read again, so is the list.
#[gpui_kit::test]
fn an_open_room_that_fails_learns_why_from_the_list(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(bots_on("c1"));
    daemon.returns::<methods::HermesRoomsList>(rooms_on("c1", "Greenhouse crew"));
    daemon.returns::<methods::HermesRoomsWatch>(view_on("r1", "Greenhouse crew", 1, "c1"));
    let store = cx.new(|_| HermesRoomsStore::new(daemon.rpc()));
    store.update(cx, |s, cx| {
        s.set_wanted(true, cx);
        s.show(Some("r1"), cx);
    });
    cx.run_until_parked();
    let says = |failed: bool, cx: &mut TestAppContext| {
        let view = HermesRoomView {
            read_failed: failed,
            ..view_on("r1", "Greenhouse crew", 1, "c1")
        };
        store.update(cx, |s, cx| s.on_event(&Event::HermesRoomsChanged(view), cx));
        cx.run_until_parked();
        let asked = daemon.calls::<methods::HermesRoomsList>().len();
        (asked, store.read_with(cx, |s, _| s.signed_out()))
    };
    assert_eq!(says(false, cx), (1, false));
    daemon.once::<methods::HermesRoomsList>(Err(signed_out()));
    assert_eq!(says(true, cx), (2, true));
    assert_eq!(says(true, cx), (2, true), "asked again though it knew");
    assert_eq!(says(false, cx), (3, false));
}

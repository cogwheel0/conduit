//! Hermes's lists that could not be read, or were a while ago, read again as
//! somebody looks.

use conduit_protocol::{Capabilities, methods};
use gpui_kit::TestAppContext;
use serde_json::json;

use super::*;
use crate::stores::event_tests::unreachable;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::sidebar_model::{AreaHint, SidebarItem};

/// They are read again as the sidebar opens on them and as the window comes
/// to the front, one read at a time, and not while the sidebar is closed. A
/// failure keeps the rows.
#[gpui_kit::test]
fn failed_hermes_lists_are_read_again_when_looked_at(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesSessions>(
        serde_json::from_value(json!({
            "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}]
        }))
        .unwrap(),
    );
    daemon.returns::<methods::HermesBotsList>(
        serde_json::from_value(json!({
            "available": true, "bots": [{"name": "scout", "title": "Scout"}]
        }))
        .unwrap(),
    );
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value(json!({"available": true, "rooms": []})).unwrap(),
    );
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(Capabilities {
            hermes: true,
            ..Default::default()
        });
        cx.notify();
    });
    // As the app wires them to what the sidebar lists.
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
    stores
        .hermes_rooms
        .update(vcx, |h, cx| h.set_wanted(true, cx));
    view.update_in(vcx, |v, window, cx| v.go_to_section(2, window, cx));
    vcx.run_until_parked();
    let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
    sidebar.read_with(vcx, |s, cx| {
        assert_eq!(s.shown_history(cx), Some(History::Hermes))
    });
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let layout = view.read_with(vcx, |v, _| v.layout.clone());
    let asked = || {
        (
            daemon.calls::<methods::HermesSessions>().len(),
            daemon.calls::<methods::HermesBotsList>().len(),
            daemon.calls::<methods::HermesRoomsList>().len(),
        )
    };
    let fail = |vcx: &mut gpui_kit::VisualTestContext| {
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.once::<methods::HermesBotsList>(Err(unreachable()));
        daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
        stores
            .areas
            .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
        stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
        vcx.run_until_parked();
    };
    let failed = |vcx: &gpui_kit::VisualTestContext| {
        let sessions = stores
            .areas
            .read_with(vcx, |a, _| a.failed.contains(&Area::Hermes));
        let (bots, rooms) = stores
            .hermes_rooms
            .read_with(vcx, |h, _| (h.bots_missing(), h.rooms_missing()));
        assert!(
            sessions == bots && bots == rooms,
            "{sessions} {bots} {rooms}"
        );
        sessions
    };
    let next = |(a, b, c): (usize, usize, usize)| (a + 1, b + 1, c + 1);

    fail(vcx);
    assert!(failed(vcx));
    stores
        .areas
        .read_with(vcx, |a, _| assert!(a.hermes.is_some()));
    let before = asked();
    // Another area is on screen, then Hermes again.
    view.update_in(vcx, |v, window, cx| v.go_to_section(1, window, cx));
    vcx.run_until_parked();
    sidebar.read_with(vcx, |s, cx| {
        assert_ne!(s.shown_history(cx), Some(History::Hermes))
    });
    assert_eq!(asked(), before, "asked behind another area");
    view.update_in(vcx, |v, window, cx| v.go_to_section(2, window, cx));
    vcx.run_until_parked();
    assert_eq!(asked(), next(before));
    assert!(!failed(vcx));

    fail(vcx);
    let before = asked();
    // Closed, nobody looks, even as the window comes to the front.
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    vcx.deactivate_window();
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(asked(), before, "asked behind a closed sidebar");
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    vcx.run_until_parked();
    assert_eq!(asked(), next(before));
    assert!(!failed(vcx));

    // Read, they are left alone.
    let read = asked();
    vcx.deactivate_window();
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(asked(), read);

    fail(vcx);
    let before = asked();
    vcx.deactivate_window();
    let held = daemon.hold::<methods::HermesSessions>();
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(asked(), next(before));
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    vcx.run_until_parked();
    assert_eq!(
        asked(),
        next(before),
        "a second read beside one that is out"
    );
    held.release();
    vcx.run_until_parked();
    assert!(!failed(vcx));

    // Having listed none before is no answer to a read that fails.
    daemon.returns::<methods::HermesBotsList>(
        serde_json::from_value(json!({"available": false, "bots": []})).unwrap(),
    );
    stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
    vcx.run_until_parked();
    assert!(!failed(vcx));
    fail(vcx);
    assert!(failed(vcx));

    // Behind a search the lists are not on screen; back from it they are.
    let before = asked();
    stores
        .chat_list
        .update(vcx, |c, cx| c.set_query("tide", cx));
    vcx.run_until_parked();
    vcx.deactivate_window();
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(asked(), before, "asked behind a search");
    stores.chat_list.update(vcx, |c, cx| c.set_query("", cx));
    vcx.run_until_parked();
    assert_eq!(asked(), next(before));

    // Looked at without a click, they come back by themselves: after 5 s, then
    // 10 s. Not while the sidebar shows something else.
    let wait = |seconds: u64, vcx: &mut gpui_kit::VisualTestContext| {
        for _ in 0..seconds {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(1));
            vcx.run_until_parked();
        }
    };
    vcx.update(|_, cx| crate::stores::list_retry::wire_in(&stores, |_| true, cx));
    fail(vcx);
    let before = asked();
    daemon.once::<methods::HermesSessions>(Err(unreachable()));
    daemon.once::<methods::HermesBotsList>(Err(unreachable()));
    daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
    wait(4, vcx);
    assert_eq!(asked(), before);
    wait(1, vcx);
    assert_eq!(asked(), next(before));
    assert!(failed(vcx));
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    wait(300, vcx);
    assert_eq!(asked(), next(before), "asked behind a closed sidebar");
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    vcx.run_until_parked();
    assert!(!failed(vcx));

    fail(vcx);
    let before = asked();
    wait(5, vcx);
    assert_eq!(asked(), next(before));
    assert!(!failed(vcx));
    wait(300, vcx);
    assert_eq!(asked(), next(before), "asked though they were read");
}

/// A chat begun on another device is listed as the window comes to the front,
/// if the list was read a minute ago: not sooner, not by itself, and not behind
/// a closed sidebar.
#[gpui_kit::test]
fn an_old_hermes_list_is_read_again_when_looked_at(cx: &mut TestAppContext) {
    let list = |titles: &[&str]| -> conduit_protocol::HermesSessions {
        let rows: Vec<_> = titles
            .iter()
            .map(|t| json!({"id": t, "chatId": format!("local:hermes_{t}"), "title": t}))
            .collect();
        serde_json::from_value(json!({"sessions": rows})).unwrap()
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesSessions>(list(&["Tides"]));
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(Capabilities {
            hermes: true,
            ..Default::default()
        });
        cx.notify();
    });
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
    view.update_in(vcx, |v, window, cx| v.go_to_section(2, window, cx));
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let layout = view.read_with(vcx, |v, _| v.layout.clone());
    let to_the_front = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.deactivate_window();
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
    };
    let wait = |seconds, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(seconds));
        vcx.run_until_parked();
    };
    let asked = || daemon.calls::<methods::HermesSessions>().len();
    let first = asked();
    assert!(first > 0);
    daemon.returns::<methods::HermesSessions>(list(&["Ferries", "Tides"]));

    wait(59, vcx);
    to_the_front(vcx);
    assert_eq!(asked(), first, "read again too soon");
    wait(300, vcx);
    assert_eq!(asked(), first, "read by itself");
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    to_the_front(vcx);
    assert_eq!(asked(), first, "read behind a closed sidebar");
    layout.update(vcx, |l, cx| l.toggle_sidebar(cx));
    vcx.run_until_parked();
    assert_eq!(asked(), first + 1);
    stores.areas.read_with(vcx, |a, _| {
        assert_eq!(a.hermes.as_ref().unwrap().sessions[0].title, "Ferries");
    });
    to_the_front(vcx);
    assert_eq!(asked(), first + 1, "twice in a minute");
    wait(60, vcx);
    to_the_front(vcx);
    assert_eq!(asked(), first + 2);
}

/// Try Again reads what failed, once, however often it is clicked.
#[gpui_kit::test]
fn try_again_reads_what_failed_once(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesBotsList>(
        serde_json::from_value(json!({"available": true, "bots": []})).unwrap(),
    );
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value(json!({"available": true, "failed": true, "rooms": []})).unwrap(),
    );
    let (stores, _, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    stores
        .hermes_rooms
        .update(vcx, |h, cx| h.set_wanted(true, cx));
    vcx.run_until_parked();
    let asked = || {
        (
            daemon.calls::<methods::HermesBotsList>().len(),
            daemon.calls::<methods::HermesRoomsList>().len(),
        )
    };
    let before = asked();
    let held = daemon.hold::<methods::HermesRoomsList>();
    let press = |hints: &[AreaHint], vcx: &mut gpui_kit::VisualTestContext| {
        for &hint in hints {
            vcx.update(|_, cx| stores.try_area_again(Area::Hermes, hint, cx));
            vcx.run_until_parked();
        }
    };
    press(
        &[
            AreaHint::RoomsFailed,
            AreaHint::BotsFailed,
            AreaHint::RoomsFailed,
        ],
        vcx,
    );
    assert_eq!(asked(), (before.0, before.1 + 1));
    held.release();
    vcx.run_until_parked();

    // The bots failed too: their message reads them.
    daemon.once::<methods::HermesBotsList>(Err(unreachable()));
    stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
    vcx.run_until_parked();
    stores
        .hermes_rooms
        .read_with(vcx, |h, _| assert!(h.bots_missing()));
    let before = asked();
    let held = daemon.hold::<methods::HermesBotsList>();
    press(&[AreaHint::BotsFailed; 3], vcx);
    assert_eq!(asked().0, before.0 + 1);
    held.release();
    vcx.run_until_parked();
    stores
        .hermes_rooms
        .read_with(vcx, |h, _| assert!(!h.bots_missing()));
    let before = asked();
    press(&[AreaHint::BotsFailed], vcx);
    assert_eq!(asked().0, before.0, "bots that are fine were read");
}

/// While the read that brings the conversations and the archived ones is
/// out, neither's message shows, whatever an action answers meanwhile. If it
/// fails, the conversations' speaks for both again. So with the rooms' and
/// the bots' own reads. That is where somebody asked for it: read by
/// themselves, what failed stays on screen.
#[gpui_kit::test]
fn no_hermes_message_shows_while_its_lists_are_read_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let list: conduit_protocol::HermesSessions = serde_json::from_value(json!({
        "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}],
        "archived": [{"id": "a1", "chatId": "local:hermes_a1", "title": "Old maps",
                      "archived": true}],
        "archivedFailed": true,
    }))
    .unwrap();
    daemon.returns::<methods::HermesSessions>(list.clone());
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(Capabilities {
            hermes: true,
            ..Default::default()
        });
        cx.notify();
    });
    stores.hermes_admin.update(vcx, |a, cx| {
        a.connections = Some(
            serde_json::from_value(json!({
                "enabled": true, "activeId": "shed",
                "connections": [{"id": "shed", "name": "Shed"}],
            }))
            .unwrap(),
        );
        cx.notify();
    });
    stores
        .sections
        .update(vcx, |s, cx| s.set_hermes_archived("shed", true, cx));
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
    view.update_in(vcx, |v, window, cx| v.go_to_section(2, window, cx));
    vcx.run_until_parked();
    let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
    let hints = |vcx: &mut gpui_kit::VisualTestContext| -> Vec<AreaHint> {
        vcx.run_until_parked();
        sidebar.read_with(vcx, |s, _| {
            s.rows()
                .iter()
                .filter_map(|row| match row {
                    SidebarItem::AreaHint { hint, .. } => Some(*hint),
                    _ => None,
                })
                .collect()
        })
    };
    let again = |hint, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.update(|_, cx| stores.try_area_again(Area::Hermes, hint, cx));
    };
    assert_eq!(hints(vcx), [AreaHint::ArchivedFailed]);

    // The archived ones alone failed; then the read of both does.
    let held = daemon.hold::<methods::HermesSessions>();
    again(AreaHint::ArchivedFailed, vcx);
    assert_eq!(hints(vcx), []);
    held.release();
    assert_eq!(hints(vcx), [AreaHint::ArchivedFailed]);
    daemon.once::<methods::HermesSessions>(Err(unreachable()));
    again(AreaHint::ArchivedFailed, vcx);
    assert_eq!(hints(vcx), [AreaHint::Failed]);
    let mut signed_out = conduit_daemon::protocol::error("rpc.unauthorized", "");
    signed_out.args.insert("reason".into(), "signedOut".into());
    daemon.once::<methods::HermesSessions>(Err(signed_out.clone()));
    again(AreaHint::Failed, vcx);
    assert_eq!(hints(vcx), [AreaHint::SignedOut]);
    daemon.once::<methods::HermesSessions>(Err(unreachable()));
    again(AreaHint::SignedOut, vcx);
    assert_eq!(hints(vcx), [AreaHint::Failed]);

    // Both failed.
    let held = daemon.hold::<methods::HermesSessions>();
    again(AreaHint::Failed, vcx);
    assert_eq!(hints(vcx), []);
    stores
        .areas
        .update(vcx, |a, cx| a.adopt_hermes(list.clone(), cx));
    assert_eq!(hints(vcx), [], "an action answered meanwhile");
    held.release();
    assert_eq!(hints(vcx), [AreaHint::ArchivedFailed]);

    // The rooms', which the conversations' message spoke for, and the bots'.
    let list_failed_archived = list.clone();
    daemon.returns::<methods::HermesSessions>(conduit_protocol::HermesSessions {
        archived_failed: false,
        ..list.clone()
    });
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value(json!({"available": true, "failed": true, "rooms": []})).unwrap(),
    );
    daemon.returns::<methods::HermesBotsList>(
        serde_json::from_value(json!({"available": true, "bots": []})).unwrap(),
    );
    daemon.once::<methods::HermesSessions>(Err(unreachable()));
    stores
        .areas
        .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
    stores
        .hermes_rooms
        .update(vcx, |h, cx| h.set_wanted(true, cx));
    assert_eq!(hints(vcx), [AreaHint::Failed]);
    for pressed in [AreaHint::Failed, AreaHint::RoomsFailed] {
        let held = daemon.hold::<methods::HermesRoomsList>();
        again(pressed, vcx);
        assert_eq!(hints(vcx), [], "{pressed:?}");
        held.release();
        assert_eq!(hints(vcx), [AreaHint::RoomsFailed]);
    }
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value(json!({"available": true, "rooms": []})).unwrap(),
    );
    daemon.once::<methods::HermesBotsList>(Err(unreachable()));
    stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
    assert_eq!(hints(vcx), [AreaHint::BotsFailed]);
    let held = daemon.hold::<methods::HermesBotsList>();
    again(AreaHint::BotsFailed, vcx);
    assert_eq!(hints(vcx), []);
    held.release();
    // The sign-in that ended is said once, though the conversations are held.
    daemon.once::<methods::HermesBotsList>(Err(signed_out.clone()));
    daemon.once::<methods::HermesRoomsList>(Err(signed_out));
    stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
    assert_eq!(hints(vcx), [AreaHint::SignedOut]);
    again(AreaHint::SignedOut, vcx);
    assert_eq!(hints(vcx), []);

    // Read by themselves, all that failed stays on screen, or it would come
    // and go with each event. Pressed while such a read is out, it goes.
    daemon.returns::<methods::HermesSessions>(list_failed_archived);
    daemon.returns::<methods::HermesRoomsList>(
        serde_json::from_value(json!({"available": true, "failed": true, "rooms": []})).unwrap(),
    );
    let by_itself = |vcx: &mut gpui_kit::VisualTestContext| {
        daemon.once::<methods::HermesBotsList>(Err(unreachable()));
        // As `hermes.changed` has them read.
        stores
            .areas
            .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
        stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
    };
    let all = [
        AreaHint::BotsFailed,
        AreaHint::RoomsFailed,
        AreaHint::ArchivedFailed,
    ];
    by_itself(vcx);
    assert_eq!(hints(vcx), all);
    let hold = || {
        (
            daemon.hold::<methods::HermesSessions>(),
            daemon.hold::<methods::HermesBotsList>(),
            daemon.hold::<methods::HermesRoomsList>(),
        )
    };
    let asked = || {
        daemon.calls::<methods::HermesSessions>().len()
            + daemon.calls::<methods::HermesBotsList>().len()
            + daemon.calls::<methods::HermesRoomsList>().len()
    };
    for round in 0..2 {
        let held = hold();
        by_itself(vcx);
        assert_eq!(hints(vcx), all, "round {round}, being read");
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(15));
        assert_eq!(hints(vcx), all, "round {round}, 15 s on");
        drop(held);
        assert_eq!(hints(vcx), all, "round {round}, answered");
    }
    let held = hold();
    daemon.once::<methods::HermesBotsList>(Err(unreachable()));
    // The network's return.
    vcx.update(|_, cx| stores.read_failed_again(cx));
    assert_eq!(hints(vcx), all);
    let before = asked();
    // The bots' or the rooms' message reads both.
    again(AreaHint::RoomsFailed, vcx);
    assert_eq!(hints(vcx), [AreaHint::ArchivedFailed]);
    again(AreaHint::ArchivedFailed, vcx);
    assert_eq!(hints(vcx), []);
    assert_eq!(asked(), before, "a second read beside one that is out");
    drop(held);
    assert_eq!(hints(vcx), all);

    // The conversations' message likewise, and Sync Now asks for all.
    for sync in [false, true] {
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        by_itself(vcx);
        assert_eq!(hints(vcx), [AreaHint::Failed]);
        let held = hold();
        by_itself(vcx);
        assert_eq!(hints(vcx), [AreaHint::Failed]);
        match sync {
            true => vcx.update(|_, cx| stores.sync_now(cx)),
            false => again(AreaHint::Failed, vcx),
        }
        assert_eq!(hints(vcx), [], "sync: {sync}");
        drop(held);
        vcx.run_until_parked();
    }

    // The gateway is back, as the first of the lists read by itself shows: what
    // the others said of the outage goes, and they are read at once. Rooms that
    // can't be read after it either are told.
    vcx.update(|_, cx| crate::stores::list_retry::wire_in(&stores, |_| true, cx));
    for (rooms_first, lasts) in [(false, false), (true, false), (false, true)] {
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
        by_itself(vcx);
        assert_eq!(hints(vcx), [AreaHint::Failed]);
        daemon.returns::<methods::HermesSessions>(conduit_protocol::HermesSessions {
            archived_failed: false,
            ..list.clone()
        });
        daemon.returns::<methods::HermesRoomsList>(
            serde_json::from_value(json!({"available": true, "failed": lasts, "rooms": []}))
                .unwrap(),
        );
        let before = daemon.calls::<methods::HermesRoomsList>().len();
        if rooms_first {
            let held = daemon.hold::<methods::HermesSessions>();
            stores.hermes_rooms.update(vcx, |h, cx| h.refresh(cx));
            assert_eq!(hints(vcx), []);
            drop(held);
        } else {
            let held = (
                daemon.hold::<methods::HermesBotsList>(),
                daemon.hold::<methods::HermesRoomsList>(),
            );
            stores
                .areas
                .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
            assert_eq!(hints(vcx), []);
            drop(held);
        }
        match lasts {
            true => assert_eq!(hints(vcx), [AreaHint::RoomsFailed]),
            false => assert_eq!(hints(vcx), []),
        }
        let read = daemon.calls::<methods::HermesRoomsList>().len() - before;
        assert_eq!(read, if lasts { 2 } else { 1 });
    }
}

/// The sidebar's pencil starts a chat with Hermes beside Hermes's list, out
/// of the folder a new chat was waiting in, and names no keys there: New
/// Chat's own start another chat. Beside the account's list it is New Chat.
#[gpui_kit::test]
fn the_pencil_starts_a_chat_with_the_list_shown(cx: &mut TestAppContext) {
    use crate::views::sidebar_model::History;
    use conduit_components::views::focus::ShortcutHints;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesSessions>(
        serde_json::from_value(json!({"sessions": []})).unwrap(),
    );
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1280.), gpui_kit::px(860.)));
    vcx.update(|_, cx| {
        cx.set_global(ShortcutHints {
            new_chat: Some("⌘N".into()),
            ..Default::default()
        })
    });
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(Capabilities {
            hermes: true,
            ..Default::default()
        });
        cx.notify();
    });
    let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
    let press = |history: History, vcx: &mut gpui_kit::VisualTestContext| {
        stores
            .navigation
            .update(vcx, |n, cx| n.new_chat_in_folder("tides".into(), cx));
        sidebar.update(vcx, |s, cx| s.show_history(history, cx));
        let keys = new_chat_keys(vcx);
        let at = vcx.debug_bounds("sidebar-compose").expect("the pencil");
        vcx.simulate_click(at.center(), Default::default());
        vcx.run_until_parked();
        stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(n.selection(), &Selection::New { temporary: false });
            assert_eq!(n.new_chat_folder(), None);
        });
        keys
    };

    // The header's button, and the pencil.
    let named = Some("⌘N".to_string());
    assert_eq!(press(History::Chats, vcx), [named.clone(), named.clone()]);
    assert_eq!(daemon.calls::<methods::ModelsSelect>().len(), 0);

    assert_eq!(press(History::Hermes, vcx), [None, named]);
    let picks = daemon.calls::<methods::ModelsSelect>();
    assert_eq!(picks.len(), 1);
    assert_eq!(picks[0]["id"], "hermes:agent:default");
    assert!(picks[0].get("chatId").is_none_or(|c| c.is_null()));
}

/// The keys each New Chat button names, those without any first.
fn new_chat_keys(vcx: &mut gpui_kit::VisualTestContext) -> Vec<Option<String>> {
    vcx.update(|window, _| window.simulate_a11y_activation());
    for _ in 0..2 {
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
    }
    let tree = vcx.update(|window, _| window.debug_a11y_tree_json());
    let tree: serde_json::Value = serde_json::from_str(&tree.expect("a tree")).unwrap();
    let nodes = tree["nodes"].as_object().unwrap().values();
    let mut keys: Vec<_> = nodes
        .map(|n| &n["aria"])
        .filter(|aria| aria["role"] == "Button" && aria["label"] == "New Chat")
        .map(|aria| aria["keyboard_shortcut"].as_str().map(str::to_string))
        .collect();
    keys.sort();
    keys
}

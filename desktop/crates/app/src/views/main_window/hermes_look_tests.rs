//! Hermes's lists that could not be read, read again as somebody looks.

use conduit_protocol::{Capabilities, methods};
use gpui_kit::TestAppContext;
use serde_json::json;

use super::*;
use crate::stores::event_tests::unreachable;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::sidebar_model::AreaHint;

/// They are read again as the sidebar opens on them and as the window comes
/// to the front, one read at a time; not by themselves, and not while the
/// sidebar is closed. A failure keeps the rows.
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
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(60));
    vcx.run_until_parked();
    assert_eq!(asked(), before, "asked by themselves");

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
    for hint in [
        AreaHint::RoomsFailed,
        AreaHint::BotsFailed,
        AreaHint::RoomsFailed,
    ] {
        vcx.update(|_, cx| stores.try_area_again(Area::Hermes, hint, cx));
        vcx.run_until_parked();
    }
    assert_eq!(asked(), (before.0, before.1 + 1));
    held.release();
}

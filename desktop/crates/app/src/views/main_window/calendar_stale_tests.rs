//! The calendar may be out of date: said over its page, which stays as it is.

use conduit_daemon::rpc::{ConnectionState, Handshake};
use conduit_protocol::methods;
use gpui_kit::{Modifiers, TestAppContext, VisualTestContext, px, size};
use serde_json::{Value, json};

use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;

fn agenda(stale: bool) -> Value {
    let at = |hour| json!({"year": 2026, "month": 11, "day": 12, "hour": hour, "minute": 0});
    let items: Vec<_> = (0..30)
        .map(|n| {
            json!({"key": format!("k{n}"), "kind": "event", "id": format!("k{n}"),
                "calendarId": "c", "title": format!("Tide {n}"), "start": at(9),
                "time": {"kind": "allDay"}})
        })
        .collect();
    json!({"available": true, "stale": stale, "firstDay": at(0), "today": at(0),
        "days": [{"day": at(0), "items": items}]})
}

/// The banner of the window that says [what], if it is there.
fn says(what: &'static str, vcx: &mut VisualTestContext) -> bool {
    vcx.debug_bounds(what).is_some()
}

#[gpui_kit::test]
fn an_agenda_out_of_date_says_so_over_its_end(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::CalendarAgenda>(|_| Ok(agenda(false)));
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    stores.connection.update(vcx, |c, _| {
        c.rpc = ConnectionState::Connected(Handshake {
            protocol_version: "1.0.0".into(),
            daemon_version: "0.1.0".into(),
            session_id: "s".into(),
            platform: "macos".into(),
            needs_onboarding: Some(false),
            response: None,
            raw: json!({}),
        })
    });
    let drawn = |vcx: &mut VisualTestContext| {
        for _ in 0..6 {
            vcx.run_until_parked();
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            view.update(vcx, |_, cx| cx.notify());
        }
        vcx.run_until_parked();
    };
    let server = |how: &str, vcx: &mut VisualTestContext| {
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                calendar: true,
                ..Default::default()
            });
            s.server = serde_json::from_value(json!({
                "activeServerId": "a", "reachability": how, "maxSupportedVersion": "0.13.2",
            }))
            .ok();
            cx.notify();
        });
        drawn(vcx);
    };
    let gets = |stale: bool, vcx: &mut VisualTestContext| {
        let agenda = serde_json::from_value(agenda(stale)).unwrap();
        stores.calendar.update(vcx, |c, cx| c.adopt(agenda, cx));
        vcx.run_until_parked();
    };
    server("reachable", vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Calendar, cx));

    let places = |vcx: &mut VisualTestContext| {
        ["calendar-header", "calendar-row-1", "calendar-row-9"]
            .map(|what| vcx.debug_bounds(what).expect("drawn"))
    };
    for width in [1200., 860., 720.] {
        vcx.simulate_resize(size(px(width), px(600.)));
        gets(false, vcx);
        drawn(vcx);
        let before = places(vcx);
        assert!(!says("banner", vcx));
        gets(true, vcx);
        drawn(vcx);
        assert_eq!(places(vcx), before, "at {width}");
        let page = vcx.debug_bounds("area-page").unwrap();
        let banner = vcx.debug_bounds("banner").expect("it is said");
        assert!(banner.top() > page.center().y && banner.bottom() <= page.bottom());
        assert!(banner.left() >= page.left() && banner.right() <= page.right());
        let retry = vcx.debug_bounds("calendar-stale-retry-button").unwrap();
        assert!(banner.contains(&retry.center()), "at {width}");
    }

    // Offline says why, alone; this comes once the server is there again.
    // Neither moves a day.
    let days = places(vcx);
    server("unreachable", vcx);
    assert!(says("banner", vcx) && !says("calendar-stale-retry-button", vcx));
    assert_eq!(places(vcx), days);
    // Out of date only then, it waits as well.
    for stale in [false, true] {
        gets(stale, vcx);
        drawn(vcx);
        assert!(says("banner", vcx) && !says("calendar-stale-retry-button", vcx));
    }
    server("reachable", vcx);
    assert!(says("calendar-stale-retry-button", vcx));
    assert_eq!(places(vcx), days);

    // Read again from here, it has nothing to say.
    let retry = vcx.debug_bounds("calendar-stale-retry-button").unwrap();
    let asked = daemon.calls::<methods::CalendarAgenda>().len();
    vcx.simulate_click(retry.center(), Modifiers::default());
    drawn(vcx);
    let calls = daemon.calls::<methods::CalendarAgenda>();
    assert_eq!(calls.len(), asked + 1);
    assert_eq!(calls.last().unwrap()["refresh"], true);
    assert!(!says("banner", vcx));

    // Another page has nothing of it.
    gets(true, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    drawn(vcx);
    assert!(!says("calendar-stale-retry-button", vcx));
}

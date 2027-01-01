//! Pages with long lists under the offline notice.

use conduit_protocol::{NoticeLevel, UiRequest, methods};
use gpui_kit::{Bounds, Entity, Pixels, TestAppContext, VisualTestContext, px};
use serde_json::{Value, json};

use super::area_toasts_tests::{connect, drawn, server};
use super::*;
use crate::stores::navigation::{AreaItem, WorkspaceSection};
use crate::stores::rpc::fake::FakeDaemon;

/// Forty rows on every page that has a list.
fn long_lists() -> FakeDaemon {
    let daemon = FakeDaemon::new();
    let rows = |row: &dyn Fn(usize) -> Value| -> Vec<Value> { (0..40).map(row).collect() };
    let day = json!({"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0});
    let events = rows(&|n| {
        json!({"key": format!("k{n}"), "kind": "event", "id": format!("k{n}"), "calendarId": "c",
            "title": format!("Tide {n}"), "start": day, "time": {"kind": "allDay"}})
    });
    let agenda = json!({"available": true, "firstDay": day, "today": day,
        "days": [{"day": day, "items": events}]});
    daemon.on::<methods::CalendarAgenda>(move |_| Ok(agenda.clone()));
    let pages =
        rows(&|n| json!({"id": format!("a{n}"), "title": format!("Tides {n}"), "mine": true}));
    daemon.on::<methods::ArtifactsList>(move |_| {
        Ok(json!({"items": pages, "total": 40, "hasMore": false}))
    });
    let tasks = rows(
        &|n| json!({"id": format!("t{n}"), "name": format!("Tides {n}"), "schedule": {"kind": "daily"}}),
    );
    daemon.on::<methods::AutomationsList>(move |_| {
        Ok(json!({"available": true, "items": tasks, "total": 40}))
    });
    let skills =
        rows(&|n| json!({"kind": "skills", "id": format!("s{n}"), "name": format!("Tides {n}")}));
    daemon.on::<methods::WorkspaceList>(move |_| {
        Ok(json!({"kind": "skills", "items": skills, "total": 40}))
    });
    daemon.on::<methods::TerminalAttach>(|_| {
        Ok(json!({"handle": "handle-avery", "cwd": "/", "supported": true, "portsOpenIn": "preview"}))
    });
    let files =
        rows(&|n| json!({"name": format!("tide-{n}.txt"), "path": format!("/tide-{n}.txt")}));
    daemon.on::<methods::TerminalList>(move |_| Ok(json!({"path": "/", "entries": files})));
    daemon
}

fn at(what: &str, vcx: &mut VisualTestContext) -> Option<Bounds<Pixels>> {
    vcx.debug_bounds(Box::leak(what.to_string().into_boxed_str()))
}

fn rows(name: &str, vcx: &mut VisualTestContext) -> Vec<(usize, Bounds<Pixels>)> {
    (0..=40)
        .filter_map(|ix| Some((ix, at(&format!("{name}-{ix}"), vcx)?)))
        .collect()
}

/// The page is open and its list has the keyboard.
fn open(
    item: &AreaItem,
    (stores, view): (&Stores, &Entity<MainWindow>),
    vcx: &mut VisualTestContext,
) {
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(item.clone(), cx));
    drawn(view, vcx);
    let area = view.read_with(vcx, |w, _| w.area_pane.clone());
    view.update_in(vcx, |_, window, cx| {
        let focus = match item {
            AreaItem::Terminal(_) => {
                let pane = area.read(cx).shown_terminal(cx).expect("a terminal");
                pane.update(cx, |p, cx| {
                    p.set_mode(crate::views::terminal::pane::Mode::Files, window, cx)
                });
                pane.read(cx).files.focus_handle(cx)
            }
            AreaItem::Calendar => area.read(cx).calendar.as_ref().unwrap().focus_handle(cx),
            AreaItem::Artifacts => area.read(cx).artifacts.as_ref().unwrap().focus_handle(cx),
            AreaItem::Automations => area.read(cx).tasks.as_ref().unwrap().focus_handle(cx),
            _ => area.read(cx).workspace.as_ref().unwrap().focus_handle(cx),
        };
        window.focus(&focus, cx);
    });
    drawn(view, vcx);
}

/// Every row that was drawn is drawn with the notice up, behind it as well, and in the same
/// place. The last one can be scrolled clear of it, and the arrow keys stop above it.
#[gpui_kit::test]
fn a_long_list_keeps_its_rows_behind_the_notice(cx: &mut TestAppContext) {
    let daemon = long_lists();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(px(1100.), px(600.)));
    connect(&stores, vcx);
    let to = |how: &str, vcx: &mut VisualTestContext| server(how, &stores, &view, vcx);
    to("reachable", vcx);
    for (item, name, first, keys) in [
        (AreaItem::Terminal("box".into()), "page-row", 0, true),
        (AreaItem::Calendar, "calendar-row", 1, true),
        (AreaItem::Artifacts, "page-row", 0, true),
        (AreaItem::Automations, "page-row", 0, true),
        // Its keys open an item, and that has the notice above its Save.
        (
            AreaItem::Workspace(WorkspaceSection::Skills),
            "page-row",
            0,
            false,
        ),
    ] {
        open(&item, (&stores, &view), vcx);
        let before = rows(name, vcx);
        assert!(before.len() > 5, "{item:?}: {before:?}");
        to("unreachable", vcx);
        let notice = at("banner", vcx).expect("the notice");
        let behind = |b: &Bounds<Pixels>| b.bottom() > notice.top() && b.top() < notice.bottom();
        assert!(
            before.iter().any(|(_, b)| behind(b)),
            "{item:?}: {notice:?}"
        );
        let with = rows(name, vcx);
        for row in &before {
            assert!(
                with.contains(row),
                "{item:?}: {row:?} is gone from {with:?}"
            );
        }
        if keys {
            for ix in first..first + 25 {
                vcx.simulate_keystrokes("down");
                drawn(&view, vcx);
                let row = at(&format!("{name}-{ix}"), vcx).expect("the row chosen");
                assert!(row.bottom() <= notice.top(), "{item:?} {ix}: {row:?}");
            }
        }
        vcx.simulate_event(gpui_kit::ScrollEvent {
            position: before[2].1.center(),
            delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(-100_000.))),
            ..Default::default()
        });
        drawn(&view, vcx);
        let ended = rows(name, vcx);
        let (ix, last) = *ended.last().unwrap();
        assert_eq!(ix, first + 39, "{item:?}");
        assert!(last.bottom() <= notice.top(), "{item:?}: {last:?}");
        to("reachable", vcx);
        assert_eq!(rows(name, vcx), ended, "{item:?}: moved as it went");
    }
}

/// A page that draws because of something of its own keeps the notice: the window draws
/// from its root each time, and that hands the notice over again.
#[gpui_kit::test]
fn a_page_with_news_of_its_own_keeps_the_notice(cx: &mut TestAppContext) {
    let daemon = long_lists();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(px(1100.), px(600.)));
    connect(&stores, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Channel("c1".into()), cx));
    server("unreachable", &stores, &view, vcx);
    let pane = view.read_with(vcx, |w, cx| w.area_pane.read(cx).channel.clone().unwrap());
    assert!(at("channel-box", vcx).is_some() && at("banner", vcx).is_some());
    let text = ["one", "one\ntwo\nthree"];
    let mut heights = vec![];
    for text in text {
        // Only the message box says that it changed.
        let composer = pane.read_with(vcx, |p, _| p.composer.clone());
        vcx.update(|window, cx| composer.update(cx, |c, cx| c.set_text(text, window, cx)));
        vcx.run_until_parked();
        heights.push(at("channel-box", vcx).unwrap().size.height);
        assert!(at("banner", vcx).is_some(), "gone with {text:?}");
    }
    assert!(heights[0] < heights[1], "no frame was drawn: {heights:?}");
}

/// With an approval to answer: the notice, a short message, the approval's card.
#[gpui_kit::test]
fn a_message_stands_below_the_notice_with_an_approval_too(cx: &mut TestAppContext) {
    let daemon = long_lists();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(px(1100.), px(800.)));
    connect(&stores, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Calendar, cx));
    server("unreachable", &stores, &view, vcx);
    let request: UiRequest = serde_json::from_value(json!({
        "requestId": "r1", "kind": "confirm", "messageCode": "tool.approval",
        "defaultChoice": "deny", "detail": {"tool": "tide_table"},
    }))
    .unwrap();
    stores
        .ui_requests
        .update(vcx, |u, cx| u.on_request(request, cx));
    stores
        .toasts
        .update(vcx, |t, cx| t.show(NoticeLevel::Info, "Saved", cx));
    drawn(&view, vcx);
    let [notice, message, card] =
        ["banner", "toast", "approval-card"].map(|what| at(what, vcx).expect(what));
    assert!(notice.bottom() <= message.top(), "{notice:?}, {message:?}");
    assert!(message.bottom() <= card.top(), "{message:?}, {card:?}");
}

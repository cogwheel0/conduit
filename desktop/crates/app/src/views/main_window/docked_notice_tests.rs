//! The offline notice in a channel, in a group chat and in an open Workspace item: nothing
//! on the page changes its place for it, and no control is under it.

use conduit_protocol::{WorkspaceKind, methods};
use gpui_kit::{Bounds, Entity, Modifiers, Pixels, TestAppContext, VisualTestContext, px};
use serde_json::json;

use super::area_toasts_tests::{connect, drawn, server};
use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::stores::navigation::{AreaItem, WorkspaceSection};
use crate::stores::rpc::fake::FakeDaemon;

type Bench<'a> = (Stores, Entity<MainWindow>, &'a mut VisualTestContext);

fn on<'a>(daemon: &FakeDaemon, item: AreaItem, cx: &'a mut TestAppContext) -> Bench<'a> {
    let (stores, view, vcx) = super::chat_menu_tests::bench(daemon, cx);
    vcx.simulate_resize(gpui_kit::size(px(1100.), px(600.)));
    connect(&stores, vcx);
    server("reachable", &stores, &view, vcx);
    stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
    drawn(&view, vcx);
    // What was said meanwhile of a daemon that answers little.
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    drawn(&view, vcx);
    (stores, view, vcx)
}

fn at(what: &str, vcx: &mut VisualTestContext) -> Option<Bounds<Pixels>> {
    vcx.debug_bounds(Box::leak(what.to_string().into_boxed_str()))
}

/// Every row drawn, and what else has a name on the page.
fn places(page: &[&str], vcx: &mut VisualTestContext) -> Vec<(String, Bounds<Pixels>)> {
    let rows = (0..60).map(|ix| format!("page-row-{ix}"));
    (page.iter().map(|what| what.to_string()).chain(rows))
        .filter_map(|what| Some((what.clone(), at(&what, vcx)?)))
        .collect()
}

fn scroll(by: f32, over: Bounds<Pixels>, view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    vcx.simulate_event(gpui_kit::ScrollEvent {
        position: over.center(),
        delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(by))),
        ..Default::default()
    });
    drawn(view, vcx);
}

/// The notice comes and goes over a page with at least `rows`.
fn moves_nothing(
    case: &str,
    rows: usize,
    (stores, view, vcx): (&Stores, &Entity<MainWindow>, &mut VisualTestContext),
) {
    let page = ["area-page", "channel-box"];
    let before = places(&page, vcx);
    assert!(before.len() > rows, "{case}: {before:?}");
    server("unreachable", stores, view, vcx);
    let notice = at("banner", vcx).expect("the notice");
    assert_eq!(places(&page, vcx), before, "{case}: moved as it came");
    // Where the messages reach to the message box. A few stand at a group chat's top.
    if before.len() > 6 {
        let newest = before.last().unwrap().1;
        assert!(
            !notice.intersects(&newest),
            "{case}: {notice:?}, {newest:?}"
        );
    }
    server("reachable", stores, view, vcx);
    assert!(at("banner", vcx).is_none());
    assert_eq!(places(&page, vcx), before, "{case}: moved as it went");
}

/// `messages` in the channel, and earlier ones that can't be read.
fn channel_of(messages: i64) -> FakeDaemon {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    let start = 1_790_000_000_000;
    let newest = (0..messages)
        .rev()
        .map(|n| message(&format!("m{n}"), start + n * 60_000, "Seedlings are up"));
    let newest = serde_json::to_value(self::page(newest.collect(), true)).unwrap();
    daemon.on::<methods::ChannelsMessages>(move |asked| match asked["older"] == true {
        true => Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "away",
        )),
        false => Ok(newest.clone()),
    });
    daemon
}

#[gpui_kit::test]
fn a_channel_stays_where_it_is_under_the_notice(cx: &mut TestAppContext) {
    for messages in [40, 5] {
        let daemon = channel_of(messages);
        let (stores, view, vcx) = on(&daemon, AreaItem::Channel("c1".into()), cx);
        moves_nothing(&format!("{messages} messages"), 3, (&stores, &view, vcx));
    }
}

/// Also on a narrow page, where the notice is as wide as the page: Try Again for earlier
/// messages, at the very top of the list, and the X of a thread.
#[gpui_kit::test]
fn a_channels_controls_at_the_top_are_free_of_the_notice(cx: &mut TestAppContext) {
    for window in [725., 905., 1100.] {
        let daemon = channel_of(40);
        let (stores, view, vcx) = on(&daemon, AreaItem::Channel("c1".into()), cx);
        vcx.simulate_resize(gpui_kit::size(px(window), px(600.)));
        drawn(&view, vcx);
        let page = at("area-page", vcx).unwrap().size.width;
        assert_eq!(page <= px(628.), window < 1000., "{page:?}");
        server("unreachable", &stores, &view, vcx);
        let row = at("page-row-39", vcx).expect("a message");
        for _ in 0..3 {
            scroll(100_000., row, &view, vcx);
        }
        let notice = at("banner", vcx).expect("the notice");
        let free = |what: &str, vcx: &mut VisualTestContext| {
            let control = at(what, vcx).unwrap_or_else(|| panic!("no {what} at {window}"));
            assert!(
                !notice.intersects(&control),
                "{window}: {notice:?}, {control:?}"
            );
            vcx.simulate_click(control.center(), Modifiers::default());
            drawn(&view, vcx);
        };
        let asked = || {
            let calls = daemon.calls::<methods::ChannelsMessages>();
            calls.iter().filter(|c| c["older"] == true).count()
        };
        let before = asked();
        free("older-retry-button", vcx);
        assert_eq!(asked(), before + 1, "{window}: Try Again was not pressed");

        let pane = view.read_with(vcx, |w, cx| w.area_pane.read(cx).channel.clone().unwrap());
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| p.open_thread("m3".into(), window, cx));
        });
        drawn(&view, vcx);
        // Over the channel's own column, not over who began the thread.
        let (notice, page) = (at("banner", vcx).unwrap(), at("area-page", vcx).unwrap());
        let thread = page.right() - px(crate::views::channels::THREAD_WIDTH);
        assert!(
            notice.left() >= page.left() && notice.right() <= thread,
            "{window}: {notice:?}, the thread from {thread:?}"
        );
        free("channel-thread-close-button", vcx);
        assert!(
            at("channel-thread-close-button", vcx).is_none(),
            "{window}: still open"
        );
    }
}

#[gpui_kit::test]
fn a_group_chat_stays_where_it_is_under_the_notice(cx: &mut TestAppContext) {
    for messages in [40, 2] {
        let daemon = FakeDaemon::new();
        let items: Vec<_> = (0..messages)
            .map(|n| {
                json!({"kind": "message", "key": format!("k{n}"), "seq": n, "own": true,
                    "text": format!("Water the ferns, row {n}")})
            })
            .collect();
        daemon.returns::<methods::HermesRoomsWatch>(
            serde_json::from_value(json!({
                "roomId": "r1", "loaded": true, "running": true, "items": items,
                "room": {"id": "r1", "name": "Greenhouse crew", "members": [
                    {"memberId": "fern", "profile": "fern", "handle": "fern", "name": "Fern"},
                ]},
            }))
            .unwrap(),
        );
        let (stores, view, vcx) = on(&daemon, AreaItem::HermesRoom("r1".into()), cx);
        (stores.hermes_rooms).update(vcx, |h, cx| h.show(Some("r1"), cx));
        // Hermes answers without the account's server: only a network that has gone is said.
        (stores.connection).update(vcx, |c, cx| c.set_online(false, cx));
        drawn(&view, vcx);
        moves_nothing(&format!("{messages} messages"), 1, (&stores, &view, vcx));
    }
}

#[gpui_kit::test]
fn an_open_item_stays_where_it_is_under_the_notice(cx: &mut TestAppContext) {
    use crate::views::workspace::editor::bench::{detail, manages_all};
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::WorkspaceCapabilities>(manages_all());
    daemon.returns::<methods::WorkspaceGet>(detail(
        WorkspaceKind::Skills,
        json!({"id": "tides", "name": "Tides", "description": "When to leave",
            "content": "Low water first.\n".repeat(60)}),
    ));
    let skills = AreaItem::Workspace(WorkspaceSection::Skills);
    let (stores, view, vcx) = on(&daemon, skills, cx);
    let pane = view.read_with(vcx, |w, cx| {
        w.area_pane.read(cx).workspace.clone().expect("a pane")
    });
    vcx.update(|window, cx| pane.update(cx, |p, cx| p.open("tides".into(), window, cx)));
    drawn(&view, vcx);
    // The names of the form's fields repeat: the last one is meant.
    let page = [
        "workspace-editor-bar",
        "form-label",
        "form-field-box",
        "area-page",
    ];
    let before = places(&page, vcx);
    assert_eq!(before.len(), page.len(), "{before:?}");

    server("unreachable", &stores, &view, vcx);
    let (banner, bar) = (
        at("banner", vcx).expect("the notice"),
        at("workspace-editor-bar", vcx).unwrap(),
    );
    assert_eq!(places(&page, vcx), before);
    assert!(banner.bottom() <= bar.top() && banner.top() > bar.top() - px(100.));

    let label = at("form-label", vcx).unwrap();
    scroll(-10_000., label, &view, vcx);
    let last = at("skill-content", vcx).unwrap();
    assert!(last.bottom() <= banner.top(), "{last:?} under {banner:?}");
    let scrolled = places(&page, vcx);
    server("reachable", &stores, &view, vcx);
    assert_eq!(places(&page, vcx), scrolled);
}

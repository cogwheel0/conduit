//! The day being read, over a channel's timeline.

use std::rc::Rc;

use chrono::{Local, TimeZone as _};
use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
use conduit_protocol::methods;
use gpui_kit::prelude::*;
use gpui_kit::{
    Context, Entity, ListOffset, ScrollDelta, ScrollEvent, TestAppContext, VisualTestContext,
    WeakEntity, Window, div, point, px,
};

use super::model::TimelineRow;
use super::timeline::{ChannelTimeline, Source};
use crate::l10n::L10n;
use crate::stores::channel::tests::{details, message, page};
use crate::stores::channel::{ChannelStore, Subscribe};
use crate::stores::rpc::fake::FakeDaemon;

struct Hosted(Entity<ChannelTimeline>);

impl Render for Hosted {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div()
            .w(px(800.))
            .h(px(600.))
            .flex()
            .flex_col()
            .child(self.0.clone())
    }
}

fn frame(cx: &mut VisualTestContext) {
    cx.executor()
        .advance_clock(std::time::Duration::from_millis(16));
    cx.update(|window, cx| window.draw(cx).clear(cx));
    cx.run_until_parked();
}

/// The day being read stands at the top while the list moves, the next
/// day's label pushes it away, and it goes once the list rests.
#[gpui_kit::test]
fn the_day_being_read_stays_at_the_top_while_the_list_moves(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        install(
            ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
            cx,
        );
        cx.set_global(L10n::new("en"));
        cx.set_global(conduit_components::Strings::default());
    });
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    let days: Vec<_> = (9..12)
        .map(|d| Local.with_ymd_and_hms(2026, 11, d, 8, 0, 0).unwrap())
        .collect();
    daemon.returns::<methods::ChannelsMessages>(page(
        (0..90)
            .rev()
            .map(|n: i64| {
                let day = days[n as usize / 30].timestamp_millis();
                message(&format!("m{n}"), day + n * 60_000, "Seedlings are up")
            })
            .collect(),
        false,
    ));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChannelStore::new(rpc, subscribe, "c1".into(), cx));
    cx.run_until_parked();
    let timeline = {
        let store = store.clone();
        cx.new(|cx| ChannelTimeline::new(store, WeakEntity::new_invalid(), Source::Channel, cx))
    };
    let host = timeline.clone();
    let (_, cx) = cx.add_window_view(move |_, _| Hosted(host));
    frame(cx);
    let shown =
        |cx: &mut VisualTestContext| timeline.read_with(cx, |t, cx| t.stuck.read(cx).shown());
    assert_eq!(shown(cx), None, "nothing moved yet");
    let scroll = |by: f32, cx: &mut VisualTestContext| {
        cx.simulate_event(ScrollEvent {
            position: point(px(400.), px(300.)),
            delta: ScrollDelta::Pixels(point(px(0.), px(by))),
            ..Default::default()
        });
        frame(cx);
    };
    // Among the second day's messages.
    let second = timeline.read_with(cx, |t, _| {
        let label = TimelineRow::Day(days[1].date_naive());
        t.rows().iter().position(|r| *r == label).unwrap()
    });
    let go_to = |item_ix, cx: &mut VisualTestContext| {
        timeline.update(cx, |t, _| {
            t.list_state().scroll_to(ListOffset {
                item_ix,
                offset_in_item: px(0.),
            })
        });
        frame(cx);
    };
    go_to(second + 5, cx);
    scroll(-3., cx);
    assert_eq!(shown(cx), Some((days[1].date_naive(), 0.)));
    // The first day's last row, with the second day's label coming up.
    go_to(second - 1, cx);
    scroll(-3., cx);
    let (day, pushed) = shown(cx).unwrap();
    assert_eq!(day, days[0].date_naive());
    assert!(pushed < 0., "the next day's label does not push it");

    for _ in 0..200 {
        frame(cx);
    }
    assert_eq!(shown(cx), None, "it stays though the list rests");
}

//! The days of a message timeline (a channel, a Hermes Group Chat): the core's
//! rule for them, the label between two days, and the day being read, which
//! stays at the top while the list moves.

use std::time::{Duration, Instant};

use chrono::{DateTime, Datelike as _, Local, NaiveDate, TimeZone};
use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::ConduitTheme;
use gpui_kit::prelude::*;
use gpui_kit::{
    Animation, AnimationExt as _, AnyElement, App, AsyncApp, Context, ElementId, EventEmitter,
    FontWeight, ListState, Role, SharedString, Task, WeakEntity, Window, div, px,
};

use super::dates::{self, Form};
use crate::l10n::{ActiveL10n as _, L10n};

/// Where a row sits among the days: its day, and whether a label goes above
/// it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DayPlace {
    pub day: NaiveDate,
    pub starts: bool,
}

/// The day of each row, given when each was written, oldest first: the core's
/// `timelineDays`, whose cases (`timeline_days.json`) hold both to it. Days
/// never go back down the list, so a late message splits none in two; a row
/// without a time is in the day of the row before it, and one from the future
/// counts as today's.
pub fn timeline_days<Tz: TimeZone>(
    times: &[Option<i64>],
    now: &DateTime<Tz>,
) -> Vec<Option<DayPlace>> {
    let today = now.date_naive();
    let day_of = |ms: i64| {
        now.timezone()
            .timestamp_millis_opt(ms)
            .earliest()
            .map_or(today, |t| t.date_naive().min(today))
    };
    let Some(mut current) = times.iter().flatten().next().map(|ms| day_of(*ms)) else {
        return vec![None; times.len()];
    };
    times
        .iter()
        .enumerate()
        .map(|(i, ms)| {
            let day = ms.map_or(current, day_of);
            let starts = i == 0 || day > current;
            current = current.max(day);
            Some(DayPlace {
                day: current,
                starts,
            })
        })
        .collect()
}

/// What a day's label says: Today, Yesterday, else the weekday and date, with
/// the year only when it is not this one.
pub fn day_title(day: NaiveDate, today: NaiveDate, l: &L10n) -> String {
    match (today - day).num_days() {
        ..=0 => l.today(),
        1 => l.yesterday(),
        _ => {
            let noon = day.and_hms_opt(12, 0, 0).unwrap_or_default();
            let ms = Local
                .from_local_datetime(&noon)
                .earliest()
                .map(|t| t.timestamp_millis())
                .unwrap_or(0);
            let form = if day.year() == today.year() {
                Form::WeekdayDayMonth
            } else {
                Form::WeekdayDayMonthYear
            };
            dates::format(ms, form, l.locale())
        }
    }
}

/// The label above a day's first message.
pub fn day_row(day: NaiveDate, l: &L10n, t: &ConduitTheme) -> AnyElement {
    let r = t.roles;
    let title = day_title(day, Local::now().date_naive(), l);
    div()
        .id(ElementId::Name(format!("day-{day}").into()))
        .role(Role::Heading)
        .aria_level(2)
        .aria_label(SharedString::from(title.clone()))
        .px(px(16.))
        .pt(px(14.))
        .pb(px(4.))
        .flex()
        .items_center()
        .gap(px(12.))
        .child(div().flex_1().h(px(1.)).bg(r.divider))
        .child(
            div()
                .flex_none()
                .text_size(px(t.metrics.caption))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(r.text_subtle)
                .child(SharedString::from(title)),
        )
        .child(div().flex_1().h(px(1.)).bg(r.divider))
        .into_any_element()
}

/// How far down the top the label of the day being read reaches: the next
/// day's own label pushes it away from there.
const REACH: f32 = 36.;
/// How long it stays once the list rests, and how long it takes to go.
const REST: Duration = Duration::from_millis(1100);
const FADE: Duration = Duration::from_millis(280);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Hidden,
    /// The list moves, or has just come to rest.
    Shown,
    Fading,
}

/// Calls `changed` whenever another day has begun.
pub fn watch_day<T: 'static>(
    cx: &mut Context<T>,
    changed: impl Fn(&mut T, &mut Context<T>) + 'static,
) -> Task<()> {
    // Looked at every few minutes, as a timer set for midnight stands
    // still while the computer sleeps.
    cx.spawn(async move |this: WeakEntity<T>, cx: &mut AsyncApp| {
        let mut today = Local::now().date_naive();
        loop {
            cx.background_executor()
                .timer(Duration::from_secs(120))
                .await;
            let now = Local::now().date_naive();
            let new = std::mem::replace(&mut today, now) != now;
            let told = this.update(cx, |this, cx| {
                if new {
                    changed(this, cx);
                }
            });
            if told.is_err() {
                break;
            }
        }
    })
}

/// Another day began: what is worded against today is built again.
pub struct DayChanged;

/// The day being read, over the top of `list` while it moves. Drawing it looks
/// only at the rows under it, however long the list is.
pub struct StuckDay {
    list: ListState,
    /// Each row's day, and whether the row is that day's own label.
    rows: Vec<(Option<NaiveDate>, bool)>,
    phase: Phase,
    /// When the list last moved: it rests from then on.
    moved: Instant,
    _rest: Option<Task<()>>,
    _day: Task<()>,
}

impl EventEmitter<DayChanged> for StuckDay {}

impl StuckDay {
    pub fn new(list: ListState, cx: &mut Context<Self>) -> Self {
        let watch = watch_day(cx, |_, cx| {
            cx.emit(DayChanged);
            cx.notify();
        });
        Self {
            list,
            rows: vec![],
            phase: Phase::Hidden,
            moved: cx.background_executor().now(),
            _rest: None,
            _day: watch,
        }
    }

    /// The list's rows, in order: the day of each that is a day's label.
    pub fn set_rows(&mut self, labels: impl Iterator<Item = Option<NaiveDate>>) {
        let mut current = None;
        self.rows = labels
            .map(|label| {
                current = label.or(current);
                (current, label.is_some())
            })
            .collect();
    }

    /// The user moved the list.
    pub fn moved(&mut self, cx: &mut Context<Self>) {
        cx.notify();
        self.moved = cx.background_executor().now();
        if self.phase == Phase::Shown {
            return;
        }
        self.phase = Phase::Shown;
        self._rest = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let mut left = REST;
                while !left.is_zero() {
                    cx.background_executor().timer(left).await;
                    let now = cx.background_executor().now();
                    let Ok(more) = this.update(cx, |s, cx| {
                        let more = (s.moved + REST).saturating_duration_since(now);
                        if more.is_zero() {
                            s.phase = Phase::Fading;
                            cx.notify();
                        }
                        more
                    }) else {
                        return;
                    };
                    left = more;
                }
                cx.background_executor().timer(FADE).await;
                let _ = this.update(cx, |s, cx| {
                    s.phase = Phase::Hidden;
                    cx.notify();
                });
            }),
        );
    }

    /// The day shown now, and how far the next day's label has pushed it up.
    pub fn shown(&self) -> Option<(NaiveDate, f32)> {
        if self.phase == Phase::Hidden {
            return None;
        }
        let top = self.list.logical_scroll_top();
        let (day, label) = *self.rows.get(top.item_ix)?;
        let day = day?;
        // Its own label is still in its place.
        if label && top.offset_in_item <= px(0.) {
            return None;
        }
        let edge = self.list.viewport_bounds().top();
        for (ix, (_, label)) in self.rows.iter().enumerate().skip(top.item_ix + 1) {
            let Some(bounds) = self.list.bounds_for_item(ix) else {
                break;
            };
            let y = f32::from(bounds.top() - edge);
            if y >= REACH {
                break;
            }
            if *label {
                return Some((day, y - REACH));
            }
        }
        Some((day, 0.))
    }
}

impl Render for StuckDay {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let Some((day, push)) = self.shown() else {
            return div().into_any_element();
        };
        let t = cx.conduit().clone();
        let r = t.roles;
        let app: &App = cx;
        let title = day_title(day, Local::now().date_naive(), app.l10n());
        // Not for VoiceOver, which reads the labels in the list.
        let label = div()
            .absolute()
            .top_0()
            .left_0()
            .right_0()
            .h(px(REACH))
            .overflow_hidden()
            .flex()
            .justify_center()
            .child(
                div()
                    .mt(px(8. + push))
                    .h(px(22.))
                    .flex_none()
                    .px(px(10.))
                    .flex()
                    .items_center()
                    .rounded_full()
                    .border_1()
                    .border_color(r.border)
                    .bg(r.overlay)
                    .text_size(px(t.metrics.caption))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(r.text_subtle)
                    .child(SharedString::from(title)),
            );
        if self.phase == Phase::Fading {
            return label
                .with_animation("stuck-day-fade", Animation::new(FADE), |d, gone| {
                    d.opacity(1. - gone)
                })
                .into_any_element();
        }
        label.into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shared_cases::{cases, same, str_at, verdict};

    fn at(text: &str) -> DateTime<Local> {
        let naive = chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S").unwrap();
        Local.from_local_datetime(&naive).earliest().unwrap()
    }

    /// The day being read stays for one rest after the last movement, however
    /// long the list moved before.
    #[gpui_kit::test]
    fn the_day_goes_one_rest_after_the_last_movement(cx: &mut gpui_kit::TestAppContext) {
        let list = ListState::new(0, gpui_kit::ListAlignment::Top, px(100.));
        let stuck = cx.new(|cx| StuckDay::new(list, cx));
        let after = |ms: u64, cx: &mut gpui_kit::TestAppContext| {
            cx.executor().advance_clock(Duration::from_millis(ms));
            cx.run_until_parked();
            stuck.read_with(cx, |s, _| s.phase)
        };
        let rest = REST.as_millis() as u64;
        // Once, and as it goes; then several times, the last just before the
        // first one's rest would have ended.
        for pauses in [vec![], vec![400, 600, 90]] {
            stuck.update(cx, |s, cx| s.moved(cx));
            for pause in pauses {
                assert_eq!(after(pause, cx), Phase::Shown);
                stuck.update(cx, |s, cx| s.moved(cx));
            }
            assert_eq!(after(rest - 1, cx), Phase::Shown);
            assert_eq!(after(1, cx), Phase::Fading);
            assert_eq!(after(FADE.as_millis() as u64, cx), Phase::Hidden);
        }
        // Moved while it fades: it is back for a whole rest.
        stuck.update(cx, |s, cx| s.moved(cx));
        assert_eq!(after(rest + 10, cx), Phase::Fading);
        stuck.update(cx, |s, cx| s.moved(cx));
        assert_eq!(after(rest - 1, cx), Phase::Shown);
        assert_eq!(after(1, cx), Phase::Fading);
    }

    #[test]
    fn the_cores_shared_day_cases() {
        const FILE: &str = "timeline_days.json";
        let l = L10n::new("en");
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["now", "times", "expected"]);
                let now = at(str_at(f, "now").unwrap());
                let times: Vec<Option<String>> = serde_json::from_value(f["times"].clone()).unwrap();
                let times: Vec<Option<i64>> = times
                    .iter()
                    .map(|t| t.as_deref().map(|t| at(t).timestamp_millis()))
                    .collect();
                let got: Vec<serde_json::Value> = timeline_days(&times, &now)
                    .into_iter()
                    .map(|place| {
                        let Some(p) = place else {
                            return serde_json::Value::Null;
                        };
                        let title = day_title(p.day, now.date_naive(), &l);
                        let kind = match title.as_str() {
                            "Today" => "today",
                            "Yesterday" => "yesterday",
                            _ => "date",
                        };
                        serde_json::json!({"day": p.day.to_string(), "kind": kind, "starts": p.starts})
                    })
                    .collect();
                let want = f["expected"].as_array().unwrap().clone();
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(FILE, results, &[]);
    }
}

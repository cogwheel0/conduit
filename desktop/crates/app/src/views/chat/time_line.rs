//! The quiet line with the time above a message: "Today · 2:02 PM", else the
//! date. The core decides which messages have one (`ChatMessageDto.timeLineMs`);
//! it is drawn as part of their row.

use std::collections::HashSet;

use chrono::{Local, TimeZone as _};
use conduit_components::ActiveConduitTheme as _;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, ListOffset, ListState, Role, SharedString, Task, div, px,
};

use super::transcript::Transcript;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::chat::{ChatStore, Row};
use crate::views::dates::{self, Form};
use crate::views::timeline_days::{day_title, watch_day};

/// The time above `row`, if a line stands there. A row being written again
/// keeps that of the message it takes the place of.
fn time_above(store: &ChatStore, row: Row) -> Option<i64> {
    let message = match row {
        Row::Stored(i) => store.messages().get(i),
        Row::Live => {
            let key = store.row_key(row);
            store.messages().iter().find(|m| m.id == key)
        }
        Row::Pending | Row::Waiting => None,
    };
    message?.time_line_ms
}

/// What the line for `ms` says.
fn words(ms: i64, l: &L10n) -> Option<String> {
    let day = Local.timestamp_millis_opt(ms).earliest()?.date_naive();
    let day = day_title(day, Local::now().date_naive(), l);
    Some(format!(
        "{day} · {}",
        dates::format(ms, Form::Time, l.locale())
    ))
}

const ROOM: (f32, f32) = (10., 4.);

/// One line of text and its room, whatever it says: known before it is laid
/// out ([`TimeLines::settle`]).
fn height(cx: &App) -> f32 {
    (cx.conduit().metrics.caption * 1.4).ceil() + ROOM.0 + ROOM.1
}

/// `element`, `row`'s, under its line.
pub fn under_its_time(store: &ChatStore, row: Row, element: AnyElement, cx: &App) -> AnyElement {
    let Some(words) = time_above(store, row).and_then(|ms| words(ms, cx.l10n())) else {
        return element;
    };
    let t = cx.conduit();
    let line = div()
        .id(ElementId::Name(
            format!("time-line-{}", store.row_key(row)).into(),
        ))
        .debug_selector(|| "time-line".into())
        .role(Role::Label)
        .aria_label(SharedString::from(words.clone()))
        .w_full()
        .h(px(height(cx)))
        .pt(px(ROOM.0))
        .pb(px(ROOM.1))
        .flex()
        .items_center()
        .justify_center()
        .overflow_hidden()
        .whitespace_nowrap()
        .text_size(px(t.metrics.caption))
        .text_color(t.roles.text_subtle)
        .child(SharedString::from(words));
    div()
        .w_full()
        .flex()
        .flex_col()
        .child(line)
        .child(element)
        .into_any_element()
}

/// Which rows have a line, so that one that comes or goes on the row at the
/// view's top (an older page can bring it) leaves the words where they are.
pub struct TimeLines {
    rows: HashSet<String>,
    _day: Task<()>,
}

impl TimeLines {
    pub fn new(cx: &mut Context<Transcript>) -> Self {
        Self {
            rows: HashSet::new(),
            _day: watch_day(cx, |_, cx| cx.notify()),
        }
    }

    /// The row at the top of `list`, whose rows are `keys`, before a change.
    pub fn top(&self, list: &ListState, keys: &[String]) -> Option<(String, ListOffset)> {
        let at = list.logical_scroll_top();
        (!list.is_following_tail()).then(|| Some((keys.get(at.item_ix)?.clone(), at)))?
    }

    /// Takes the rows as they are now. The list holds a row by its top, so if
    /// the row that was at `top` has its line only since or no more, the list
    /// moves by that line.
    pub fn settle(
        &mut self,
        top: Option<(String, ListOffset)>,
        list: &ListState,
        store: &ChatStore,
        cx: &App,
    ) {
        let rows: HashSet<String> = store
            .rows()
            .iter()
            .filter(|row| time_above(store, **row).is_some())
            .map(|row| store.row_key(*row))
            .collect();
        let had = std::mem::replace(&mut self.rows, rows);
        let Some((key, at)) = top else {
            return;
        };
        let offset = match (had.contains(&key), self.rows.contains(&key)) {
            (false, true) => at.offset_in_item + px(height(cx)),
            (true, false) => (at.offset_in_item - px(height(cx))).max(px(0.)),
            _ => return,
        };
        let row = store
            .rows()
            .iter()
            .position(|row| store.row_key(*row) == key);
        if let Some(item_ix) = row {
            // Points from here on: the list would scale them by how much the
            // row grew, as for text that is wrapped anew.
            list.remeasure_items(item_ix..item_ix + 1);
            list.scroll_to(ListOffset {
                item_ix,
                offset_in_item: offset,
            });
        }
    }
}

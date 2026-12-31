//! The quiet line with the time above a message: "Today · 2:02 PM", else the
//! date. The core decides which messages have one (`ChatMessageDto.timeLineMs`);
//! it is drawn as part of their row. A question on its way has no stored copy
//! yet, nor has an answer written anew in another's place: whether they will have one is
//! decided here, by the core's rule.

use std::collections::HashSet;

use chrono::{DateTime, Local, TimeZone};
use conduit_components::ActiveConduitTheme as _;
use conduit_protocol::ChatMessageDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, ListOffset, ListState, Role, SharedString, Task, div, px,
};

use super::transcript::Transcript;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::chat::{ChatStore, Row, Unstored};
use crate::views::dates::{self, Form};
use crate::views::timeline_days::{day_title, timeline_days, watch_day};

/// The time above `row`, if a line stands there: none for one that is no date
/// here ([`words`]).
pub(super) fn time_above(store: &ChatStore, row: Row) -> Option<i64> {
    if let Row::Stored(i) = row
        && let Some(question) = store.asked_again(i)
    {
        return line_of_next(question, false);
    }
    let message = match row {
        Row::Stored(i) => match store.stood_in(i) {
            // As [`Row::Live`] has it: with the times of the answer before.
            Some((_, true)) if store.messages()[i].timestamp_ms < YEAR_2000_MS => None,
            Some((message, answer)) => return line_of_next(message, answer),
            None => store.messages().get(i),
        },
        Row::Live => match store.stored_live() {
            None => {
                // Where the server gives no times, the new one gets none.
                let anew = store.written_anew().filter(|_| !store.asks_again());
                let anew = anew.filter(|(old, _)| old.timestamp_ms >= YEAR_2000_MS);
                return anew.and_then(|(_, next)| line_of_next(next, true));
            }
            stored => stored,
        },
        Row::Pending => {
            return (store.on_its_way()).and_then(|next| line_of_next(next, false));
        }
        Row::Waiting => None,
    };
    (message?.time_line_ms).filter(|ms| Local.timestamp_millis_opt(*ms).earliest().is_some())
}

/// The time above a message of that time, after those `before` it.
fn line_of_next((ms, before, older): Unstored, answer: bool) -> Option<i64> {
    let at = Local.timestamp_millis_opt(ms).earliest()?;
    next_has_line(before, older, answer, &at).then_some(ms)
}

/// The pause after which the next message has a line.
const PAUSE_MS: i64 = 3_600_000;

/// Whether a question sent now, or an answer written now, has a line, after the
/// messages `before` it: the core's `transcriptTimeLines` for a chat's last one,
/// whose cases (`time_lines.json`) hold both to it. `older` says there are
/// earlier messages not read yet.
fn next_has_line<Tz: TimeZone>(
    before: &[ChatMessageDto],
    older: bool,
    answer: bool,
    now: &DateTime<Tz>,
) -> bool {
    // No line stands inside an answer: it goes on where the one above is an answer, too,
    // whatever the server wrote between them, and whenever that was.
    let mut above = (before.iter().rev()).filter(|m| m.server_written.is_none() && !m.hidden);
    if answer && above.next().is_some_and(|m| m.role == "assistant") {
        return false;
    }
    // A message without a known time is stamped with that of the read. The
    // first with a known one has a line, so what is above that has none.
    let known = before
        .iter()
        .position(|m| older || m.time_line_ms.is_some())
        .unwrap_or(before.len());
    let mut starts = vec![];
    let mut last = None;
    let mut in_answer = false;
    for m in &before[known..] {
        if m.server_written.is_some() || m.hidden {
            continue;
        }
        let assistant = m.role == "assistant";
        let continues = assistant && in_answer;
        in_answer = assistant;
        // A server that gives no time leaves it at the epoch.
        if m.timestamp_ms < YEAR_2000_MS {
            continue;
        }
        // A message after the pause has a line, if its time is known. One without has that of
        // the read, and is passed over.
        let paused = last.is_some_and(|last| m.timestamp_ms - last > PAUSE_MS);
        // So does the first of a day.
        let new_day = || {
            let latest = starts.iter().copied().flatten().max();
            let days = timeline_days(&[latest, Some(m.timestamp_ms)], now);
            days[1].is_some_and(|day| day.starts)
        };
        if !continues && m.time_line_ms.is_none() && (paused || new_day()) {
            continue;
        }
        if !continues {
            starts.push(Some(m.timestamp_ms));
        }
        last = Some(m.timestamp_ms);
    }
    let sent = now.timestamp_millis();
    if last.is_some_and(|last| sent - last > PAUSE_MS) {
        return true;
    }
    let first = starts.is_empty();
    starts.push(Some(sent));
    let day = timeline_days(&starts, now).pop().flatten();
    day.is_some_and(|day| day.starts) && !(first && older)
}

const YEAR_2000_MS: i64 = 946_684_800_000;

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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shared_cases::{Case, cases, file, str_at, verdict};

    /// Every message of the core's cases, as one sent or written then after the
    /// messages above it.
    #[test]
    fn the_cores_shared_cases_for_the_next_message() {
        const FILE: &str = "transcript/time_lines.json";
        let at = |text: &str| {
            let naive = chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S").unwrap();
            Local.from_local_datetime(&naive).earliest().unwrap()
        };
        let now = at(file(FILE)["now"].as_str().unwrap());
        let run = |case: &Case| {
            let f = case.take(&["messages", "expected", "now"]);
            let read = str_at(f, "now").map_or(now, at);
            let expected: Vec<String> = serde_json::from_value(f["expected"].clone()).unwrap();
            let mut before: Vec<ChatMessageDto> = vec![];
            for m in f["messages"].as_array().unwrap() {
                let m = m.as_object().unwrap();
                let id = str_at(m, "id").unwrap();
                let time = str_at(m, "at").map(at);
                let line = expected.iter().any(|e| e == id);
                let written = str_at(m, "serverWritten");
                let answer = m["role"] == "assistant";
                if let Some(time) = time.filter(|_| written.is_none())
                    && next_has_line(&before, false, answer, &time) != line
                {
                    return Err(format!("{id}: the core says {line}"));
                }
                // As the wire has it: one without a time has the read's.
                let ms = time.unwrap_or(read).timestamp_millis();
                let message = serde_json::json!({
                    "id": id, "role": m["role"], "content": "High water",
                    "timestampMs": ms, "timeLineMs": line.then_some(ms), "serverWritten": written,
                });
                before.push(serde_json::from_value(message).unwrap());
            }
            Ok(())
        };
        let results = cases(FILE)
            .iter()
            .map(|c| (c.name.clone(), run(c)))
            .collect();
        let not_on_the_wire = "the protocol does not say it";
        verdict(
            FILE,
            results,
            &[(
                "the pause counts from when the answer ended",
                not_on_the_wire,
            )],
        );
    }
}

//! A date or date-time field of an MCP server's form, between the date
//! picker and the wire: the core's rule (`openwebui_elicitation.dart`),
//! copied because the field follows the picker at once, and held to it by
//! the shared cases (`transcript/elicitation_draft.json`).
//!
//! A date goes as `YYYY-MM-DD`, a date-time as RFC 3339 with the
//! computer's offset (`Z` at zero) and its seconds `00`, as the picker
//! shows minutes. A server's default the picker can't show is drawn, and
//! sent, as written.

use std::rc::Rc;

use chrono::{DateTime, NaiveDate, Offset as _, TimeZone};
use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::Button;
use conduit_protocol::{ChatElicitationFieldDto, ChatElicitationFieldKind, ChatElicitationFormat};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, Window, div, px};

use crate::l10n::L10n;
use crate::shell::date_picker::{PickerMode, WallClock, moment_in, wall_at};
use crate::views::calendar::format;

/// What a date field's buttons do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DateAct {
    /// Pick its day or its time of day; Add picks the first day.
    Pick(PickerMode),
    /// Let it go, as if never set.
    Clear,
}

/// A date field's button was pressed.
pub type OnDate = Rc<dyn Fn(String, DateAct, &mut Window, &mut App)>;

/// Whether `field` is filled in with the date picker.
pub fn is_date(field: &ChatElicitationFieldDto) -> bool {
    field.kind == ChatElicitationFieldKind::Text
        && matches!(
            field.format,
            ChatElicitationFormat::Date | ChatElicitationFormat::DateTime
        )
}

/// Four-digit years, as the wire takes them.
fn in_range(wall: WallClock) -> Option<WallClock> {
    (1..=9999).contains(&wall.year).then_some(wall)
}

/// What the field sends for `wall`, picked in `zone`.
pub fn wire<Tz: TimeZone>(
    wall: WallClock,
    format: ChatElicitationFormat,
    zone: &Tz,
) -> Option<String> {
    let day = |w: WallClock| format!("{:04}-{:02}-{:02}", w.year, w.month, w.day);
    let wall = in_range(wall)?;
    match format {
        ChatElicitationFormat::Date => Some(day(wall)),
        ChatElicitationFormat::DateTime => {
            let at = moment_in(zone, wall)?;
            // An hour a clock change skips is the one after it.
            let wall = wall_at(&at);
            let offset = at.offset().fix().local_minus_utc() / 60;
            let zone = match offset {
                0 => "Z".to_string(),
                _ => format!(
                    "{}{:02}:{:02}",
                    if offset < 0 { '-' } else { '+' },
                    offset.abs() / 60,
                    offset.abs() % 60
                ),
            };
            Some(format!(
                "{}T{:02}:{:02}:00{zone}",
                day(wall),
                wall.hour,
                wall.minute
            ))
        }
        _ => None,
    }
}

/// What the picker shows in `zone` for `text`; none when the core's check
/// would refuse it.
pub fn shown<Tz: TimeZone>(
    text: &str,
    format: ChatElicitationFormat,
    zone: &Tz,
) -> Option<WallClock> {
    let b = text.as_bytes();
    let dated = b.len() >= 10
        && b[..10].iter().enumerate().all(|(i, c)| match i {
            4 | 7 => *c == b'-',
            _ => c.is_ascii_digit(),
        });
    if !dated {
        return None;
    }
    match format {
        ChatElicitationFormat::Date => {
            use chrono::Datelike as _;
            let day = NaiveDate::parse_from_str(text, "%Y-%m-%d").ok()?;
            in_range(WallClock {
                year: day.year(),
                month: day.month(),
                day: day.day(),
                // Midnight is skipped where a clock changes at it.
                hour: 12,
                minute: 0,
            })
        }
        // chrono also reads a space for the T, and a leap second.
        ChatElicitationFormat::DateTime
            if matches!(b.get(10), Some(b'T' | b't')) && b.get(17) != Some(&b'6') =>
        {
            let at = DateTime::parse_from_rfc3339(text).ok()?;
            in_range(wall_at(&at.with_timezone(zone)))
        }
        _ => None,
    }
}

/// The field itself: its day (and time) as buttons that open the picker,
/// with Clear; Add while it holds none; a default the picker can't show as
/// words, with Clear.
pub fn row(
    id: String,
    field: &ChatElicitationFieldDto,
    text: Option<&str>,
    on_date: Option<OnDate>,
    l10n: &L10n,
    cx: &App,
) -> AnyElement {
    let button = |part: &str, label: String, act: DateAct| {
        let name = field.name.clone();
        let button = Button::new(ElementId::Name(format!("{id}-{part}").into()), label)
            .disabled(on_date.is_none());
        match on_date.clone() {
            Some(on_date) => button.on_click(Rc::new(move |_, window, cx| {
                on_date(name.clone(), act, window, cx)
            })),
            None => button,
        }
    };
    let day = DateAct::Pick(PickerMode::Date);
    let mut parts: Vec<AnyElement> = Vec::new();
    match text {
        // Add and the day share an id, so the keyboard stays on it.
        None => parts.push(button("day", l10n.desktop_add(), day).into_any_element()),
        Some(text) => {
            match shown(text, field.format, &chrono::Local).map(format::wall_of) {
                Some(wall) => {
                    parts.push(
                        button("day", format::full_day(&wall, l10n), day)
                            .icon(IconName::Calendar)
                            .into_any_element(),
                    );
                    if field.format == ChatElicitationFormat::DateTime {
                        parts.push(
                            button(
                                "time",
                                format::time(&wall, l10n),
                                DateAct::Pick(PickerMode::Time),
                            )
                            .icon(IconName::Clock)
                            .into_any_element(),
                        );
                    }
                }
                None => {
                    let t = cx.conduit();
                    parts.push(
                        super::words(text, t.metrics.control, t.roles.text).into_any_element(),
                    );
                }
            }
            parts.push(
                button("clear", l10n.clear(), DateAct::Clear)
                    .ghost()
                    .into_any_element(),
            );
        }
    }
    div()
        .id(ElementId::Name(id.clone().into()))
        .role(Role::Group)
        .aria_label(SharedString::from(field.title.clone()))
        .flex()
        .flex_wrap()
        .items_center()
        .gap(px(8.))
        .children(parts)
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use chrono::{FixedOffset, NaiveDateTime};
    use serde_json::Value;

    use super::*;
    use crate::shared_cases::{cases_at, verdict};

    const FILE: &str = "transcript/elicitation_draft.json";

    fn format_of(value: &Value) -> ChatElicitationFormat {
        serde_json::from_value(value.clone()).unwrap()
    }

    fn zone_of(value: &Value) -> FixedOffset {
        FixedOffset::east_opt(value.as_i64().unwrap() as i32 * 60).unwrap()
    }

    fn check(got: Option<String>, want: &Value) -> Result<(), String> {
        (got.as_deref() == want.as_str())
            .then_some(())
            .ok_or_else(|| format!("{got:?}, not {want}"))
    }

    #[test]
    fn what_the_picker_writes_is_the_shared_cases() {
        let results = cases_at(FILE, "dates")
            .iter()
            .map(|case| {
                let c = case.take(&["format", "shown", "offsetMinutes", "sent"]);
                let zone = zone_of(&c["offsetMinutes"]);
                let shown = NaiveDateTime::parse_from_str(
                    c["shown"].as_str().unwrap(),
                    "%Y-%m-%dT%H:%M:%S",
                )
                .unwrap();
                let wall = wall_at(&zone.from_local_datetime(&shown).unwrap());
                let got = wire(wall, format_of(&c["format"]), &zone);
                (case.name.clone(), check(got, &c["sent"]))
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    #[test]
    fn what_the_picker_shows_for_a_default_is_the_shared_cases() {
        let results = cases_at(FILE, "defaults")
            .iter()
            .map(|case| {
                let c = case.take(&["format", "text", "offsetMinutes", "shows"]);
                let format = format_of(&c["format"]);
                let zone = zone_of(&c["offsetMinutes"]);
                let got = shown(c["text"].as_str().unwrap(), format, &zone).map(|w| {
                    let day = format!("{:04}-{:02}-{:02}", w.year, w.month, w.day);
                    match format {
                        ChatElicitationFormat::Date => day,
                        _ => format!("{day}T{:02}:{:02}", w.hour, w.minute),
                    }
                });
                (case.name.clone(), check(got, &c["shows"]))
            })
            .collect();
        verdict(FILE, results, &[]);
    }
}

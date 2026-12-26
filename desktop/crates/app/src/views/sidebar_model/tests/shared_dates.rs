//! The dates of the sidebar's rows and sections, against the core's shared
//! cases.

use serde_json::json;

use super::*;
use crate::shared_cases::{cases, same, str_at, verdict};

/// The core's shared cases (`sidebar_date_sections.json`, the core's
/// `sidebarDateSections`): the date sections of Recent. Their times are
/// wall-clock ones, read as UTC: every day has 24 hours here.
#[test]
fn the_core_shared_date_section_cases() {
    let results = cases("sidebar_date_sections.json")
        .iter()
        .map(|case| {
            let f = case.take(&["now", "chats", "expected"]);
            let chats = f["chats"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| {
                    let c = c.as_object().unwrap();
                    dated(
                        str_at(c, "id").unwrap(),
                        wall(str_at(c, "updatedAt").unwrap()),
                    )
                })
                .collect();
            let now = wall(str_at(f, "now").unwrap());
            let got: Vec<_> = build_sidebar(&list(chats, vec![]), &now)
                .recent
                .iter()
                .map(|(section, chats)| {
                    let section = match section {
                        DateBucket::Today => "today".to_string(),
                        DateBucket::Yesterday => "yesterday".into(),
                        DateBucket::Previous7Days => "previous7Days".into(),
                        DateBucket::Previous30Days => "previous30Days".into(),
                        DateBucket::Month { year, month } => format!("{year}-{month:02}"),
                    };
                    let ids: Vec<_> = chats.iter().map(|c| c.id.clone()).collect();
                    json!({ "section": section, "chats": ids })
                })
                .collect();
            (case.name.clone(), same(json!(got), f["expected"].clone()))
        })
        .collect();
    verdict("sidebar_date_sections.json", results, &[]);
}

/// A shared case's wall-clock time.
fn wall(s: &str) -> DateTime<Utc> {
    Utc.from_utc_datetime(&chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S").unwrap())
}

/// The core's shared cases (`hermes_room_activity.json`): how a Hermes
/// room's row dates its last activity, which the desktop's room row
/// takes from [`room_stamp_for`] (`dates::room_stamp`).
#[test]
fn the_core_shared_room_activity_cases() {
    let results = cases("hermes_room_activity.json")
        .iter()
        .map(|case| {
            let f = case.take(&["now", "at", "kind"]);
            let now = wall(str_at(f, "now").unwrap());
            let at = wall(str_at(f, "at").unwrap()).timestamp_millis();
            let kind = match room_stamp_for(at, &now) {
                Stamp::Time => "time",
                Stamp::Yesterday => "yesterday",
                Stamp::Weekday(_) => "weekday",
                Stamp::Date => "date",
            };
            (case.name.clone(), same(kind, str_at(f, "kind").unwrap()))
        })
        .collect();
    verdict("hermes_room_activity.json", results, &[]);
}

/// A chat keeps its weekday through the whole sixth day back, by the core's
/// rule for chats; a room only while less than six whole days have passed.
#[test]
fn a_room_and_a_chat_part_at_six_whole_days() {
    let now = wall("2026-11-11T12:00:00");
    let stamps = |s| {
        let ms = wall(s).timestamp_millis();
        (stamp_for(ms, &now), room_stamp_for(ms, &now))
    };
    let thursday = Stamp::Weekday(Weekday::Thu);
    assert_eq!(stamps("2026-11-05T12:00:00"), (thursday, thursday));
    assert_eq!(stamps("2026-11-05T00:00:00"), (thursday, Stamp::Date));
    assert_eq!(stamps("2026-11-04T23:59:00"), (Stamp::Date, Stamp::Date));
}

/// A zone whose clocks go from midnight to 01:00 on 8 March 2026 (UTC
/// before, an hour ahead after): that day has no midnight.
#[derive(Clone, Copy, Debug)]
struct NoMidnight;

impl NoMidnight {
    fn offset(ahead: bool) -> chrono::FixedOffset {
        chrono::FixedOffset::east_opt(if ahead { 3600 } else { 0 }).unwrap()
    }
}

impl TimeZone for NoMidnight {
    type Offset = chrono::FixedOffset;

    fn from_offset(_: &chrono::FixedOffset) -> Self {
        NoMidnight
    }

    fn offset_from_local_date(&self, d: &NaiveDate) -> chrono::LocalResult<chrono::FixedOffset> {
        self.offset_from_local_datetime(&d.and_hms_opt(12, 0, 0).unwrap())
    }

    fn offset_from_local_datetime(
        &self,
        local: &chrono::NaiveDateTime,
    ) -> chrono::LocalResult<chrono::FixedOffset> {
        let change = wall("2026-03-08T00:00:00").naive_utc();
        if *local < change {
            chrono::LocalResult::Single(Self::offset(false))
        } else if *local < change + Duration::hours(1) {
            chrono::LocalResult::None
        } else {
            chrono::LocalResult::Single(Self::offset(true))
        }
    }

    fn offset_from_utc_date(&self, d: &NaiveDate) -> chrono::FixedOffset {
        self.offset_from_utc_datetime(&d.and_hms_opt(0, 0, 0).unwrap())
    }

    fn offset_from_utc_datetime(&self, utc: &chrono::NaiveDateTime) -> chrono::FixedOffset {
        Self::offset(*utc >= wall("2026-03-08T00:00:00").naive_utc())
    }
}

/// A day without a midnight begins at its first moment, 01:00.
#[test]
fn a_room_is_dated_on_a_day_without_a_midnight() {
    let now = NoMidnight.with_ymd_and_hms(2026, 3, 8, 12, 0, 0).unwrap();
    let at = |h, m| {
        NoMidnight
            .with_ymd_and_hms(2026, 3, 2, h, m, 0)
            .unwrap()
            .timestamp_millis()
    };
    assert_eq!(room_stamp_for(at(0, 0), &now), Stamp::Date);
    assert_eq!(room_stamp_for(at(0, 1), &now), Stamp::Weekday(Weekday::Mon));
}

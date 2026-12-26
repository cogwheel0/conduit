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
/// takes from [`stamp_for`] (`dates::stamp`).
#[test]
fn the_core_shared_room_activity_cases() {
    let results = cases("hermes_room_activity.json")
        .iter()
        .map(|case| {
            let f = case.take(&["now", "at", "kind"]);
            let now = wall(str_at(f, "now").unwrap());
            let at = wall(str_at(f, "at").unwrap()).timestamp_millis();
            let kind = match stamp_for(at, &now) {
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

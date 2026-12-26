//! A Group Chat's rows: its messages with a label between two days, and the
//! quiet lines between them (who a message went to, what stopped a bot).

use chrono::{DateTime, TimeZone};

use super::*;
use crate::views::timeline_days::timeline_days;

/// The timeline's rows for `items`, each day under its label. A line about who
/// a message went to has no time of its own: it is in that message's day.
pub(super) fn item_rows<Tz: TimeZone>(items: &[HermesRoomItemDto], now: &DateTime<Tz>) -> Vec<Row> {
    let times: Vec<Option<i64>> = items.iter().map(|i| i.created_at_ms).collect();
    let mut rows = Vec::with_capacity(items.len() + 4);
    for (item, place) in items.iter().zip(timeline_days(&times, now)) {
        let mut item = item.clone();
        if let Some(place) = place.filter(|p| p.starts) {
            rows.push(Row::Day(place.day));
            // The label stands between it and the message before.
            item.continued = false;
        }
        rows.push(Row::Item(item));
    }
    rows
}

pub(super) fn quiet_line(
    key: &str,
    text: String,
    italic: bool,
    leading: Option<AnyElement>,
    color: gpui_kit::Hsla,
    t: &ConduitTheme,
) -> AnyElement {
    div()
        .id(ElementId::Name(format!("hermes-room-line-{key}").into()))
        .role(Role::Status)
        .aria_label(SharedString::from(text.clone()))
        .w_full()
        .py(px(6.))
        .flex()
        .justify_center()
        .items_center()
        .gap(px(6.))
        .children(leading)
        .child(
            div()
                .max_w(px(560.))
                .text_center()
                .text_size(px(t.metrics.small))
                .text_color(color)
                .when(italic, |d| d.italic())
                .child(SharedString::from(text)),
        )
        .into_any_element()
}

pub(super) fn notice_label(kind: Option<HermesRoomNoticeKind>, l: &L10n) -> String {
    match kind {
        Some(HermesRoomNoticeKind::TurnFailed) => l.hermes_room_turn_failed(),
        Some(HermesRoomNoticeKind::TurnCancelled) => l.hermes_room_turn_cancelled(),
        Some(HermesRoomNoticeKind::TurnDeferred) => l.hermes_room_turn_deferred(),
        Some(HermesRoomNoticeKind::MemberUnavailable) => l.hermes_room_member_unavailable(),
        Some(HermesRoomNoticeKind::Stopped) => l.hermes_room_stopped(),
        Some(HermesRoomNoticeKind::Disbanded) => l.hermes_room_disbanded(),
        Some(HermesRoomNoticeKind::AuthorityLost) => l.hermes_room_authority_lost(),
        _ => l.hermes_room_work_limit(),
    }
}

pub(super) fn route_text(item: &HermesRoomItemDto, l: &L10n) -> String {
    let names = item.names.join(", ");
    let lead = item.lead.clone().unwrap_or_default();
    match item.route {
        Some(HermesRoomRouteKind::RoutedTo) => l.hermes_room_routed_to(&names),
        Some(HermesRoomRouteKind::RoutedEveryone) => l.hermes_room_routed_everyone(),
        Some(HermesRoomRouteKind::RoutedFallback) => l.hermes_room_routed_fallback(),
        Some(HermesRoomRouteKind::Assigned) => l.hermes_room_assigned(&lead, &names),
        Some(HermesRoomRouteKind::LeadTaking) => l.hermes_room_lead_taking(&lead),
        Some(HermesRoomRouteKind::Continued) => l.hermes_room_continued(),
        _ => l.hermes_room_handoff(&lead, &names),
    }
}

#[cfg(test)]
mod tests {
    use chrono::Local;

    use super::*;

    #[test]
    fn a_label_stands_between_messages_of_two_days() {
        let at = |day, hour| {
            Local
                .with_ymd_and_hms(2026, 11, day, hour, 0, 0)
                .unwrap()
                .timestamp_millis()
        };
        let item = |key: &str, ms: Option<i64>, continued: bool| -> HermesRoomItemDto {
            serde_json::from_value(serde_json::json!({
                "kind": if ms.is_some() { "message" } else { "route" },
                "key": key, "seq": 1, "continued": continued, "createdAtMs": ms,
            }))
            .unwrap()
        };
        let items = [
            item("a", Some(at(6, 22)), false),
            item("b", Some(at(6, 23)), true),
            item("to-fern", None, false),
            item("c", Some(at(8, 9)), true),
        ];
        let now = Local.with_ymd_and_hms(2026, 11, 8, 12, 0, 0).unwrap();
        let rows = item_rows(&items, &now);
        let keys: Vec<String> = rows.iter().map(Row::key).collect();
        assert_eq!(
            keys,
            ["day-2026-11-06", "a", "b", "to-fern", "day-2026-11-08", "c"]
        );
        let continued: Vec<bool> = rows
            .iter()
            .filter_map(|r| match r {
                Row::Item(i) => Some(i.continued),
                _ => None,
            })
            .collect();
        assert_eq!(continued, [false, true, false, false]);
    }
}

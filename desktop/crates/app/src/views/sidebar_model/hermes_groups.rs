//! Hermes's Bots and Rooms, above its conversations.

use super::*;

/// Hermes's Bots and Rooms groups: each under its heading (with its
/// count), its rows while it is open. Bots only on a gateway with Bot Mode;
/// Rooms where Hermes hosts Group Chats and there are rooms or one can be
/// made (its heading then carries New Room). One that could not be read says
/// so above the rows still known, closed too, unless the conversations' message speaks
/// for all of them.
pub(super) fn hermes_groups(lists: &AreaLists) -> Vec<SidebarItem> {
    let mut out = vec![];
    let tells = !lists.failed.contains(&Area::Hermes) && !lists.hermes_signed_out;
    let mut group = |group, count, can_create, failed: Option<AreaHint>, rows: Vec<AreaRow>| {
        let expanded = !lists.closed(HermesGroup::key(group));
        out.push(SidebarItem::HermesGroup {
            group,
            count,
            expanded,
            can_create,
        });
        out.extend(failed.map(|hint| SidebarItem::AreaHint {
            area: Area::Hermes,
            hint,
        }));
        if expanded {
            out.extend(rows.into_iter().map(SidebarItem::AreaRow));
        }
    };
    let failed = (lists.bots_failed && tells).then_some(AreaHint::BotsFailed);
    if !lists.bots.is_empty() || failed.is_some() {
        let rows = lists.bots.iter().map(|bot| AreaRow {
            title: bot.title.clone(),
            updated_at_ms: bot.last_active_ms,
            bot: Some(Box::new(bot.clone())),
            ..AreaRow::of(AreaItem::HermesBot(bot.name.clone()))
        });
        group(
            HermesGroup::Bots,
            lists.bots.len(),
            false,
            failed,
            rows.collect(),
        );
    }
    let failed = (lists.rooms_failed && tells).then_some(AreaHint::RoomsFailed);
    let rooms = lists.rooms.filter(|r| r.available);
    if rooms.is_some() || failed.is_some() {
        let known = rooms.map_or(&[][..], |r| &r.rooms);
        let rows = known.iter().map(|room| AreaRow {
            title: room.name.clone(),
            updated_at_ms: room.updated_at_ms,
            room: Some(Box::new(room.clone())),
            ..AreaRow::of(AreaItem::HermesRoom(room.id.clone()))
        });
        let can_create = rooms.is_some_and(|r| r.can_create);
        group(
            HermesGroup::Rooms,
            known.len(),
            can_create,
            failed,
            rows.collect(),
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(lists: &AreaLists) -> Vec<String> {
        area_rows(Area::Hermes, lists, false, &chrono::Utc::now())
            .iter()
            .map(|row| match row {
                SidebarItem::HermesGroup { group, .. } => format!("[{group:?}]"),
                SidebarItem::AreaHint { hint, .. } => format!("{hint:?}"),
                SidebarItem::AreaRow(row) => row.title.clone(),
                _ => "-".into(),
            })
            .filter(|row| row != "-")
            .collect()
    }

    /// Each list that could not be read says so above the rows it had;
    /// with the conversations gone too, theirs is the only message.
    #[test]
    fn a_list_that_failed_says_so_above_the_rows_it_had() {
        let bots: Vec<HermesBotDto> = serde_json::from_value(serde_json::json!([
            {"name": "scout", "title": "Scout"}
        ]))
        .unwrap();
        let rooms: HermesRooms = serde_json::from_value(serde_json::json!({
            "available": true, "failed": true,
            "rooms": [{"id": "r1", "name": "Daily standup"}]
        }))
        .unwrap();
        let hermes: HermesSessions = serde_json::from_value(serde_json::json!({
            "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}]
        }))
        .unwrap();
        let known = AreaLists {
            hermes: Some(&hermes),
            bots: &bots,
            rooms: Some(&rooms),
            bots_failed: true,
            rooms_failed: true,
            ..Default::default()
        };
        assert_eq!(
            shown(&known),
            [
                "[Bots]",
                "BotsFailed",
                "Scout",
                "[Rooms]",
                "RoomsFailed",
                "Daily standup",
                "[Conversations]",
                "Tide tables"
            ]
        );
        assert_eq!(
            shown(&AreaLists {
                failed: &[Area::Hermes],
                ..known
            }),
            [
                "[Bots]",
                "Scout",
                "[Rooms]",
                "Daily standup",
                "Failed",
                "[Conversations]",
                "Tide tables"
            ]
        );
        // Above the pinned too, and with Conversations closed: it speaks for
        // the bots and rooms, so it must not be out of sight.
        let pinned: HermesSessions = serde_json::from_value(serde_json::json!({
            "sessions": [
                {"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables", "pinned": true}
            ]
        }))
        .unwrap();
        let closed = [HermesGroup::Conversations.key().to_string()].into();
        assert_eq!(
            shown(&AreaLists {
                hermes: Some(&pinned),
                failed: &[Area::Hermes],
                collapsed: Some(&closed),
                ..Default::default()
            }),
            ["Failed", "Tide tables", "[Conversations]"]
        );
        // A closed group says it too: its rows are all that closing hides.
        let closed = [HermesGroup::Bots, HermesGroup::Rooms]
            .map(|group| group.key().to_string())
            .into();
        assert_eq!(
            shown(&AreaLists {
                collapsed: Some(&closed),
                ..known
            })[..4],
            ["[Bots]", "BotsFailed", "[Rooms]", "RoomsFailed"]
        );
        // Never read: the headings alone carry the message.
        let unread = AreaLists {
            hermes: Some(&hermes),
            bots_failed: true,
            rooms_failed: true,
            ..Default::default()
        };
        assert_eq!(
            shown(&unread)[..4],
            ["[Bots]", "BotsFailed", "[Rooms]", "RoomsFailed"]
        );
        // None there, none missing.
        let none = AreaLists {
            hermes: Some(&hermes),
            ..Default::default()
        };
        assert_eq!(shown(&none), ["[Conversations]", "Tide tables"]);
    }
}

//! Hermes's conversations that aren't pinned: under the dates the chats use, or
//! by project.

use conduit_protocol::HermesProjectGroupDto;

use super::*;
use crate::stores::sections::project_key;

/// A project's heading in Hermes's list.
#[derive(Clone, Debug, PartialEq)]
pub struct HermesProjectHead {
    /// Hermes's id; `None` heads the conversations in no project.
    pub id: Option<String>,
    /// Its name; empty for the conversations in none.
    pub name: String,
    /// `#rrggbb`, where somebody chose one.
    pub color: Option<String>,
    /// How many conversations are under it.
    pub count: usize,
    pub expanded: bool,
}

/// `recent` (newest first) by project where `hermes` groups them, else by date.
pub(super) fn rows<Tz: TimeZone>(
    lists: &AreaLists,
    hermes: &HermesSessions,
    recent: &[&HermesSessionDto],
    session: impl Fn(&HermesSessionDto) -> AreaRow,
    now: &DateTime<Tz>,
) -> Vec<SidebarItem> {
    if let Some(projects) = &hermes.projects {
        return by_project(projects, recent, lists.closed_projects, session);
    }
    let mut out = vec![];
    for (bucket, sessions) in hermes_dated(recent, now) {
        let section = Section::HermesDate(bucket);
        let shown = !lists.closed(&section.key());
        out.push(SidebarItem::Header(section, None));
        if shown {
            out.extend(sessions.iter().map(|s| SidebarItem::AreaRow(session(s))));
        }
    }
    out
}

/// `recent` under `projects`, in the order they come in. One in none of them
/// stands above them all: nobody knows yet where it belongs.
fn by_project(
    projects: &[HermesProjectGroupDto],
    recent: &[&HermesSessionDto],
    closed: Option<&BTreeSet<String>>,
    session: impl Fn(&HermesSessionDto) -> AreaRow,
) -> Vec<SidebarItem> {
    let row = |s: &HermesSessionDto| SidebarItem::AreaRow(session(s));
    let held: HashMap<&str, &HermesSessionDto> =
        recent.iter().map(|&s| (s.id.as_str(), s)).collect();
    let placed: HashSet<&str> = projects
        .iter()
        .flat_map(|p| p.session_ids.iter().map(String::as_str))
        .collect();
    let mut out: Vec<SidebarItem> = recent
        .iter()
        .filter(|s| !placed.contains(s.id.as_str()))
        .map(|&s| row(s))
        .collect();
    for project in projects {
        let sessions: Vec<&HermesSessionDto> = project
            .session_ids
            .iter()
            .filter_map(|id| held.get(id.as_str()).copied())
            .collect();
        if sessions.is_empty() {
            continue;
        }
        let key = project_key(project.id.as_deref());
        let expanded = !closed.is_some_and(|c| c.contains(&key));
        out.push(SidebarItem::HermesProject(HermesProjectHead {
            id: project.id.clone(),
            name: project.name.clone(),
            color: project.color.clone(),
            count: sessions.len(),
            expanded,
        }));
        if expanded {
            out.extend(sessions.into_iter().map(&row));
        }
    }
    out
}

/// `sessions` (newest first) under the dates the chats use
/// ([`bucket_for`]), newest section first. A session with no time takes the
/// section of the one before it (the first, Today): the gateway's order
/// stands, and no date is made up for it.
pub fn hermes_dated<'a, Tz: TimeZone>(
    sessions: &[&'a HermesSessionDto],
    now: &DateTime<Tz>,
) -> Vec<(DateBucket, Vec<&'a HermesSessionDto>)> {
    let mut out: Vec<(DateBucket, Vec<&HermesSessionDto>)> = vec![];
    let mut last = DateBucket::Today;
    for &s in sessions {
        let bucket = s.updated_at_ms.map_or(last, |ms| bucket_for(ms, now));
        last = bucket;
        match out.iter_mut().find(|(b, _)| *b == bucket) {
            Some((_, list)) => list.push(s),
            None => out.push((bucket, vec![s])),
        }
    }
    out.sort_by_key(|(b, _)| b.order());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(hermes: &HermesSessions, closed: Option<&BTreeSet<String>>) -> Vec<String> {
        let lists = AreaLists {
            hermes: Some(hermes),
            closed_projects: closed,
            ..Default::default()
        };
        area_rows(Area::Hermes, &lists, false, &chrono::Utc::now())
            .iter()
            .map(|row| match row {
                SidebarItem::HermesProject(p) => format!(
                    "{}{} {}",
                    if p.expanded { "v" } else { ">" },
                    if p.id.is_some() {
                        p.name.as_str()
                    } else {
                        "(none)"
                    },
                    p.count
                ),
                SidebarItem::HermesGroup { group, .. } => format!("[{group:?}]"),
                SidebarItem::Header(section, _) => format!("<{section:?}>"),
                SidebarItem::AreaHint { hint, .. } => format!("{hint:?}"),
                SidebarItem::AreaRow(row) => row.title.clone(),
                other => format!("{other:?}"),
            })
            .collect()
    }

    fn sessions(more: serde_json::Value) -> HermesSessions {
        let now = chrono::Utc::now().timestamp_millis();
        let session = |id: &str, pinned: bool| {
            serde_json::json!({
                "id": id, "chatId": format!("local:hermes_{id}"), "title": id,
                "pinned": pinned, "updatedAtMs": now,
            })
        };
        let mut all = serde_json::json!({"sessions": [
            session("plan", true), session("new", false), session("lens", false),
            session("tide", false), session("stairs", false), session("soup", false),
        ]});
        all.as_object_mut()
            .unwrap()
            .extend(more.as_object().unwrap().clone());
        serde_json::from_value(all).unwrap()
    }

    #[test]
    fn projects_take_the_place_of_the_dates() {
        let hermes = sessions(serde_json::json!({"projects": [
            {"id": "p_light", "name": "Lighthouse", "sessionIds": ["lens", "stairs", "gone"]},
            {"id": "p_empty", "name": "Empty", "sessionIds": ["gone too"]},
            {"id": "p_tide", "name": "Tides", "sessionIds": ["tide"]},
            {"sessionIds": ["soup"]},
        ]}));
        assert_eq!(
            shown(&hermes, None),
            [
                "<HermesPinned>",
                "plan",
                "[Conversations]",
                "new",
                "vLighthouse 2",
                "lens",
                "stairs",
                "vTides 1",
                "tide",
                "v(none) 1",
                "soup"
            ]
        );
        let closed = [project_key(Some("p_light")), project_key(None)].into();
        assert_eq!(
            shown(&hermes, Some(&closed))[3..],
            ["new", ">Lighthouse 2", "vTides 1", "tide", ">(none) 1"]
        );
    }

    #[test]
    fn a_hermes_too_old_for_projects_says_so_above_the_dates() {
        let hermes = sessions(serde_json::json!({"projectsTooOld": true}));
        assert_eq!(
            shown(&hermes, None)[2..],
            [
                "[Conversations]",
                "ProjectsTooOld",
                "<HermesDate(Today)>",
                "new",
                "lens",
                "tide",
                "stairs",
                "soup"
            ]
        );
    }
}

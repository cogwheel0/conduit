//! The Scheduled Agents row: whether it shows, and the line under its name.

use gpui_kit::{App, Context, SharedString};

use super::SidebarView;
use crate::l10n::L10n;
use crate::stores::hermes_admin::{HermesAdminStore, Loaded};

/// Whether the sidebar lists Hermes's Scheduled Agents: the connection
/// in use is reachable for jobs (as far as its status says; until it is
/// read, as long as one is in use).
pub(super) fn hermes_jobs_shown(admin: &HermesAdminStore) -> bool {
    if admin.active().is_none() || !admin.connections.as_ref().is_some_and(|l| l.enabled) {
        return false;
    }
    admin
        .status
        .as_ref()
        .and_then(Loaded::ready)
        .is_none_or(|s| s.capabilities.jobs || !s.reachable)
}

/// What the row says under its name (the core's `hermesSchedulesSummary`,
/// held to `hermes_schedules_summary.json`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Summary {
    Loading,
    Unavailable,
    None,
    Active { active: usize, total: usize },
}

impl Summary {
    /// A list once read says what it holds, whatever a later read came to:
    /// but not once it isn't known whose it is, and that can't be read.
    fn of(admin: &HermesAdminStore) -> Self {
        if !admin.in_use_known() && admin.connections_failed() {
            return Self::Unavailable;
        }
        let jobs = match &admin.jobs {
            None | Some(Loaded::Loading) => return Self::Loading,
            Some(Loaded::Failed(_)) => return Self::Unavailable,
            Some(Loaded::Ready(jobs)) => &jobs.jobs,
        };
        if jobs.is_empty() {
            return Self::None;
        }
        Self::Active {
            active: jobs.iter().filter(|j| j.enabled).count(),
            total: jobs.len(),
        }
    }

    fn words(self, l: &L10n) -> String {
        match self {
            Self::Loading => l.hermes_schedules_loading(),
            Self::Unavailable => l.hermes_schedules_unavailable(),
            Self::None => l.hermes_no_schedules_yet(),
            Self::Active { active, total } => {
                l.hermes_schedules_summary(active as i64, total as i64)
            }
        }
    }
}

impl SidebarView {
    /// The line under Scheduled Agents. The first draw for a connection
    /// reads its schedules; the store reads them again as Hermes changes.
    pub(super) fn schedules_line(&self, l: &L10n, cx: &mut Context<Self>) -> SharedString {
        let (summary, unread) = {
            let admin = self.stores.hermes_admin.read(cx);
            (Summary::of(admin), admin.jobs.is_none())
        };
        if unread {
            let store = self.stores.hermes_admin.clone();
            cx.defer(move |cx: &mut App| {
                store.update(cx, |a, cx| {
                    if a.jobs.is_none() {
                        a.refresh_jobs(cx);
                    }
                })
            });
        }
        summary.words(l).into()
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};
    use serde_json::{Value, json};

    use super::*;
    use crate::shared_cases::{bool_at, cases, same, str_at, verdict};

    #[gpui_kit::test]
    fn the_core_shared_schedules_cases(cx: &mut TestAppContext) {
        const FILE: &str = "hermes_schedules_summary.json";
        let store = cx.new(|_| HermesAdminStore::default());
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&[
                    "offered", "jobs", "failed", "shown", "kind", "active", "total",
                ]);
                let got = store.update(cx, |s, _| {
                    s.connections = Some(
                        serde_json::from_value(json!({
                            "enabled": true, "activeId": "shed",
                            "connections": [{"id": "shed", "name": "Shed", "active": true}],
                        }))
                        .unwrap(),
                    );
                    s.status = f["offered"].as_bool().map(|jobs| {
                        Loaded::Ready(
                            serde_json::from_value(json!({
                                "configured": true, "reachable": true,
                                "capabilities": {"jobs": jobs},
                            }))
                            .unwrap(),
                        )
                    });
                    let failed = bool_at(f, "failed", false);
                    s.jobs = match f["jobs"].as_array() {
                        // A failed read keeps the list it had.
                        Some(on) => Some(Loaded::Ready(
                            serde_json::from_value(json!({"jobs": on.iter().enumerate()
                                .map(|(i, on)| json!({"id": format!("j{i}"), "name": "Watering",
                                    "enabled": on}))
                                .collect::<Vec<Value>>()}))
                            .unwrap(),
                        )),
                        None if failed => Some(Loaded::Failed("down".into())),
                        None => None,
                    };
                    (hermes_jobs_shown(s), Summary::of(s))
                });
                let count = |key: &str| f[key].as_u64().unwrap() as usize;
                let want = match str_at(f, "kind").unwrap() {
                    "loading" => Summary::Loading,
                    "unavailable" => Summary::Unavailable,
                    "none" => Summary::None,
                    _ => Summary::Active {
                        active: count("active"),
                        total: count("total"),
                    },
                };
                (
                    case.name.clone(),
                    same(got, (bool_at(f, "shown", true), want)),
                )
            })
            .collect();
        verdict(FILE, results, &[]);
    }
}

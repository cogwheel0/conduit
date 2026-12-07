//! A group's permissions draft: the switches as read, the ones changed,
//! and the `updated_at` the changes began from. What the server combines,
//! which switches ask first, and the sparse merge a save writes are the
//! daemon's ([`AdminPermission`]); this holds what the editor draws and
//! sends. Built to be shared with the default permissions editor.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | reading | `read` none, `failure` none | nothing to draw yet |
//! | read, untouched | `changes` empty | every new read replaces it; Save not offered |
//! | changed | `changes` some, `seen` = the `updated_at` of the read the first change was made on | Save sends only `changes`, with `seen` (refused with nothing sent if the group changed since); a new read keeps them and `seen` |
//! | changed elsewhere | `rebase` | the next read takes its `updated_at` as `seen`: the changes stay, to be saved over what the server has now |
//! | refresh failed | `refresh_failed`, `read` kept | the switches as last read; Save not offered until read again |

use std::collections::BTreeMap;

use conduit_protocol::{
    AdminGroupEdit, AdminGroupKey, AdminGroupPermissions, AdminPermission, AdminPermissionChange,
    AdminReadFailure,
};

#[derive(Clone, PartialEq)]
pub struct PermissionsDraft {
    pub group_id: String,
    /// The last read that succeeded.
    pub read: Option<AdminGroupPermissions>,
    /// `section.key` → the value picked here, only where it differs from
    /// the group's own as read.
    pub changes: BTreeMap<String, bool>,
    pub seen: Option<i64>,
    /// The first read failed (nothing to draw).
    pub failure: Option<AdminReadFailure>,
    /// A read after the last good one failed for a reason Try Again may
    /// get past: the switches stay as last read.
    pub refresh_failed: bool,
    rebase: bool,
    ours: bool,
    generation: u64,
}

impl PermissionsDraft {
    pub fn new(group_id: String) -> Self {
        Self {
            group_id,
            read: None,
            changes: BTreeMap::new(),
            seen: None,
            failure: None,
            refresh_failed: false,
            rebase: false,
            ours: false,
            generation: 0,
        }
    }

    pub fn request(&mut self, account_id: &str) -> (u64, AdminGroupKey) {
        self.generation += 1;
        (
            self.generation,
            AdminGroupKey {
                account_id: account_id.to_string(),
                group_id: self.group_id.clone(),
            },
        )
    }

    /// No read out now is answered: its answer is dropped.
    pub fn forget_reads(&mut self) {
        self.generation += 1;
    }

    /// A read's answer; false when an older ask's, or another group's.
    pub fn adopt(&mut self, generation: u64, reply: AdminGroupPermissions) -> bool {
        if generation != self.generation || reply.group_id != self.group_id {
            return false;
        }
        match reply.failure {
            // A read that fails never un-reads switches that were read.
            Some(AdminReadFailure::Unreachable) if self.read.is_some() => {
                self.refresh_failed = true;
            }
            Some(f) => {
                self.failure = Some(f);
                if f != AdminReadFailure::Unreachable {
                    self.read = None;
                    self.changes.clear();
                    self.seen = None;
                }
            }
            None => {
                let own = |entries: &[AdminPermission], p: &str| {
                    entries.iter().find(|e| path(e) == p).map(|e| e.own)
                };
                if std::mem::take(&mut self.ours)
                    && self
                        .changes
                        .keys()
                        .all(|p| own(self.entries(), p) == own(&reply.entries, p))
                {
                    self.rebase = true;
                }
                if self.rebase || self.changes.is_empty() {
                    self.seen = (!self.changes.is_empty()).then_some(reply.updated_at);
                }
                self.rebase = false;
                self.failure = None;
                self.refresh_failed = false;
                self.read = Some(reply);
                // A change that now matches what the group has is no change.
                let own: BTreeMap<String, bool> = self
                    .entries()
                    .iter()
                    .map(|e| (path(e), e.own.unwrap_or(false)))
                    .collect();
                self.changes.retain(|p, v| own.get(p) != Some(v));
                if self.changes.is_empty() {
                    self.seen = None;
                }
            }
        }
        true
    }

    pub fn entries(&self) -> &[AdminPermission] {
        self.read
            .as_ref()
            .map(|r| r.entries.as_slice())
            .unwrap_or(&[])
    }

    fn entry(&self, path_of: &str) -> Option<&AdminPermission> {
        self.entries().iter().find(|e| path(e) == path_of)
    }

    /// The switch as drawn: the value picked here, else the group's own.
    pub fn value(&self, path_of: &str) -> bool {
        self.changes
            .get(path_of)
            .copied()
            .unwrap_or_else(|| self.entry(path_of).and_then(|e| e.own).unwrap_or(false))
    }

    /// Sets a switch; back to the group's own value, it is no change.
    pub fn set(&mut self, path_of: &str, value: bool) {
        let Some(own) = self.entry(path_of).map(|e| e.own.unwrap_or(false)) else {
            return;
        };
        if self.changes.is_empty() {
            self.seen = self.read.as_ref().map(|r| r.updated_at);
        }
        if value == own {
            self.changes.remove(path_of);
        } else {
            self.changes.insert(path_of.to_string(), value);
        }
        if self.changes.is_empty() {
            self.seen = None;
        }
    }

    pub fn toggle(&mut self, path_of: &str) {
        let now = self.value(path_of);
        self.set(path_of, !now);
    }

    /// Reset to Defaults: the group grants nothing of its own. What it
    /// turned on goes off; what it never set stays unset (writing today's
    /// defaults in would pin them). Waits for Save; turns nothing on.
    pub fn reset_to_defaults(&mut self) {
        self.revert();
        let on: Vec<String> = self
            .entries()
            .iter()
            .filter(|e| e.own == Some(true))
            .map(path)
            .collect();
        for p in on {
            self.set(&p, false);
        }
    }

    /// Whether a row says turning it off here doesn't take it away: its
    /// members get it anyway, and it is off because this draft turned it
    /// off or the group stores an explicit `false`.
    pub fn shows_still_granted(&self, e: &AdminPermission) -> bool {
        let p = path(e);
        e.granted
            && !self.value(&p)
            && (self.changes.get(&p) == Some(&false) || e.own == Some(false))
    }

    /// A save of these changes was made: they are the group's own now,
    /// drawn and acted on as such until the read after it answers.
    pub fn saved(&mut self) {
        let changes = std::mem::take(&mut self.changes);
        if let Some(read) = self.read.as_mut() {
            for e in &mut read.entries {
                if let Some(v) = changes.get(&path(e)) {
                    e.own = Some(*v);
                }
            }
        }
        self.seen = None;
    }

    /// Another change of ours to this group was made, moving its
    /// `updated_at`: the next read is the base the changes are saved over,
    /// unless it shows a switch changed here was changed elsewhere too.
    pub fn rebase_if_unchanged_on_next_read(&mut self) {
        self.ours = true;
    }

    pub fn revert(&mut self) {
        self.changes.clear();
        self.seen = None;
    }

    /// After a save refused because the group changed elsewhere: the next
    /// read is the base the changes are saved over.
    pub fn rebase_on_next_read(&mut self) {
        self.rebase = true;
    }

    /// The sensitive switches the changes turn on, in the editor's order.
    pub fn sensitive_on(&self) -> Vec<String> {
        self.entries()
            .iter()
            .filter(|e| e.sensitive && self.changes.get(&path(e)) == Some(&true))
            .map(path)
            .collect()
    }

    /// The save as it would be sent: only the changes, with the
    /// `updated_at` they began from.
    pub fn edit(&self, account_id: &str) -> Option<AdminGroupEdit> {
        if self.changes.is_empty() || self.refresh_failed || self.read.is_none() {
            return None;
        }
        Some(AdminGroupEdit {
            account_id: account_id.to_string(),
            group_id: self.group_id.clone(),
            seen_updated_at: self.seen?,
            name: None,
            group_description: None,
            r#move: false,
            parent_group_id: None,
            share: None,
            // Named by the entry's own section and key, never by splitting
            // the path: either may hold a dot.
            permission_changes: self
                .changes
                .iter()
                .filter_map(|(p, v)| {
                    let e = self.entry(p)?;
                    Some(AdminPermissionChange {
                        section: e.section.clone(),
                        key: e.key.clone(),
                        value: *v,
                    })
                })
                .collect(),
        })
    }
}

pub fn path(e: &AdminPermission) -> String {
    format!("{}.{}", e.section, e.key)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn entry(path: &str, own: Option<bool>, granted: bool) -> AdminPermission {
        let (section, key) = path.split_once('.').unwrap();
        AdminPermission {
            section: section.into(),
            key: key.into(),
            own,
            granted,
            sensitive: matches!(path, "workspace.tools" | "features.api_keys"),
        }
    }

    pub(crate) fn reply(
        group: &str,
        updated_at: i64,
        entries: Vec<AdminPermission>,
    ) -> AdminGroupPermissions {
        AdminGroupPermissions {
            account_id: "account-avery".into(),
            group_id: group.into(),
            updated_at,
            entries,
            failure: None,
        }
    }

    pub(crate) fn lamp_room() -> Vec<AdminPermission> {
        vec![
            entry("workspace.tools", None, true),
            entry("features.api_keys", Some(true), false),
            entry("features.notes", None, true),
            entry("chat.edit", None, false),
        ]
    }

    fn read(updated_at: i64) -> PermissionsDraft {
        let mut d = PermissionsDraft::new("g-lamp".into());
        let (g, _) = d.request("account-avery");
        assert!(d.adopt(g, reply("g-lamp", updated_at, lamp_room())));
        d
    }

    #[test]
    fn a_save_sends_only_the_switches_changed_with_the_updated_at_they_began_on() {
        let mut d = read(100);
        assert!(d.edit("a").is_none(), "nothing changed, nothing to save");
        d.toggle("chat.edit");
        d.set("features.api_keys", false);
        let edit = d.edit("a").unwrap();
        assert_eq!(edit.seen_updated_at, 100);
        let sent: Vec<(String, bool)> = edit
            .permission_changes
            .iter()
            .map(|c| (format!("{}.{}", c.section, c.key), c.value))
            .collect();
        assert_eq!(
            sent,
            vec![
                ("chat.edit".into(), true),
                ("features.api_keys".into(), false)
            ]
        );
        assert_eq!(
            (edit.name, edit.group_description, edit.r#move),
            (None, None, false)
        );
        // Back to what the group has: no change left to send.
        d.toggle("chat.edit");
        d.set("features.api_keys", true);
        assert!(d.edit("a").is_none());
        assert!(d.seen.is_none());
    }

    #[test]
    fn reset_to_defaults_makes_the_group_grant_nothing_of_its_own() {
        let mut d = read(100);
        d.set("chat.edit", true);
        d.reset_to_defaults();
        // (switch) → drawn, sent: what the group turned on goes off; what it
        // never set stays unset, so members get the defaults and parents'.
        for (p, sent) in [
            ("workspace.tools", None),
            ("features.api_keys", Some(false)),
            ("features.notes", None),
            ("chat.edit", None),
        ] {
            assert!(!d.value(p), "{p}: drawn");
            assert_eq!(d.changes.get(p).copied(), sent, "{p}: sent");
        }
        assert!(
            d.sensitive_on().is_empty(),
            "turns nothing on, so never asks"
        );
        // It only fills the draft: a Save sends it.
        assert_eq!(d.edit("a").unwrap().seen_updated_at, 100);
    }

    #[test]
    fn the_still_granted_note_shows_only_where_the_group_turns_off_what_members_get_anyway() {
        // (own, granted, turned off here) → note
        for (own, granted, off_here, note) in [
            (None, true, false, false),
            (Some(true), true, true, true),
            (Some(true), true, false, false),
            (Some(false), true, false, true),
            (Some(true), false, true, false),
            (Some(false), false, false, false),
        ] {
            let mut d = PermissionsDraft::new("g-lamp".into());
            let (g, _) = d.request("a");
            d.adopt(
                g,
                reply("g-lamp", 100, vec![entry("chat.edit", own, granted)]),
            );
            if off_here {
                d.set("chat.edit", false);
            }
            let e = d.entries()[0].clone();
            assert_eq!(
                d.shows_still_granted(&e),
                note,
                "own {own:?}, granted {granted}, off here {off_here}"
            );
        }
    }

    #[test]
    fn only_sensitive_switches_turned_on_ask() {
        // (changes) → the ones that ask
        type Way = fn(&mut PermissionsDraft);
        let rows: [(&str, Way, Vec<&str>); 4] = [
            (
                "tools on",
                |d| d.set("workspace.tools", true),
                vec!["workspace.tools"],
            ),
            (
                "api keys off",
                |d| d.set("features.api_keys", false),
                vec![],
            ),
            ("chat edit on", |d| d.set("chat.edit", true), vec![]),
            (
                "tools on, api keys off",
                |d| {
                    d.set("workspace.tools", true);
                    d.set("features.api_keys", false);
                },
                vec!["workspace.tools"],
            ),
        ];
        for (label, way, asks) in rows {
            let mut d = read(100);
            way(&mut d);
            assert_eq!(d.sensitive_on(), asks, "{label}");
        }
    }

    #[test]
    fn reads_follow_an_untouched_draft_and_keep_one_that_was_changed() {
        // Untouched: the new read replaces it.
        let mut d = read(100);
        let (g, _) = d.request("a");
        let mut newer = lamp_room();
        newer[3].own = Some(true);
        d.adopt(g, reply("g-lamp", 110, newer.clone()));
        assert!(d.value("chat.edit"));
        assert!(d.edit("a").is_none());
        // Changed: kept over the new read, still saved against the
        // updated_at it began on (so a change elsewhere refuses it).
        let mut d = read(100);
        d.set("workspace.tools", true);
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 110, lamp_room()));
        assert!(d.value("workspace.tools"));
        assert_eq!(d.edit("a").unwrap().seen_updated_at, 100);
        // Refused as changed elsewhere: the next read is its new base.
        d.rebase_on_next_read();
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 120, lamp_room()));
        assert!(d.value("workspace.tools"));
        assert_eq!(d.edit("a").unwrap().seen_updated_at, 120);
        // An older ask's answer, or another group's, is dropped.
        let (old, _) = d.request("a");
        let (_, _) = d.request("a");
        assert!(!d.adopt(old, reply("g-lamp", 130, lamp_room())));
        let (g, _) = d.request("a");
        assert!(!d.adopt(g, reply("g-other", 130, lamp_room())));
    }

    #[test]
    fn a_read_that_fails_keeps_the_switches_and_offers_no_save_until_read() {
        let failed = |f| AdminGroupPermissions {
            account_id: "a".into(),
            group_id: "g-lamp".into(),
            updated_at: 0,
            entries: vec![],
            failure: Some(f),
        };
        // (how it failed) → switches kept, changes kept
        for (f, kept) in [
            (AdminReadFailure::Unreachable, true),
            (AdminReadFailure::NotFound, false),
            (AdminReadFailure::NotAdmin, false),
        ] {
            let mut d = read(100);
            d.set("chat.edit", true);
            let (g, _) = d.request("a");
            d.adopt(g, failed(f));
            assert_eq!(d.read.is_some(), kept, "{f:?}: read");
            assert_eq!(d.value("chat.edit"), kept, "{f:?}: changes");
            assert!(d.edit("a").is_none(), "{f:?}: no save meanwhile");
        }
        // Nothing read yet: the failure is said.
        let mut d = PermissionsDraft::new("g-lamp".into());
        let (g, _) = d.request("a");
        d.adopt(g, failed(AdminReadFailure::Unreachable));
        assert_eq!(d.failure, Some(AdminReadFailure::Unreachable));
    }
}

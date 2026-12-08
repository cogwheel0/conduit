//! A permissions draft, a group's or the defaults': the switches as read,
//! the ones changed, and the version the changes began from (a group's
//! `updated_at`, or the defaults' digest, read as one). What the server
//! combines, which switches ask first, and the merge a save writes are the
//! daemon's ([`AdminPermission`]); this holds what the editor draws and
//! sends.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | reading | `read` none, `failure` none | nothing to draw yet |
//! | read, untouched | `changes` empty | every new read replaces it; Save not offered |
//! | changed | `changes` some, each with the group's own value it was made over; `seen` = the `updated_at` of the read the first change was made on | Save sends only `changes`, with `seen` (refused with nothing sent if the group changed since); a new read keeps them and `seen`; after another change of ours, the next read is the new `seen` only if every changed switch is still what it was made over |
//! | changed elsewhere | `rebase` | the next read takes its `updated_at` as `seen`: the changes stay, to be saved over what the server has now |
//! | refresh failed | `refresh_failed`, `read` kept | the switches as last read; Save not offered until read again |

use std::collections::BTreeMap;

use conduit_protocol::{
    AdminGroupEdit, AdminGroupKey, AdminGroupPermissions, AdminPermission, AdminPermissionChange,
    AdminReadFailure,
};

/// A switch: its section and key as the server names them, never joined
/// (either may hold a dot).
pub type Switch = (String, String);

pub fn switch(e: &AdminPermission) -> Switch {
    (e.section.clone(), e.key.clone())
}

/// The switch's `section.key` form, for a label lookup and for showing a
/// switch with no label; never to identify one.
pub fn path(s: &Switch) -> String {
    format!("{}.{}", s.0, s.1)
}

/// A row's element id: the same for a switch wherever it is drawn, so
/// focus stays with it when rows come or go, and never shared by two (the
/// section's length keeps `a.b` + `c` apart from `a` + `b.c`).
pub fn row_id(s: &Switch) -> String {
    format!("admin-perm-{}-{}.{}", s.0.len(), s.0, s.1)
}

#[derive(Clone, PartialEq)]
pub struct PermissionsDraft {
    pub group_id: String,
    /// The last read that succeeded.
    pub read: Option<AdminGroupPermissions>,
    /// The value picked here, only where it differs from the group's own
    /// as read.
    pub changes: BTreeMap<Switch, bool>,
    /// For each change, the group's own value it was made over (or saved
    /// over, after a refusal said the group changed elsewhere).
    over: BTreeMap<Switch, Option<bool>>,
    pub seen: Option<i64>,
    /// The first read failed (nothing to draw).
    pub failure: Option<AdminReadFailure>,
    /// A read after the last good one failed for a reason Try Again may
    /// get past: the switches stay as last read.
    pub refresh_failed: bool,
    rebase: bool,
    ours: bool,
    /// A save was made but its group not read back: no `updated_at` to
    /// save against until the next read.
    unbased: bool,
    generation: u64,
}

impl PermissionsDraft {
    pub fn new(group_id: String) -> Self {
        Self {
            group_id,
            read: None,
            changes: BTreeMap::new(),
            over: BTreeMap::new(),
            seen: None,
            failure: None,
            refresh_failed: false,
            rebase: false,
            ours: false,
            unbased: false,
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

    /// Whether a read was ever asked for this draft.
    pub fn asked(&self) -> bool {
        self.generation > 0
    }

    /// A read numbered by the caller's own counter, unique across drafts:
    /// an answer to a read of a draft since dropped never matches it.
    pub fn request_numbered(&mut self, account_id: &str, generation: u64) -> (u64, AdminGroupKey) {
        let (_, key) = self.request(account_id);
        self.generation = generation;
        (generation, key)
    }

    /// No read out now is answered: its answer is dropped (no numbered
    /// read is 0).
    pub fn forget_reads(&mut self) {
        self.generation = 0;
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
                    self.revert();
                }
            }
            None => {
                let own_now = |s: &Switch| {
                    reply
                        .entries
                        .iter()
                        .find(|e| e.section == s.0 && e.key == s.1)
                        .and_then(|e| e.own)
                };
                // A save may skip the changed-elsewhere refusal only when
                // nobody else has changed any switch it writes since that
                // switch was changed here.
                if std::mem::take(&mut self.ours)
                    && self.over.iter().all(|(s, over)| own_now(s) == *over)
                {
                    self.rebase = true;
                }
                if self.rebase {
                    for (s, over) in &mut self.over {
                        *over = own_now(s);
                    }
                }
                if self.rebase || self.changes.is_empty() {
                    self.seen = (!self.changes.is_empty()).then_some(reply.updated_at);
                }
                self.rebase = false;
                self.unbased = false;
                self.failure = None;
                self.refresh_failed = false;
                self.read = Some(reply);
                // A change that now matches what the group has is no change.
                let own: BTreeMap<Switch, bool> = self
                    .entries()
                    .iter()
                    .map(|e| (switch(e), e.own.unwrap_or(false)))
                    .collect();
                // And a change to a switch no longer drawn goes with it:
                // nothing is written over what can't be seen.
                self.changes
                    .retain(|s, v| own.get(s).is_some_and(|own| own != v));
                let changes = &self.changes;
                self.over.retain(|s, _| changes.contains_key(s));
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

    fn entry(&self, s: &Switch) -> Option<&AdminPermission> {
        self.entries()
            .iter()
            .find(|e| e.section == s.0 && e.key == s.1)
    }

    /// The switch as drawn: the value picked here, else the group's own.
    pub fn value(&self, s: &Switch) -> bool {
        self.changes
            .get(s)
            .copied()
            .unwrap_or_else(|| self.entry(s).and_then(|e| e.own).unwrap_or(false))
    }

    /// Sets a switch; back to the group's own value, it is no change.
    pub fn set(&mut self, s: &Switch, value: bool) {
        let Some(own) = self.entry(s).map(|e| e.own) else {
            return;
        };
        if self.changes.is_empty() {
            self.seen = self.read.as_ref().map(|r| r.updated_at);
        }
        if value == own.unwrap_or(false) {
            self.changes.remove(s);
            self.over.remove(s);
        } else {
            self.changes.insert(s.clone(), value);
            self.over.entry(s.clone()).or_insert(own);
        }
        if self.changes.is_empty() {
            self.seen = None;
        }
    }

    pub fn toggle(&mut self, s: &Switch) {
        let now = self.value(s);
        self.set(s, !now);
    }

    /// Reset to Defaults: the group grants nothing of its own. What it
    /// turned on goes off; what it never set stays unset (writing today's
    /// defaults in would pin them). Waits for Save; turns nothing on.
    pub fn reset_to_defaults(&mut self) {
        self.revert();
        let on: Vec<Switch> = self
            .entries()
            .iter()
            .filter(|e| e.own == Some(true))
            .map(switch)
            .collect();
        for s in on {
            self.set(&s, false);
        }
    }

    /// Whether a row says turning it off here doesn't take it away: its
    /// members get it anyway, and it is off because this draft turned it
    /// off or the group stores an explicit `false`.
    pub fn shows_still_granted(&self, e: &AdminPermission) -> bool {
        let s = switch(e);
        e.granted
            && !self.value(&s)
            && (self.changes.get(&s) == Some(&false) || e.own == Some(false))
    }

    /// A save of these changes was made: they are the group's own now,
    /// drawn and acted on as such until the read after it answers, at the
    /// `updated_at` the save's read-back gave (none: nothing is saved
    /// until that read).
    pub fn saved(&mut self, updated_at: Option<i64>) {
        let changes = std::mem::take(&mut self.changes);
        if let Some(read) = self.read.as_mut() {
            for e in &mut read.entries {
                if let Some(v) = changes.get(&switch(e)) {
                    e.own = Some(*v);
                }
            }
            match updated_at {
                Some(at) => read.updated_at = at,
                // The next read is the base, as after any change of ours:
                // unless it shows a switch changed here meanwhile was
                // changed elsewhere too.
                None => {
                    self.unbased = true;
                    self.ours = true;
                }
            }
        }
        self.revert();
    }

    /// Another change of ours to this group was made, moving its
    /// `updated_at`: the next read is the base the changes are saved over,
    /// unless it shows a switch changed here was changed elsewhere since.
    pub fn rebase_if_unchanged_on_next_read(&mut self) {
        self.ours = true;
    }

    /// Every switch set to `values` where it differs (Reset to Defaults in
    /// the defaults pane: the server's stock values). A value for a switch
    /// not drawn is no change. Waits for Save.
    pub fn fill(&mut self, values: &[AdminPermissionChange]) {
        self.revert();
        for v in values {
            self.set(&(v.section.clone(), v.key.clone()), v.value);
        }
    }

    pub fn revert(&mut self) {
        self.changes.clear();
        self.over.clear();
        self.seen = None;
    }

    /// After a save refused because the group changed elsewhere: the next
    /// read is the base the changes are saved over.
    pub fn rebase_on_next_read(&mut self) {
        self.rebase = true;
    }

    /// The sensitive switches the changes turn on, in the editor's order.
    pub fn sensitive_on(&self) -> Vec<Switch> {
        self.entries()
            .iter()
            .filter(|e| e.sensitive && self.changes.get(&switch(e)) == Some(&true))
            .map(switch)
            .collect()
    }

    /// The save as it would be sent: the version the changes began from,
    /// and only the changes. None while there is nothing to save or no
    /// version known to save against.
    pub fn save(&self) -> Option<(i64, Vec<AdminPermissionChange>)> {
        if self.changes.is_empty() || self.refresh_failed || self.unbased || self.read.is_none() {
            return None;
        }
        let changes = self
            .changes
            .iter()
            .map(|((section, key), value)| AdminPermissionChange {
                section: section.clone(),
                key: key.clone(),
                value: *value,
            })
            .collect();
        Some((self.seen?, changes))
    }

    /// A group's save as it would be sent.
    pub fn edit(&self, account_id: &str) -> Option<AdminGroupEdit> {
        let (seen, permission_changes) = self.save()?;
        Some(AdminGroupEdit {
            account_id: account_id.to_string(),
            group_id: self.group_id.clone(),
            seen_updated_at: seen,
            name: None,
            group_description: None,
            r#move: false,
            parent_group_id: None,
            share: None,
            permission_changes,
            default_models: None,
        })
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A switch from the familiar `section.key` form, split at the first
    /// dot: test input only.
    pub(crate) fn sw(path: &str) -> Switch {
        let (section, key) = path.split_once('.').unwrap();
        (section.into(), key.into())
    }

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
        d.toggle(&sw("chat.edit"));
        d.set(&sw("features.api_keys"), false);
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
        d.toggle(&sw("chat.edit"));
        d.set(&sw("features.api_keys"), true);
        assert!(d.edit("a").is_none());
        assert!(d.seen.is_none());
        // Two switches whose section and key join alike are sent apart.
        let mut entries = lamp_room();
        entries.push(entry("custom.section.flag", None, false));
        entries.push(AdminPermission {
            section: "custom.section".into(),
            key: "flag".into(),
            ..entry("custom.x", None, false)
        });
        let mut d = PermissionsDraft::new("g-lamp".into());
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 100, entries));
        d.set(&("custom".into(), "section.flag".into()), true);
        d.set(&("custom.section".into(), "flag".into()), true);
        let sent: Vec<(String, String, bool)> = d
            .edit("a")
            .unwrap()
            .permission_changes
            .into_iter()
            .map(|c| (c.section, c.key, c.value))
            .collect();
        assert_eq!(
            sent,
            vec![
                ("custom".into(), "section.flag".into(), true),
                ("custom.section".into(), "flag".into(), true),
            ]
        );
    }

    #[test]
    fn reset_to_defaults_makes_the_group_grant_nothing_of_its_own() {
        let mut d = read(100);
        d.set(&sw("chat.edit"), true);
        d.reset_to_defaults();
        // (switch) → drawn, sent: what the group turned on goes off; what it
        // never set stays unset, so members get the defaults and parents'.
        for (p, sent) in [
            ("workspace.tools", None),
            ("features.api_keys", Some(false)),
            ("features.notes", None),
            ("chat.edit", None),
        ] {
            assert!(!d.value(&sw(p)), "{p}: drawn");
            assert_eq!(d.changes.get(&sw(p)).copied(), sent, "{p}: sent");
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
                d.set(&sw("chat.edit"), false);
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
    fn two_switches_whose_names_join_alike_stay_apart() {
        let dotted_section = AdminPermission {
            section: "custom.section".into(),
            key: "flag".into(),
            own: Some(true),
            granted: false,
            sensitive: false,
        };
        let dotted_key = AdminPermission {
            section: "custom".into(),
            key: "section.flag".into(),
            own: None,
            granted: false,
            sensitive: false,
        };
        let mut d = PermissionsDraft::new("g-lamp".into());
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 100, vec![dotted_section, dotted_key]));
        let (a, b) = (
            ("custom.section".to_string(), "flag".to_string()),
            ("custom".to_string(), "section.flag".to_string()),
        );
        assert_ne!(row_id(&a), row_id(&b), "each row has its own id");
        d.toggle(&b);
        assert!(d.value(&a), "the other one is left as it was");
        assert!(d.value(&b));
        let sent: Vec<(String, String, bool)> = d
            .edit("a")
            .unwrap()
            .permission_changes
            .into_iter()
            .map(|c| (c.section, c.key, c.value))
            .collect();
        assert_eq!(sent, vec![("custom".into(), "section.flag".into(), true)]);
    }

    #[test]
    fn only_sensitive_switches_turned_on_ask() {
        // (changes) → the ones that ask
        type Way = fn(&mut PermissionsDraft);
        let rows: [(&str, Way, Vec<&str>); 4] = [
            (
                "tools on",
                |d| d.set(&sw("workspace.tools"), true),
                vec!["workspace.tools"],
            ),
            (
                "api keys off",
                |d| d.set(&sw("features.api_keys"), false),
                vec![],
            ),
            ("chat edit on", |d| d.set(&sw("chat.edit"), true), vec![]),
            (
                "tools on, api keys off",
                |d| {
                    d.set(&sw("workspace.tools"), true);
                    d.set(&sw("features.api_keys"), false);
                },
                vec!["workspace.tools"],
            ),
        ];
        for (label, way, asks) in rows {
            let mut d = read(100);
            way(&mut d);
            let asks: Vec<Switch> = asks.into_iter().map(sw).collect();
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
        assert!(d.value(&sw("chat.edit")));
        assert!(d.edit("a").is_none());
        // Changed: kept over the new read, still saved against the
        // updated_at it began on (so a change elsewhere refuses it).
        let mut d = read(100);
        d.set(&sw("workspace.tools"), true);
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 110, lamp_room()));
        assert!(d.value(&sw("workspace.tools")));
        assert_eq!(d.edit("a").unwrap().seen_updated_at, 100);
        // Refused as changed elsewhere: the next read is its new base.
        d.rebase_on_next_read();
        let (g, _) = d.request("a");
        d.adopt(g, reply("g-lamp", 120, lamp_room()));
        assert!(d.value(&sw("workspace.tools")));
        assert_eq!(d.edit("a").unwrap().seen_updated_at, 120);
        // An older ask's answer, or another group's, is dropped.
        let (old, _) = d.request("a");
        let (_, _) = d.request("a");
        assert!(!d.adopt(old, reply("g-lamp", 130, lamp_room())));
        let (g, _) = d.request("a");
        assert!(!d.adopt(g, reply("g-other", 130, lamp_room())));
        // A switch no longer drawn (the group now stores a value there this
        // app doesn't know) takes its change with it: nothing is written
        // over what can't be seen.
        let mut d = read(100);
        d.set(&sw("workspace.tools"), true);
        d.set(&sw("chat.edit"), true);
        let (g, _) = d.request("a");
        let mut fewer = lamp_room();
        fewer.remove(0);
        d.adopt(g, reply("g-lamp", 110, fewer));
        let sent: Vec<(String, String)> = d
            .edit("a")
            .unwrap()
            .permission_changes
            .into_iter()
            .map(|c| (c.section, c.key))
            .collect();
        assert_eq!(sent, vec![("chat".into(), "edit".into())]);
        // A save made but not read back: a switch changed before the next
        // read is saved against that read, unless the read shows it was
        // changed elsewhere too (then the old base stays, and the save is
        // refused as it should be).
        for (elsewhere, base) in [(false, 105), (true, 100)] {
            let mut d = read(100);
            d.set(&sw("workspace.tools"), true);
            d.saved(None);
            d.set(&sw("chat.edit"), true);
            assert!(d.edit("a").is_none(), "nothing to save against yet");
            let (g, _) = d.request("a");
            let mut now = lamp_room();
            now[0].own = Some(true);
            if elsewhere {
                now[3].own = Some(false);
            }
            d.adopt(g, reply("g-lamp", 105, now));
            assert_eq!(
                d.edit("a").unwrap().seen_updated_at,
                base,
                "changed elsewhere: {elsewhere}"
            );
        }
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
            d.set(&sw("chat.edit"), true);
            let (g, _) = d.request("a");
            d.adopt(g, failed(f));
            assert_eq!(d.read.is_some(), kept, "{f:?}: read");
            assert_eq!(d.value(&sw("chat.edit")), kept, "{f:?}: changes");
            assert!(d.edit("a").is_none(), "{f:?}: no save meanwhile");
        }
        // Nothing read yet: the failure is said.
        let mut d = PermissionsDraft::new("g-lamp".into());
        let (g, _) = d.request("a");
        d.adopt(g, failed(AdminReadFailure::Unreachable));
        assert_eq!(d.failure, Some(AdminReadFailure::Unreachable));
    }
}

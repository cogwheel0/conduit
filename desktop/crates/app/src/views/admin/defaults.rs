//! The Default Permissions pane, beside the group list: the switches every
//! user starts from, in the same draft as a group's ([`PermissionsDraft`],
//! its version the defaults' digest), Reset to Defaults from the server's
//! stock values, and the question before every save.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | not shown | `defaults` none | nothing |
//! | shown, not asked yet | `defaults` some, its draft never requested | the pane reads ([`GroupsState::defaults_wanted`]) |
//! | read | the draft as for a group | Save after its question; Reset fills the draft |
//! | saving | `changing` = Defaults | nothing else changes in the window |

use std::collections::BTreeMap;

use conduit_protocol::{
    AdminChangeOutcome, AdminDefaultPermissions, AdminDefaultPermissionsEdit,
    AdminDefaultPermissionsQuery, AdminDefaultPermissionsResult, AdminGroupPermissions,
    AdminPermissionChange, AdminReadFailure, AdminRefusal,
};

use super::groups::{GroupAction, GroupNotice, GroupsState};
use super::permissions::{PermissionsDraft, Switch};

#[derive(Clone, PartialEq)]
pub struct DefaultsPane {
    pub draft: PermissionsDraft,
    /// The server's stock values, as last read.
    pub stock: Vec<AdminPermissionChange>,
    pub notice: Option<GroupNotice>,
}

/// A way out of the group or pane shown.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Leave {
    Group(String),
    Defaults,
    NewGroup,
    /// The window's close: its button, ⌘W, or Quit.
    Window,
}

/// What a way out does now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Leaving {
    /// Not now (a change whose form would go is out): nothing happens, no
    /// question, the switches untouched.
    Refused,
    /// Switches changed and not saved would go: asked first.
    Ask,
    Go,
}

/// The question before a defaults save: its Yes is good only for the
/// switches it asked about, while no change ended since.
#[derive(Clone, Debug, PartialEq)]
pub struct AskedDefaults {
    changes: BTreeMap<Switch, bool>,
    ended: u64,
}

/// The defaults read as the draft keeps a read: its version in place of a
/// group's `updated_at`.
fn as_read(d: AdminDefaultPermissions) -> AdminGroupPermissions {
    AdminGroupPermissions {
        account_id: d.account_id,
        group_id: String::new(),
        updated_at: d.version,
        entries: d.entries,
        failure: d.failure,
    }
}

impl GroupsState {
    /// Shows the Default Permissions pane in place of a group (none while a
    /// form's change is out, as for picking another group).
    pub fn show_defaults(&mut self) -> bool {
        if self.defaults.is_some() || self.form_change_out() {
            return false;
        }
        self.selected = None;
        self.shown = None;
        self.creating = None;
        self.deleted = None;
        self.members = None;
        self.member = None;
        self.defaults = Some(DefaultsPane {
            draft: PermissionsDraft::new(String::new()),
            stock: vec![],
            notice: None,
        });
        true
    }

    /// What `to` does now: refused while the change it would leave is out
    /// (as picking it is), else asked first when switches would be lost.
    pub fn leaving(&self, to: &Leave) -> Leaving {
        let allowed = match to {
            Leave::Group(id) => {
                self.selected.as_deref() != Some(id.as_str()) && !self.form_change_out()
            }
            Leave::Defaults => self.defaults.is_none() && !self.form_change_out(),
            Leave::NewGroup => self.can(GroupAction::Create),
            // Every form goes with the window.
            Leave::Window => self.changing.is_none() && !self.busy_elsewhere,
        };
        match () {
            _ if !allowed => Leaving::Refused,
            _ if self.unsaved_switches() => Leaving::Ask,
            _ => Leaving::Go,
        }
    }

    /// Where the group list's keys lead: Default Permissions is the row
    /// above the first group, and arriving on a row opens it (as a group's
    /// does). Return or Space with no row chosen opens the first.
    pub fn list_step(&self, key: &str) -> Option<Leave> {
        let ids: Vec<String> = self.tree().iter().map(|(g, _)| g.id.clone()).collect();
        let at = if self.defaults.is_some() {
            Some(0)
        } else {
            self.selected
                .as_ref()
                .and_then(|s| ids.iter().position(|i| i == s))
                .map(|i| i + 1)
        };
        let row = match (key, at) {
            ("enter" | "space", None) => Some(0),
            _ => conduit_components::views::table::row_step(key, at, ids.len() + 1),
        }?;
        Some(match row {
            0 => Leave::Defaults,
            i => Leave::Group(ids[i - 1].clone()),
        })
    }

    /// Switches changed and not saved, in the group's Permissions tab or the
    /// defaults pane: picking another group or pane would drop them.
    pub fn unsaved_switches(&self) -> bool {
        self.permissions
            .as_ref()
            .is_some_and(|d| !d.changes.is_empty())
            || self
                .defaults
                .as_ref()
                .is_some_and(|p| !p.draft.changes.is_empty())
    }

    pub fn discard_switches(&mut self) {
        if let Some(d) = self.permissions.as_mut() {
            d.revert();
        }
        if let Some(p) = self.defaults.as_mut() {
            p.draft.revert();
        }
    }

    /// Whether the pane is to read now: shown, and not read or being read.
    pub fn defaults_wanted(&self) -> bool {
        !self.not_admin && self.defaults.as_ref().is_some_and(|p| !p.draft.asked())
    }

    pub fn defaults_request(&mut self) -> Option<(u64, AdminDefaultPermissionsQuery)> {
        // None while a save is out: its answer comes first.
        if self.not_admin || self.saving(GroupAction::Defaults) {
            return None;
        }
        let account_id = self.account_id.clone();
        let generation = self.next_read();
        let (generation, _) = self
            .defaults
            .as_mut()?
            .draft
            .request_numbered(&account_id, generation);
        Some((generation, AdminDefaultPermissionsQuery { account_id }))
    }

    /// A read's answer; false when an older ask's, or another account's.
    /// Only an answer adopted can say the admin role is gone.
    pub fn adopt_defaults(&mut self, generation: u64, reply: AdminDefaultPermissions) -> bool {
        if reply.account_id != self.account_id {
            return false;
        }
        let Some(pane) = self.defaults.as_mut() else {
            return false;
        };
        let not_admin = reply.failure == Some(AdminReadFailure::NotAdmin);
        let stock = (reply.failure.is_none()).then(|| reply.stock.clone());
        let adopted = pane.draft.adopt(generation, as_read(reply));
        if adopted && let Some(stock) = stock {
            pane.stock = stock;
            // Read: a notice that said the defaults couldn't be read says
            // what it does now.
            if let Some(again) = pane.notice.and_then(GroupNotice::read_again) {
                pane.notice = again;
            }
        }
        if adopted && not_admin {
            self.not_admin = true;
        }
        adopted
    }

    /// Reset to Defaults: the draft takes the server's stock values, and
    /// waits for Save.
    pub fn reset_defaults_to_stock(&mut self) {
        if let Some(pane) = self.defaults.as_mut() {
            let stock = pane.stock.clone();
            pane.draft.fill(&stock);
        }
    }

    /// The save as it would be sent now; Save is offered exactly when this
    /// is some.
    pub fn defaults_save_of(&self) -> Option<AdminDefaultPermissionsEdit> {
        let pane = self.defaults.as_ref()?;
        if !self.can(GroupAction::Defaults) {
            return None;
        }
        let (seen_version, permission_changes) = pane.draft.save()?;
        Some(AdminDefaultPermissionsEdit {
            account_id: self.account_id.clone(),
            seen_version,
            permission_changes,
        })
    }

    /// Every defaults save is asked about first.
    pub fn ask_defaults(&self) -> Option<AskedDefaults> {
        self.defaults_save_of()?;
        Some(AskedDefaults {
            changes: self.defaults.as_ref()?.draft.changes.clone(),
            ended: self.ended,
        })
    }

    pub fn defaults_asked_request(
        &mut self,
        asked: &AskedDefaults,
    ) -> Option<AdminDefaultPermissionsEdit> {
        let pane = self.defaults.as_ref()?;
        if self.ended != asked.ended || pane.draft.changes != asked.changes {
            return None;
        }
        let edit = self.defaults_save_of()?;
        self.start(GroupAction::Defaults, None);
        // A read still out is older than the save.
        if let Some(pane) = self.defaults.as_mut() {
            pane.draft.forget_reads();
        }
        Some(edit)
    }

    /// A defaults save's answer, with the defaults read after it. Made:
    /// the switches show what was saved, at the read-back's version (none:
    /// nothing is saved until the next read). Not known: what the server
    /// has. Changed elsewhere: the switches are kept, over the next read.
    /// Refused otherwise: kept, to be corrected.
    pub fn adopt_defaults_change(&mut self, result: AdminDefaultPermissionsResult) -> bool {
        if result.account_id != self.account_id
            || self
                .changing
                .as_ref()
                .is_none_or(|c| c.action != GroupAction::Defaults)
        {
            return false;
        }
        self.end_change();
        if result.not_admin {
            self.not_admin = true;
            return true;
        }
        // Numbered now: the read-back is adopted as a read of its own.
        let generation = self.next_read();
        let account = self.account_id.clone();
        let Some(pane) = self.defaults.as_mut() else {
            return true;
        };
        let read_back = result.read.filter(|r| r.failure.is_none());
        let read = read_back.is_some();
        pane.notice = match result.outcome {
            // Read back: the switches show that read. Not read back: what
            // was saved, with nothing saved until the next read.
            AdminChangeOutcome::Made if read => {
                pane.draft.revert();
                None
            }
            AdminChangeOutcome::Made => {
                pane.draft.saved(None);
                Some(GroupNotice::MadeUnread)
            }
            AdminChangeOutcome::Unknown => {
                pane.draft.revert();
                Some(if read {
                    GroupNotice::OutcomeUnknown
                } else {
                    GroupNotice::Unverified
                })
            }
            // Kept, to be saved over what the server has now: its read
            // back, or the next read.
            AdminChangeOutcome::Refused => match result.refusal {
                Some(AdminRefusal::ChangedElsewhere) => {
                    pane.draft.rebase_on_next_read();
                    Some(if read {
                        GroupNotice::ChangedElsewhereKept
                    } else {
                        GroupNotice::ChangedElsewhereUnread
                    })
                }
                refusal => Some(GroupNotice::refused(refusal)),
            },
        };
        if let Some(back) = read_back {
            let stock = back.stock.clone();
            let (generation, _) = pane.draft.request_numbered(&account, generation);
            if pane.draft.adopt(generation, as_read(back)) {
                pane.stock = stock;
            }
        }
        true
    }

    /// A defaults save's call failed with no answer.
    pub fn defaults_change_failed(&mut self) {
        if self
            .changing
            .as_ref()
            .is_some_and(|c| c.action == GroupAction::Defaults)
        {
            self.end_change();
            if let Some(pane) = self.defaults.as_mut() {
                pane.draft.revert();
                pane.notice = Some(GroupNotice::Unverified);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AdminGroup, AdminGroupDetail, AdminGroupList, AdminGroupShare};

    use super::*;
    use crate::views::admin::permissions::tests::{entry, sw};

    const ME: &str = "account-avery";

    fn defaults(
        version: i64,
        entries: Vec<conduit_protocol::AdminPermission>,
    ) -> AdminDefaultPermissions {
        AdminDefaultPermissions {
            account_id: ME.into(),
            version,
            entries,
            stock: vec![
                AdminPermissionChange {
                    section: "chat".into(),
                    key: "edit".into(),
                    value: true,
                },
                AdminPermissionChange {
                    section: "features".into(),
                    key: "api_keys".into(),
                    value: false,
                },
                // Not drawn here: no change.
                AdminPermissionChange {
                    section: "sharing".into(),
                    key: "automations".into(),
                    value: true,
                },
            ],
            failure: None,
        }
    }

    /// chat.edit off, features.api_keys on, as stored.
    fn switches() -> Vec<conduit_protocol::AdminPermission> {
        vec![
            entry("chat.edit", Some(false), false),
            entry("features.api_keys", Some(true), false),
            entry("features.notes", Some(true), false),
        ]
    }

    fn group(id: &str) -> AdminGroup {
        AdminGroup {
            id: id.into(),
            name: format!("Group {id}"),
            group_description: String::new(),
            parent_group_id: None,
            share: Some(AdminGroupShare::Members),
            member_count: 1,
            updated_at: 100,
            custom_permissions: false,
            default_models: vec![],
        }
    }

    /// The list read, the Default Permissions pane shown and read at 7.
    fn shown() -> GroupsState {
        let mut s = GroupsState::new(ME.into());
        let g = s.list_request();
        s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups: vec![group("a"), group("b")],
                unassigns_tasks: false,
                failure: None,
            },
        );
        assert!(s.show_defaults());
        let (g, _) = s.defaults_request().unwrap();
        assert!(s.adopt_defaults(g, defaults(7, switches())));
        s
    }

    fn draft(s: &mut GroupsState) -> &mut PermissionsDraft {
        &mut s.defaults.as_mut().unwrap().draft
    }

    #[test]
    fn the_defaults_pane_reads_whenever_it_is_shown_and_unread() {
        let mut s = GroupsState::new(ME.into());
        assert!(!s.defaults_wanted(), "not shown");
        assert!(s.show_defaults());
        assert!(s.defaults_wanted(), "shown");
        let (old, _) = s.defaults_request().unwrap();
        assert!(!s.defaults_wanted(), "being read");
        // Another group picked: the pane and its draft go; back again, it
        // reads again.
        let g = s.list_request();
        s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups: vec![group("a")],
                unassigns_tasks: false,
                failure: None,
            },
        );
        let (g, _) = s.select("a".into()).unwrap();
        s.adopt_detail(
            g,
            AdminGroupDetail {
                account_id: ME.into(),
                group_id: "a".into(),
                group: Some(group("a")),
                failure: None,
            },
        );
        assert!(s.defaults.is_none() && !s.defaults_wanted());
        assert!(s.show_defaults());
        assert!(s.defaults_wanted(), "shown again");
        // An answer from before, or from before the admin role came back,
        // changes nothing.
        let mut late = defaults(7, switches());
        late.failure = Some(AdminReadFailure::NotAdmin);
        assert!(!s.adopt_defaults(old, late.clone()));
        let (g, _) = s.defaults_request().unwrap();
        s.admin_back();
        assert!(!s.adopt_defaults(g, late));
        assert!(!s.not_admin);
        s.not_admin = true;
        assert!(!s.defaults_wanted(), "the admin role lost");
    }

    #[test]
    fn every_defaults_save_is_asked_and_its_yes_is_good_only_for_the_draft_it_asked_about() {
        // Not sensitive, and still asked.
        let mut s = shown();
        draft(&mut s).set(&sw("features.notes"), false);
        let asked = s.ask_defaults().unwrap();
        let edit = s.defaults_asked_request(&asked).unwrap();
        assert_eq!(edit.seen_version, 7);
        assert_eq!(edit.permission_changes.len(), 1);
        assert!(!s.can(GroupAction::Edit), "one change at a time");
        // A Yes after something else happened sends nothing.
        type Meanwhile = fn(&mut GroupsState);
        let ways: [(&str, Meanwhile); 4] = [
            ("another switch changed", |s| {
                draft(s).set(&sw("chat.edit"), true);
            }),
            ("a change ended", |s| {
                s.start(GroupAction::Defaults, None);
                s.defaults_change_failed();
            }),
            ("a group picked", |s| {
                s.select("a".into());
            }),
            ("the admin role lost", |s| s.not_admin = true),
        ];
        for (label, meanwhile) in ways {
            let mut s = shown();
            draft(&mut s).set(&sw("features.notes"), false);
            let asked = s.ask_defaults().unwrap();
            meanwhile(&mut s);
            assert!(s.defaults_asked_request(&asked).is_none(), "{label}");
        }
        // Nothing changed: nothing to ask.
        assert!(shown().ask_defaults().is_none());
    }

    #[test]
    fn reset_to_defaults_here_takes_the_stock_values_and_waits_for_save() {
        let mut s = shown();
        draft(&mut s).set(&sw("features.notes"), false);
        s.reset_defaults_to_stock();
        let d = &s.defaults.as_ref().unwrap().draft;
        // (switch) → drawn, sent
        for (p, on, sent) in [
            ("chat.edit", true, Some(true)),
            ("features.api_keys", false, Some(false)),
            ("features.notes", true, None),
        ] {
            assert_eq!(d.value(&sw(p)), on, "{p}");
            assert_eq!(d.changes.get(&sw(p)).copied(), sent, "{p}");
        }
        assert!(!d.changes.contains_key(&sw("sharing.automations")));
        assert!(s.changing.is_none(), "nothing sent until Save");
    }

    #[test]
    fn a_defaults_save_answered_draws_what_was_saved_and_keeps_what_was_not() {
        // The defaults as read back: chat.edit as given, and features.notes
        // turned off by another admin meanwhile, with other stock values.
        let back = |version: i64, edit: bool| {
            let mut d = defaults(
                version,
                vec![
                    entry("chat.edit", Some(edit), false),
                    entry("features.api_keys", Some(true), false),
                    entry("features.notes", Some(false), false),
                ],
            );
            d.stock.truncate(1);
            d
        };
        // (outcome, refusal, read back) → chat.edit drawn on, still to save,
        // notice, features.notes drawn on, and what a save of another switch
        // then sends
        let rows = [
            (
                AdminChangeOutcome::Made,
                None,
                Some(back(9, true)),
                true,
                false,
                None,
                false,
                Some(9),
            ),
            (
                AdminChangeOutcome::Made,
                None,
                None,
                true,
                false,
                Some(GroupNotice::MadeUnread),
                true,
                None,
            ),
            (
                AdminChangeOutcome::Unknown,
                None,
                Some(back(9, false)),
                false,
                false,
                Some(GroupNotice::OutcomeUnknown),
                false,
                Some(9),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                Some(back(9, false)),
                true,
                true,
                Some(GroupNotice::ChangedElsewhereKept),
                false,
                Some(9),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                None,
                true,
                true,
                Some(GroupNotice::ChangedElsewhereUnread),
                true,
                Some(7),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::NotSent),
                None,
                true,
                true,
                Some(GroupNotice::NotSent),
                true,
                Some(7),
            ),
        ];
        for (outcome, refusal, read, on, unsaved, notice, notes, then) in rows {
            let label = format!("{outcome:?} {refusal:?} read back {}", read.is_some());
            let stock = read.as_ref().map(|r| r.stock.clone());
            let mut s = shown();
            draft(&mut s).set(&sw("chat.edit"), true);
            let asked = s.ask_defaults().unwrap();
            s.defaults_asked_request(&asked).unwrap();
            assert!(s.adopt_defaults_change(AdminDefaultPermissionsResult {
                account_id: ME.into(),
                outcome,
                refusal,
                not_admin: false,
                read,
            }));
            let pane = s.defaults.as_ref().unwrap();
            assert_eq!(pane.draft.value(&sw("chat.edit")), on, "{label}: drawn");
            assert_eq!(!pane.draft.changes.is_empty(), unsaved, "{label}: to save");
            assert_eq!(pane.notice, notice, "{label}: notice");
            assert_eq!(
                pane.draft.value(&sw("features.notes")),
                notes,
                "{label}: notes"
            );
            if let Some(stock) = stock {
                assert_eq!(pane.stock, stock, "{label}: stock from the read-back");
            }
            draft(&mut s).set(&sw("features.api_keys"), false);
            let sends = s.defaults_save_of().map(|e| e.seen_version);
            assert_eq!(sends, then, "{label}: the next save");
        }
    }

    #[test]
    fn a_way_out_or_the_close_is_refused_while_a_change_is_out_and_asked_only_when_switches_would_go()
     {
        // Group b shown (its switches read), or the defaults pane; then
        // (where it goes, a change out, switches unsaved) → what it does
        fn from_group() -> GroupsState {
            let mut s = shown();
            let (g, _) = s.select("b".into()).unwrap();
            s.adopt_detail(
                g,
                AdminGroupDetail {
                    account_id: ME.into(),
                    group_id: "b".into(),
                    group: Some(group("b")),
                    failure: None,
                },
            );
            let (g, _) = s.permissions_for_shown().unwrap();
            s.adopt_permissions(
                g,
                AdminGroupPermissions {
                    account_id: ME.into(),
                    group_id: "b".into(),
                    updated_at: 100,
                    entries: switches(),
                    failure: None,
                },
            );
            s
        }
        type Start = fn() -> GroupsState;
        let ways: [(&str, Start, Leave, bool, bool, Leaving); 17] = [
            (
                "group → group",
                from_group,
                Leave::Group("a".into()),
                false,
                false,
                Leaving::Go,
            ),
            (
                "group → group, unsaved",
                from_group,
                Leave::Group("a".into()),
                false,
                true,
                Leaving::Ask,
            ),
            (
                "group → group, change out",
                from_group,
                Leave::Group("a".into()),
                true,
                true,
                Leaving::Refused,
            ),
            (
                "group → defaults",
                from_group,
                Leave::Defaults,
                false,
                false,
                Leaving::Go,
            ),
            (
                "group → defaults, unsaved",
                from_group,
                Leave::Defaults,
                false,
                true,
                Leaving::Ask,
            ),
            (
                "group → defaults, change out",
                from_group,
                Leave::Defaults,
                true,
                true,
                Leaving::Refused,
            ),
            (
                "group → new",
                from_group,
                Leave::NewGroup,
                false,
                false,
                Leaving::Go,
            ),
            (
                "group → new, unsaved",
                from_group,
                Leave::NewGroup,
                false,
                true,
                Leaving::Ask,
            ),
            (
                "group → new, change out",
                from_group,
                Leave::NewGroup,
                true,
                false,
                Leaving::Refused,
            ),
            (
                "defaults → group, unsaved",
                shown,
                Leave::Group("a".into()),
                false,
                true,
                Leaving::Ask,
            ),
            (
                "defaults → group, its save out",
                shown,
                Leave::Group("a".into()),
                true,
                true,
                Leaving::Refused,
            ),
            (
                "defaults → new, its save out",
                shown,
                Leave::NewGroup,
                true,
                true,
                Leaving::Refused,
            ),
            (
                "group → closed",
                from_group,
                Leave::Window,
                false,
                false,
                Leaving::Go,
            ),
            (
                "group → closed, unsaved",
                from_group,
                Leave::Window,
                false,
                true,
                Leaving::Ask,
            ),
            (
                "group → closed, change out",
                from_group,
                Leave::Window,
                true,
                false,
                Leaving::Refused,
            ),
            (
                "defaults → closed, unsaved",
                shown,
                Leave::Window,
                false,
                true,
                Leaving::Ask,
            ),
            (
                "defaults → closed, its save out",
                shown,
                Leave::Window,
                true,
                true,
                Leaving::Refused,
            ),
        ];
        for (label, start, to, out, unsaved, does) in ways {
            let mut s = start();
            if unsaved {
                match s.defaults.as_mut() {
                    Some(p) => p.draft.set(&sw("features.notes"), false),
                    None => s
                        .permissions
                        .as_mut()
                        .unwrap()
                        .set(&sw("features.notes"), false),
                }
            }
            if out {
                let action = if s.defaults.is_some() {
                    GroupAction::Defaults
                } else {
                    GroupAction::Edit
                };
                s.start(action, s.selected.clone());
            }
            assert_eq!(s.leaving(&to), does, "{label}");
        }
        // A change out in Users keeps the window too.
        let mut s = from_group();
        s.busy_elsewhere = true;
        assert_eq!(s.leaving(&Leave::Window), Leaving::Refused);
    }

    #[test]
    fn the_list_keys_reach_default_permissions_above_the_first_group() {
        // (shown, key) → where it leads
        let rows: [(Option<&str>, &str, Option<Leave>); 8] = [
            (Some("a"), "up", Some(Leave::Defaults)),
            (Some("b"), "home", Some(Leave::Defaults)),
            (None, "down", Some(Leave::Group("a".into()))),
            (None, "end", Some(Leave::Group("b".into()))),
            (None, "up", None),
            (Some("b"), "down", None),
            // Nothing chosen: Return or Space opens the first row.
            (Some("-"), "enter", Some(Leave::Defaults)),
            (Some("-"), "space", Some(Leave::Defaults)),
        ];
        for (from, key, to) in rows {
            let mut s = shown();
            match from {
                Some("-") => s.defaults = None,
                Some(id) => {
                    s.select(id.into());
                }
                None => {}
            }
            assert_eq!(s.list_step(key), to, "{from:?} {key}");
        }
    }
    #[test]
    fn a_notice_that_said_the_defaults_could_not_be_read_says_what_it_does_once_they_are() {
        // (outcome, refusal) without a read-back → its notice, then the
        // notice once the next read answers (the switches kept when kept)
        let rows = [
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                GroupNotice::ChangedElsewhereUnread,
                Some(GroupNotice::ChangedElsewhereKept),
                true,
            ),
            (
                AdminChangeOutcome::Unknown,
                None,
                GroupNotice::Unverified,
                Some(GroupNotice::OutcomeUnknown),
                false,
            ),
            (
                AdminChangeOutcome::Made,
                None,
                GroupNotice::MadeUnread,
                None,
                true,
            ),
        ];
        for (outcome, refusal, before, after, edit_on) in rows {
            let label = format!("{outcome:?} {refusal:?}");
            let mut s = shown();
            draft(&mut s).set(&sw("chat.edit"), true);
            let asked = s.ask_defaults().unwrap();
            s.defaults_asked_request(&asked).unwrap();
            s.adopt_defaults_change(AdminDefaultPermissionsResult {
                account_id: ME.into(),
                outcome,
                refusal,
                not_admin: false,
                read: None,
            });
            assert_eq!(s.defaults.as_ref().unwrap().notice, Some(before), "{label}");
            // The server has the switch as before, or as saved when made.
            let mut read = switches();
            read[0] = entry(
                "chat.edit",
                Some(outcome == AdminChangeOutcome::Made),
                false,
            );
            let (g, _) = s.defaults_request().unwrap();
            assert!(s.adopt_defaults(g, defaults(9, read)));
            let pane = s.defaults.as_ref().unwrap();
            assert_eq!(pane.notice, after, "{label}: read again");
            assert_eq!(
                pane.draft.value(&sw("chat.edit")),
                edit_on,
                "{label}: switch"
            );
        }
    }

    #[test]
    fn a_read_out_when_a_save_starts_never_changes_the_draft_before_its_answer() {
        let mut s = shown();
        draft(&mut s).set(&sw("chat.edit"), true);
        // A refresh out when Save starts, finding chat.edit already on (set
        // elsewhere, before it was set back off).
        let (old, _) = s.defaults_request().unwrap();
        let asked = s.ask_defaults().unwrap();
        s.defaults_asked_request(&asked).unwrap();
        let mut on = switches();
        on[0] = entry("chat.edit", Some(true), false);
        assert!(!s.adopt_defaults(old, defaults(8, on)), "dropped");
        assert!(
            s.defaults_request().is_none(),
            "no read while the save is out"
        );
        assert_eq!(
            s.defaults
                .as_ref()
                .unwrap()
                .draft
                .changes
                .get(&sw("chat.edit")),
            Some(&true)
        );
        // Refused as changed elsewhere, read back with chat.edit off: the
        // change is still there to save, as the notice says.
        s.adopt_defaults_change(AdminDefaultPermissionsResult {
            account_id: ME.into(),
            outcome: AdminChangeOutcome::Refused,
            refusal: Some(AdminRefusal::ChangedElsewhere),
            not_admin: false,
            read: Some(defaults(9, switches())),
        });
        let pane = s.defaults.as_ref().unwrap();
        assert_eq!(pane.notice, Some(GroupNotice::ChangedElsewhereKept));
        assert!(pane.draft.value(&sw("chat.edit")));
        assert_eq!(s.defaults_save_of().map(|e| e.seen_version), Some(9));
    }
    #[test]
    fn a_read_from_a_closed_pane_is_never_taken_by_the_pane_reopened() {
        let mut s = GroupsState::new(ME.into());
        let g = s.list_request();
        s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups: vec![group("a")],
                unassigns_tasks: false,
                failure: None,
            },
        );
        // The defaults: a read out, the pane closed, reopened, its own read
        // out, then the old answer arrives (saying not an admin, too).
        assert!(s.show_defaults());
        let (old, _) = s.defaults_request().unwrap();
        s.select("a".into());
        assert!(s.show_defaults());
        let (new, _) = s.defaults_request().unwrap();
        let mut late = defaults(7, switches());
        late.failure = Some(AdminReadFailure::NotAdmin);
        assert!(!s.adopt_defaults(old, late), "the old answer");
        assert!(!s.not_admin);
        assert!(s.adopt_defaults(new, defaults(8, switches())), "its own");
    }
}

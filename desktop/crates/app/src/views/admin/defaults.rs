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
        if self.not_admin {
            return None;
        }
        let account_id = self.account_id.clone();
        let (generation, _) = self.defaults.as_mut()?.draft.request(&account_id);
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
        let Some(pane) = self.defaults.as_mut() else {
            return true;
        };
        let read_back = result.read.as_ref().filter(|r| r.failure.is_none());
        pane.notice = match result.outcome {
            AdminChangeOutcome::Made => {
                pane.draft.saved(read_back.map(|r| r.version));
                read_back.is_none().then_some(GroupNotice::MadeUnread)
            }
            AdminChangeOutcome::Unknown => {
                pane.draft.revert();
                Some(if read_back.is_some() {
                    GroupNotice::OutcomeUnknown
                } else {
                    GroupNotice::Unverified
                })
            }
            AdminChangeOutcome::Refused => match result.refusal {
                Some(AdminRefusal::ChangedElsewhere) => {
                    pane.draft.rebase_on_next_read();
                    Some(GroupNotice::ChangedElsewhereKept)
                }
                refusal => Some(GroupNotice::refused(refusal)),
            },
        };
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
                groups: vec![group("a")],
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
        // (outcome, refusal, read back at) → chat.edit drawn on, still to
        // save, notice, and what a save of another switch then sends
        let rows = [
            (
                AdminChangeOutcome::Made,
                None,
                Some(9),
                true,
                false,
                None,
                Some(9),
            ),
            (
                AdminChangeOutcome::Made,
                None,
                None,
                true,
                false,
                Some(GroupNotice::MadeUnread),
                None,
            ),
            (
                AdminChangeOutcome::Unknown,
                None,
                Some(9),
                false,
                false,
                Some(GroupNotice::OutcomeUnknown),
                Some(7),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                Some(9),
                true,
                true,
                Some(GroupNotice::ChangedElsewhereKept),
                Some(7),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::NotSent),
                None,
                true,
                true,
                Some(GroupNotice::NotSent),
                Some(7),
            ),
        ];
        for (outcome, refusal, back, on, unsaved, notice, then) in rows {
            let label = format!("{outcome:?} {refusal:?} {back:?}");
            let mut s = shown();
            draft(&mut s).set(&sw("chat.edit"), true);
            let asked = s.ask_defaults().unwrap();
            s.defaults_asked_request(&asked).unwrap();
            assert!(s.adopt_defaults_change(AdminDefaultPermissionsResult {
                account_id: ME.into(),
                outcome,
                refusal,
                not_admin: false,
                read: back.map(|v| defaults(v, switches())),
            }));
            let pane = s.defaults.as_ref().unwrap();
            assert_eq!(pane.draft.value(&sw("chat.edit")), on, "{label}: drawn");
            assert_eq!(!pane.draft.changes.is_empty(), unsaved, "{label}: to save");
            assert_eq!(pane.notice, notice, "{label}: notice");
            draft(&mut s).set(&sw("features.notes"), false);
            let sends = s.defaults_save_of().map(|e| e.seen_version);
            assert_eq!(sends, then, "{label}: the next save");
        }
    }
}

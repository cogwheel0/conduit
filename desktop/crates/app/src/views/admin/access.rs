//! The Groups pane's Access tab: what a group's members can reach (its
//! models, knowledge and tools), read-only. Read only when the tab is
//! opened: the server's preview of a group reads all three whole.

use conduit_protocol::{AdminGroupAccess, AdminGroupKey, AdminReadFailure};

use super::groups::GroupsState;

/// What the latest read that ended without the lists says, over what was
/// last read: one at a time, the newest replacing the one before.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Said {
    /// It failed: Try Again.
    Failed(AdminReadFailure),
    /// It ended with no answer (the session ended under it): nothing reads
    /// by itself until the tab is entered again, Refresh or Try Again.
    Unanswered,
}

/// The tab for one group: the last read that answered, kept through a
/// failed read after it.
#[derive(Clone, PartialEq)]
pub struct AccessPane {
    pub group_id: String,
    pub read: Option<AdminGroupAccess>,
    pub said: Option<Said>,
    /// The read out, by its number; 0 with none.
    asked: u64,
    /// A change to the group ended since the last read: it may reach other
    /// things now, so it is read again.
    behind: bool,
}

impl AccessPane {
    pub fn reading(&self) -> bool {
        self.asked != 0
    }

    /// No answer to the read out is taken (the admin role came back).
    pub(super) fn forget_read(&mut self) {
        self.asked = 0;
    }
}

impl GroupsState {
    /// Whether the Access tab, when it is the one shown, is to read: a group
    /// is shown and what it reaches isn't read, being read, or said to have
    /// failed or gone unanswered (only an entry or Try Again reads then), or
    /// a change to the group ended since it was read.
    pub fn access_wanted(&self) -> bool {
        !self.not_admin
            && self.creating.is_none()
            && self.group().is_some_and(|g| {
                self.access.as_ref().is_none_or(|a| {
                    a.group_id != g.id
                        || (!a.reading() && (a.behind || (a.read.is_none() && a.said.is_none())))
                })
            })
    }

    /// The read numbered `generation` ended with no answer to adopt (the
    /// session ended under it): no longer out, and said so, with nothing
    /// read again by itself.
    pub fn access_dropped(&mut self, generation: u64) {
        if let Some(pane) = self.access.as_mut()
            && pane.asked == generation
        {
            pane.asked = 0;
            pane.said = Some(Said::Unanswered);
        }
    }

    /// A change to the group ended (made, or not known): a read out is
    /// dropped and the tab reads again, once, when it is on screen.
    pub(super) fn access_behind(&mut self, group_id: &str) {
        if let Some(pane) = self.access.as_mut()
            && pane.group_id == group_id
        {
            pane.asked = 0;
            pane.behind = true;
        }
    }

    /// A read of what the shown group reaches, starting its pane if it has
    /// none (or another group's).
    pub fn access_request(&mut self) -> Option<(u64, AdminGroupKey)> {
        if self.not_admin || self.creating.is_some() {
            return None;
        }
        let id = self.group()?.id.clone();
        if self.access.as_ref().is_none_or(|a| a.group_id != id) {
            self.access = Some(AccessPane {
                group_id: id.clone(),
                read: None,
                said: None,
                asked: 0,
                behind: false,
            });
        }
        let generation = self.next_read();
        let pane = self.access.as_mut()?;
        pane.asked = generation;
        pane.behind = false;
        Some((
            generation,
            AdminGroupKey {
                account_id: self.account_id.clone(),
                group_id: id,
            },
        ))
    }

    /// An answer to the read out for the pane's group; any other is dropped.
    pub fn adopt_access(&mut self, generation: u64, reply: AdminGroupAccess) -> bool {
        if reply.account_id != self.account_id {
            return false;
        }
        let Some(pane) = self.access.as_mut() else {
            return false;
        };
        if pane.asked != generation || pane.group_id != reply.group_id {
            return false;
        }
        pane.asked = 0;
        match reply.failure {
            Some(failure) => {
                pane.said = Some(Said::Failed(failure));
                if failure == AdminReadFailure::NotAdmin {
                    self.not_admin = true;
                }
            }
            None => {
                pane.said = None;
                pane.read = Some(reply);
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AdminAccessItem, AdminAccessList, AdminGroupDetail};

    use super::*;
    use crate::views::admin::groups::GroupAction;
    use crate::views::admin::groups::tests::{detail, group, result, showing};
    use conduit_protocol::AdminChangeOutcome;

    const ME: &str = "account-avery";

    fn reach(id: &str, models: i64) -> AdminGroupAccess {
        AdminGroupAccess {
            account_id: ME.into(),
            group_id: id.into(),
            models: AdminAccessList {
                items: vec![AdminAccessItem {
                    id: "m-lantern".into(),
                    name: "Lantern 8B".into(),
                }],
                total: models,
            },
            knowledge: AdminAccessList::default(),
            tools: AdminAccessList::default(),
            failure: None,
        }
    }

    fn failed(id: &str, failure: AdminReadFailure) -> AdminGroupAccess {
        AdminGroupAccess {
            failure: Some(failure),
            ..reach(id, 0)
        }
    }

    fn total(s: &GroupsState) -> Option<i64> {
        s.access.as_ref()?.read.as_ref().map(|r| r.models.total)
    }

    #[test]
    fn the_access_tab_keeps_what_it_showed_through_a_failed_read_and_takes_only_its_own_answer() {
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        assert!(s.access_wanted());
        let (g1, key) = s.access_request().unwrap();
        assert_eq!(key.group_id, "a");
        assert!(!s.access_wanted());
        assert!(s.access.as_ref().unwrap().reading());
        assert!(s.adopt_access(g1, reach("a", 5)));
        assert!(!s.access.as_ref().unwrap().reading());
        assert_eq!(total(&s), Some(5));
        // Try Again that fails: what was shown stays, said as not read.
        let (g2, _) = s.access_request().unwrap();
        assert!(s.adopt_access(g2, failed("a", AdminReadFailure::Unreachable)));
        let pane = s.access.clone().unwrap();
        assert_eq!(pane.said, Some(Said::Failed(AdminReadFailure::Unreachable)));
        assert_eq!(total(&s), Some(5));
        // An older request, or another group's answer, changes nothing.
        let (g3, _) = s.access_request().unwrap();
        assert!(!s.adopt_access(g2, reach("a", 9)));
        assert!(!s.adopt_access(g3, reach("b", 9)));
        assert!(s.adopt_access(g3, reach("a", 6)));
        assert_eq!(s.access.as_ref().unwrap().said, None);
        assert_eq!(total(&s), Some(6));
        // Entering the tab again reads again, keeping what it shows.
        let (g5, _) = s.access_request().unwrap();
        assert_eq!(total(&s), Some(6));
        assert!(s.adopt_access(g5, reach("a", 7)));
        assert_eq!(total(&s), Some(7));
        // Not an admin any more: the panel says so.
        let (g4, _) = s.access_request().unwrap();
        assert!(s.adopt_access(g4, failed("a", AdminReadFailure::NotAdmin)));
        assert!(s.not_admin);
        assert!(s.access_request().is_none());
    }

    fn show(s: &mut GroupsState, id: &str) {
        let (g, _) = s.select(id.into()).unwrap();
        s.adopt_detail(
            g,
            AdminGroupDetail {
                account_id: ME.into(),
                group_id: id.into(),
                group: Some(group(id, None)),
                failure: None,
            },
        );
        s.settle_drafts();
    }

    #[test]
    fn a_read_that_ends_without_an_answer_is_said_and_waits_for_the_next_entry() {
        let mut s = showing(vec![group("a", None)], "a");
        let (g, _) = s.access_request().unwrap();
        assert!(!s.access_wanted());
        // The session ended under it: said (no Loading for good), and not
        // read again by itself.
        s.access_dropped(g);
        let pane = s.access.clone().unwrap();
        assert!(pane.said == Some(Said::Unanswered) && !pane.reading());
        assert!(!s.access_wanted());
        assert!(!s.adopt_access(g, reach("a", 5)));
        // Entered again (or Try Again): read, and no longer said.
        let (g, _) = s.access_request().unwrap();
        assert!(s.adopt_access(g, reach("a", 5)));
        assert_eq!(s.access.as_ref().unwrap().said, None);
        // With a read held, one dropped keeps it, and isn't asked again.
        let (g, _) = s.access_request().unwrap();
        s.access_dropped(g);
        assert!(!s.access_wanted());
        assert_eq!(total(&s), Some(5));
    }

    #[test]
    fn only_the_newest_outcome_is_said() {
        let said = |s: &GroupsState| s.access.as_ref().unwrap().said;
        let mut s = showing(vec![group("a", None)], "a");
        let (g, _) = s.access_request().unwrap();
        assert!(s.adopt_access(g, reach("a", 5)));
        // Couldn't reach, then Try Again whose session ended: only that it
        // went unanswered is said, over the lists.
        let (g, _) = s.access_request().unwrap();
        s.adopt_access(g, failed("a", AdminReadFailure::Unreachable));
        let (g, _) = s.access_request().unwrap();
        s.access_dropped(g);
        assert_eq!(said(&s), Some(Said::Unanswered));
        // Unanswered, then Try Again that can't reach: only that.
        let (g, _) = s.access_request().unwrap();
        s.adopt_access(g, failed("a", AdminReadFailure::Unreachable));
        assert_eq!(said(&s), Some(Said::Failed(AdminReadFailure::Unreachable)));
        assert_eq!(total(&s), Some(5));
    }

    #[test]
    fn a_change_to_the_group_drops_the_read_out_and_reads_once_more() {
        let mut s = showing(vec![group("a", None)], "a");
        let (g, _) = s.access_request().unwrap();
        assert!(s.adopt_access(g, reach("a", 5)));
        // A read out (from before a parent change) when the change lands:
        // its answer is dropped, and the tab reads once more.
        let (old, _) = s.access_request().unwrap();
        s.start(GroupAction::Edit, Some("a".into()));
        assert!(s.adopt_change(result(
            AdminChangeOutcome::Made,
            "a",
            Some(detail(group("a", None)))
        )));
        assert!(!s.adopt_access(old, reach("a", 9)));
        assert!(s.access_wanted());
        let (g, _) = s.access_request().unwrap();
        assert!(!s.access_wanted());
        assert!(s.adopt_access(g, reach("a", 6)));
        assert_eq!(total(&s), Some(6));
        assert!(!s.access_wanted());
        // Not known: read again too. Refused (nothing changed): not.
        s.start(GroupAction::Edit, Some("a".into()));
        s.adopt_change(result(
            AdminChangeOutcome::Unknown,
            "a",
            Some(detail(group("a", None))),
        ));
        assert!(s.access_wanted());
        let (g, _) = s.access_request().unwrap();
        s.adopt_access(g, reach("a", 6));
        s.start(GroupAction::Edit, Some("a".into()));
        s.adopt_change(result(
            AdminChangeOutcome::Refused,
            "a",
            Some(detail(group("a", None))),
        ));
        assert!(!s.access_wanted());
    }

    #[test]
    fn the_access_tab_reads_whenever_its_group_is_shown_unread() {
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        let (g, _) = s.access_request().unwrap();
        s.adopt_access(g, reach("a", 5));
        // Another group: its own read, and a's late answer is dropped.
        let (g, _) = s.access_request().unwrap();
        show(&mut s, "b");
        assert!(s.access_wanted());
        assert!(!s.adopt_access(g, reach("a", 9)));
        let (g, key) = s.access_request().unwrap();
        assert_eq!(key.group_id, "b");
        assert!(s.adopt_access(g, reach("b", 2)));
        assert!(!s.access_wanted());
        // New Group, then the group again: read again.
        assert!(s.begin_create());
        s.settle_drafts();
        assert!(s.access.is_none());
        assert!(!s.access_wanted());
        assert!(s.access_request().is_none());
        s.cancel_create();
        show(&mut s, "b");
        assert!(s.access_wanted());
    }
}

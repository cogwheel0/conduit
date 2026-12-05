//! What the Admin Panel's Users pane holds, apart from drawing it.
//!
//! Every request it makes carries a generation; an answer for an older
//! one (an earlier page, sort or search) is dropped, so the table only
//! ever shows the latest question's answer. A selection is a person's id:
//! it survives a sort or a page change and never slides to whoever is now
//! at the same row. Approve is aimed at the id the inspector shows when it
//! is pressed, and holds its button until that change's own read-back
//! lands.
//!
//! Approve's states:
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | idle | `approving` none | Approve on a pending person shown |
//! | change out | `approving` = id | no Approve; reads of others go on; a read of the person asked before Approve is dropped, one asked during it waits behind the change at the daemon |
//! | read-back out | `approving` = id, `readback` = gen | the change's own answer never came (the daemon refused the call): only the read of the person asked for it settles the change |
//! | settled | `approving` none, `settled` = (fence, row) | the read-back is what the inspector and the row show: a read of the person started before it landed is dropped, and a page started before it landed (generation up to the fence) has the row put back; the notice says what the change left unknown |
//!
//! In short: a read is shown only if it started after the last change for
//! its person settled, and the person a change was aimed at is read back on
//! every path, whoever is selected.

use conduit_components::views::table::Sort;
use conduit_protocol::{
    AdminChangeOutcome, AdminChangeResult, AdminReadFailure, AdminRole, AdminRoleChange,
    AdminUserDetail, AdminUserPage, AdminUserQuery, AdminUserRef, AdminUserRow, AdminUserSort,
};

/// The table's columns, in order.
pub const COLUMNS: [AdminUserSort; 5] = [
    AdminUserSort::Name,
    AdminUserSort::Role,
    AdminUserSort::Email,
    AdminUserSort::LastActive,
    AdminUserSort::Created,
];

/// The order the panel opens with: oldest first, as the web's.
pub const FIRST_SORT: Sort = Sort {
    column: 4,
    descending: false,
};

/// The page as the latest answer left it.
#[derive(Clone, PartialEq)]
pub enum Listing {
    /// Asked, and nothing answered yet.
    Loading,
    Rows {
        rows: Vec<AdminUserRow>,
        page: usize,
        page_size: usize,
        total: usize,
    },
    Failed(AdminReadFailure),
}

/// A notice beside the inspector after Approve, true only while the
/// inspector shows the read that followed it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notice {
    /// The server didn't confirm the change; this shows what it has now.
    OutcomeUnknown,
    /// The server didn't confirm the change, and couldn't be read again.
    Unverified,
    /// The server refused the change; the person is still there.
    Refused,
}

/// The inspector's person.
#[derive(Clone, PartialEq)]
pub struct Shown {
    pub user_id: String,
    /// Null until read.
    pub detail: Option<AdminUserDetail>,
    /// What the change before this read left to say.
    pub notice: Option<Notice>,
}

// No Debug on these: they hold other people's names and emails.
#[derive(Clone)]
pub struct UsersState {
    pub account_id: String,
    pub query: String,
    pub sort: Sort,
    pub page: usize,
    pub listing: Listing,
    pub selected: Option<String>,
    pub shown: Option<Shown>,
    /// The id Approve was pressed for, until its read-back lands.
    pub approving: Option<String>,
    /// The account is no longer an admin: nothing more is asked.
    pub not_admin: bool,
    list_generation: u64,
    detail_generation: u64,
    /// The read asked for a change whose answer never came.
    readback: Option<u64>,
    /// A settled change's read-back row, and the last list request it
    /// outranks.
    settled: Option<(u64, AdminUserRow)>,
}

impl UsersState {
    pub fn new(account_id: String) -> Self {
        Self {
            account_id,
            query: String::new(),
            sort: FIRST_SORT,
            page: 1,
            listing: Listing::Loading,
            selected: None,
            shown: None,
            approving: None,
            not_admin: false,
            list_generation: 0,
            detail_generation: 0,
            readback: None,
            settled: None,
        }
    }

    /// A new list request for the query, sort and page as they stand.
    pub fn list_request(&mut self) -> (u64, AdminUserQuery) {
        self.list_generation += 1;
        if !matches!(self.listing, Listing::Rows { .. }) {
            self.listing = Listing::Loading;
        }
        (
            self.list_generation,
            AdminUserQuery {
                account_id: self.account_id.clone(),
                query: self.query.trim().to_string(),
                sort: COLUMNS[self.sort.column.min(COLUMNS.len() - 1)],
                descending: self.sort.descending,
                page: self.page as i64,
            },
        )
    }

    /// A changed search starts again from the first page.
    pub fn set_query(&mut self, query: String) -> bool {
        let changed = query.trim() != self.query.trim();
        self.query = query;
        if changed {
            self.page = 1;
        }
        changed
    }

    /// A changed sort starts again from the first page.
    pub fn set_sort(&mut self, sort: Sort) {
        self.sort = sort;
        self.page = 1;
    }

    pub fn set_page(&mut self, page: usize) {
        self.page = page.max(1);
    }

    /// The answer to request `generation`; false (and nothing changed) when
    /// a newer request is out, or it answers for another account.
    pub fn adopt_page(&mut self, generation: u64, page: AdminUserPage) -> bool {
        if generation != self.list_generation || page.account_id != self.account_id {
            return false;
        }
        self.listing = match page.failure {
            Some(AdminReadFailure::NotAdmin) => {
                self.not_admin = true;
                Listing::Failed(AdminReadFailure::NotAdmin)
            }
            Some(f) => Listing::Failed(f),
            None => {
                // The server's page: the last one when the one asked for went
                // past the end.
                self.page = page.page.max(1) as usize;
                let mut rows = page.items;
                match &self.settled {
                    // Asked before the change: its read-back outranks it.
                    Some((fence, settled)) if generation <= *fence => {
                        if let Some(row) = rows.iter_mut().find(|r| r.id == settled.id) {
                            *row = settled.clone();
                        }
                    }
                    Some(_) => self.settled = None,
                    None => {}
                }
                Listing::Rows {
                    rows,
                    page: self.page,
                    page_size: page.page_size.max(1) as usize,
                    total: page.total.max(0) as usize,
                }
            }
        };
        true
    }

    pub fn rows(&self) -> &[AdminUserRow] {
        match &self.listing {
            Listing::Rows { rows, .. } => rows,
            _ => &[],
        }
    }

    /// The selected person's row on this page, if they are on it.
    pub fn selected_index(&self) -> Option<usize> {
        let id = self.selected.as_deref()?;
        self.rows().iter().position(|r| r.id == id)
    }

    /// Selects the row at `index` on this page; a detail request for them
    /// when the selection changed.
    pub fn select_index(&mut self, index: usize) -> Option<(u64, AdminUserRef)> {
        let id = self.rows().get(index)?.id.clone();
        self.select(id)
    }

    /// Selects the person `id`; a detail request when the selection changed.
    pub fn select(&mut self, id: String) -> Option<(u64, AdminUserRef)> {
        if self.selected.as_deref() == Some(id.as_str()) {
            return None;
        }
        self.selected = Some(id.clone());
        self.shown = Some(Shown {
            user_id: id,
            detail: None,
            notice: None,
        });
        self.detail_request()
    }

    /// A detail request for the selected person (Try Again too).
    pub fn detail_request(&mut self) -> Option<(u64, AdminUserRef)> {
        let id = self.selected.clone()?;
        self.detail_generation += 1;
        Some((
            self.detail_generation,
            AdminUserRef {
                account_id: self.account_id.clone(),
                user_id: id,
            },
        ))
    }

    /// The answer to detail request `generation`: shown only while it is
    /// the latest and is for the person still selected.
    pub fn adopt_detail(&mut self, generation: u64, detail: AdminUserDetail) -> bool {
        if self.readback == Some(generation)
            && detail.account_id == self.account_id
            && self.approving.as_deref() == Some(detail.user_id.as_str())
        {
            // The read that settles a change whose answer never came.
            let outcome = AdminChangeOutcome::Unknown;
            return self.settle(outcome, detail, false);
        }
        if generation != self.detail_generation
            || detail.account_id != self.account_id
            || self.selected.as_deref() != Some(detail.user_id.as_str())
        {
            return false;
        }
        if detail.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        self.patch_row(&detail);
        self.shown = Some(Shown {
            user_id: detail.user_id.clone(),
            detail: Some(detail),
            notice: None,
        });
        true
    }

    /// Whether the inspector offers Approve now: it shows a read person whose
    /// role is `pending`, and no Approve is out. A role this app does not
    /// know offers no change.
    pub fn can_approve(&self) -> bool {
        self.approving.is_none() && !self.not_admin && self.approvable().is_some()
    }

    /// Whether Approve is shown at all: the inspector's person is pending
    /// (greyed while an Approve is out).
    pub fn shows_approve(&self) -> bool {
        self.approvable().is_some() || self.approving.is_some()
    }

    fn approvable(&self) -> Option<&str> {
        let shown = self.shown.as_ref()?;
        let user = shown.detail.as_ref()?.user.as_ref()?;
        (user.role == "pending" && self.selected.as_deref() == Some(shown.user_id.as_str()))
            .then_some(shown.user_id.as_str())
    }

    /// Approve pressed: the change for the person the inspector shows, its
    /// button held until the answer.
    pub fn approve_request(&mut self) -> Option<AdminRoleChange> {
        if !self.can_approve() {
            return None;
        }
        let id = self.approvable()?.to_string();
        self.approving = Some(id.clone());
        // A detail read still out is older than the change: dropped.
        self.detail_generation += 1;
        self.readback = None;
        Some(AdminRoleChange {
            account_id: self.account_id.clone(),
            user_id: id,
            role: AdminRole::User,
        })
    }

    /// Approve's answer failed to arrive at all (the daemon refused it):
    /// the button is given back; the inspector reads the person again.
    pub fn approve_failed(&mut self) -> Option<(u64, AdminUserRef)> {
        let id = self.approving.clone()?;
        // Held until this read lands: until then it isn't known whether the
        // change was made.
        self.detail_generation += 1;
        self.readback = Some(self.detail_generation);
        Some((
            self.detail_generation,
            AdminUserRef {
                account_id: self.account_id.clone(),
                user_id: id,
            },
        ))
    }

    /// The change's answer, with the read that followed it. The row and the
    /// inspector show that read; a notice says what the change left unknown.
    pub fn adopt_change(&mut self, result: AdminChangeResult) -> bool {
        let detail = result.detail;
        if detail.account_id != self.account_id
            || self.approving.as_deref() != Some(detail.user_id.as_str())
            || self.readback.is_some()
        {
            return false;
        }
        self.settle(result.outcome, detail, result.not_admin)
    }

    /// The change for `detail`'s person is over: its read-back is what the
    /// row and (for the person shown) the inspector show from now on.
    fn settle(
        &mut self,
        outcome: AdminChangeOutcome,
        detail: AdminUserDetail,
        not_admin: bool,
    ) -> bool {
        self.approving = None;
        self.readback = None;
        if not_admin || detail.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        self.patch_row(&detail);
        // Every page asked until now started before this read-back.
        self.settled = detail.user.clone().map(|row| (self.list_generation, row));
        if self.selected.as_deref() == Some(detail.user_id.as_str()) {
            // A read of this person still out is older than this read-back.
            self.detail_generation += 1;
            let notice = match (outcome, detail.failure) {
                (AdminChangeOutcome::Unknown, None) => Some(Notice::OutcomeUnknown),
                (AdminChangeOutcome::Unknown, Some(_)) => Some(Notice::Unverified),
                (AdminChangeOutcome::Refused, None) if !not_admin => Some(Notice::Refused),
                _ => None,
            };
            self.shown = Some(Shown {
                user_id: detail.user_id.clone(),
                detail: Some(detail),
                notice,
            });
        }
        true
    }

    /// The row of the person a read was for shows what the read found. One
    /// the server no longer has stays until the page is read again.
    fn patch_row(&mut self, detail: &AdminUserDetail) {
        let Some(user) = detail.user.clone() else {
            return;
        };
        if let Listing::Rows { rows, .. } = &mut self.listing
            && let Some(row) = rows.iter_mut().find(|r| r.id == user.id)
        {
            *row = user;
        }
    }

    /// The inspector's person is no longer on the server: the page is read
    /// again and the selection let go.
    pub fn take_gone(&mut self) -> bool {
        let gone = self
            .shown
            .as_ref()
            .and_then(|s| s.detail.as_ref())
            .is_some_and(|d| d.failure == Some(AdminReadFailure::NotFound));
        if gone {
            self.selected = None;
            self.shown = None;
        }
        gone
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ME: &str = "account-avery";

    fn person(id: &str, role: &str) -> AdminUserRow {
        AdminUserRow {
            id: id.into(),
            name: format!("Person {id}"),
            email: format!("{id}@example.test"),
            role: role.into(),
            last_active_at: 0,
            created_at: 0,
        }
    }

    fn page(rows: Vec<AdminUserRow>, page: i64, total: i64) -> AdminUserPage {
        AdminUserPage {
            account_id: ME.into(),
            query: String::new(),
            sort: AdminUserSort::Created,
            descending: false,
            page,
            page_size: 30,
            total,
            items: rows,
            failure: None,
        }
    }

    fn detail(id: &str, role: &str) -> AdminUserDetail {
        AdminUserDetail {
            account_id: ME.into(),
            user_id: id.into(),
            user: Some(person(id, role)),
            groups: vec![],
            is_active: false,
            failure: None,
        }
    }

    fn change(outcome: AdminChangeOutcome, detail: AdminUserDetail) -> AdminChangeResult {
        AdminChangeResult {
            outcome,
            detail,
            not_admin: false,
        }
    }

    /// A page with `rows`, and `id` selected and read as pending.
    fn showing_pending(rows: Vec<AdminUserRow>, id: &str) -> UsersState {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.list_request();
        s.adopt_page(g, page(rows, 1, 2));
        let (gd, _) = s.select(id.into()).unwrap();
        assert!(s.adopt_detail(gd, detail(id, "pending")));
        s
    }

    #[test]
    fn an_answer_for_an_older_page_sort_or_search_is_dropped() {
        let mut s = UsersState::new(ME.into());
        let (first, _) = s.list_request();
        s.set_sort(Sort {
            column: 0,
            descending: false,
        });
        let (second, q) = s.list_request();
        assert_eq!(q.sort, AdminUserSort::Name);
        assert!(!s.adopt_page(first, page(vec![person("a", "user")], 1, 1)));
        assert!(s.listing == Listing::Loading);
        assert!(s.adopt_page(second, page(vec![person("b", "user")], 1, 1)));
        assert_eq!(s.rows()[0].id, "b");
        // Another account's answer, even to the latest request.
        let (third, _) = s.list_request();
        let mut theirs = page(vec![person("c", "user")], 1, 1);
        theirs.account_id = "account-riley".into();
        assert!(!s.adopt_page(third, theirs));
        assert_eq!(s.rows()[0].id, "b");
    }

    #[test]
    fn a_selection_is_a_person_not_a_row() {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.list_request();
        s.adopt_page(
            g,
            page(vec![person("a", "user"), person("b", "pending")], 1, 2),
        );
        assert!(s.select_index(1).is_some());
        // Sorted the other way: b is first now, and still the one selected.
        s.set_sort(Sort {
            column: 0,
            descending: true,
        });
        let (g, _) = s.list_request();
        s.adopt_page(
            g,
            page(vec![person("b", "pending"), person("a", "user")], 1, 2),
        );
        assert_eq!(s.selected.as_deref(), Some("b"));
        assert_eq!(s.selected_index(), Some(0));
        // On a page without them: still selected, on no row.
        s.set_page(2);
        let (g, _) = s.list_request();
        s.adopt_page(g, page(vec![person("c", "user")], 2, 31));
        assert_eq!(s.selected.as_deref(), Some("b"));
        assert_eq!(s.selected_index(), None);
    }

    #[test]
    fn a_detail_read_shows_only_for_the_person_still_selected() {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.list_request();
        s.adopt_page(
            g,
            page(vec![person("a", "user"), person("b", "pending")], 1, 2),
        );
        let (ga, _) = s.select_index(0).unwrap();
        let (gb, _) = s.select_index(1).unwrap();
        assert!(!s.adopt_detail(ga, detail("a", "user")));
        // Even the latest answer is not shown for someone else.
        assert!(!s.adopt_detail(gb, detail("a", "user")));
        assert!(s.adopt_detail(gb, detail("b", "pending")));
        assert!(s.can_approve());
    }

    #[test]
    fn approve_is_aimed_at_the_shown_person_and_held_until_its_read_back() {
        let mut s = showing_pending(vec![person("a", "user"), person("b", "pending")], "b");
        let asked_before = s.detail_request().unwrap().0;
        let c = s.approve_request().unwrap();
        assert_eq!((c.user_id.as_str(), c.role), ("b", AdminRole::User));
        assert_eq!(c.account_id, ME);
        // Held: a second press asks nothing.
        assert!(s.approve_request().is_none());
        assert!(!s.can_approve() && s.shows_approve());
        // A detail read asked before the change is older than it.
        assert!(!s.adopt_detail(asked_before, detail("b", "pending")));
        // Its own read-back lands: the row and the inspector show it.
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("b", "user"))));
        assert!(s.approving.is_none());
        assert_eq!(s.rows()[1].role, "user");
        assert_eq!(s.shown.as_ref().unwrap().notice, None);
        assert!(!s.shows_approve());
    }

    #[test]
    fn a_change_not_known_says_so_only_with_the_read_that_followed_it() {
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.adopt_change(change(AdminChangeOutcome::Unknown, detail("b", "user")));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );
        // Read again (Try Again, or reselected): the notice goes.
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(g, detail("b", "user"));
        assert_eq!(s.shown.as_ref().unwrap().notice, None);

        // Not known, and the read back failed too: nothing earlier shown as
        // current.
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.adopt_change(change(
            AdminChangeOutcome::Unknown,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::Unreachable),
                ..detail("b", "pending")
            },
        ));
        let shown = s.shown.as_ref().unwrap();
        assert_eq!(shown.notice, Some(Notice::Unverified));
        assert!(shown.detail.as_ref().unwrap().user.is_none());
        assert_eq!(s.rows()[0].role, "pending");
    }

    #[test]
    fn approve_answered_after_the_selection_moved_updates_the_row_not_the_inspector() {
        let mut s = showing_pending(vec![person("a", "user"), person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.select_index(0).unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Unknown, detail("b", "user"))));
        assert_eq!(s.rows()[1].role, "user");
        assert_eq!(s.shown.as_ref().unwrap().user_id, "a");
        assert_eq!(s.shown.as_ref().unwrap().notice, None);
    }

    #[test]
    fn approve_refused_for_someone_deleted_meanwhile_lets_them_go() {
        let mut s = showing_pending(vec![person("a", "user"), person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.adopt_change(change(
            AdminChangeOutcome::Refused,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::NotFound),
                ..detail("b", "pending")
            },
        ));
        assert!(s.take_gone());
        assert!(s.selected.is_none() && s.shown.is_none());
    }

    #[test]
    fn approve_refused_for_someone_still_there_says_so_with_their_read() {
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.adopt_change(change(AdminChangeOutcome::Refused, detail("b", "pending")));
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Refused));
        assert!(s.can_approve());
    }

    #[test]
    fn a_read_of_the_person_asked_while_approve_ran_never_undoes_its_read_back() {
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        s.approve_request().unwrap();
        s.select("b".into()).unwrap();
        // Back to the approved person while the change runs: a new read.
        let (again, _) = s.select("a".into()).unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Unknown, detail("a", "user"))));
        // That read, landing after the read-back with what it saw before.
        assert!(!s.adopt_detail(again, detail("a", "pending")));
        let shown = s.shown.as_ref().unwrap();
        assert_eq!(
            shown.detail.as_ref().unwrap().user.as_ref().unwrap().role,
            "user"
        );
        assert_eq!(shown.notice, Some(Notice::OutcomeUnknown));
        assert!(!s.can_approve());
    }

    #[test]
    fn a_page_started_before_the_read_back_landed_never_undoes_it() {
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        let (before, _) = s.list_request();
        s.approve_request().unwrap();
        let (during, _) = s.list_request();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        // The older of the two is dropped as any stale page is.
        assert!(!s.adopt_page(before, page(vec![person("a", "pending")], 1, 1)));
        // One asked while the change ran, landing after its read-back.
        assert!(s.adopt_page(
            during,
            page(vec![person("a", "pending"), person("b", "user")], 1, 2)
        ));
        assert_eq!(s.rows()[0].role, "user");
        // A page asked after the change settled shows what it read.
        let (after, _) = s.list_request();
        assert!(s.adopt_page(after, page(vec![person("a", "admin")], 1, 1)));
        assert_eq!(s.rows()[0].role, "admin");

        // A page asked before Approve, still the latest, landing after.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        let (before, _) = s.list_request();
        s.approve_request().unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Unknown, detail("a", "user"))));
        assert!(s.adopt_page(before, page(vec![person("a", "pending")], 1, 1)));
        assert_eq!(s.rows()[0].role, "user");
    }

    #[test]
    fn approve_whose_answer_never_came_stays_held_until_its_read_back_lands() {
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        s.approve_request().unwrap();
        let (readback, r) = s.approve_failed().unwrap();
        assert_eq!(r.user_id, "a");
        // Not known yet: still held, the old Pending not offered again.
        assert!(!s.can_approve());
        assert!(s.approve_request().is_none());
        // The selection moves on; the read-back still settles the change.
        s.select("b".into()).unwrap();
        assert!(s.adopt_detail(readback, detail("a", "user")));
        assert!(s.approving.is_none());
        assert_eq!(s.rows()[0].role, "user");
        assert_eq!(s.shown.as_ref().unwrap().user_id, "b");

        // Read back on the same person: shown with the not-known notice.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (readback, _) = s.approve_failed().unwrap();
        assert!(s.adopt_detail(readback, detail("a", "user")));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );

        // And the read-back failed too: unverified, nothing shown as current.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (readback, _) = s.approve_failed().unwrap();
        assert!(s.adopt_detail(
            readback,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::Unreachable),
                ..detail("a", "pending")
            }
        ));
        assert!(s.approving.is_none());
        let shown = s.shown.as_ref().unwrap();
        assert_eq!(shown.notice, Some(Notice::Unverified));
        assert!(shown.detail.as_ref().unwrap().user.is_none());
    }

    #[test]
    fn a_role_this_app_does_not_know_offers_no_change() {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.list_request();
        s.adopt_page(g, page(vec![person("x", "superuser")], 1, 1));
        let (gx, _) = s.select_index(0).unwrap();
        s.adopt_detail(gx, detail("x", "superuser"));
        assert!(!s.can_approve() && !s.shows_approve());
        assert!(s.approve_request().is_none());
    }

    #[test]
    fn not_an_admin_any_more_stops_approve() {
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        let (g, _) = s.list_request();
        let mut refused = page(vec![], 1, 0);
        refused.failure = Some(AdminReadFailure::NotAdmin);
        assert!(s.adopt_page(g, refused));
        assert!(s.not_admin);
        assert!(s.approve_request().is_none());
    }

    #[test]
    fn the_page_the_server_answered_is_the_page_shown() {
        let mut s = UsersState::new(ME.into());
        s.set_page(3);
        let (g, q) = s.list_request();
        assert_eq!(q.page, 3);
        assert!(s.adopt_page(g, page(vec![person("a", "user")], 2, 31)));
        assert_eq!(s.page, 2);
        // A new search goes back to the first page; the same one does not.
        assert!(s.set_query("ju".into()));
        assert_eq!(s.page, 1);
        s.set_page(2);
        assert!(!s.set_query(" ju ".into()));
        assert_eq!(s.page, 2);
    }
}

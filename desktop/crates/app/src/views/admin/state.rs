//! What the Admin Panel's Users pane holds, apart from drawing it.
//!
//! Every request it makes carries a generation; an answer for an older
//! one (an earlier page, sort or search) is dropped, so the table only
//! ever shows the latest question's answer. A selection is a person's id:
//! it survives a sort or a page change and never slides to whoever is now
//! at the same row. Approve is aimed at the id the inspector shows when it
//! is pressed.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | idle | `approving` none | Approve on a pending person shown, read after the last change for them ended |
//! | change out | `approving` = id | no Approve; a read of the person asked before Approve is dropped |
//!
//! The change call ends with an answer or an error, and either way Approve
//! is let go. Every page still out is dropped and the page asked for again
//! (`take_refresh`), so the table is only ever drawn from a page asked after
//! the last change ended; until it lands the rows stay as they were. If the
//! person is still selected, the inspector shows the read the answer carries
//! or, with no answer, nothing of theirs until an ordinary read of them
//! lands; a read of them asked earlier is dropped. Someone else selected is
//! left alone. So a Pending read from before a change never offers Approve.
//!
//! Selecting the selected person again reads them only when nothing of
//! theirs is shown and no read of them is out (`detail_out`, which ends with
//! the read's answer, its failure of any kind, or a newer request).
//! A change not known stays marked unchecked (`unverified`) through failed
//! reads, until a read of the person succeeds or someone else is selected.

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
    /// The id Approve was pressed for, until the change call ends.
    pub approving: Option<String>,
    /// The account is no longer an admin: nothing more is asked.
    pub not_admin: bool,
    list_generation: u64,
    detail_generation: u64,
    /// The latest detail request is still out.
    detail_out: bool,
    /// The person whose change ended without it being known whether it was
    /// made, until a read of them succeeds or someone else is selected.
    unverified: Option<String>,
    /// A change ended: the page is to be asked for again.
    refresh: bool,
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
            detail_out: false,
            unverified: None,
            refresh: false,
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
                Listing::Rows {
                    rows: page.items,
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

    /// Selects the person `id`; a detail request when the selection changed,
    /// or when nothing of the selected person is shown and no read of them
    /// is out (one that ended with nothing to show). A row is selected on
    /// mouse-down and again on the click, which then asks nothing.
    pub fn select(&mut self, id: String) -> Option<(u64, AdminUserRef)> {
        if self.selected.as_deref() == Some(id.as_str()) {
            if self.detail_out || self.shown.as_ref().is_some_and(|s| s.detail.is_some()) {
                return None;
            }
        } else {
            self.unverified = None;
            self.selected = Some(id.clone());
            self.shown = Some(Shown {
                user_id: id,
                detail: None,
                notice: None,
            });
        }
        self.detail_request()
    }

    /// A detail request for the selected person (Try Again too).
    pub fn detail_request(&mut self) -> Option<(u64, AdminUserRef)> {
        let id = self.selected.clone()?;
        self.detail_generation += 1;
        self.detail_out = true;
        Some((
            self.detail_generation,
            AdminUserRef {
                account_id: self.account_id.clone(),
                user_id: id,
            },
        ))
    }

    /// Detail request `generation` ended with nothing to adopt (the session
    /// ended, or it was never sent).
    pub fn read_ended(&mut self, generation: u64) {
        if generation == self.detail_generation {
            self.detail_out = false;
        }
    }

    /// Every detail read still out is older than what happened now.
    fn drop_detail_reads(&mut self) {
        self.detail_generation += 1;
        self.detail_out = false;
    }

    /// The answer to detail request `generation`: shown only while it is
    /// the latest and is for the person still selected.
    pub fn adopt_detail(&mut self, generation: u64, detail: AdminUserDetail) -> bool {
        self.read_ended(generation);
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
        // Until a read succeeds, a change not known stays unchecked; the
        // first read that does says it shows what the server has now.
        let notice = (self.unverified.as_deref() == Some(detail.user_id.as_str())).then(|| {
            if detail.user.is_some() {
                self.unverified = None;
                Notice::OutcomeUnknown
            } else {
                Notice::Unverified
            }
        });
        self.shown = Some(Shown {
            user_id: detail.user_id.clone(),
            detail: Some(detail),
            notice,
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
        self.drop_detail_reads();
        Some(AdminRoleChange {
            account_id: self.account_id.clone(),
            user_id: id,
            role: AdminRole::User,
        })
    }

    /// The change call failed with no answer (the daemon refused it): it
    /// isn't known whether it was made. The person, if still selected, is
    /// read again as usual; nothing of theirs is shown until that lands.
    pub fn approve_failed(&mut self) -> Option<(u64, AdminUserRef)> {
        let id = self.end_change()?;
        self.unverified = Some(id.clone());
        self.shown = Some(Shown {
            user_id: id,
            detail: None,
            notice: Some(Notice::Unverified),
        });
        if self.not_admin {
            self.drop_detail_reads();
            return None;
        }
        self.detail_request()
    }

    /// The change's answer, with the read that followed it. The inspector
    /// shows that read if the person is still selected, with a notice of
    /// what the change left unknown; the row waits for the page asked for
    /// again.
    pub fn adopt_change(&mut self, result: AdminChangeResult) -> bool {
        let detail = result.detail;
        if detail.account_id != self.account_id
            || self.approving.as_deref() != Some(detail.user_id.as_str())
        {
            return false;
        }
        if result.not_admin || detail.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        if self.end_change().is_some() {
            self.drop_detail_reads();
            self.unverified = None;
            let notice = match (result.outcome, detail.failure) {
                (AdminChangeOutcome::Unknown, None) => Some(Notice::OutcomeUnknown),
                (AdminChangeOutcome::Unknown, Some(_)) => {
                    self.unverified = Some(detail.user_id.clone());
                    Some(Notice::Unverified)
                }
                (AdminChangeOutcome::Refused, None | Some(AdminReadFailure::Unreachable))
                    if !self.not_admin =>
                {
                    Some(Notice::Refused)
                }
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

    /// The change call ended: Approve is let go and the page is to be asked
    /// for again. The person's id, if they are still selected.
    fn end_change(&mut self) -> Option<String> {
        let id = self.approving.take()?;
        self.list_generation += 1;
        self.refresh = true;
        (self.selected.as_deref() == Some(id.as_str())).then_some(id)
    }

    /// The account is an admin again (or its role is to be asked again):
    /// the selected person is read again, as nothing of theirs is held.
    pub fn admin_back(&mut self) -> Option<(u64, AdminUserRef)> {
        self.not_admin = false;
        self.detail_request()
    }

    /// Whether a change ended since the last call: the page is to be asked
    /// for again.
    pub fn take_refresh(&mut self) -> bool {
        std::mem::take(&mut self.refresh)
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
    fn approve_is_aimed_at_the_shown_person_and_held_until_the_change_ends() {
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
        // Its own read-back lands: the inspector shows it, and the page is
        // asked for again; the row waits for that page.
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("b", "user"))));
        assert!(s.approving.is_none());
        assert_eq!(s.rows()[1].role, "pending");
        assert!(s.take_refresh());
        assert!(!s.take_refresh());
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
    fn approve_answered_after_the_selection_moved_asks_for_the_page_not_the_inspector() {
        let mut s = showing_pending(vec![person("a", "user"), person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.select_index(0).unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Unknown, detail("b", "user"))));
        assert!(s.take_refresh());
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

        // Refused, and the read back could not reach the server: the
        // refusal is still said.
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        s.approve_request().unwrap();
        s.adopt_change(change(
            AdminChangeOutcome::Refused,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::Unreachable),
                ..detail("b", "pending")
            },
        ));
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Refused));
        assert!(s.approving.is_none());
    }

    #[test]
    fn approve_whose_read_back_cannot_start_is_released_not_left_locked() {
        let mut s = showing_pending(vec![person("b", "pending")], "b");
        s.approve_request().unwrap();
        // A page asked before Approve answers that the account is no longer
        // an admin; then the change call itself fails.
        let (g, _) = s.list_request();
        let mut refused = page(vec![], 1, 0);
        refused.failure = Some(AdminReadFailure::NotAdmin);
        s.adopt_page(g, refused);
        assert!(s.approve_failed().is_none());
        // Not held: it may have gone out, which the notice says.
        assert!(s.approving.is_none());
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Unverified));
        // Admin access back: Approve is offered again once the person is read.
        assert!(s.take_refresh());
        let (g, r) = s.admin_back().unwrap();
        assert_eq!(r.user_id, "b");
        // The Pending read before the change offers nothing: only a read
        // after it does.
        assert!(!s.can_approve());
        assert!(s.adopt_detail(g, detail("b", "pending")));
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
    fn a_page_asked_before_a_change_settled_is_dropped_for_a_fresh_one() {
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        s.approve_request().unwrap();
        let (during, _) = s.list_request();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert!(s.take_refresh());
        // Asked while the change ran, landing after it settled.
        assert!(!s.adopt_page(
            during,
            page(vec![person("a", "pending"), person("b", "user")], 1, 2)
        ));
        let (after, _) = s.list_request();
        assert!(s.adopt_page(after, page(vec![person("a", "admin")], 1, 1)));
        assert_eq!(s.rows()[0].role, "admin");

        // Two approvals settle before one page asked earlier lands.
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "pending")], "a");
        let (before, _) = s.list_request();
        s.approve_request().unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert!(s.take_refresh());
        let (g, _) = s.select("b".into()).unwrap();
        assert!(s.adopt_detail(g, detail("b", "pending")));
        s.approve_request().unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("b", "user"))));
        assert!(s.take_refresh());
        assert!(!s.adopt_page(
            before,
            page(vec![person("a", "pending"), person("b", "pending")], 1, 2)
        ));
        let (fresh, _) = s.list_request();
        assert!(s.adopt_page(
            fresh,
            page(vec![person("a", "user"), person("b", "user")], 1, 2)
        ));
        assert!(s.rows().iter().all(|r| r.role == "user"));
    }

    #[test]
    fn approve_whose_answer_never_came_is_let_go_and_the_selected_person_read_as_usual() {
        // The person approved is still selected: an ordinary read of them,
        // nothing held, and nothing offered until it lands.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (g, r) = s.approve_failed().unwrap();
        assert_eq!(r.user_id, "a");
        assert!(s.approving.is_none());
        assert!(s.take_refresh());
        assert!(!s.can_approve());
        assert!(s.adopt_detail(g, detail("a", "user")));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );

        // That read fails: its ordinary failed state, still not known.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (g, _) = s.approve_failed().unwrap();
        assert!(s.adopt_detail(
            g,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::Unreachable),
                ..detail("a", "pending")
            }
        ));
        let shown = s.shown.as_ref().unwrap();
        assert_eq!(shown.notice, Some(Notice::Unverified));
        assert!(shown.detail.as_ref().unwrap().user.is_none());
        // Try Again fails as well, twice: still not checked. The first read
        // that succeeds says what the server has now.
        for _ in 0..2 {
            let (g, _) = s.detail_request().unwrap();
            assert!(s.adopt_detail(
                g,
                AdminUserDetail {
                    user: None,
                    failure: Some(AdminReadFailure::Unreachable),
                    ..detail("a", "pending")
                }
            ));
            assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Unverified));
        }
        let (g, _) = s.detail_request().unwrap();
        assert!(s.adopt_detail(g, detail("a", "user")));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );
        let (g, _) = s.detail_request().unwrap();
        assert!(s.adopt_detail(g, detail("a", "user")));
        assert_eq!(s.shown.as_ref().unwrap().notice, None);

        // It ends in auth.sessionExpired, so nothing is adopted: nothing is
        // held, and selecting the selected row again reads them again. A
        // row is selected on mouse-down and again on the click: while that
        // read is out, the click asks nothing more.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (g, _) = s.approve_failed().unwrap();
        assert!(s.select("a".into()).is_none());
        s.read_ended(g);
        assert!(s.approving.is_none() && !s.can_approve());
        let (g, r) = s.select("a".into()).unwrap();
        assert_eq!(r.user_id, "a");
        assert!(s.select("a".into()).is_none());
        assert!(s.adopt_detail(g, detail("a", "pending")));
        assert!(s.can_approve());

        // Someone else is selected, with their read still out: nothing is
        // read for the person approved, and the other read lands.
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        s.approve_request().unwrap();
        let (gb, _) = s.select("b".into()).unwrap();
        assert!(s.approve_failed().is_none());
        assert!(s.approving.is_none());
        assert!(s.adopt_detail(gb, detail("b", "user")));
        assert_eq!(s.shown.as_ref().unwrap().user_id, "b");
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

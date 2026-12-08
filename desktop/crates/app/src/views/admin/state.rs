//! What the Admin Panel's Users pane holds, apart from drawing it.
//!
//! Every request it makes carries a generation; an answer for an older
//! one (an earlier page, sort or search) is dropped, so the table only
//! ever shows the latest question's answer. A selection is a person's id:
//! it survives a sort or a page change and never slides to whoever is now
//! at the same row. A change is aimed at the id the inspector shows when it
//! is asked for.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | idle | `changing` none | the changes [`UsersState::can_change`] offers, from a read of the selected person made after the last change for them ended |
//! | asking | `changing` none, a sheet's [`Asked`] out | nothing sent until Yes, and then only if [`UsersState::confirmed`] still holds (same person selected, no change ended since, still offered) |
//! | editing | `editing` = the person and what was shown | Save sends only the fields changed since then |
//! | adding | `adding` some, nobody selected | Create sends the new person |
//! | change out | `changing` = action and person (none for Add) | no other change anywhere in the window; reads go on, and a read of the person asked before the change is dropped |
//!
//! One change at a time in the window: while one is out every change control
//! is greyed, another person's too (the daemon runs them one at a time).
//! The change call ends with an answer or an error, and either way the hold
//! goes ([`UsersState::end_change`]). Every page still out is dropped and the
//! page asked for again (`take_refresh`), so the table is only ever drawn
//! from a page asked after the last change ended; until it lands the rows
//! stay as they were. If the person is still selected, the inspector shows
//! the read the answer carries or, with no answer, nothing of theirs until
//! an ordinary read of them lands; a read of them asked earlier is dropped.
//! Someone else selected is left alone. So a read from before a change never
//! offers another.
//!
//! Selecting the selected person again reads them only when nothing of
//! theirs is shown and no read of them is out (`detail_out`, which ends with
//! the read's answer, its failure of any kind, or a newer request).
//! A change not known stays marked unchecked (`unverified`) through failed
//! reads, until a read of the person succeeds or someone else is selected.
//! A draft (an edit, Add User, a password) belongs to the window's account
//! and to the person it was begun on; selecting someone else ends it.

use conduit_components::views::table::Sort;
use conduit_protocol::{
    AdminAddResult, AdminChangeOutcome, AdminChangeResult, AdminPasswordChange, AdminReadFailure,
    AdminRefusal, AdminRole, AdminRoleChange, AdminUserDetail, AdminUserEdit, AdminUserNew,
    AdminUserPage, AdminUserQuery, AdminUserRef, AdminUserRow, AdminUserSort,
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

/// A notice after a change, true only while the inspector (or the Add User
/// form) shows the read that followed it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notice {
    /// The server didn't confirm the change; this shows what it has now.
    OutcomeUnknown,
    /// The server didn't confirm the change, and couldn't be read again.
    Unverified,
    /// The server refused the change; the person is still there.
    Refused,
    /// Refused: another account has the email.
    EmailTaken,
    /// Refused: the server doesn't read the email as an address.
    InvalidEmail,
    /// Refused: the password breaks the server's rule.
    Password,
    /// An add whose outcome isn't known: there is no person to read back,
    /// and the list (asked for again) is the evidence.
    AddUnknown,
    /// A password was set.
    PasswordSet,
    /// The person was signed out on every device.
    SignedOut,
    /// The change was made, but the person couldn't be read again: they
    /// show as last read.
    MadeUnread,
}

impl Notice {
    fn refused(refusal: Option<AdminRefusal>) -> Self {
        match refusal {
            Some(AdminRefusal::EmailTaken) => Self::EmailTaken,
            Some(AdminRefusal::InvalidEmail) => Self::InvalidEmail,
            Some(AdminRefusal::Password) => Self::Password,
            _ => Self::Refused,
        }
    }
}

/// What a change does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    /// A pending person's role becomes user.
    Approve,
    Role(AdminRole),
    Edit,
    Password,
    SignOut,
    Delete,
    Add,
}

impl Action {
    /// Whether a sheet asks before it is sent: making someone an admin, and
    /// the ones that can't be taken back.
    pub fn asks_first(self) -> bool {
        matches!(
            self,
            Self::Role(AdminRole::Admin) | Self::Password | Self::SignOut | Self::Delete
        )
    }
}

/// The change out, until its call ends. `target` is none for Add.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Change {
    pub action: Action,
    pub target: Option<String>,
}

/// A sheet's question: good for the person it named, and only while no
/// change ended since it was asked.
#[derive(Clone, PartialEq)]
pub struct Asked {
    pub action: Action,
    pub user_id: String,
    /// The name the sheet says, from the read it was asked from.
    pub name: String,
    ended: u64,
}

/// A change sent after a sheet's Yes.
#[derive(Clone)]
pub enum AskedChange {
    Role(AdminRoleChange),
    Password(AdminPasswordChange),
    SignOut(AdminUserRef),
    Delete(AdminUserRef),
}

/// An edit of a person's name and email, with what was shown when it began.
#[derive(Clone, PartialEq)]
pub struct EditDraft {
    pub user_id: String,
    pub name: String,
    pub email: String,
}

/// The Add User form.
#[derive(Clone, Default, PartialEq)]
pub struct AddDraft {
    pub role: Option<AdminRole>,
    pub notice: Option<Notice>,
    /// Bumped by every edit of the form (a field, the role): a sheet asked
    /// about one version of it is good for that version only. The password
    /// itself is never kept here.
    version: u64,
}

/// The sheet asked before an admin is added: good only for the form as it
/// stood (its version), while no change ended since.
#[derive(Clone, PartialEq)]
pub struct AddAsked {
    /// The name typed, for the sheet.
    pub name: String,
    version: u64,
    ended: u64,
}

/// The inspector's person.
#[derive(Clone, PartialEq)]
pub struct Shown {
    pub user_id: String,
    /// Null until read.
    pub detail: Option<AdminUserDetail>,
    /// What the change before this read left to say.
    pub notice: Option<Notice>,
    /// A refresh after this read failed for a reason Try Again may get
    /// past: the person stays shown as last read (a refresh that fails
    /// doesn't un-read them), with no change offered until read again.
    pub refresh_failed: bool,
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
    /// The change out, until its call ends.
    pub changing: Option<Change>,
    /// The Groups pane's change is out: one change at a time in the window,
    /// so none here meanwhile (set by the window).
    pub busy_elsewhere: bool,
    /// The account is no longer an admin: nothing more is asked.
    pub not_admin: bool,
    pub editing: Option<EditDraft>,
    pub adding: Option<AddDraft>,
    /// The person a password is being typed for.
    pub password_for: Option<String>,
    /// The name of the person just deleted, for the inspector to say so.
    pub deleted: Option<String>,
    list_generation: u64,
    detail_generation: u64,
    /// The latest detail request is still out.
    detail_out: bool,
    /// The person whose change ended without it being known whether it was
    /// made, until a read of them succeeds or someone else is selected.
    unverified: Option<String>,
    /// A change ended: the page is to be asked for again.
    refresh: bool,
    /// How many changes have ended: a sheet asked before the last one is no
    /// longer good.
    ended: u64,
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
            changing: None,
            busy_elsewhere: false,
            not_admin: false,
            editing: None,
            adding: None,
            password_for: None,
            deleted: None,
            list_generation: 0,
            detail_generation: 0,
            detail_out: false,
            unverified: None,
            refresh: false,
            ended: 0,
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
            // A form whose change is out belongs to that change until it
            // ends: its answer is shown on it, so nobody else is selected
            // meanwhile.
            if self
                .changing
                .as_ref()
                .is_some_and(|c| matches!(c.action, Action::Add | Action::Edit | Action::Password))
            {
                return None;
            }
            self.unverified = None;
            self.editing = None;
            self.adding = None;
            self.password_for = None;
            self.deleted = None;
            self.selected = Some(id.clone());
            self.shown = Some(Shown {
                user_id: id,
                detail: None,
                notice: None,
                refresh_failed: false,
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
        // A refresh of a person already read that failed for a reason Try
        // Again may get past keeps them, their forms and what was typed.
        if detail.failure == Some(AdminReadFailure::Unreachable)
            && let Some(shown) = self.shown.as_mut()
            && shown.user_id == detail.user_id
            && shown.detail.as_ref().is_some_and(|d| d.user.is_some())
        {
            shown.refresh_failed = true;
            shown.notice = notice.or(shown.notice);
            return true;
        }
        self.shown = Some(Shown {
            user_id: detail.user_id.clone(),
            detail: Some(detail),
            notice,
            refresh_failed: false,
        });
        true
    }

    /// The selected person's read, when it is current enough to act on:
    /// read, of the person selected, a role this app knows, admin known.
    fn person(&self) -> Option<(&Shown, &AdminUserRow, &AdminUserDetail)> {
        let shown = self.shown.as_ref()?;
        let detail = shown.detail.as_ref()?;
        let user = detail.user.as_ref()?;
        let known = matches!(user.role.as_str(), "admin" | "user" | "pending");
        (known && self.selected.as_deref() == Some(shown.user_id.as_str()))
            .then_some((shown, user, detail))
    }

    /// Whether `action` belongs to the person shown at all, from their read:
    /// your own role and deleting an admin (yourself included) are not
    /// offered, as on the web, and a role this app doesn't know offers no
    /// change. This decides which controls exist.
    pub fn offered(&self, action: Action) -> bool {
        if action == Action::Add {
            return true;
        }
        let Some((_, user, detail)) = self.person() else {
            return false;
        };
        match action {
            Action::Approve => user.role == "pending",
            Action::Role(role) => {
                !detail.is_self && !role_name(role).is_empty() && role_name(role) != user.role
            }
            Action::Delete => !detail.is_self && user.role != "admin",
            Action::Edit | Action::Password | Action::SignOut | Action::Add => true,
        }
    }

    /// Whether `action` can be asked for now: offered, no change out, and
    /// the account still an admin. This decides whether a control is
    /// enabled.
    pub fn can_change(&self, action: Action) -> bool {
        self.changing.is_none()
            && !self.busy_elsewhere
            && !self.not_admin
            // A failed refresh holds the person's changes, not Add User.
            && (action == Action::Add || !self.shown.as_ref().is_some_and(|s| s.refresh_failed))
            && self.offered(action)
    }

    /// The role menu is enabled exactly when some role picked from it
    /// would be sent (or asked about, for Admin).
    pub fn role_menu_offered(&self) -> bool {
        [AdminRole::Admin, AdminRole::User, AdminRole::Pending]
            .iter()
            .any(|r| self.can_change(Action::Role(*r)) && self.person().is_some())
    }

    /// Whether `action`'s control is drawn for the person shown: offered, or
    /// the one out. It stays, greyed, while any change is out.
    pub fn shows(&self, action: Action) -> bool {
        self.offered(action) || self.changing.as_ref().is_some_and(|c| c.action == action)
    }

    /// A sheet's question for `action` on the person shown.
    pub fn ask(&self, action: Action) -> Option<Asked> {
        if !action.asks_first() || !self.can_change(action) {
            return None;
        }
        let (shown, user, _) = self.person()?;
        Some(Asked {
            action,
            user_id: shown.user_id.clone(),
            name: user.name.clone(),
            ended: self.ended,
        })
    }

    /// Whether a Yes to `asked` may still be sent: the person it named is
    /// still selected, no change ended since it was asked, and it is still
    /// offered (which also needs admin known and nothing out).
    pub fn confirmed(&self, asked: &Asked) -> bool {
        self.ended == asked.ended
            && self.selected.as_deref() == Some(asked.user_id.as_str())
            && self.can_change(asked.action)
    }

    /// Starts `action` on the person shown: the hold, and reads of them
    /// still out dropped (they are older than the change).
    fn start(&mut self, action: Action) -> Option<String> {
        if !self.can_change(action) {
            return None;
        }
        let id = self.person()?.0.user_id.clone();
        self.changing = Some(Change {
            action,
            target: Some(id.clone()),
        });
        self.drop_detail_reads();
        Some(id)
    }

    fn user_ref(&self, user_id: String) -> AdminUserRef {
        AdminUserRef {
            account_id: self.account_id.clone(),
            user_id,
        }
    }

    /// Approve pressed: the pending person shown becomes a user.
    pub fn approve_request(&mut self) -> Option<AdminRoleChange> {
        let id = self.start(Action::Approve)?;
        Some(AdminRoleChange {
            account_id: self.account_id.clone(),
            user_id: id,
            role: AdminRole::User,
        })
    }

    /// A role picked for the person shown. Admin is asked first ([`ask`]).
    pub fn role_request(&mut self, role: AdminRole) -> Option<AdminRoleChange> {
        if Action::Role(role).asks_first() {
            return None;
        }
        let id = self.start(Action::Role(role))?;
        Some(AdminRoleChange {
            account_id: self.account_id.clone(),
            user_id: id,
            role,
        })
    }

    /// The change a sheet's Yes sends, if [`Self::confirmed`] still holds.
    /// `password` is the text typed, for a password.
    pub fn asked_request(&mut self, asked: &Asked, password: String) -> Option<AskedChange> {
        if !self.confirmed(asked) {
            return None;
        }
        if asked.action == Action::Password
            && (password.trim().is_empty() || self.password_for.as_ref() != Some(&asked.user_id))
        {
            return None;
        }
        let id = self.start(asked.action)?;
        Some(match asked.action {
            Action::Role(role) => AskedChange::Role(AdminRoleChange {
                account_id: self.account_id.clone(),
                user_id: id,
                role,
            }),
            Action::Password => AskedChange::Password(AdminPasswordChange {
                account_id: self.account_id.clone(),
                user_id: id,
                password,
            }),
            Action::SignOut => AskedChange::SignOut(self.user_ref(id)),
            _ => AskedChange::Delete(self.user_ref(id)),
        })
    }

    /// Edit pressed: the draft keeps what is shown now. The name and email
    /// to fill the fields with.
    pub fn begin_edit(&mut self) -> Option<(String, String)> {
        if !self.can_change(Action::Edit) {
            return None;
        }
        let (shown, user, _) = self.person()?;
        let draft = EditDraft {
            user_id: shown.user_id.clone(),
            name: user.name.clone(),
            email: user.email.clone(),
        };
        let fill = (draft.name.clone(), draft.email.clone());
        self.editing = Some(draft);
        Some(fill)
    }

    pub fn cancel_edit(&mut self) {
        self.editing = None;
    }

    /// Save of the edit: only the fields changed since editing began. The
    /// server has no version for a person, so a field changed elsewhere
    /// that this edit didn't touch is never sent over it.
    pub fn edit_request(&mut self, name: &str, email: &str) -> Option<AdminUserEdit> {
        let (name, email) = self.edited(name, email)?;
        let id = self.start(Action::Edit)?;
        Some(AdminUserEdit {
            account_id: self.account_id.clone(),
            user_id: id,
            name,
            email,
        })
    }

    /// The fields an edit would send (each trimmed, None when unchanged),
    /// if it would be sent at all.
    fn edited(&self, name: &str, email: &str) -> Option<(Option<String>, Option<String>)> {
        let draft = self.editing.clone()?;
        if self.selected.as_deref() != Some(draft.user_id.as_str()) {
            return None;
        }
        // Edited means the field's text is not what was filled in when the
        // form opened (compared as it stands); only an edited field is
        // checked (never blank) and sent, trimmed.
        let edited = |now: &str, then: &str| (now != then).then(|| now.trim().to_string());
        let (name, email) = (edited(name, &draft.name), edited(email, &draft.email));
        if name.as_deref().is_some_and(str::is_empty)
            || email.as_deref().is_some_and(str::is_empty)
            || (name.is_none() && email.is_none())
        {
            return None;
        }
        Some((name, email))
    }

    /// Save is enabled exactly when the edit would be sent.
    pub fn save_offered(&self, name: &str, email: &str) -> bool {
        self.edited(name, email).is_some()
            && self.can_change(Action::Edit)
            && self.person().is_some()
    }

    /// Set Password pressed: a field for the person shown.
    pub fn begin_password(&mut self) -> bool {
        if !self.can_change(Action::Password) {
            return false;
        }
        self.password_for = self.selected.clone();
        self.password_for.is_some()
    }

    pub fn cancel_password(&mut self) {
        self.password_for = None;
    }

    /// Add User pressed: the form, with nobody selected.
    pub fn begin_add(&mut self) -> bool {
        if !self.can_change(Action::Add) {
            return false;
        }
        self.selected = None;
        self.shown = None;
        self.editing = None;
        self.password_for = None;
        self.deleted = None;
        self.adding = Some(AddDraft::default());
        true
    }

    pub fn cancel_add(&mut self) {
        self.adding = None;
    }

    /// Every draft of a person ends (an import covers their forms), as a
    /// new Add User ends the others.
    pub fn end_drafts(&mut self) {
        self.editing = None;
        self.password_for = None;
        self.adding = None;
    }

    /// The Add User form was edited (a field typed in).
    pub fn add_changed(&mut self) {
        if let Some(draft) = self.adding.as_mut() {
            draft.version += 1;
            draft.notice = None;
        }
    }

    /// The role picked in the Add User form.
    pub fn set_add_role(&mut self, role: AdminRole) {
        if let Some(draft) = self.adding.as_mut() {
            draft.role = Some(role);
            draft.version += 1;
        }
    }

    fn add_role(&self) -> AdminRole {
        self.adding
            .as_ref()
            .and_then(|d| d.role)
            .unwrap_or(AdminRole::User)
    }

    /// Create pressed: the new person, with the role picked (User unless
    /// another was, as on the web). An admin is asked first ([`Self::add_ask`]).
    pub fn add_request(&mut self, name: &str, email: &str, password: &str) -> Option<AdminUserNew> {
        if self.add_role() == AdminRole::Admin {
            return None;
        }
        self.build_add(name, email, password)
    }

    /// Create pressed with Admin picked: the sheet's question, for the form
    /// as it stands.
    pub fn add_ask(&self, name: &str, email: &str, password: &str) -> Option<AddAsked> {
        let draft = self.adding.as_ref()?;
        (self.add_role() == AdminRole::Admin
            && self.can_change(Action::Add)
            && !name.trim().is_empty()
            && !email.trim().is_empty()
            && !password.trim().is_empty())
        .then(|| AddAsked {
            name: name.trim().to_string(),
            version: draft.version,
            ended: self.ended,
        })
    }

    /// The new admin a Yes sends: only for the form as it was asked about
    /// (same version, nothing ended since, still offered), from the fields
    /// as they stand.
    pub fn add_asked_request(
        &mut self,
        asked: &AddAsked,
        name: &str,
        email: &str,
        password: &str,
    ) -> Option<AdminUserNew> {
        let draft = self.adding.as_ref()?;
        if draft.version != asked.version
            || self.ended != asked.ended
            || self.add_role() != AdminRole::Admin
        {
            return None;
        }
        self.build_add(name, email, password)
    }

    /// Create is enabled exactly when it would send the new person, or
    /// ask about them first (an admin).
    pub fn create_offered(&self, name: &str, email: &str, password: &str) -> bool {
        if self.add_role() == AdminRole::Admin {
            self.add_ask(name, email, password).is_some()
        } else {
            self.add_ready(name, email, password)
        }
    }

    fn add_ready(&self, name: &str, email: &str, password: &str) -> bool {
        self.adding.is_some()
            && !name.trim().is_empty()
            && !email.trim().is_empty()
            && !password.trim().is_empty()
            && self.can_change(Action::Add)
    }

    fn build_add(&mut self, name: &str, email: &str, password: &str) -> Option<AdminUserNew> {
        if !self.add_ready(name, email, password) {
            return None;
        }
        let (name, email) = (name.trim(), email.trim());
        self.changing = Some(Change {
            action: Action::Add,
            target: None,
        });
        Some(AdminUserNew {
            account_id: self.account_id.clone(),
            name: name.to_string(),
            email: email.to_string(),
            password: password.to_string(),
            role: self.add_role(),
        })
    }

    /// The Add User answer. Made: the form goes and the new person is
    /// selected (a detail request for them). Refused or not known: the form
    /// stays, saying why.
    pub fn adopt_add(&mut self, result: AdminAddResult) -> Option<(u64, AdminUserRef)> {
        if result.account_id != self.account_id
            || self.changing.as_ref().map(|c| c.action) != Some(Action::Add)
        {
            return None;
        }
        self.end_change();
        if result.not_admin {
            self.not_admin = true;
        }
        let notice = match result.outcome {
            AdminChangeOutcome::Made => {
                self.adding = None;
                return result.user_id.and_then(|id| self.select(id));
            }
            AdminChangeOutcome::Refused if result.not_admin => None,
            AdminChangeOutcome::Refused => Some(Notice::refused(result.refusal)),
            // No person to read back: the list is the evidence.
            AdminChangeOutcome::Unknown => Some(Notice::AddUnknown),
        };
        if let Some(draft) = self.adding.as_mut() {
            draft.notice = notice;
        }
        None
    }

    /// The Add User call failed with no answer: it isn't known whether the
    /// person was added; the form stays, and the page is read again.
    pub fn add_failed(&mut self) {
        if self.changing.as_ref().map(|c| c.action) != Some(Action::Add) {
            return;
        }
        self.end_change();
        if let Some(draft) = self.adding.as_mut() {
            draft.notice = Some(Notice::AddUnknown);
        }
    }

    /// A person change's call failed with no answer (the daemon refused
    /// it): it isn't known whether it was made. The person, if still
    /// selected, is read again as usual; nothing of theirs is shown until
    /// that lands.
    pub fn change_failed(&mut self) -> Option<(u64, AdminUserRef)> {
        let (_, id) = self.end_change()?;
        let id = id?;
        self.unverified = Some(id.clone());
        self.shown = Some(Shown {
            user_id: id,
            detail: None,
            notice: Some(Notice::Unverified),
            refresh_failed: false,
        });
        if self.not_admin {
            self.drop_detail_reads();
            return None;
        }
        self.detail_request()
    }

    /// A person change's answer, with the read that followed it. The
    /// inspector shows that read if the person is still selected, with a
    /// notice of what the change did or left unknown; the row waits for
    /// the page asked for again. A deleted person leaves the inspector,
    /// which says so.
    pub fn adopt_change(&mut self, result: AdminChangeResult) -> bool {
        let detail = result.detail;
        let Some(change) = self.changing.clone() else {
            return false;
        };
        if detail.account_id != self.account_id
            || change.target.as_deref() != Some(detail.user_id.as_str())
        {
            return false;
        }
        if result.not_admin || detail.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        let Some((action, Some(id))) = self.end_change() else {
            return true;
        };
        self.drop_detail_reads();
        self.unverified = None;
        // A made delete is gone, whatever the read after it got; a delete not
        // known goes by that read.
        if action == Action::Delete
            && (result.outcome == AdminChangeOutcome::Made
                || detail.failure == Some(AdminReadFailure::NotFound))
        {
            self.deleted = self
                .shown
                .as_ref()
                .and_then(|s| s.detail.as_ref()?.user.as_ref())
                .map(|u| u.name.clone());
            self.selected = None;
            self.shown = None;
            self.editing = None;
            self.password_for = None;
            return true;
        }
        let made = result.outcome == AdminChangeOutcome::Made;
        let notice = match (result.outcome, detail.failure) {
            (AdminChangeOutcome::Unknown, None) => Some(Notice::OutcomeUnknown),
            (AdminChangeOutcome::Unknown, Some(_)) => {
                self.unverified = Some(id.clone());
                Some(Notice::Unverified)
            }
            (AdminChangeOutcome::Refused, None | Some(AdminReadFailure::Unreachable))
                if !self.not_admin =>
            {
                Some(Notice::refused(result.refusal))
            }
            (AdminChangeOutcome::Made, _) if action == Action::Password => {
                Some(Notice::PasswordSet)
            }
            (AdminChangeOutcome::Made, _) if action == Action::SignOut => Some(Notice::SignedOut),
            _ => None,
        };
        // A made change's draft goes. So does an edit not known: its notice
        // says the inspector shows what the server has now, which a form
        // still holding the typed values would not. A refused one stays.
        match action {
            Action::Edit if result.outcome != AdminChangeOutcome::Refused => self.editing = None,
            Action::Password if made => self.password_for = None,
            _ => {}
        }
        // A read-back that fails for a reason Try Again may get past never
        // un-reads the person: they stay as last read, with their forms,
        // and nothing is offered until they read again.
        if detail.failure == Some(AdminReadFailure::Unreachable)
            && let Some(shown) = self.shown.as_mut()
            && shown.user_id == id
            && shown.detail.as_ref().is_some_and(|d| d.user.is_some())
        {
            shown.refresh_failed = true;
            shown.notice = match notice {
                None if made => Some(Notice::MadeUnread),
                n => n,
            };
            return true;
        }
        self.shown = Some(Shown {
            user_id: id,
            detail: Some(detail),
            notice,
            refresh_failed: false,
        });
        true
    }

    /// The change call ended: the hold goes, sheets asked before now are no
    /// longer good, and the page is to be asked for again. The action, and
    /// the person if they are still selected.
    fn end_change(&mut self) -> Option<(Action, Option<String>)> {
        let change = self.changing.take()?;
        self.ended += 1;
        self.list_generation += 1;
        self.refresh = true;
        let selected = change
            .target
            .filter(|id| self.selected.as_deref() == Some(id.as_str()));
        Some((change.action, selected))
    }

    /// The account is an admin again (or its role is to be asked again):
    /// the selected person is read again, as nothing of theirs is held.
    pub fn admin_back(&mut self) -> Option<(u64, AdminUserRef)> {
        self.not_admin = false;
        self.detail_request()
    }

    /// The person whose details the inspector draws: the panel is not
    /// replaced (admin known), Add User is not in its place, and their read
    /// has them. The inspector draws a draft's form only for this person.
    fn drawn_person(&self) -> Option<&str> {
        if self.not_admin || self.adding.is_some() {
            return None;
        }
        let shown = self.shown.as_ref()?;
        shown.detail.as_ref()?.user.as_ref()?;
        Some(shown.user_id.as_str())
    }

    /// The Edit form is on screen.
    pub fn edit_shown(&self) -> bool {
        let drawn = self.drawn_person();
        self.editing
            .as_ref()
            .is_some_and(|e| drawn == Some(e.user_id.as_str()))
    }

    /// The password field is on screen.
    pub fn password_shown(&self) -> bool {
        let drawn = self.drawn_person();
        self.password_for
            .as_deref()
            .is_some_and(|id| drawn == Some(id))
    }

    /// Ends every draft whose form is not on screen, whatever took it away
    /// (another change's result, a failed read, the admin role lost, the
    /// person gone, another selected): a typed password, Add User's form or
    /// an edit of someone's name and email exists only while it is drawn.
    /// Runs before each draw, which then empties the ended forms' fields.
    pub fn settle_drafts(&mut self) {
        if !self.edit_shown() {
            self.editing = None;
        }
        if !self.password_shown() {
            self.password_for = None;
        }
        if self.not_admin {
            self.adding = None;
        }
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
            self.editing = None;
            self.password_for = None;
        }
        gone
    }
}

/// The server's name for `role`.
pub fn role_name(role: AdminRole) -> &'static str {
    match role {
        AdminRole::Admin => "admin",
        AdminRole::User => "user",
        AdminRole::Pending => "pending",
        // A role a newer daemon names: never one this app offers.
        AdminRole::Unknown => "",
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
            group_ids: vec![],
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
            is_self: false,
            failure: None,
        }
    }

    fn change(outcome: AdminChangeOutcome, detail: AdminUserDetail) -> AdminChangeResult {
        AdminChangeResult {
            outcome,
            detail,
            refusal: None,
            not_admin: false,
        }
    }

    fn refused(refusal: AdminRefusal, detail: AdminUserDetail) -> AdminChangeResult {
        AdminChangeResult {
            refusal: Some(refusal),
            ..change(AdminChangeOutcome::Refused, detail)
        }
    }

    fn gone(id: &str) -> AdminUserDetail {
        AdminUserDetail {
            user: None,
            failure: Some(AdminReadFailure::NotFound),
            ..detail(id, "user")
        }
    }

    /// A page with `rows`, and `id` selected and read as `role`.
    fn showing(rows: Vec<AdminUserRow>, id: &str, role: &str) -> UsersState {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.list_request();
        s.adopt_page(g, page(rows, 1, 2));
        let (gd, _) = s.select(id.into()).unwrap();
        assert!(s.adopt_detail(gd, detail(id, role)));
        s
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
        assert!(s.can_change(Action::Approve));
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
        assert!(!s.can_change(Action::Approve) && s.shows(Action::Approve));
        // A detail read asked before the change is older than it.
        assert!(!s.adopt_detail(asked_before, detail("b", "pending")));
        // Its own read-back lands: the inspector shows it, and the page is
        // asked for again; the row waits for that page.
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("b", "user"))));
        assert!(s.changing.is_none());
        assert_eq!(s.rows()[1].role, "pending");
        assert!(s.take_refresh());
        assert!(!s.take_refresh());
        assert_eq!(s.shown.as_ref().unwrap().notice, None);
        assert!(!s.shows(Action::Approve));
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

        // Not known, and the read back failed too: the person stays as last
        // read, said not known and not read again, with nothing offered.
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
        assert!(shown.refresh_failed);
        assert!(!s.can_change(Action::Approve));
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
        assert!(s.can_change(Action::Approve));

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
        assert!(s.changing.is_none());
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
        assert!(s.change_failed().is_none());
        // Not held: it may have gone out, which the notice says.
        assert!(s.changing.is_none());
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Unverified));
        // Admin access back: Approve is offered again once the person is read.
        assert!(s.take_refresh());
        let (g, r) = s.admin_back().unwrap();
        assert_eq!(r.user_id, "b");
        // The Pending read before the change offers nothing: only a read
        // after it does.
        assert!(!s.can_change(Action::Approve));
        assert!(s.adopt_detail(g, detail("b", "pending")));
        assert!(s.can_change(Action::Approve));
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
        assert!(!s.can_change(Action::Approve));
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
        let (g, r) = s.change_failed().unwrap();
        assert_eq!(r.user_id, "a");
        assert!(s.changing.is_none());
        assert!(s.take_refresh());
        assert!(!s.can_change(Action::Approve));
        assert!(s.adopt_detail(g, detail("a", "user")));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );

        // That read fails: its ordinary failed state, still not known.
        let mut s = showing_pending(vec![person("a", "pending")], "a");
        s.approve_request().unwrap();
        let (g, _) = s.change_failed().unwrap();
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
        let (g, _) = s.change_failed().unwrap();
        assert!(s.select("a".into()).is_none());
        s.read_ended(g);
        assert!(s.changing.is_none() && !s.can_change(Action::Approve));
        let (g, r) = s.select("a".into()).unwrap();
        assert_eq!(r.user_id, "a");
        assert!(s.select("a".into()).is_none());
        assert!(s.adopt_detail(g, detail("a", "pending")));
        assert!(s.can_change(Action::Approve));

        // Someone else is selected, with their read still out: nothing is
        // read for the person approved, and the other read lands.
        let mut s = showing_pending(vec![person("a", "pending"), person("b", "user")], "a");
        s.approve_request().unwrap();
        let (gb, _) = s.select("b".into()).unwrap();
        assert!(s.change_failed().is_none());
        assert!(s.changing.is_none());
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
        assert!(!s.can_change(Action::Approve) && !s.shows(Action::Approve));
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

    #[test]
    fn what_each_person_is_offered_and_nothing_while_a_change_is_out() {
        use Action::*;
        let all = [
            Approve,
            Role(AdminRole::Admin),
            Role(AdminRole::User),
            Role(AdminRole::Pending),
            Edit,
            Password,
            SignOut,
            Delete,
        ];
        let you = AdminUserDetail {
            is_self: true,
            ..detail("a", "admin")
        };
        for (label, read, offered) in [
            (
                "pending",
                detail("a", "pending"),
                vec![
                    Approve,
                    Role(AdminRole::Admin),
                    Role(AdminRole::User),
                    Edit,
                    Password,
                    SignOut,
                    Delete,
                ],
            ),
            (
                "user",
                detail("a", "user"),
                vec![
                    Role(AdminRole::Admin),
                    Role(AdminRole::Pending),
                    Edit,
                    Password,
                    SignOut,
                    Delete,
                ],
            ),
            // Another admin: no Delete, as on the web.
            (
                "admin",
                detail("a", "admin"),
                vec![
                    Role(AdminRole::User),
                    Role(AdminRole::Pending),
                    Edit,
                    Password,
                    SignOut,
                ],
            ),
            // Yourself: no role change, no Delete.
            ("you", you, vec![Edit, Password, SignOut]),
            ("unknown role", detail("a", "superuser"), vec![]),
        ] {
            let mut s = UsersState::new(ME.into());
            let (g, _) = s.select("a".into()).unwrap();
            s.adopt_detail(g, read);
            for action in all {
                assert_eq!(
                    s.can_change(action),
                    offered.contains(&action),
                    "{label} {action:?}"
                );
            }
            assert!(s.can_change(Add), "{label}");
            // Admin role lost: nothing.
            s.not_admin = true;
            assert!(all.iter().all(|a| !s.can_change(*a)), "{label}");
        }

        // One change at a time in the window: another person's controls
        // wait for it too, and come back when it ends.
        let mut s = showing(
            vec![person("a", "pending"), person("b", "user")],
            "a",
            "pending",
        );
        s.approve_request().unwrap();
        let (g, _) = s.select("b".into()).unwrap();
        assert!(s.adopt_detail(g, detail("b", "user")));
        assert!(all.iter().all(|a| !s.can_change(*a)));
        assert!(!s.can_change(Add) && !s.begin_add());
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert!(s.can_change(Delete));
    }

    #[test]
    fn controls_stay_greyed_while_a_change_is_out_and_never_appear_where_not_offered() {
        use Action::*;
        let person_actions = [
            Role(AdminRole::Admin),
            Role(AdminRole::Pending),
            Edit,
            Password,
            SignOut,
            Delete,
        ];
        // A user, while a role change for them is out.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        s.role_request(AdminRole::Pending).unwrap();
        for action in person_actions {
            assert!(s.shows(action), "{action:?} drawn");
            assert!(!s.can_change(action), "{action:?} greyed");
        }
        assert!(s.shows(Role(AdminRole::Pending)));
        assert!(!s.can_change(Add));
        // Not offered at all, change out or not: an admin's Delete, your own
        // role, a role this app doesn't know.
        for (read, absent) in [
            (detail("a", "admin"), vec![Delete]),
            (
                AdminUserDetail {
                    is_self: true,
                    ..detail("a", "admin")
                },
                vec![Role(AdminRole::User), Role(AdminRole::Pending), Delete],
            ),
            (detail("a", "superuser"), person_actions.to_vec()),
        ] {
            let mut s = UsersState::new(ME.into());
            let (g, _) = s.select("a".into()).unwrap();
            s.adopt_detail(g, read);
            for busy in [false, true] {
                if busy {
                    s.changing = Some(Change {
                        action: Add,
                        target: None,
                    });
                }
                for action in &absent {
                    assert!(!s.shows(*action), "{action:?} busy {busy}");
                }
            }
        }
    }

    #[test]
    fn a_sheet_s_yes_is_sent_only_for_the_person_it_named_while_it_still_holds() {
        // Asked, then answered as it was: sent for the id it named.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        let asked = s.ask(Action::Delete).unwrap();
        assert_eq!(
            (asked.user_id.as_str(), asked.name.as_str()),
            ("a", "Person a")
        );
        let Some(AskedChange::Delete(r)) = s.asked_request(&asked, String::new()) else {
            panic!("not sent");
        };
        assert_eq!((r.account_id.as_str(), r.user_id.as_str()), (ME, "a"));
        assert!(s.ask(Action::Delete).is_none());

        // Nothing is sent when, by the Yes, the selection moved, a read says
        // the action is no longer offered, the admin role is gone, or a
        // change ended since it was asked.
        for (label, meanwhile) in [
            (
                "selection moved",
                (|s: &mut UsersState| {
                    s.select("b".into());
                }) as fn(&mut UsersState),
            ),
            ("now an admin", |s| {
                let (g, _) = s.detail_request().unwrap();
                s.adopt_detail(g, detail("a", "admin"));
            }),
            ("admin role lost", |s| s.not_admin = true),
            ("a change ended", |s| {
                s.role_request(AdminRole::Pending).unwrap();
                s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "pending")));
            }),
        ] {
            let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
            let asked = s.ask(Action::Delete).unwrap();
            meanwhile(&mut s);
            assert!(!s.confirmed(&asked), "{label}");
            assert!(s.asked_request(&asked, String::new()).is_none(), "{label}");
            assert!(s.changing.is_none(), "{label}");
        }

        // Making someone an admin is asked; the other roles are not.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        assert!(s.role_request(AdminRole::Admin).is_none());
        assert!(s.ask(Action::Role(AdminRole::Pending)).is_none());
        let asked = s.ask(Action::Role(AdminRole::Admin)).unwrap();
        let Some(AskedChange::Role(c)) = s.asked_request(&asked, String::new()) else {
            panic!("not sent");
        };
        assert_eq!(c.role, AdminRole::Admin);
    }

    #[test]
    fn a_made_delete_leaves_the_inspector_saying_so_and_a_not_known_one_shows_what_the_server_has()
    {
        let unreachable = AdminUserDetail {
            user: None,
            failure: Some(AdminReadFailure::Unreachable),
            ..detail("a", "user")
        };
        for (outcome, read, deleted) in [
            (AdminChangeOutcome::Made, gone("a"), true),
            // Made, and the read after it failed: gone all the same.
            (AdminChangeOutcome::Made, unreachable.clone(), true),
            (AdminChangeOutcome::Unknown, gone("a"), true),
            (AdminChangeOutcome::Unknown, detail("a", "user"), false),
            (AdminChangeOutcome::Unknown, unreachable, false),
        ] {
            let mut s = showing(vec![person("a", "user")], "a", "user");
            let asked = s.ask(Action::Delete).unwrap();
            s.asked_request(&asked, String::new()).unwrap();
            assert!(s.adopt_change(change(outcome, read)));
            assert!(s.take_refresh());
            assert_eq!(s.deleted.is_some(), deleted, "{outcome:?}");
            if deleted {
                assert_eq!(s.deleted.as_deref(), Some("Person a"));
                assert!(s.selected.is_none() && s.shown.is_none());
                // Selecting someone else lets the line go.
                s.select("b".into());
                assert!(s.deleted.is_none());
            } else if !s.shown.as_ref().unwrap().refresh_failed {
                let shown = s.shown.as_ref().unwrap();
                assert_eq!(shown.notice, Some(Notice::OutcomeUnknown));
                assert!(s.can_change(Action::Delete));
            } else {
                // Not read again: kept as last read, said, nothing offered.
                assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Unverified));
                assert!(!s.can_change(Action::Delete));
            }
        }
    }

    #[test]
    fn an_edit_sends_only_what_changed_and_a_refusal_keeps_it() {
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        let (name, email) = s.begin_edit().unwrap();
        assert_eq!(
            (name.as_str(), email.as_str()),
            ("Person a", "a@example.test")
        );
        // Nothing changed, or a field emptied: nothing to send.
        assert!(s.edit_request("Person a", "a@example.test").is_none());
        assert!(s.edit_request("", "a@example.test").is_none());
        // A read meanwhile (someone renamed them elsewhere) leaves the
        // untouched name out of what is sent.
        let (g, _) = s.detail_request().unwrap();
        let mut renamed = detail("a", "user");
        renamed.user.as_mut().unwrap().name = "Person A Elsewhere".into();
        s.adopt_detail(g, renamed);
        let edit = s.edit_request("Person a", " a.new@example.test ").unwrap();
        assert_eq!(edit.name, None);
        assert_eq!(edit.email.as_deref(), Some("a.new@example.test"));
        assert_eq!(edit.user_id, "a");
        // Refused: the email is someone else's. The draft stays, saying so.
        assert!(s.adopt_change(refused(AdminRefusal::EmailTaken, detail("a", "user"))));
        assert!(s.editing.is_some());
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::EmailTaken));
        // Made: the draft goes.
        s.edit_request("Person a", "a.other@example.test").unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert!(s.editing.is_none());
        // Not known, with the person read after it: the draft goes too. The
        // notice says the inspector shows what the server has now, which a
        // form still holding the typed values would not.
        s.begin_edit().unwrap();
        s.edit_request("Person a", "a.unsure@example.test").unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Unknown, detail("a", "user"))));
        assert!(s.editing.is_none());
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(Notice::OutcomeUnknown)
        );
        // Another person selected ends a draft.
        s.begin_edit().unwrap();
        s.select("b".into());
        assert!(s.editing.is_none());
        assert!(s.edit_request("Person b", "b2@example.test").is_none());
    }

    #[test]
    fn an_edit_of_the_email_alone_leaves_a_name_with_spaces_around_it_unsent() {
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.select("a".into()).unwrap();
        let mut spaced = detail("a", "user");
        spaced.user.as_mut().unwrap().name = " Person a ".into();
        s.adopt_detail(g, spaced);
        let (name, _) = s.begin_edit().unwrap();
        assert_eq!(name, " Person a ");
        let edit = s.edit_request(&name, " a.new@example.test").unwrap();
        assert_eq!(edit.name, None);
        assert_eq!(edit.email.as_deref(), Some("a.new@example.test"));
    }

    #[test]
    fn a_password_is_sent_only_for_the_person_it_was_typed_for() {
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        assert!(s.begin_password());
        let asked = s.ask(Action::Password).unwrap();
        // Nothing typed, or only spaces: nothing sent.
        assert!(s.asked_request(&asked, String::new()).is_none());
        assert!(s.asked_request(&asked, "   ".into()).is_none());
        assert!(s.changing.is_none());
        // Spaces around a password are part of it: sent as typed.
        let Some(AskedChange::Password(p)) =
            s.asked_request(&asked, "  harbour lantern 42 ".into())
        else {
            panic!("not sent");
        };
        assert_eq!(p.user_id, "a");
        assert_eq!(p.password, "  harbour lantern 42 ");
        // Refused by the server's rule: the field stays for another try.
        assert!(s.adopt_change(refused(AdminRefusal::Password, detail("a", "user"))));
        assert_eq!(s.password_for.as_deref(), Some("a"));
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::Password));
        let asked = s.ask(Action::Password).unwrap();
        s.asked_request(&asked, "harbour-lantern-43".into())
            .unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert!(s.password_for.is_none());
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::PasswordSet));

        // Typed for a, asked for a, then b selected: nothing goes to b.
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        s.begin_password();
        let asked = s.ask(Action::Password).unwrap();
        let (g, _) = s.select("b".into()).unwrap();
        s.adopt_detail(g, detail("b", "user"));
        assert!(s.password_for.is_none());
        assert!(
            s.asked_request(&asked, "harbour-lantern-42".into())
                .is_none()
        );

        // The field was let go (Cancel) by the Yes: nothing is sent.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        s.begin_password();
        let asked = s.ask(Action::Password).unwrap();
        s.cancel_password();
        assert!(
            s.asked_request(&asked, "harbour-lantern-42".into())
                .is_none()
        );

        // Sign Out All Devices made says so.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        let asked = s.ask(Action::SignOut).unwrap();
        s.asked_request(&asked, String::new()).unwrap();
        assert!(s.adopt_change(change(AdminChangeOutcome::Made, detail("a", "user"))));
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::SignedOut));
    }

    #[test]
    fn a_form_whose_change_is_out_keeps_its_answer_through_a_click_on_a_row() {
        // Create out, a row clicked, Create refused: the form is still
        // there, saying why.
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        s.begin_add();
        s.add_request("Wren", "wren@example.test", "harbour-lantern-42")
            .unwrap();
        assert!(s.select("b".into()).is_none());
        assert!(s.selected.is_none());
        s.adopt_add(AdminAddResult {
            account_id: ME.into(),
            outcome: AdminChangeOutcome::Refused,
            user_id: None,
            refusal: Some(AdminRefusal::EmailTaken),
            not_admin: false,
        });
        assert_eq!(s.adding.as_ref().unwrap().notice, Some(Notice::EmailTaken));
        // Not known, with no answer at all: the same, saying it isn't known.
        s.add_request("Wren", "wren@example.test", "harbour-lantern-42")
            .unwrap();
        s.add_failed();
        assert_eq!(s.adding.as_ref().unwrap().notice, Some(Notice::AddUnknown));
        // Once nothing is out, a row can be picked again.
        assert!(s.select("b".into()).is_some());

        // An edit's Save out: the same.
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        s.begin_edit();
        s.edit_request("Person a", "b@example.test").unwrap();
        assert!(s.select("b".into()).is_none());
        assert!(s.adopt_change(refused(AdminRefusal::EmailTaken, detail("a", "user"))));
        assert!(s.editing.is_some());
        assert_eq!(s.shown.as_ref().unwrap().notice, Some(Notice::EmailTaken));

        // Set Password out: the same.
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        s.begin_password();
        let asked = s.ask(Action::Password).unwrap();
        s.asked_request(&asked, "x".repeat(80)).unwrap();
        assert!(s.select("b".into()).is_none());
        assert!(s.adopt_change(refused(AdminRefusal::Password, detail("a", "user"))));
        assert_eq!(s.password_for.as_deref(), Some("a"));

        // Any other change out: a row can be picked.
        let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
        s.role_request(AdminRole::Pending).unwrap();
        assert!(s.select("b".into()).is_some());

        // A person found gone takes their drafts with them.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        s.begin_password();
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(g, gone("a"));
        assert!(s.take_gone());
        assert!(s.password_for.is_none() && s.editing.is_none());
    }

    #[test]
    fn a_draft_lives_only_while_its_form_is_on_screen() {
        let unreachable = AdminUserDetail {
            user: None,
            failure: Some(AdminReadFailure::Unreachable),
            ..detail("a", "user")
        };
        type Way = fn(&mut UsersState, &AdminUserDetail);
        let ways: [(&str, Way); 7] = [
            // (A change whose read-back fails for a reason Try Again may get
            // past keeps them: a_change_whose_read_back_fails_keeps_the_person_and_their_drafts.)
            // (A refresh that failed for a reason Try Again may get past
            // keeps them: a_refresh_that_fails_keeps_the_person_and_drafts.)
            ("the admin role lost (a page says so)", |s, _| {
                let (g, _) = s.list_request();
                let mut refused = page(vec![], 1, 0);
                refused.failure = Some(AdminReadFailure::NotAdmin);
                s.adopt_page(g, refused);
            }),
            ("the person gone", |s, _| {
                let (g, _) = s.detail_request().unwrap();
                s.adopt_detail(g, gone("a"));
                s.take_gone();
            }),
            ("another selected", |s, _| {
                s.select("b".into());
            }),
            ("Add User in its place", |s, _| {
                s.begin_add();
            }),
            ("a made delete", |s, _| {
                let asked = s.ask(Action::Delete).unwrap();
                s.asked_request(&asked, String::new()).unwrap();
                s.adopt_change(change(AdminChangeOutcome::Made, gone("a")));
            }),
            ("a change with no answer", |s, _| {
                s.role_request(AdminRole::Pending).unwrap();
                s.change_failed();
            }),
            ("the selection let go", |s, _| {
                s.selected = None;
                s.shown = None;
            }),
        ];
        for (label, way) in ways {
            let mut s = showing(vec![person("a", "user"), person("b", "user")], "a", "user");
            assert!(s.begin_password());
            s.begin_edit().unwrap();
            s.settle_drafts();
            assert!(s.password_shown() && s.edit_shown(), "{label}: drawn");
            way(&mut s, &unreachable);
            s.settle_drafts();
            assert!(s.password_for.is_none(), "{label}: password");
            assert!(s.editing.is_none(), "{label}: edit");
        }
        // Add User's form (and with it its password field) goes when a page
        // says the account is no longer an admin and the panel is replaced.
        let mut s = UsersState::new(ME.into());
        s.begin_add();
        let (g, _) = s.list_request();
        let mut refused = page(vec![], 1, 0);
        refused.failure = Some(AdminReadFailure::NotAdmin);
        s.adopt_page(g, refused);
        s.settle_drafts();
        assert!(s.adding.is_none());
        // And a draft on screen stays.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        s.begin_password();
        s.settle_drafts();
        assert_eq!(s.password_for.as_deref(), Some("a"));
    }

    #[test]
    fn an_admin_added_is_asked_first_and_sent_only_for_the_draft_asked_about() {
        fn new_admin() -> UsersState {
            let mut s = UsersState::new(ME.into());
            s.begin_add();
            s.set_add_role(AdminRole::Admin);
            s
        }
        let (name, email, pw) = ("Wren", "wren@example.test", "harbour-lantern-42");
        // Create with Admin sends nothing until Yes.
        let mut s = new_admin();
        assert!(s.add_request(name, email, pw).is_none());
        assert!(s.changing.is_none());
        let asked = s.add_ask(name, email, pw).unwrap();
        assert_eq!(asked.name, "Wren");
        // A No sends nothing and leaves the form as it was.
        assert!(s.adding.is_some() && s.changing.is_none());
        // Yes sends the person, as an admin.
        let new = s.add_asked_request(&asked, name, email, pw).unwrap();
        assert_eq!((new.role, new.name.as_str()), (AdminRole::Admin, "Wren"));
        // Anything changed under the sheet: the Yes sends nothing, and the
        // form stays.
        type Meanwhile = fn(&mut UsersState);
        let meanwhile: [(&str, Meanwhile); 5] = [
            ("a field edited", |s| s.add_changed()),
            ("the role changed", |s| s.set_add_role(AdminRole::User)),
            ("the form cancelled", |s| s.cancel_add()),
            ("the admin role lost", |s| s.not_admin = true),
            ("another change out", |s| {
                s.changing = Some(Change {
                    action: Action::Approve,
                    target: Some("a".into()),
                })
            }),
        ];
        for (label, change) in meanwhile {
            let mut s = new_admin();
            let asked = s.add_ask(name, email, pw).unwrap();
            change(&mut s);
            assert!(
                s.add_asked_request(&asked, name, email, pw).is_none(),
                "{label}"
            );
            assert_ne!(
                s.changing.as_ref().map(|c| c.action),
                Some(Action::Add),
                "{label}"
            );
        }
        // User and Pending are sent at once, as before; nothing to ask.
        for role in [AdminRole::User, AdminRole::Pending] {
            let mut s = UsersState::new(ME.into());
            s.begin_add();
            s.set_add_role(role);
            assert!(s.add_ask(name, email, pw).is_none());
            assert_eq!(s.add_request(name, email, pw).unwrap().role, role);
        }
    }

    #[test]
    fn an_edit_checks_and_sends_only_the_fields_it_changed() {
        // Stored with an empty name: changing the email alone sends it.
        let mut s = UsersState::new(ME.into());
        let (g, _) = s.select("a".into()).unwrap();
        let mut unnamed = detail("a", "user");
        unnamed.user.as_mut().unwrap().name = String::new();
        s.adopt_detail(g, unnamed);
        let (name, _) = s.begin_edit().unwrap();
        let edit = s.edit_request(&name, "a.new@example.test").unwrap();
        assert_eq!(edit.name, None);
        assert_eq!(edit.email.as_deref(), Some("a.new@example.test"));
        // A name changed to blank is still refused.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        let (_, email) = s.begin_edit().unwrap();
        assert!(s.edit_request("  ", &email).is_none());
        assert!(s.changing.is_none());
    }

    #[test]
    fn add_user_selects_the_new_person_or_keeps_the_form_saying_why() {
        fn added(outcome: AdminChangeOutcome, refusal: Option<AdminRefusal>) -> AdminAddResult {
            AdminAddResult {
                account_id: ME.into(),
                outcome,
                user_id: (outcome == AdminChangeOutcome::Made).then(|| "new".into()),
                refusal,
                not_admin: false,
            }
        }
        let mut s = showing(vec![person("a", "user")], "a", "user");
        assert!(s.begin_add());
        assert!(s.selected.is_none() && s.shown.is_none());
        assert!(s.add_request("Wren", "", "harbour-lantern-42").is_none());
        assert!(s.add_request("Wren", "wren@example.test", "  ").is_none());
        let new = s
            .add_request(" Wren ", "wren@example.test", " harbour-lantern-42")
            .unwrap();
        assert_eq!((new.name.as_str(), new.role), ("Wren", AdminRole::User));
        assert_eq!(new.password, " harbour-lantern-42");
        assert_eq!(new.account_id, ME);
        // While it is out, nothing else is offered.
        assert!(!s.can_change(Action::Add));
        for (outcome, refusal, notice) in [
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::EmailTaken),
                Notice::EmailTaken,
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::InvalidEmail),
                Notice::InvalidEmail,
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::Password),
                Notice::Password,
            ),
            // No person to read back: the list is the evidence.
            (AdminChangeOutcome::Unknown, None, Notice::AddUnknown),
        ] {
            assert!(s.adopt_add(added(outcome, refusal)).is_none());
            assert_eq!(s.adding.as_ref().unwrap().notice, Some(notice));
            assert!(s.take_refresh());
            s.add_request("Wren", "wren@example.test", "harbour-lantern-42")
                .unwrap();
        }
        // Made: the form goes, the new person is read and selected.
        let (_, r) = s.adopt_add(added(AdminChangeOutcome::Made, None)).unwrap();
        assert_eq!(r.user_id, "new");
        assert!(s.adding.is_none());
        assert_eq!(s.selected.as_deref(), Some("new"));
        // Made, with no id the window can read: the form goes, the page is
        // asked for again, and nobody is selected.
        let mut t = showing(vec![person("a", "user")], "a", "user");
        t.begin_add();
        t.add_request("Wren", "wren@example.test", "harbour-lantern-42")
            .unwrap();
        let mut no_id = added(AdminChangeOutcome::Made, None);
        no_id.user_id = None;
        assert!(t.adopt_add(no_id).is_none());
        assert!(t.adding.is_none() && t.selected.is_none());
        assert!(t.take_refresh());
        // An answer for another account, or with nothing out, is dropped.
        assert!(s.adopt_add(added(AdminChangeOutcome::Made, None)).is_none());
        assert_eq!(s.selected.as_deref(), Some("new"));
    }

    #[test]
    fn a_refresh_that_fails_keeps_the_person_and_drafts() {
        // (how the refresh failed) → the person still shown with their
        // forms; no change offered meanwhile
        let rows = [
            (AdminReadFailure::Unreachable, true),
            (AdminReadFailure::NotFound, false),
            (AdminReadFailure::NotAdmin, false),
        ];
        for (failure, kept) in rows {
            let mut s = showing(vec![person("a", "user")], "a", "user");
            assert!(s.begin_password());
            s.begin_edit().unwrap();
            s.settle_drafts();
            let (g, _) = s.detail_request().unwrap();
            s.adopt_detail(
                g,
                AdminUserDetail {
                    user: None,
                    failure: Some(failure),
                    ..detail("a", "user")
                },
            );
            s.take_gone();
            s.settle_drafts();
            assert_eq!(s.edit_shown(), kept, "{failure:?}: edit");
            assert_eq!(s.password_shown(), kept, "{failure:?}: password");
            assert_eq!(
                s.shown.as_ref().is_some_and(|p| p.refresh_failed),
                kept,
                "{failure:?}: said"
            );
            assert!(
                !s.can_change(Action::Edit),
                "{failure:?}: nothing meanwhile"
            );
        }
        // Try Again reads them: the drafts stay and changes come back.
        let mut s = showing(vec![person("a", "user")], "a", "user");
        s.begin_edit().unwrap();
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(
            g,
            AdminUserDetail {
                user: None,
                failure: Some(AdminReadFailure::Unreachable),
                ..detail("a", "user")
            },
        );
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(g, detail("a", "user"));
        s.settle_drafts();
        assert!(s.edit_shown() && s.can_change(Action::Edit));
    }

    #[test]
    fn a_control_is_offered_exactly_when_its_request_would_be_made() {
        type Way = fn(&mut UsersState);
        let ways: [(&str, Way); 6] = [
            ("as read", |_| {}),
            ("a refresh failed", |s| {
                let (g, _) = s.detail_request().unwrap();
                s.adopt_detail(
                    g,
                    AdminUserDetail {
                        user: None,
                        failure: Some(AdminReadFailure::Unreachable),
                        ..detail("a", "pending")
                    },
                );
            }),
            ("the Groups pane's change out", |s| s.busy_elsewhere = true),
            ("a change out here", |s| {
                s.changing = Some(Change {
                    action: Action::SignOut,
                    target: Some("a".into()),
                });
            }),
            ("the admin role lost", |s| s.not_admin = true),
            ("nothing typed", |_| {}),
        ];
        for (label, way) in ways {
            let mut s = showing_pending(vec![person("a", "pending")], "a");
            let filled = s.begin_edit().unwrap();
            way(&mut s);
            let typed = if label == "nothing typed" {
                (filled.0.clone(), filled.1.clone())
            } else {
                ("Wren Hollis".to_string(), "wren@example.test".to_string())
            };
            let typed = (typed.0.as_str(), typed.1.as_str());
            // Save is never offered with nothing changed, or a field blank.
            if label == "nothing typed" {
                assert!(
                    !s.save_offered(typed.0, typed.1),
                    "Save with nothing changed"
                );
            }
            assert!(
                !s.save_offered("  ", typed.1),
                "{label}: Save with a blank name"
            );
            let same = |offer: bool, made: bool, control: &str| {
                assert_eq!(offer, made, "{label}: {control}");
            };
            // The role menu: offered when some role would be sent.
            let roles = [AdminRole::Admin, AdminRole::User];
            same(
                s.role_menu_offered(),
                roles.iter().any(|r| {
                    let mut c = s.clone();
                    match r {
                        AdminRole::Admin => c.ask(Action::Role(*r)).is_some(),
                        _ => c.role_request(*r).is_some(),
                    }
                }),
                "role menu",
            );
            same(
                s.can_change(Action::Approve),
                s.clone().approve_request().is_some(),
                "Approve",
            );
            same(
                s.can_change(Action::Edit),
                s.clone().begin_edit().is_some(),
                "Edit…",
            );
            same(
                s.save_offered(typed.0, typed.1),
                s.clone().edit_request(typed.0, typed.1).is_some(),
                "Save",
            );
            same(
                s.can_change(Action::Password),
                s.clone().begin_password(),
                "Set Password…",
            );
            for action in [Action::Password, Action::SignOut, Action::Delete] {
                same(
                    s.can_change(action),
                    s.ask(action).is_some(),
                    &format!("{action:?}"),
                );
            }
            same(
                s.can_change(Action::Add),
                s.clone().begin_add(),
                "Add User…",
            );
            // Create, in the Add User form.
            let mut adding = s.clone();
            let opened = adding.can_change(Action::Add);
            if opened {
                adding.begin_add();
            } else {
                adding.adding = Some(AddDraft::default());
            }
            same(
                adding.create_offered("Nell Brightwater", "nell@example.test", "harbour lantern"),
                adding
                    .clone()
                    .add_request("Nell Brightwater", "nell@example.test", "harbour lantern")
                    .is_some(),
                "Create",
            );
            // Create is held by whatever holds Add: a change out anywhere,
            // the admin role lost.
            assert_eq!(
                adding.create_offered("Nell Brightwater", "nell@example.test", "harbour lantern"),
                adding.can_change(Action::Add),
                "{label}: Create follows Add"
            );
            // A failed refresh of the person shown keeps Add User: it
            // doesn't act on them.
            if label == "a refresh failed" {
                assert!(s.can_change(Action::Add), "Add User over a failed read");
                assert!(!s.role_menu_offered(), "role menu over a failed read");
            }
        }
    }

    #[test]
    fn a_change_whose_read_back_fails_keeps_the_person_and_their_drafts() {
        let unreachable = AdminUserDetail {
            user: None,
            failure: Some(AdminReadFailure::Unreachable),
            ..detail("a", "user")
        };
        // (the change, its outcome) → the Edit form kept, the notice
        type Start = fn(&mut UsersState);
        let rows: [(&str, Start, AdminChangeOutcome, bool, Option<Notice>); 4] = [
            (
                "an edit made",
                |s| {
                    s.edit_request("Wren Hollis", "a@example.test").unwrap();
                },
                AdminChangeOutcome::Made,
                false,
                Some(Notice::MadeUnread),
            ),
            (
                "an edit refused",
                |s| {
                    s.edit_request("Wren Hollis", "a@example.test").unwrap();
                },
                AdminChangeOutcome::Refused,
                true,
                Some(Notice::Refused),
            ),
            (
                "an edit not known",
                |s| {
                    s.edit_request("Wren Hollis", "a@example.test").unwrap();
                },
                AdminChangeOutcome::Unknown,
                false,
                Some(Notice::Unverified),
            ),
            (
                "a role made",
                |s| {
                    s.role_request(AdminRole::Pending).unwrap();
                },
                AdminChangeOutcome::Made,
                true,
                Some(Notice::MadeUnread),
            ),
        ];
        for (label, start, outcome, form, notice) in rows {
            let mut s = showing(vec![person("a", "user")], "a", "user");
            s.begin_edit().unwrap();
            start(&mut s);
            if label == "a role made" {
                // The Edit form isn't the change here; it stays open.
            }
            let mut answer = change(outcome, unreachable.clone());
            if outcome == AdminChangeOutcome::Refused {
                answer.refusal = Some(AdminRefusal::Other);
            }
            assert!(s.adopt_change(answer), "{label}");
            s.settle_drafts();
            let shown = s.shown.clone().unwrap();
            assert!(shown.refresh_failed, "{label}: kept as last read");
            assert!(
                shown.detail.as_ref().is_some_and(|d| d.user.is_some()),
                "{label}: the person still shown"
            );
            assert_eq!(s.edit_shown(), form, "{label}: form");
            assert_eq!(shown.notice, notice, "{label}: notice");
            assert!(!s.can_change(Action::Edit), "{label}: nothing until read");
        }
    }
}

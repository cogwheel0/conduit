//! What the Admin Panel's Groups pane holds, apart from drawing it.
//!
//! The same machine as the Users pane ([`super::state`]): every read
//! carries a generation and an answer to an older one is dropped; a
//! selection is a group's id; one change at a time in the whole window
//! (`busy_elsewhere` is the Users pane's hold, set by the window).
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | idle | `changing` none | the changes [`GroupsState::can`] offers for the group shown, read after its last change ended |
//! | editing General | `general` = the group, the `updated_at` and values the form began from | nothing typed: the form follows every read; typed: kept, taking only the `updated_at` of this window's own member change ([`GroupsState::follow_read`]). Save sends only the fields changed, with that `updated_at` (the daemon refuses, sending nothing, if the group changed since) |
//! | creating | `creating` some, nothing selected | Create sends the new group |
//! | picking members | `picker` = the group, the people chosen (kept across pages and searches), the page asked and its answer | Add sends all chosen in one change; a new search or page shows nothing of the old one until it comes |
//! | members asked | `membership`, `member_query`, `member_page` | rows and the pick are of that ask only ([`GroupsState::view_members`]) |
//! | asking | a sheet's [`AskedDelete`] out | nothing sent until Yes, then only if [`GroupsState::confirmed`] still holds |
//! | change out | `changing` = action and group | no other change in the window, and no choosing in the picker; reads go on; a read of the group asked before the change is dropped |
//! | not answered | `unconfirmed` = the group a change with no answer was made on | the first read of that group adopted, whatever asked it, says the change isn't known, with or without the group; a new change or selection forgets it |
//!
//! A change ends with its answer or its error; either way the hold goes,
//! the list and the members page are asked for again, and the group is
//! shown as the read the answer carries (or, with no answer, read again).
//! A failed read draws what is true of it ([`ReadFailed`]): gone only when
//! the server said so, otherwise Try Again; not-admin replaces the panel.
//! A draft lives only while its form is drawn ([`GroupsState::settle_drafts`]).

use std::collections::BTreeSet;

use conduit_protocol::{
    AdminChangeOutcome, AdminGroup, AdminGroupChangeResult, AdminGroupDetail, AdminGroupEdit,
    AdminGroupKey, AdminGroupList, AdminGroupMemberChange, AdminGroupMembersPage,
    AdminGroupMembersQuery, AdminGroupMembership, AdminGroupNew, AdminGroupPermissions,
    AdminGroupShare, AdminReadFailure, AdminRefusal, AdminUserPage, AdminUserQuery, AdminUserSort,
};

use super::access::AccessPane;
use super::defaults::DefaultsPane;
use super::permissions::{PermissionsDraft, Switch};

/// A notice beside a group after a change, true only while the group shown
/// is the read that followed it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupNotice {
    /// The server didn't confirm the change; this shows what it has now.
    OutcomeUnknown,
    /// The server didn't confirm the change, and couldn't be read again.
    Unverified,
    /// The server refused the change.
    Refused,
    /// The group was gone.
    Gone,
    /// The parent picked is the group or one of its subgroups.
    ParentCycle,
    /// The parent picked is gone.
    ParentGone,
    /// The group changed elsewhere since editing began: nothing was sent.
    ChangedElsewhere,
    /// The same for a permissions save: the switches changed are kept,
    /// over what the server has now, for another Save.
    ChangedElsewhereKept,
    /// The same, and the group couldn't be read again: it shows as last
    /// read, with what was typed.
    ChangedElsewhereUnread,
    /// The group couldn't be read before saving: nothing was sent.
    NotSent,
    /// The change was made, but the group couldn't be read again: it shows
    /// as last read.
    MadeUnread,
    /// The server didn't confirm the change, and the group couldn't be read
    /// again: it shows as last read.
    UnverifiedBefore,
    /// A new group was made but couldn't be read yet.
    CreatedUnread,
    /// People chosen weren't in the group when it was read after an add.
    Dropped(usize),
    /// An add was made, but who is in the group couldn't be read after it.
    MembersUnchecked,
}

impl GroupNotice {
    /// A notice once what it is about has been read again: one that said it
    /// couldn't be read becomes what it says with a read (the outcome and
    /// what was kept still told), or goes; `None` for any other notice,
    /// which a read doesn't change.
    pub(super) fn read_again(self) -> Option<Option<Self>> {
        match self {
            Self::ChangedElsewhereUnread => Some(Some(Self::ChangedElsewhereKept)),
            Self::Unverified | Self::UnverifiedBefore => Some(Some(Self::OutcomeUnknown)),
            Self::MadeUnread | Self::CreatedUnread => Some(None),
            _ => None,
        }
    }

    pub(super) fn refused(refusal: Option<AdminRefusal>) -> Self {
        match refusal {
            Some(AdminRefusal::NotFound) => Self::Gone,
            Some(AdminRefusal::ParentCycle) => Self::ParentCycle,
            Some(AdminRefusal::ParentNotFound) => Self::ParentGone,
            Some(AdminRefusal::ChangedElsewhere) => Self::ChangedElsewhere,
            Some(AdminRefusal::NotSent) => Self::NotSent,
            _ => Self::Refused,
        }
    }
}

/// What a group change does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupAction {
    Create,
    Edit,
    /// A save of the switches of the group's permissions.
    Permissions,
    /// A save of the default permissions.
    Defaults,
    Delete,
    AddMembers,
    RemoveMembers,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GroupChange {
    pub action: GroupAction,
    /// None for Create.
    pub target: Option<String>,
}

/// The values the General form began from, for the group it began on.
#[derive(Clone, PartialEq)]
pub struct GeneralDraft {
    pub group_id: String,
    pub seen_updated_at: i64,
    pub name: String,
    pub description: String,
    pub parent: Option<String>,
    pub share: Option<AdminGroupShare>,
    /// The parent and sharing picked in the form now.
    pub parent_now: Option<String>,
    pub share_now: Option<AdminGroupShare>,
    /// The default models the form began with, and as edited now (each id
    /// once, in order).
    pub models: Vec<String>,
    pub models_now: Vec<String>,
}

impl GeneralDraft {
    fn of(g: &AdminGroup) -> Self {
        Self {
            group_id: g.id.clone(),
            seen_updated_at: g.updated_at,
            name: g.name.clone(),
            description: g.group_description.clone(),
            parent: g.parent_group_id.clone(),
            share: g.share,
            parent_now: g.parent_group_id.clone(),
            share_now: g.share,
            models: g.default_models.clone(),
            models_now: g.default_models.clone(),
        }
    }

    /// Whether the form differs from what it began with, given the fields'
    /// text.
    pub fn typed(&self, name: &str, description: &str) -> bool {
        name != self.name
            || description != self.description
            || self.parent_now != self.parent
            || self.share_now != self.share
            || self.models_now != self.models
    }

    /// Whether `g` shows what the form began from, `updated_at` aside.
    fn began_from(&self, g: &AdminGroup) -> bool {
        self.group_id == g.id
            && self.name == g.name
            && self.description == g.group_description
            && self.parent == g.parent_group_id
            && self.share == g.share
            && self.models == g.default_models
    }
}

/// The New Group form.
#[derive(Clone, Default, PartialEq)]
pub struct CreateDraft {
    pub parent: Option<String>,
    pub share: Option<AdminGroupShare>,
    pub notice: Option<GroupNotice>,
}

/// Add Members: the people chosen for the group it was opened on, kept
/// across pages and searches, and the page of people shown.
#[derive(Clone, PartialEq)]
pub struct Picker {
    pub group_id: String,
    pub chosen: BTreeSet<String>,
    pub query: String,
    pub page: usize,
    /// The latest page read for `query` and `page`; None while the first
    /// is out.
    pub people: Option<AdminUserPage>,
}

impl Picker {
    /// The person is in the group already, as the page shown says: marked,
    /// and never chosen.
    pub fn already_in(&self, user_id: &str) -> bool {
        self.people.as_ref().is_some_and(|p| {
            p.items
                .iter()
                .any(|u| u.id == user_id && u.group_ids.contains(&self.group_id))
        })
    }
}

/// What a failed read draws in place of what it would have shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadFailed {
    /// The panel gives way to "not an admin" (as the Users pane's).
    NotAdmin,
    /// "That group no longer exists."
    Gone,
    /// "Couldn't reach {server}." with Try Again.
    Unreachable,
}

/// The reads the Groups pane makes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupRead {
    List,
    Group,
    Members,
    People,
}

impl ReadFailed {
    /// Gone only where the server said the group isn't there; any other
    /// failure is one Try Again may get past.
    pub fn of(read: GroupRead, failure: AdminReadFailure) -> Self {
        match (read, failure) {
            (_, AdminReadFailure::NotAdmin) => Self::NotAdmin,
            (GroupRead::Group | GroupRead::Members, AdminReadFailure::NotFound) => Self::Gone,
            _ => Self::Unreachable,
        }
    }
}

/// The question before a permissions save that turns sensitive switches
/// on: good for the draft it asked about only.
#[derive(Clone, PartialEq)]
pub struct AskedPermissions {
    pub group_id: String,
    pub changes: std::collections::BTreeMap<Switch, bool>,
    /// The sensitive switches turned on, for the sheet.
    pub switches: Vec<Switch>,
    ended: u64,
}

/// Where a deleted group's subgroups go, as the Delete sheet says it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SubgroupsGo {
    /// The group is top-level: they become top-level groups.
    Top,
    /// Up to its parent, by name.
    To(String),
    /// Up to its parent, which isn't in the list read: not named.
    Up,
}

/// The Delete sheet's question: good for the group it named, while no
/// change ended since.
#[derive(Clone, PartialEq)]
pub struct AskedDelete {
    pub group_id: String,
    pub name: String,
    pub subgroups: SubgroupsGo,
    ended: u64,
}

/// The groups list as the latest answer left it.
#[derive(Clone, PartialEq)]
pub enum GroupListing {
    Loading,
    Groups(Vec<AdminGroup>),
    Failed(AdminReadFailure),
}

/// The group shown.
#[derive(Clone, PartialEq)]
pub struct ShownGroup {
    pub group_id: String,
    pub detail: Option<AdminGroupDetail>,
    pub notice: Option<GroupNotice>,
    /// A read after this one failed for a reason Try Again may get past:
    /// the group stays shown as last read (a refresh that fails doesn't
    /// un-read it), with no change offered until it is read again.
    pub refresh_failed: bool,
    /// What an add's member check found, said beside a notice that the
    /// group couldn't be read again (one notice must not hide the other).
    pub also: Option<GroupNotice>,
}

// No Debug: groups and members name people.
#[derive(Clone)]
pub struct GroupsState {
    pub account_id: String,
    pub listing: GroupListing,
    pub query: String,
    pub selected: Option<String>,
    pub shown: Option<ShownGroup>,
    pub members: Option<AdminGroupMembersPage>,
    pub membership: AdminGroupMembership,
    pub member_query: String,
    pub member_page: usize,
    /// The direct member picked in the members list (for Remove).
    pub member: Option<String>,
    /// Whether this server unassigns folder tasks when a group change
    /// takes edit access away (moving a group, removing a member, deleting
    /// a group), as the latest list read said; a failed read keeps it.
    unassigns_tasks: bool,
    pub changing: Option<GroupChange>,
    /// The Users pane's change is out: no change here meanwhile.
    pub busy_elsewhere: bool,
    pub not_admin: bool,
    pub general: Option<GeneralDraft>,
    /// The Permissions tab's draft, for the group shown.
    pub permissions: Option<PermissionsDraft>,
    /// The Default Permissions pane, while it is shown in place of a group.
    pub defaults: Option<DefaultsPane>,
    /// The Access tab, for the group shown.
    pub access: Option<AccessPane>,
    pub creating: Option<CreateDraft>,
    pub picker: Option<Picker>,
    /// The name of the group just deleted, for the pane to say so.
    pub deleted: Option<String>,
    list_generation: u64,
    detail_generation: u64,
    members_generation: u64,
    people_generation: u64,
    /// A group just made is selected: its row is to be brought into view
    /// when the list that holds it is read.
    reveal: bool,
    /// The group a change with no answer was made on: the first read of
    /// it adopted says the change isn't known ([`GroupNotice::OutcomeUnknown`]
    /// with the group read, [`GroupNotice::Unverified`] without).
    unconfirmed: Option<String>,
    refresh: bool,
    pub(super) ended: u64,
    reads: u64,
}

impl GroupsState {
    pub fn new(account_id: String) -> Self {
        Self {
            account_id,
            listing: GroupListing::Loading,
            unassigns_tasks: false,
            query: String::new(),
            selected: None,
            shown: None,
            members: None,
            membership: AdminGroupMembership::Direct,
            member_query: String::new(),
            member_page: 1,
            member: None,
            changing: None,
            busy_elsewhere: false,
            not_admin: false,
            general: None,
            permissions: None,
            defaults: None,
            access: None,
            creating: None,
            picker: None,
            deleted: None,
            list_generation: 0,
            detail_generation: 0,
            members_generation: 0,
            people_generation: 0,
            reveal: false,
            unconfirmed: None,
            refresh: false,
            ended: 0,
            reads: 0,
        }
    }

    /// The admin role is back: no read asked before it may say otherwise.
    pub fn admin_back(&mut self) {
        self.not_admin = false;
        self.list_generation += 1;
        self.detail_generation += 1;
        self.members_generation += 1;
        self.people_generation = self.next_read();
        if let Some(draft) = self.permissions.as_mut() {
            draft.forget_reads();
        }
        if let Some(pane) = self.defaults.as_mut() {
            pane.draft.forget_reads();
        }
        if let Some(pane) = self.access.as_mut() {
            pane.forget_read();
        }
    }

    // ---- reads ----

    pub fn list_request(&mut self) -> u64 {
        self.list_generation += 1;
        if !matches!(self.listing, GroupListing::Groups(_)) {
            self.listing = GroupListing::Loading;
        }
        self.list_generation
    }

    pub fn adopt_list(&mut self, generation: u64, list: AdminGroupList) -> bool {
        if generation != self.list_generation || list.account_id != self.account_id {
            return false;
        }
        self.listing = match list.failure {
            Some(AdminReadFailure::NotAdmin) => {
                self.not_admin = true;
                GroupListing::Failed(AdminReadFailure::NotAdmin)
            }
            Some(f) => GroupListing::Failed(f),
            None => {
                self.unassigns_tasks = list.unassigns_tasks;
                GroupListing::Groups(list.groups)
            }
        };
        true
    }

    /// Whether the parent picker, Remove Member and Delete Group's question
    /// say that the change unassigns tasks from people who lose edit access.
    pub fn unassigns_tasks(&self) -> bool {
        self.unassigns_tasks
    }

    pub fn groups(&self) -> &[AdminGroup] {
        match &self.listing {
            GroupListing::Groups(g) => g,
            _ => &[],
        }
    }

    /// The tree, in order: each group with its depth, under its parent (a
    /// group whose parent isn't listed is drawn at the top). A search keeps
    /// a match's ancestors.
    pub fn tree(&self) -> Vec<(&AdminGroup, usize)> {
        let groups = self.groups();
        let query = self.query.trim().to_lowercase();
        let by_id = |id: &str| groups.iter().find(|g| g.id == id);
        let matches = |g: &AdminGroup| query.is_empty() || g.name.to_lowercase().contains(&query);
        let mut keep: BTreeSet<&str> = BTreeSet::new();
        for g in groups.iter().filter(|g| matches(g)) {
            let mut at = Some(g);
            let mut seen = BTreeSet::new();
            while let Some(group) = at {
                if !seen.insert(group.id.as_str()) {
                    break;
                }
                keep.insert(group.id.as_str());
                at = group.parent_group_id.as_deref().and_then(by_id);
            }
        }
        let mut sorted: Vec<&AdminGroup> = groups.iter().collect();
        sorted.sort_by_key(|g| g.name.to_lowercase());
        let mut out = Vec::new();
        let mut placed = BTreeSet::new();
        fn walk<'a>(
            parent: Option<&str>,
            depth: usize,
            all: &[&'a AdminGroup],
            keep: &BTreeSet<&str>,
            placed: &mut BTreeSet<String>,
            out: &mut Vec<(&'a AdminGroup, usize)>,
            listed: &dyn Fn(&str) -> bool,
        ) {
            for g in all.iter().copied() {
                let under = match (parent, g.parent_group_id.as_deref()) {
                    (None, None) => true,
                    (None, Some(p)) => !listed(p),
                    (Some(p), Some(q)) => p == q,
                    (Some(_), None) => false,
                };
                if under && keep.contains(g.id.as_str()) && placed.insert(g.id.clone()) {
                    out.push((g, depth));
                    walk(Some(&g.id), depth + 1, all, keep, placed, out, listed);
                }
            }
        }
        let listed = |id: &str| by_id(id).is_some();
        walk(None, 0, &sorted, &keep, &mut placed, &mut out, &listed);
        out
    }

    /// The groups a group may be moved under: not itself, nor any of its
    /// subgroups.
    pub fn parent_choices(&self, group_id: Option<&str>) -> Vec<&AdminGroup> {
        let groups = self.groups();
        let below = |g: &AdminGroup| -> bool {
            let Some(id) = group_id else {
                return false;
            };
            let mut at = Some(g);
            let mut steps = 0;
            while let Some(group) = at {
                if group.id == id {
                    return true;
                }
                steps += 1;
                if steps > groups.len() {
                    break;
                }
                at = group
                    .parent_group_id
                    .as_deref()
                    .and_then(|p| groups.iter().find(|x| x.id == p));
            }
            false
        };
        groups.iter().filter(|g| !below(g)).collect()
    }

    pub fn select(&mut self, id: String) -> Option<(u64, AdminGroupKey)> {
        if self.selected.as_deref() == Some(id.as_str()) {
            return None;
        }
        if self.form_change_out() {
            return None;
        }
        self.defaults = None;
        self.selected = Some(id.clone());
        self.unconfirmed = None;
        self.reveal = false;
        self.shown = Some(ShownGroup {
            group_id: id,
            detail: None,
            notice: None,
            refresh_failed: false,
            also: None,
        });
        self.creating = None;
        self.deleted = None;
        self.members = None;
        self.member = None;
        self.member_query.clear();
        self.member_page = 1;
        self.detail_request()
    }

    /// A form whose change is out keeps its answer: nobody picks another
    /// group or pane meanwhile.
    pub(super) fn form_change_out(&self) -> bool {
        self.changing.as_ref().is_some_and(|c| {
            matches!(
                c.action,
                GroupAction::Create
                    | GroupAction::Edit
                    | GroupAction::AddMembers
                    | GroupAction::Defaults
            )
        })
    }

    pub fn detail_request(&mut self) -> Option<(u64, AdminGroupKey)> {
        let id = self.selected.clone()?;
        self.detail_generation += 1;
        Some((
            self.detail_generation,
            AdminGroupKey {
                account_id: self.account_id.clone(),
                group_id: id,
            },
        ))
    }

    pub fn adopt_detail(&mut self, generation: u64, detail: AdminGroupDetail) -> bool {
        if generation != self.detail_generation
            || detail.account_id != self.account_id
            || self.selected.as_deref() != Some(detail.group_id.as_str())
        {
            return false;
        }
        if detail.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        let unconfirmed = self.unconfirmed.as_deref() == Some(detail.group_id.as_str());
        if unconfirmed {
            self.unconfirmed = None;
        }
        let notice = unconfirmed.then(|| {
            if detail.group.is_some() {
                GroupNotice::OutcomeUnknown
            } else {
                GroupNotice::Unverified
            }
        });
        // Read: a notice that said the group couldn't be read says what it
        // does now.
        let carried = detail
            .group
            .as_ref()
            .and(self.shown.as_ref())
            .filter(|s| s.group_id == detail.group_id)
            .and_then(|s| s.notice)
            .and_then(GroupNotice::read_again)
            .flatten();
        let notice = notice.or(carried);
        // A refresh of a group already read that failed for a reason Try
        // Again may get past keeps the group, its form and what was typed.
        if detail.failure == Some(AdminReadFailure::Unreachable)
            && let Some(shown) = self.shown.as_mut()
            && shown.group_id == detail.group_id
            && shown.detail.as_ref().is_some_and(|d| d.group.is_some())
        {
            shown.refresh_failed = true;
            shown.notice = notice.or(shown.notice);
            return true;
        }
        self.shown = Some(ShownGroup {
            group_id: detail.group_id.clone(),
            detail: Some(detail),
            notice,
            refresh_failed: false,
            also: None,
        });
        true
    }

    /// The group shown, when read.
    pub fn group(&self) -> Option<&AdminGroup> {
        let shown = self.shown.as_ref()?;
        (self.selected.as_deref() == Some(shown.group_id.as_str()))
            .then_some(())
            .and(shown.detail.as_ref()?.group.as_ref())
    }

    /// The members list asked for differently (Direct or Inherited, a
    /// search, a page): the rows of the old ask are not drawn or acted on
    /// while the new one is out.
    pub fn view_members(
        &mut self,
        membership: AdminGroupMembership,
        query: &str,
        page: usize,
    ) -> Option<(u64, AdminGroupMembersQuery)> {
        let query = query.trim();
        let page = page.max(1);
        if (membership, query, page)
            != (
                self.membership,
                self.member_query.as_str(),
                self.member_page,
            )
        {
            self.membership = membership;
            self.member_query = query.to_string();
            self.member_page = page;
            self.members = None;
            self.member = None;
        }
        self.members_request()
    }

    pub fn members_request(&mut self) -> Option<(u64, AdminGroupMembersQuery)> {
        let id = self.selected.clone()?;
        self.members_generation += 1;
        Some((
            self.members_generation,
            AdminGroupMembersQuery {
                account_id: self.account_id.clone(),
                group_id: id,
                membership: self.membership,
                query: self.member_query.trim().to_string(),
                page: self.member_page as i64,
            },
        ))
    }

    pub fn adopt_members(&mut self, generation: u64, page: AdminGroupMembersPage) -> bool {
        if generation != self.members_generation
            || page.account_id != self.account_id
            || self.selected.as_deref() != Some(page.group_id.as_str())
        {
            return false;
        }
        if page.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        if page.failure.is_none() {
            self.member_page = page.page.max(1) as usize;
        }
        if self
            .member
            .as_ref()
            .is_some_and(|m| !page.items.iter().any(|i| &i.id == m && i.direct))
        {
            self.member = None;
        }
        self.members = Some(page);
        true
    }

    // ---- what is offered ----

    /// Whether `action` is offered now. Never while a change is out here or
    /// in the Users pane.
    pub fn can(&self, action: GroupAction) -> bool {
        if self.changing.is_some() || self.busy_elsewhere || self.not_admin {
            return false;
        }
        if self.shown.as_ref().is_some_and(|s| s.refresh_failed) {
            return false;
        }
        match action {
            GroupAction::Create => true,
            GroupAction::Defaults => self.defaults.is_some(),
            GroupAction::RemoveMembers => self.group().is_some() && self.member.is_some(),
            _ => self.group().is_some(),
        }
    }

    // ---- the General form ----

    /// The General form for the group shown: its values when editing began.
    pub fn begin_general(&mut self) -> Option<GeneralDraft> {
        let g = self.group()?.clone();
        if self.general.as_ref().is_some_and(|d| d.group_id == g.id) {
            return self.general.clone();
        }
        let draft = GeneralDraft::of(&g);
        self.general = Some(draft.clone());
        Some(draft)
    }

    /// Before each draw. With nothing typed the form isn't an edit yet: it
    /// follows every read of the group, its values and `updated_at`. With
    /// something typed it keeps what was typed and the `updated_at` it
    /// began from (see [`Self::adopt_change`] for this window's own member
    /// changes). Returns the draft when the fields should show it afresh.
    pub fn follow_read(&mut self, typed: bool) -> Option<GeneralDraft> {
        if self.not_admin {
            return None;
        }
        let g = self.group()?;
        let fresh = GeneralDraft::of(g);
        match &self.general {
            Some(d) if d.group_id == g.id && (typed || *d == fresh) => None,
            _ => {
                self.general = Some(fresh.clone());
                Some(fresh)
            }
        }
    }

    /// Save: only the fields that differ from what the form began with.
    /// The name can't be left blank.
    /// Save, as it would be sent now; Save is offered exactly when this is
    /// some (as each `*_of` below for its button).
    pub fn edit_of(
        &self,
        name: &str,
        description: &str,
        parent: Option<String>,
        share: Option<AdminGroupShare>,
    ) -> Option<AdminGroupEdit> {
        let draft = self.general.clone()?;
        if self.selected.as_deref() != Some(draft.group_id.as_str()) || !self.can(GroupAction::Edit)
        {
            return None;
        }
        let name = (name != draft.name).then(|| name.trim().to_string());
        let description =
            (description != draft.description).then(|| description.trim().to_string());
        let moved = parent != draft.parent;
        let share = share.filter(|s| Some(*s) != draft.share);
        let default_models = (draft.models_now != draft.models).then(|| draft.models_now.clone());
        if name.as_deref().is_some_and(str::is_empty)
            || (name.is_none()
                && description.is_none()
                && !moved
                && share.is_none()
                && default_models.is_none())
        {
            return None;
        }
        Some(AdminGroupEdit {
            account_id: self.account_id.clone(),
            group_id: draft.group_id,
            seen_updated_at: draft.seen_updated_at,
            name,
            group_description: description,
            r#move: moved,
            parent_group_id: if moved { parent } else { None },
            share,
            permission_changes: vec![],
            default_models,
        })
    }

    pub fn edit_request(
        &mut self,
        name: &str,
        description: &str,
        parent: Option<String>,
        share: Option<AdminGroupShare>,
    ) -> Option<AdminGroupEdit> {
        let edit = self.edit_of(name, description, parent, share)?;
        self.start(GroupAction::Edit, Some(edit.group_id.clone()));
        Some(edit)
    }

    pub fn cancel_general(&mut self) {
        self.general = None;
    }

    /// Whether the shown group's default models can be edited now: its
    /// General form open, the group editable and nothing of it out.
    pub fn models_editable(&self) -> bool {
        self.general
            .as_ref()
            .is_some_and(|d| self.selected.as_deref() == Some(d.group_id.as_str()))
            && self.can(GroupAction::Edit)
    }

    /// Adds `id` at the end of the form's default models, once.
    pub fn add_model(&mut self, id: &str) -> bool {
        self.edit_models(|ids| {
            if ids.iter().any(|i| i == id) {
                return false;
            }
            ids.push(id.to_string());
            true
        })
    }

    /// Moves `id` one place up (`by` −1) or down (+1), by the id.
    pub fn move_model(&mut self, id: &str, by: isize) -> bool {
        self.edit_models(|ids| {
            let Some(from) = ids.iter().position(|i| i == id) else {
                return false;
            };
            let Some(to) = from.checked_add_signed(by).filter(|to| *to < ids.len()) else {
                return false;
            };
            ids.swap(from, to);
            true
        })
    }

    /// Removes `id` from the form's default models.
    pub fn remove_model(&mut self, id: &str) -> bool {
        self.edit_models(|ids| {
            let before = ids.len();
            ids.retain(|i| i != id);
            ids.len() != before
        })
    }

    fn edit_models(&mut self, edit: impl FnOnce(&mut Vec<String>) -> bool) -> bool {
        if !self.models_editable() {
            return false;
        }
        self.general
            .as_mut()
            .is_some_and(|d| edit(&mut d.models_now))
    }

    // ---- the Permissions tab ----

    /// A read of the shown group's permissions, starting its draft if it
    /// has none (or another group's).
    pub fn permissions_for_shown(&mut self) -> Option<(u64, AdminGroupKey)> {
        // None while a save of the switches is out: its answer comes first.
        if self.not_admin || self.saving(GroupAction::Permissions) {
            return None;
        }
        let id = self.group()?.id.clone();
        if self.permissions.as_ref().is_none_or(|d| d.group_id != id) {
            self.permissions = Some(PermissionsDraft::new(id));
        }
        let account = self.account_id.clone();
        let generation = self.next_read();
        Some(
            self.permissions
                .as_mut()?
                .request_numbered(&account, generation),
        )
    }

    pub fn adopt_permissions(&mut self, generation: u64, reply: AdminGroupPermissions) -> bool {
        if reply.account_id != self.account_id {
            return false;
        }
        let not_admin = reply.failure == Some(AdminReadFailure::NotAdmin);
        // An answer to a read since asked again, or out before the admin
        // role came back, changes nothing.
        let adopted = self
            .permissions
            .as_mut()
            .is_some_and(|d| d.adopt(generation, reply));
        if adopted && not_admin {
            self.not_admin = true;
        }
        adopted
    }

    /// The permissions save as it would be sent now; Save is offered
    /// exactly when this is some.
    pub fn permissions_save_of(&self) -> Option<AdminGroupEdit> {
        let draft = self.permissions.as_ref()?;
        if self.selected.as_deref() != Some(draft.group_id.as_str())
            || !self.can(GroupAction::Permissions)
        {
            return None;
        }
        draft.edit(&self.account_id)
    }

    /// Save pressed: sent at once unless it turns a sensitive switch on
    /// (then [`Self::ask_permissions`] first).
    pub fn permissions_save_request(&mut self) -> Option<AdminGroupEdit> {
        let edit = self.permissions_save_of()?;
        if !self.permissions.as_ref()?.sensitive_on().is_empty() {
            return None;
        }
        self.start_permissions_save(edit.group_id.clone());
        Some(edit)
    }

    /// A save of the switches starts: a read still out is older than it.
    fn start_permissions_save(&mut self, group_id: String) {
        self.start(GroupAction::Permissions, Some(group_id));
        if let Some(draft) = self.permissions.as_mut() {
            draft.forget_reads();
        }
    }

    /// The number of the next permissions, Access or Add Members read: one
    /// counter for the window, so an answer to a read of a pane since
    /// closed never matches a later one's.
    pub(super) fn next_read(&mut self) -> u64 {
        self.reads += 1;
        self.reads
    }

    pub(super) fn saving(&self, action: GroupAction) -> bool {
        self.changing.as_ref().is_some_and(|c| c.action == action)
    }

    /// The question before a save that turns sensitive switches on.
    pub fn ask_permissions(&self) -> Option<AskedPermissions> {
        self.permissions_save_of()?;
        let draft = self.permissions.as_ref()?;
        let switches = draft.sensitive_on();
        (!switches.is_empty()).then(|| AskedPermissions {
            group_id: draft.group_id.clone(),
            changes: draft.changes.clone(),
            switches,
            ended: self.ended,
        })
    }

    /// The Yes is good only for the draft it asked about: the same group
    /// and switches, while no change ended since.
    pub fn permissions_asked_request(
        &mut self,
        asked: &AskedPermissions,
    ) -> Option<AdminGroupEdit> {
        let draft = self.permissions.as_ref()?;
        if self.ended != asked.ended
            || draft.group_id != asked.group_id
            || draft.changes != asked.changes
        {
            return None;
        }
        let edit = self.permissions_save_of()?;
        self.start_permissions_save(edit.group_id.clone());
        Some(edit)
    }

    // ---- New Group ----

    pub fn begin_create(&mut self) -> bool {
        if !self.can(GroupAction::Create) {
            return false;
        }
        self.selected = None;
        self.shown = None;
        self.general = None;
        self.picker = None;
        self.members = None;
        self.member = None;
        self.deleted = None;
        self.defaults = None;
        self.creating = Some(CreateDraft::default());
        true
    }

    pub fn cancel_create(&mut self) {
        self.creating = None;
    }

    pub fn create_request(&mut self, name: &str, description: &str) -> Option<AdminGroupNew> {
        let new = self.create_of(name, description)?;
        self.start(GroupAction::Create, None);
        Some(new)
    }

    pub fn create_of(&self, name: &str, description: &str) -> Option<AdminGroupNew> {
        let draft = self.creating.clone()?;
        let name = name.trim();
        if name.is_empty() || !self.can(GroupAction::Create) {
            return None;
        }
        Some(AdminGroupNew {
            account_id: self.account_id.clone(),
            name: name.to_string(),
            group_description: description.trim().to_string(),
            parent_group_id: draft.parent,
            share: draft.share.unwrap_or(AdminGroupShare::Members),
        })
    }

    // ---- delete ----

    pub fn ask_delete(&self) -> Option<AskedDelete> {
        if !self.can(GroupAction::Delete) {
            return None;
        }
        let g = self.group()?;
        Some(AskedDelete {
            group_id: g.id.clone(),
            name: g.name.clone(),
            subgroups: self.subgroups_go()?,
            ended: self.ended,
        })
    }

    /// Where the shown group's subgroups would go if it were deleted now.
    fn subgroups_go(&self) -> Option<SubgroupsGo> {
        let g = self.group()?;
        Some(match g.parent_group_id.as_deref() {
            None => SubgroupsGo::Top,
            Some(p) => match self.groups().iter().find(|x| x.id == p) {
                Some(parent) => SubgroupsGo::To(parent.name.clone()),
                None => SubgroupsGo::Up,
            },
        })
    }

    /// The Yes is good only for what was asked: the group, while no change
    /// ended, and its subgroups still going where the sheet said.
    pub fn confirmed(&self, asked: &AskedDelete) -> bool {
        self.ended == asked.ended
            && self.selected.as_deref() == Some(asked.group_id.as_str())
            && self.can(GroupAction::Delete)
            && self.subgroups_go().as_ref() == Some(&asked.subgroups)
    }

    pub fn delete_request(&mut self, asked: &AskedDelete) -> Option<AdminGroupKey> {
        if !self.confirmed(asked) {
            return None;
        }
        self.start(GroupAction::Delete, Some(asked.group_id.clone()));
        Some(AdminGroupKey {
            account_id: self.account_id.clone(),
            group_id: asked.group_id.clone(),
        })
    }

    // ---- members ----

    pub fn begin_picker(&mut self) -> bool {
        let Some(id) = self.group().map(|g| g.id.clone()) else {
            return false;
        };
        if !self.can(GroupAction::AddMembers) {
            return false;
        }
        self.picker = Some(Picker {
            group_id: id,
            chosen: BTreeSet::new(),
            query: String::new(),
            page: 1,
            people: None,
        });
        true
    }

    /// A read of the picker's people: `query` as typed (a new search starts
    /// at page 1) and the page moved by `step`.
    pub fn people_request(&mut self, query: &str, step: isize) -> Option<(u64, AdminUserQuery)> {
        let picker = self.picker.as_mut()?;
        let query = query.trim();
        let page = if picker.query != query {
            1
        } else {
            picker.page.saturating_add_signed(step).max(1)
        };
        if (query, page) != (picker.query.as_str(), picker.page) {
            // The old page isn't shown, or chosen from, under the new ask.
            picker.query = query.to_string();
            picker.page = page;
            picker.people = None;
        }
        let (query, page) = (picker.query.clone(), picker.page as i64);
        self.people_generation = self.next_read();
        Some((
            self.people_generation,
            AdminUserQuery {
                account_id: self.account_id.clone(),
                query,
                sort: AdminUserSort::Name,
                descending: false,
                page,
            },
        ))
    }

    /// Add Members' page asked for again, its people possibly changed (a
    /// change ended in Users): the old page isn't shown or chosen from
    /// meanwhile.
    pub fn people_again(&mut self) -> Option<(u64, AdminUserQuery)> {
        let picker = self.picker.as_mut()?;
        picker.people = None;
        let query = picker.query.clone();
        self.people_request(&query, 0)
    }

    /// A person deleted in this window: no longer chosen in Add Members.
    pub fn forget_person(&mut self, user_id: &str) {
        if let Some(p) = self.picker.as_mut() {
            p.chosen.remove(user_id);
        }
    }

    pub fn adopt_people(&mut self, generation: u64, page: AdminUserPage) -> bool {
        if generation != self.people_generation || page.account_id != self.account_id {
            return false;
        }
        let Some(picker) = self.picker.as_mut() else {
            return false;
        };
        if page.failure == Some(AdminReadFailure::NotAdmin) {
            self.not_admin = true;
        }
        if page.failure.is_none() {
            picker.page = page.page.max(1) as usize;
        }
        picker.people = Some(page);
        // One the page now marks is no longer chosen.
        let marked: Vec<String> = picker
            .chosen
            .iter()
            .filter(|id| picker.already_in(id))
            .cloned()
            .collect();
        for id in marked {
            picker.chosen.remove(&id);
        }
        true
    }

    /// Choose or unchoose a person; not while a change is out, which would
    /// not carry it, nor one already in the group.
    pub fn toggle_chosen(&mut self, user_id: &str) {
        if self.changing.is_some() {
            return;
        }
        if let Some(p) = self.picker.as_mut()
            && !p.already_in(user_id)
            && !p.chosen.remove(user_id)
        {
            p.chosen.insert(user_id.to_string());
        }
    }

    pub fn cancel_picker(&mut self) {
        self.picker = None;
    }

    /// Add: everyone chosen, in one change, to the group the picker opened
    /// on.
    pub fn add_request(&mut self) -> Option<AdminGroupMemberChange> {
        let change = self.add_of()?;
        self.start(GroupAction::AddMembers, Some(change.group_id.clone()));
        Some(change)
    }

    pub fn add_of(&self) -> Option<AdminGroupMemberChange> {
        let picker = self.picker.clone()?;
        if picker.chosen.is_empty()
            || self.selected.as_deref() != Some(picker.group_id.as_str())
            || !self.can(GroupAction::AddMembers)
        {
            return None;
        }
        Some(AdminGroupMemberChange {
            account_id: self.account_id.clone(),
            group_id: picker.group_id,
            user_ids: picker.chosen.into_iter().collect(),
        })
    }

    pub fn remove_request(&mut self) -> Option<AdminGroupMemberChange> {
        let change = self.remove_of()?;
        self.start(GroupAction::RemoveMembers, Some(change.group_id.clone()));
        Some(change)
    }

    pub fn remove_of(&self) -> Option<AdminGroupMemberChange> {
        let member = self.member.clone()?;
        let id = self.group()?.id.clone();
        if !self.can(GroupAction::RemoveMembers) {
            return None;
        }
        Some(AdminGroupMemberChange {
            account_id: self.account_id.clone(),
            group_id: id,
            user_ids: vec![member],
        })
    }

    // ---- a change's one completion path ----

    pub(super) fn start(&mut self, action: GroupAction, target: Option<String>) {
        self.changing = Some(GroupChange { action, target });
        self.unconfirmed = None;
        // A read of the group still out is older than the change.
        self.detail_generation += 1;
    }

    pub(super) fn end_change(&mut self) -> Option<GroupChange> {
        let change = self.changing.take()?;
        self.ended += 1;
        self.list_generation += 1;
        self.members_generation += 1;
        self.refresh = true;
        Some(change)
    }

    /// A group change's answer, with the group read after it. A made create
    /// selects the new group (a members read for it); a made delete leaves
    /// the pane saying so; otherwise the group is shown as that read.
    pub fn adopt_change(&mut self, result: AdminGroupChangeResult) -> bool {
        let Some(change) = self.changing.clone() else {
            return false;
        };
        if result.account_id != self.account_id
            || (change.target.is_some()
                && change.target.as_deref() != Some(result.group_id.as_str()))
        {
            return false;
        }
        self.end_change();
        if result.not_admin {
            self.not_admin = true;
            return true;
        }
        let made = result.outcome == AdminChangeOutcome::Made;
        // What it reaches may have changed (a new parent): read again.
        if result.outcome != AdminChangeOutcome::Refused {
            self.access_behind(&result.group_id);
        }
        if change.action == GroupAction::Create {
            if made {
                self.creating = None;
                let failure = result.detail.as_ref().and_then(|d| d.failure);
                if failure == Some(AdminReadFailure::NotAdmin) {
                    self.not_admin = true;
                    return true;
                }
                if !result.group_id.is_empty() {
                    self.reveal = true;
                    // Made, but not read yet: said, with Try Again beside it.
                    let unread = result.detail.as_ref().is_none_or(|d| d.group.is_none());
                    self.selected = Some(result.group_id.clone());
                    self.detail_generation += 1;
                    self.shown = Some(ShownGroup {
                        group_id: result.group_id.clone(),
                        detail: Some(result.detail.unwrap_or(AdminGroupDetail {
                            account_id: self.account_id.clone(),
                            group_id: result.group_id,
                            group: None,
                            failure: Some(AdminReadFailure::Unreachable),
                        })),
                        notice: unread.then_some(GroupNotice::CreatedUnread),
                        refresh_failed: false,
                        also: None,
                    });
                }
            } else if let Some(draft) = self.creating.as_mut() {
                draft.notice = Some(match result.outcome {
                    AdminChangeOutcome::Refused => GroupNotice::refused(result.refusal),
                    _ => GroupNotice::Unverified,
                });
            }
            return true;
        }
        let selected = self.selected.as_deref() == Some(result.group_id.as_str());
        let gone = result
            .detail
            .as_ref()
            .is_some_and(|d| d.failure == Some(AdminReadFailure::NotFound));
        if change.action == GroupAction::Delete && (made || gone) {
            if selected {
                self.deleted = self
                    .group()
                    .map(|g| g.name.clone())
                    .or_else(|| self.deleted.clone());
                self.selected = None;
                self.shown = None;
                self.members = None;
            }
            return true;
        }
        if !selected {
            return true;
        }
        // One rule for every read: a read that fails for a reason Try Again
        // may get past never un-reads a group that was read. The read-back
        // of a change is such a read: the group stays as last read, with
        // the failure and Try Again beside it, and nothing is offered until
        // it reads again; the notice says the change's outcome truly.
        let read_back = result.detail.as_ref().and_then(|d| d.group.as_ref());
        let unread = read_back.is_none()
            && result
                .detail
                .as_ref()
                .is_none_or(|d| d.failure == Some(AdminReadFailure::Unreachable));
        let kept = unread && self.group().is_some();
        if result
            .detail
            .as_ref()
            .is_some_and(|d| d.failure == Some(AdminReadFailure::NotAdmin))
        {
            self.not_admin = true;
        }
        let notice = match (result.outcome, result.refusal) {
            (AdminChangeOutcome::Unknown, _) if read_back.is_some() => {
                Some(GroupNotice::OutcomeUnknown)
            }
            (AdminChangeOutcome::Unknown, _) if kept => Some(GroupNotice::UnverifiedBefore),
            (AdminChangeOutcome::Unknown, _) => Some(GroupNotice::Unverified),
            (AdminChangeOutcome::Refused, Some(AdminRefusal::ChangedElsewhere)) if kept => {
                Some(GroupNotice::ChangedElsewhereUnread)
            }
            (AdminChangeOutcome::Refused, refusal) => Some(GroupNotice::refused(refusal)),
            (AdminChangeOutcome::Made, _) if kept => Some(GroupNotice::MadeUnread),
            (AdminChangeOutcome::Made, _) if result.members_unchecked => {
                Some(GroupNotice::MembersUnchecked)
            }
            (AdminChangeOutcome::Made, _) if !result.dropped_user_ids.is_empty() => {
                Some(GroupNotice::Dropped(result.dropped_user_ids.len()))
            }
            _ => None,
        };
        match change.action {
            // Made, or not known: the form closes, showing the group as the
            // notice says (now, or as last read). Refused: kept, to be
            // corrected, except an edit refused because the group changed
            // elsewhere, which starts over from the read that says so.
            GroupAction::Edit if result.outcome != AdminChangeOutcome::Refused => {
                self.general = None
            }
            GroupAction::Edit
                if result.refusal == Some(AdminRefusal::ChangedElsewhere)
                    && read_back.is_some() =>
            {
                self.general = None
            }
            GroupAction::AddMembers if made => self.picker = None,
            GroupAction::RemoveMembers if made => self.member = None,
            // Made: the switches show what was saved until the read after
            // it answers. Not known: what the server has (read again).
            // Changed elsewhere: kept, over the next read. Refused
            // otherwise: kept, to be corrected.
            GroupAction::Permissions => {
                if let Some(draft) = self.permissions.as_mut() {
                    match result.outcome {
                        AdminChangeOutcome::Made => draft.saved(read_back.map(|g| g.updated_at)),
                        AdminChangeOutcome::Unknown => draft.revert(),
                        _ if result.refusal == Some(AdminRefusal::ChangedElsewhere) => {
                            draft.rebase_on_next_read()
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
        let notice = match (change.action, notice) {
            (GroupAction::Permissions, Some(GroupNotice::ChangedElsewhere)) => {
                Some(GroupNotice::ChangedElsewhereKept)
            }
            (_, n) => n,
        };
        // A change of ours that was made moves the group's `updated_at`;
        // its read is what the other open form now stands beside, so the
        // form takes it, unless that read shows the form's own values
        // changed elsewhere. One refused or not known changed nothing
        // here, so its read's `updated_at` may be another admin's.
        if made
            && change.action != GroupAction::Edit
            && let (Some(draft), Some(g)) = (self.general.as_mut(), read_back)
            && draft.began_from(g)
        {
            draft.seen_updated_at = g.updated_at;
        }
        if made
            && change.action != GroupAction::Permissions
            && let Some(draft) = self.permissions.as_mut()
            && draft.group_id == result.group_id
        {
            draft.rebase_if_unchanged_on_next_read();
        }
        self.detail_generation += 1;
        if kept && let Some(shown) = self.shown.as_mut() {
            shown.refresh_failed = true;
            shown.notice = notice;
            shown.also = match () {
                _ if !made => None,
                _ if result.members_unchecked => Some(GroupNotice::MembersUnchecked),
                _ if !result.dropped_user_ids.is_empty() => {
                    Some(GroupNotice::Dropped(result.dropped_user_ids.len()))
                }
                _ => None,
            };
            return true;
        }
        self.shown = Some(ShownGroup {
            group_id: result.group_id,
            detail: result.detail,
            notice,
            refresh_failed: false,
            also: None,
        });
        true
    }

    /// A group change's call failed with no answer: it isn't known whether
    /// it was made. The group, if still selected, is read again.
    pub fn change_failed(&mut self) -> Option<(u64, AdminGroupKey)> {
        let change = self.end_change()?;
        if change.action == GroupAction::Create {
            if let Some(draft) = self.creating.as_mut() {
                draft.notice = Some(GroupNotice::Unverified);
            }
            return None;
        }
        let id = change.target?;
        self.access_behind(&id);
        if self.selected.as_deref() != Some(id.as_str()) {
            return None;
        }
        self.shown = Some(ShownGroup {
            group_id: id,
            detail: None,
            notice: Some(GroupNotice::Unverified),
            refresh_failed: false,
            also: None,
        });
        let request = self.detail_request();
        self.unconfirmed = request.as_ref().map(|(_, key)| key.group_id.clone());
        request
    }

    /// The row of a group just made, once it is drawn (then not again).
    /// It waits through a list read that fails and a search that hides
    /// it; another group picked, or none, ends it.
    pub fn reveal_row(&mut self) -> Option<usize> {
        if !self.reveal {
            return None;
        }
        let Some(selected) = self.selected.as_deref() else {
            self.reveal = false;
            return None;
        };
        let row = self.tree().iter().position(|(g, _)| g.id == selected)?;
        self.reveal = false;
        Some(row)
    }

    /// Whether the Permissions tab, when it is the one shown, is to read:
    /// a group is shown and its switches aren't read or being read.
    pub fn permissions_wanted(&self) -> bool {
        !self.not_admin
            && self.creating.is_none()
            && self
                .group()
                .is_some_and(|g| self.permissions.as_ref().is_none_or(|d| d.group_id != g.id))
    }

    pub fn take_refresh(&mut self) -> bool {
        std::mem::take(&mut self.refresh)
    }

    /// A draft lives only while its form is drawn: the General form, the
    /// picker and the Access tab for the group drawn, New Group while the
    /// panel is.
    pub fn settle_drafts(&mut self) {
        let drawn = if self.not_admin || self.creating.is_some() {
            None
        } else {
            self.group().map(|g| g.id.clone())
        };
        if self.general.as_ref().map(|d| &d.group_id) != drawn.as_ref() {
            self.general = None;
        }
        if self.picker.as_ref().map(|p| &p.group_id) != drawn.as_ref() {
            self.picker = None;
        }
        if self.permissions.as_ref().map(|p| &p.group_id) != drawn.as_ref() {
            self.permissions = None;
        }
        if self.access.as_ref().map(|p| &p.group_id) != drawn.as_ref() {
            self.access = None;
        }
        if self.not_admin {
            self.creating = None;
            self.defaults = None;
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::views::admin::permissions::tests::sw;
    use conduit_protocol::AdminUserRow;

    const ME: &str = "account-avery";

    pub(crate) fn group(id: &str, parent: Option<&str>) -> AdminGroup {
        AdminGroup {
            id: id.into(),
            name: format!("Group {id}"),
            group_description: String::new(),
            parent_group_id: parent.map(Into::into),
            share: Some(AdminGroupShare::Members),
            member_count: 1,
            updated_at: 100,
            custom_permissions: false,
            default_models: vec![],
        }
    }

    pub(crate) fn detail(g: AdminGroup) -> AdminGroupDetail {
        AdminGroupDetail {
            account_id: ME.into(),
            group_id: g.id.clone(),
            group: Some(g),
            failure: None,
        }
    }

    pub(crate) fn result(
        outcome: AdminChangeOutcome,
        id: &str,
        detail: Option<AdminGroupDetail>,
    ) -> AdminGroupChangeResult {
        AdminGroupChangeResult {
            account_id: ME.into(),
            outcome,
            group_id: id.into(),
            refusal: None,
            not_admin: false,
            detail,
            dropped_user_ids: vec![],
            members_unchecked: false,
        }
    }

    /// The list of `groups`, with `id` selected and read.
    pub(crate) fn showing(groups: Vec<AdminGroup>, id: &str) -> GroupsState {
        let mut s = GroupsState::new(ME.into());
        let g = s.list_request();
        let read = groups.iter().find(|x| x.id == id).cloned().unwrap();
        s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups,
                unassigns_tasks: false,
                failure: None,
            },
        );
        let (g, _) = s.select(id.into()).unwrap();
        assert!(s.adopt_detail(g, detail(read)));
        s
    }

    #[test]
    fn the_tree_puts_subgroups_under_their_parents_and_a_search_keeps_ancestors() {
        let mut s = showing(
            vec![
                group("b", None),
                group("a", None),
                group("a1", Some("a")),
                group("orphan", Some("gone")),
            ],
            "a",
        );
        let ids = |s: &GroupsState| -> Vec<(String, usize)> {
            s.tree().iter().map(|(g, d)| (g.id.clone(), *d)).collect()
        };
        assert_eq!(
            ids(&s),
            vec![
                ("a".into(), 0),
                ("a1".into(), 1),
                ("b".into(), 0),
                ("orphan".into(), 0)
            ]
        );
        s.query = "a1".into();
        assert_eq!(ids(&s), vec![("a".into(), 0), ("a1".into(), 1)]);
        // A group can't move under itself or a subgroup.
        let choices: Vec<String> = s
            .parent_choices(Some("a"))
            .iter()
            .map(|g| g.id.clone())
            .collect();
        assert!(!choices.contains(&"a".into()) && !choices.contains(&"a1".into()));
        assert!(choices.contains(&"b".into()));
    }

    #[test]
    fn a_general_save_sends_only_what_changed_with_the_updated_at_it_began_from() {
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        let d = s.begin_general().unwrap();
        // Nothing changed: nothing to send.
        assert!(
            s.edit_request(&d.name, &d.description, d.parent.clone(), d.share)
                .is_none()
        );
        // A blank name is refused.
        assert!(
            s.edit_request("  ", &d.description, None, d.share)
                .is_none()
        );
        let edit = s
            .edit_request(
                &d.name,
                &d.description,
                Some("b".into()),
                Some(AdminGroupShare::NoOne),
            )
            .unwrap();
        assert_eq!(edit.seen_updated_at, 100);
        assert_eq!((edit.name, edit.group_description), (None, None));
        assert!(edit.r#move);
        assert_eq!(edit.parent_group_id.as_deref(), Some("b"));
        assert_eq!(edit.share, Some(AdminGroupShare::NoOne));
        // One change at a time: nothing else meanwhile.
        assert!(!s.can(GroupAction::Delete) && !s.can(GroupAction::Create));
        // Refused because the group changed elsewhere: the form starts over
        // from the read that came with the answer.
        let mut refused = result(
            AdminChangeOutcome::Refused,
            "a",
            Some(detail(group("a", None))),
        );
        refused.refusal = Some(AdminRefusal::ChangedElsewhere);
        assert!(s.adopt_change(refused));
        assert!(s.general.is_none());
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(GroupNotice::ChangedElsewhere)
        );
        assert!(s.take_refresh());

        // Default models: edited by id, sent alone when they changed, and
        // only while the form can be edited.
        let mut lark = group("a", None);
        lark.default_models = vec!["model-lark".into()];
        let mut s = showing(vec![lark, group("b", None)], "a");
        let d = s.begin_general().unwrap();
        assert!(!s.add_model("model-lark"), "already there");
        assert!(s.add_model("model-heron"));
        assert!(s.move_model("model-heron", -1));
        assert!(!s.move_model("model-kite", 1), "not in the list");
        let typed = s.general.clone().unwrap();
        assert!(typed.typed(&d.name, &d.description));
        let edit = s
            .edit_of(&d.name, &d.description, d.parent.clone(), d.share)
            .unwrap();
        assert_eq!(
            edit.default_models,
            Some(vec!["model-heron".to_string(), "model-lark".to_string()])
        );
        assert_eq!((edit.name, edit.share, edit.r#move), (None, None, false));
        // Put back as stored: nothing to send.
        assert!(s.remove_model("model-heron"));
        assert!(
            s.edit_of(&d.name, &d.description, d.parent.clone(), d.share)
                .is_none()
        );
        // Cleared: sent as an empty list (the server's own then).
        assert!(s.remove_model("model-lark"));
        let cleared = s
            .edit_request(&d.name, &d.description, d.parent.clone(), d.share)
            .unwrap();
        assert_eq!(cleared.default_models, Some(vec![]));
        // The save out: nothing edits the list.
        assert!(!s.add_model("model-wren"));
    }

    #[test]
    fn delete_is_asked_and_its_yes_is_good_only_while_it_holds() {
        // Yes as asked: sent for the group named; the pane says it went.
        let mut s = showing(vec![group("p", None), group("a", Some("p"))], "a");
        let asked = s.ask_delete().unwrap();
        assert_eq!(asked.subgroups, SubgroupsGo::To("Group p".into()));
        let key = s.delete_request(&asked).unwrap();
        assert_eq!(key.group_id, "a");
        assert!(s.adopt_change(result(AdminChangeOutcome::Made, "a", None)));
        assert_eq!(s.deleted.as_deref(), Some("Group a"));
        assert!(s.selected.is_none());
        // Nothing sent when, by the Yes, another group is selected, a change
        // ended, or the admin role is gone.
        type Meanwhile = fn(&mut GroupsState);
        let ways: [(&str, Meanwhile); 3] = [
            ("another selected", |s| {
                s.select("p".into());
            }),
            ("a change ended", |s| {
                let d = s.begin_general().unwrap();
                s.edit_request("Renamed", &d.description, d.parent.clone(), d.share)
                    .unwrap();
                s.adopt_change(result(
                    AdminChangeOutcome::Made,
                    "a",
                    Some(detail(group("a", Some("p")))),
                ));
            }),
            ("the admin role lost", |s| s.not_admin = true),
        ];
        for (label, meanwhile) in ways {
            let mut s = showing(vec![group("p", None), group("a", Some("p"))], "a");
            let asked = s.ask_delete().unwrap();
            meanwhile(&mut s);
            assert!(s.delete_request(&asked).is_none(), "{label}");
        }
        // Nothing while the Users pane's change is out.
        let mut s = showing(vec![group("a", None)], "a");
        s.busy_elsewhere = true;
        assert!(s.ask_delete().is_none());
    }

    #[test]
    fn members_are_added_in_one_change_and_the_dropped_are_said() {
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_picker());
        s.toggle_chosen("u-wren");
        s.toggle_chosen("u-nobody");
        s.toggle_chosen("u-nell");
        s.toggle_chosen("u-nell");
        let change = s.add_request().unwrap();
        assert_eq!(
            change.user_ids,
            vec!["u-nobody".to_string(), "u-wren".into()]
        );
        // Another group can't be picked while the add is out.
        assert!(s.select("b".into()).is_none());
        let mut made = result(
            AdminChangeOutcome::Made,
            "a",
            Some(detail(group("a", None))),
        );
        made.dropped_user_ids = vec!["u-nobody".into()];
        assert!(s.adopt_change(made));
        assert!(s.picker.is_none());
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(GroupNotice::Dropped(1))
        );
        // Remove needs a direct member picked.
        assert!(s.remove_request().is_none());
        s.member = Some("u-wren".into());
        assert_eq!(
            s.remove_request().unwrap().user_ids,
            vec!["u-wren".to_string()]
        );
    }

    #[test]
    fn a_group_made_is_selected_and_one_not_made_keeps_the_form() {
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_create());
        assert!(s.create_request("  ", "").is_none());
        let new = s.create_request(" Night Shift ", "").unwrap();
        assert_eq!(new.name, "Night Shift");
        assert_eq!(new.share, AdminGroupShare::Members);
        let mut refused = result(AdminChangeOutcome::Refused, "", None);
        refused.refusal = Some(AdminRefusal::ParentNotFound);
        assert!(s.adopt_change(refused));
        assert_eq!(
            s.creating.as_ref().unwrap().notice,
            Some(GroupNotice::ParentGone)
        );
        s.create_request("Night Shift", "").unwrap();
        s.change_failed();
        assert_eq!(
            s.creating.as_ref().unwrap().notice,
            Some(GroupNotice::Unverified)
        );
        s.create_request("Night Shift", "").unwrap();
        assert!(s.adopt_change(result(
            AdminChangeOutcome::Made,
            "g-new",
            Some(detail(group("g-new", None)))
        )));
        assert!(s.creating.is_none());
        assert_eq!(s.selected.as_deref(), Some("g-new"));
        // Brought into view once its row is drawn, once: a list read that
        // fails, or a search that hides the row, leaves it waiting.
        let list = |groups: Vec<AdminGroup>, failure| AdminGroupList {
            account_id: ME.into(),
            groups,
            unassigns_tasks: false,
            failure,
        };
        let g = s.list_request();
        s.adopt_list(g, list(vec![], Some(AdminReadFailure::Unreachable)));
        assert_eq!(s.reveal_row(), None, "the list read failed");
        let g = s.list_request();
        s.adopt_list(g, list(vec![group("a", None), group("g-new", None)], None));
        s.query = "Group a".into();
        assert_eq!(s.reveal_row(), None, "a search that hides it");
        s.query.clear();
        assert_eq!(s.reveal_row(), Some(1));
        assert_eq!(s.reveal_row(), None, "once");
        // Another group picked meanwhile: nothing left to bring into view.
        let mut s = showing(vec![group("a", None)], "a");
        s.begin_create();
        s.create_request("Night Shift", "").unwrap();
        s.adopt_change(result(
            AdminChangeOutcome::Made,
            "g-new",
            Some(detail(group("g-new", None))),
        ));
        s.query = "Group a".into();
        s.select("a".into());
        s.query.clear();
        assert_eq!(s.reveal_row(), None, "another group picked");
    }

    #[test]
    fn a_draft_lives_only_while_its_form_is_drawn() {
        type Way = fn(&mut GroupsState);
        let ways: [(&str, Way); 4] = [
            ("another group", |s| {
                s.select("b".into());
            }),
            ("New Group in its place", |s| {
                s.begin_create();
            }),
            ("the admin role lost", |s| s.not_admin = true),
            // (A read that failed for a reason Try Again may get past keeps
            // them: a_refresh_that_fails_keeps_the_group_and_what_was_typed.)
            ("the group gone", |s| {
                let (g, _) = s.detail_request().unwrap();
                s.adopt_detail(
                    g,
                    AdminGroupDetail {
                        account_id: ME.into(),
                        group_id: "a".into(),
                        group: None,
                        failure: Some(AdminReadFailure::NotFound),
                    },
                );
            }),
        ];
        for (label, way) in ways {
            let mut s = showing(vec![group("a", None), group("b", None)], "a");
            s.begin_general().unwrap();
            s.begin_picker();
            s.settle_drafts();
            assert!(s.general.is_some() && s.picker.is_some(), "{label}: drawn");
            way(&mut s);
            s.settle_drafts();
            assert!(s.general.is_none() && s.picker.is_none(), "{label}");
        }
    }

    fn people(
        page: i64,
        total: i64,
        query: &str,
        failure: Option<AdminReadFailure>,
    ) -> AdminUserPage {
        AdminUserPage {
            account_id: ME.into(),
            query: query.into(),
            sort: AdminUserSort::Name,
            descending: false,
            page,
            page_size: 30,
            total,
            items: vec![],
            failure,
        }
    }

    #[test]
    fn the_delete_sheet_names_where_the_subgroups_go_only_when_it_knows() {
        // (the group's parent, the groups listed) → what the sheet says
        let rows: [(Option<&str>, bool, SubgroupsGo); 3] = [
            (None, true, SubgroupsGo::Top),
            (Some("p"), true, SubgroupsGo::To("Group p".into())),
            // The list read failed after the group was: the parent is
            // there, but not by name.
            (Some("p"), false, SubgroupsGo::Up),
        ];
        for (parent, listed, says) in rows {
            let mut s = showing(vec![group("p", None), group("a", parent)], "a");
            if !listed {
                let g = s.list_request();
                s.adopt_list(
                    g,
                    AdminGroupList {
                        account_id: ME.into(),
                        groups: vec![],
                        unassigns_tasks: false,
                        failure: Some(AdminReadFailure::Unreachable),
                    },
                );
            }
            assert_eq!(
                s.ask_delete().unwrap().subgroups,
                says,
                "{parent:?} {listed}"
            );
        }
    }

    #[test]
    fn the_general_form_follows_reads_until_typed_in_and_takes_our_own_member_changes() {
        fn read_back(name: &str, updated_at: i64) -> AdminGroupDetail {
            let mut g = group("a", None);
            g.name = name.into();
            g.updated_at = updated_at;
            detail(g)
        }
        // (typed in?, what came: our member change's read or a plain read,
        // its name and updated_at) → the updated_at a save sends, the name
        // the form began from
        enum Came {
            OurAdd(&'static str, i64),
            /// A permissions save of ours, made.
            OurPermissions(&'static str, i64),
            /// Our add, answered so: its read may carry another admin's
            /// change (to permissions, say), so it moves nothing.
            OurAddAnswered(AdminChangeOutcome, i64),
            Read(&'static str, i64),
        }
        let rows: [(&str, bool, Came, i64, &str); 10] = [
            (
                "typed, our permissions save",
                true,
                Came::OurPermissions("Group a", 105),
                105,
                "Group a",
            ),
            (
                "typed, our permissions save over a rename",
                true,
                Came::OurPermissions("Renamed elsewhere", 105),
                100,
                "Group a",
            ),
            (
                "nothing typed, our add",
                false,
                Came::OurAdd("Group a", 105),
                105,
                "Group a",
            ),
            (
                "nothing typed, a read",
                false,
                Came::Read("Renamed elsewhere", 110),
                110,
                "Renamed elsewhere",
            ),
            (
                "typed, our add",
                true,
                Came::OurAdd("Group a", 105),
                105,
                "Group a",
            ),
            // Our add's read shows the name changed elsewhere too: the
            // save is still checked against what the form began from.
            (
                "typed, our add over a rename",
                true,
                Came::OurAdd("Renamed elsewhere", 105),
                100,
                "Group a",
            ),
            (
                "typed, a read",
                true,
                Came::Read("Renamed elsewhere", 110),
                100,
                "Group a",
            ),
            (
                "typed, our add moved nothing",
                true,
                Came::OurAdd("Group a", 100),
                100,
                "Group a",
            ),
            (
                "typed, our add refused",
                true,
                Came::OurAddAnswered(AdminChangeOutcome::Refused, 101),
                100,
                "Group a",
            ),
            (
                "typed, our add not known",
                true,
                Came::OurAddAnswered(AdminChangeOutcome::Unknown, 101),
                100,
                "Group a",
            ),
        ];
        for (label, typed, came, sends, began) in rows {
            let mut s = showing(vec![group("a", None)], "a");
            s.follow_read(false).unwrap();
            match came {
                Came::OurAdd(name, at) => {
                    assert!(s.begin_picker());
                    s.toggle_chosen("u-wren");
                    s.add_request().unwrap();
                    s.adopt_change(result(
                        AdminChangeOutcome::Made,
                        "a",
                        Some(read_back(name, at)),
                    ));
                }
                Came::OurPermissions(name, at) => {
                    use crate::views::admin::permissions::tests::{lamp_room, reply};
                    let (g, _) = s.permissions_for_shown().unwrap();
                    s.adopt_permissions(g, reply("a", 100, lamp_room()));
                    s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
                    s.permissions_save_request().unwrap();
                    s.adopt_change(result(
                        AdminChangeOutcome::Made,
                        "a",
                        Some(read_back(name, at)),
                    ));
                }
                Came::OurAddAnswered(outcome, at) => {
                    assert!(s.begin_picker());
                    s.toggle_chosen("u-wren");
                    s.add_request().unwrap();
                    s.adopt_change(result(outcome, "a", Some(read_back("Group a", at))));
                }
                Came::Read(name, at) => {
                    let (g, _) = s.detail_request().unwrap();
                    s.adopt_detail(g, read_back(name, at));
                }
            }
            s.settle_drafts();
            s.follow_read(typed);
            let d = s.general.clone().unwrap();
            assert_eq!(d.name, began, "{label}");
            let edit = s
                .edit_request("Night Crew", &d.description, d.parent.clone(), d.share)
                .unwrap();
            assert_eq!(edit.seen_updated_at, sends, "{label}");
        }
    }

    #[test]
    fn the_picker_pages_and_searches_keeping_who_is_chosen() {
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_picker());
        let (g1, q) = s.people_request("", 0).unwrap();
        assert_eq!(q.page, 1);
        assert!(s.adopt_people(g1, people(1, 75, "", None)));
        s.toggle_chosen("u-wren");
        // Next, then a search: a new search starts at page 1.
        let (g2, q) = s.people_request("", 1).unwrap();
        assert_eq!(q.page, 2);
        // The old page isn't shown, or chosen from, under the new ask.
        assert!(s.picker.as_ref().unwrap().people.is_none());
        // An answer to an older ask is dropped.
        assert!(!s.adopt_people(g1, people(1, 75, "", None)));
        assert!(s.adopt_people(g2, people(2, 75, "", None)));
        s.toggle_chosen("u-nell");
        let (_, q) = s.people_request(" ne ", 0).unwrap();
        assert_eq!((q.query.as_str(), q.page), ("ne", 1));
        // Everyone chosen on any page or search goes in the one add.
        assert_eq!(
            s.add_request().unwrap().user_ids,
            vec!["u-nell".to_string(), "u-wren".into()]
        );
        // While the add is out, nobody can be chosen or unchosen: the add
        // would not carry it.
        s.toggle_chosen("u-avery");
        s.toggle_chosen("u-wren");
        assert_eq!(
            s.picker.as_ref().unwrap().chosen,
            BTreeSet::from(["u-nell".to_string(), "u-wren".into()])
        );
    }

    #[test]
    fn people_already_in_the_group_are_marked_by_the_page_shown_and_never_chosen() {
        fn person(id: &str, groups: &[&str]) -> AdminUserRow {
            AdminUserRow {
                id: id.into(),
                name: String::new(),
                email: String::new(),
                role: "user".into(),
                last_active_at: 0,
                created_at: 0,
                group_ids: groups.iter().map(|g| g.to_string()).collect(),
            }
        }
        let page_of = |rows: Vec<AdminUserRow>| AdminUserPage {
            items: rows,
            ..people(1, 2, "", None)
        };
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        assert!(s.begin_picker());
        let (g1, _) = s.people_request("", 0).unwrap();
        assert!(s.adopt_people(
            g1,
            page_of(vec![person("u-wren", &["a"]), person("u-nell", &["b"])])
        ));
        let picker = || s.picker.clone().unwrap();
        assert!(picker().already_in("u-wren"));
        assert!(!picker().already_in("u-nell"));
        s.toggle_chosen("u-wren");
        s.toggle_chosen("u-nell");
        assert_eq!(
            s.picker.as_ref().unwrap().chosen,
            BTreeSet::from(["u-nell".to_string()])
        );
        // Read again after Nell joined elsewhere: marked, and no longer chosen.
        let (g2, _) = s.people_again().unwrap();
        assert!(s.adopt_people(
            g2,
            page_of(vec![
                person("u-wren", &["a"]),
                person("u-nell", &["a", "b"])
            ])
        ));
        let p = s.picker.clone().unwrap();
        assert!(p.already_in("u-nell"));
        assert!(p.chosen.is_empty());
        // An older answer that says otherwise changes nothing.
        assert!(!s.adopt_people(g1, page_of(vec![person("u-nell", &["b"])])));
        assert!(s.picker.as_ref().unwrap().already_in("u-nell"));
    }

    #[test]
    fn each_failed_read_draws_what_is_true_of_it() {
        use AdminReadFailure::{NotAdmin, NotFound, Unreachable};
        use GroupRead::{Group, List, Members, People};
        // (the read, how it failed) → what is drawn in its place
        let rows = [
            (List, Unreachable, ReadFailed::Unreachable),
            (List, NotAdmin, ReadFailed::NotAdmin),
            (List, NotFound, ReadFailed::Unreachable),
            (Group, Unreachable, ReadFailed::Unreachable),
            (Group, NotFound, ReadFailed::Gone),
            (Group, NotAdmin, ReadFailed::NotAdmin),
            (Members, Unreachable, ReadFailed::Unreachable),
            (Members, NotFound, ReadFailed::Gone),
            (Members, NotAdmin, ReadFailed::NotAdmin),
            (People, Unreachable, ReadFailed::Unreachable),
            (People, NotFound, ReadFailed::Unreachable),
            (People, NotAdmin, ReadFailed::NotAdmin),
        ];
        for (read, failure, drawn) in rows {
            assert_eq!(ReadFailed::of(read, failure), drawn, "{read:?} {failure:?}");
        }
        // Whether a group change unassigns tasks is what the latest list
        // read said; one that fails keeps it.
        let mut s = GroupsState::new(ME.into());
        assert!(!s.unassigns_tasks(), "nothing read");
        for (unassigns, failure, after) in [
            (true, None, true),
            (false, Some(Unreachable), true),
            (false, None, false),
        ] {
            let g = s.list_request();
            assert!(s.adopt_list(
                g,
                AdminGroupList {
                    account_id: ME.into(),
                    groups: vec![group("a", None)],
                    unassigns_tasks: unassigns,
                    failure,
                },
            ));
            assert_eq!(s.unassigns_tasks(), after, "{unassigns} {failure:?}");
        }
        // Not-admin from any read replaces the panel.
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_picker());
        let (g, _) = s.people_request("", 0).unwrap();
        s.adopt_people(g, people(1, 0, "", Some(NotAdmin)));
        assert!(s.not_admin);
    }

    #[test]
    fn a_change_with_no_answer_keeps_saying_so_through_the_read_after_it() {
        let gone = |s: &mut GroupsState, g: u64, group: Option<AdminGroup>| {
            s.adopt_detail(
                g,
                AdminGroupDetail {
                    account_id: ME.into(),
                    group_id: "a".into(),
                    failure: group.is_none().then_some(AdminReadFailure::Unreachable),
                    group,
                },
            );
        };
        // (the read after it found the group?) → the notice, then after the
        // next read that finds it
        for (found, notice, next) in [
            (true, GroupNotice::OutcomeUnknown, None),
            // "Couldn't be asked again" becomes "not known" once read.
            (
                false,
                GroupNotice::Unverified,
                Some(GroupNotice::OutcomeUnknown),
            ),
        ] {
            let mut s = showing(vec![group("a", None)], "a");
            s.member = Some("u-wren".into());
            s.remove_request().unwrap();
            let (g, _) = s.change_failed().unwrap();
            gone(&mut s, g, found.then(|| group("a", None)));
            assert_eq!(s.shown.as_ref().unwrap().notice, Some(notice), "{found}");
            let (g, _) = s.detail_request().unwrap();
            gone(&mut s, g, Some(group("a", None)));
            assert_eq!(s.shown.as_ref().unwrap().notice, next, "{found}: read");
            // A read after that one is an ordinary read.
            let (g, _) = s.detail_request().unwrap();
            gone(&mut s, g, Some(group("a", None)));
            assert_eq!(
                s.shown.as_ref().unwrap().notice,
                None,
                "{found}: read again"
            );
        }
    }

    #[test]
    fn an_edit_not_known_closes_its_form_and_one_refused_keeps_it() {
        for (outcome, kept) in [
            (AdminChangeOutcome::Unknown, false),
            (AdminChangeOutcome::Made, false),
            (AdminChangeOutcome::Refused, true),
        ] {
            let mut s = showing(vec![group("a", None)], "a");
            let d = s.begin_general().unwrap();
            s.edit_request("Night Crew", &d.description, d.parent.clone(), d.share)
                .unwrap();
            s.adopt_change(result(outcome, "a", Some(detail(group("a", None)))));
            assert_eq!(s.general.is_some(), kept, "{outcome:?}");
        }
    }

    #[test]
    fn members_asked_differently_drop_the_old_rows_and_the_pick() {
        let page = |q: &AdminGroupMembersQuery| AdminGroupMembersPage {
            account_id: ME.into(),
            group_id: q.group_id.clone(),
            membership: q.membership,
            query: q.query.clone(),
            page: q.page,
            page_size: 30,
            total: 31,
            direct: 31,
            inherited: 0,
            items: vec![conduit_protocol::AdminGroupMember {
                id: "u-wren".into(),
                name: "Wren Hollis".into(),
                email: "wren@example.test".into(),
                role: "user".into(),
                direct: true,
                via_group_ids: vec![],
            }],
            failure: None,
        };
        let mut s = showing(vec![group("a", None)], "a");
        let (g, q) = s.members_request().unwrap();
        s.adopt_members(g, page(&q));
        s.member = Some("u-wren".into());
        // The same ask again (a refresh after a change): kept meanwhile.
        s.view_members(AdminGroupMembership::Direct, "", 1);
        assert!(s.members.is_some() && s.member.is_some());
        type Ask = (AdminGroupMembership, &'static str, usize);
        let asks: [(&str, Ask); 3] = [
            ("Inherited", (AdminGroupMembership::Inherited, "", 1)),
            ("a search", (AdminGroupMembership::Direct, "wr", 1)),
            ("the next page", (AdminGroupMembership::Direct, "", 2)),
        ];
        for (label, (m, q, n)) in asks {
            let mut s = s.clone();
            s.view_members(m, q, n).unwrap();
            assert!(s.members.is_none() && s.member.is_none(), "{label}");
            assert!(!s.can(GroupAction::RemoveMembers), "{label}");
        }
    }

    #[test]
    fn small_resets_new_group_and_the_admin_role_back() {
        // New Group drops the member picked in the last group.
        let mut s = showing(vec![group("a", None)], "a");
        s.member = Some("u-wren".into());
        assert!(s.begin_create());
        assert!(s.member.is_none());
        // A read out before the admin role came back can't take it away.
        let mut s = showing(vec![group("a", None)], "a");
        let g = s.list_request();
        s.admin_back();
        assert!(!s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups: vec![],
                unassigns_tasks: false,
                failure: Some(AdminReadFailure::NotAdmin),
            },
        ));
        assert!(!s.not_admin);
        // So can't a permissions read out before it, or one asked again.
        let not_admin = |g: &str| AdminGroupPermissions {
            account_id: ME.into(),
            group_id: g.into(),
            updated_at: 0,
            entries: vec![],
            failure: Some(AdminReadFailure::NotAdmin),
        };
        let mut s = showing(vec![group("a", None)], "a");
        let (g, _) = s.permissions_for_shown().unwrap();
        s.admin_back();
        assert!(!s.adopt_permissions(g, not_admin("a")));
        assert!(!s.not_admin, "out before the role came back");
        let (old, _) = s.permissions_for_shown().unwrap();
        s.permissions_for_shown().unwrap();
        assert!(!s.adopt_permissions(old, not_admin("a")));
        assert!(!s.not_admin, "asked again since");
        // An add made but not checked says so, not "all added".
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_picker());
        s.toggle_chosen("u-wren");
        s.add_request().unwrap();
        let mut made = result(
            AdminChangeOutcome::Made,
            "a",
            Some(detail(group("a", None))),
        );
        made.members_unchecked = true;
        s.adopt_change(made);
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(GroupNotice::MembersUnchecked)
        );
    }

    #[test]
    fn a_refresh_that_fails_keeps_the_group_and_what_was_typed() {
        // (how the read after it failed) → the group still shown with its
        // form and draft; changes offered meanwhile
        let rows = [
            (AdminReadFailure::Unreachable, true),
            (AdminReadFailure::NotFound, false),
            (AdminReadFailure::NotAdmin, false),
        ];
        for (failure, kept) in rows {
            let mut s = showing(vec![group("a", None)], "a");
            s.follow_read(false).unwrap();
            let (g, _) = s.detail_request().unwrap();
            s.adopt_detail(
                g,
                AdminGroupDetail {
                    account_id: ME.into(),
                    group_id: "a".into(),
                    group: None,
                    failure: Some(failure),
                },
            );
            s.settle_drafts();
            s.follow_read(true);
            assert_eq!(s.group().is_some(), kept, "{failure:?}: shown");
            assert_eq!(s.general.is_some(), kept, "{failure:?}: draft");
            assert!(
                !s.can(GroupAction::Edit),
                "{failure:?}: no change meanwhile"
            );
            assert_eq!(
                s.shown.as_ref().is_some_and(|g| g.refresh_failed),
                kept,
                "{failure:?}: said"
            );
        }
        // Try Again reads it: the typed draft stays, and changes come back.
        let mut s = showing(vec![group("a", None)], "a");
        let typed = s.follow_read(false).unwrap();
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(
            g,
            AdminGroupDetail {
                account_id: ME.into(),
                group_id: "a".into(),
                group: None,
                failure: Some(AdminReadFailure::Unreachable),
            },
        );
        let (g, _) = s.detail_request().unwrap();
        let mut renamed = group("a", None);
        renamed.updated_at = 110;
        s.adopt_detail(g, detail(renamed));
        s.settle_drafts();
        assert!(s.follow_read(true).is_none());
        assert_eq!(
            s.general.as_ref().unwrap().seen_updated_at,
            typed.seen_updated_at
        );
        assert!(s.can(GroupAction::Edit));
    }

    #[test]
    fn a_person_deleted_in_users_leaves_add_members_and_its_page_is_read_again() {
        let mut s = showing(vec![group("a", None)], "a");
        assert!(s.begin_picker());
        let (g, _) = s.people_request("", 0).unwrap();
        s.adopt_people(g, people(1, 2, "", None));
        s.toggle_chosen("u-wren");
        s.toggle_chosen("u-nell");
        s.forget_person("u-wren");
        assert_eq!(
            s.picker.as_ref().unwrap().chosen,
            BTreeSet::from(["u-nell".to_string()])
        );
        // The page shown may name them: it goes until read again.
        let (_, q) = s.people_again().unwrap();
        assert_eq!((q.query.as_str(), q.page), ("", 1));
        assert!(s.picker.as_ref().unwrap().people.is_none());
    }

    #[test]
    fn a_change_whose_read_back_fails_never_un_reads_the_group() {
        use AdminChangeOutcome::{Made, Refused, Unknown};
        use GroupNotice as N;
        #[derive(Clone, Copy, Debug)]
        enum Act {
            Edit,
            Add,
            Remove,
        }
        #[derive(Clone, Copy, Debug)]
        enum Back {
            Read,
            Unreachable,
            NotFound,
            NotAdmin,
        }
        // (action, outcome, refusal, read-back) → the group still shown as
        // last read with Try Again beside it, the form (or picker) kept,
        // the notice
        type Row = (
            Act,
            AdminChangeOutcome,
            Option<AdminRefusal>,
            Back,
            bool,
            bool,
            Option<N>,
            Option<N>,
        );
        let rows: [Row; 18] = [
            (Act::Edit, Made, None, Back::Read, false, false, None, None),
            (
                Act::Edit,
                Made,
                None,
                Back::Unreachable,
                true,
                false,
                Some(N::MadeUnread),
                None,
            ),
            (
                Act::Edit,
                Made,
                None,
                Back::NotFound,
                false,
                false,
                None,
                None,
            ),
            (
                Act::Edit,
                Made,
                None,
                Back::NotAdmin,
                false,
                false,
                None,
                None,
            ),
            (
                Act::Edit,
                Unknown,
                None,
                Back::Read,
                false,
                false,
                Some(N::OutcomeUnknown),
                None,
            ),
            (
                Act::Edit,
                Unknown,
                None,
                Back::Unreachable,
                true,
                false,
                Some(N::UnverifiedBefore),
                None,
            ),
            // Nothing sent: the group couldn't be read before saving.
            (
                Act::Edit,
                Refused,
                Some(AdminRefusal::NotSent),
                Back::Unreachable,
                true,
                true,
                Some(N::NotSent),
                None,
            ),
            (
                Act::Edit,
                Refused,
                Some(AdminRefusal::NotSent),
                Back::Read,
                false,
                true,
                Some(N::NotSent),
                None,
            ),
            (
                Act::Edit,
                Refused,
                Some(AdminRefusal::ChangedElsewhere),
                Back::Read,
                false,
                false,
                Some(N::ChangedElsewhere),
                None,
            ),
            (
                Act::Edit,
                Refused,
                Some(AdminRefusal::ChangedElsewhere),
                Back::Unreachable,
                true,
                true,
                Some(N::ChangedElsewhereUnread),
                None,
            ),
            (
                Act::Edit,
                Refused,
                Some(AdminRefusal::Other),
                Back::Unreachable,
                true,
                true,
                Some(N::Refused),
                None,
            ),
            (
                Act::Add,
                Made,
                None,
                Back::Unreachable,
                true,
                false,
                Some(N::MadeUnread),
                None,
            ),
            (
                Act::Add,
                Refused,
                Some(AdminRefusal::Other),
                Back::Unreachable,
                true,
                true,
                Some(N::Refused),
                None,
            ),
            (
                Act::Add,
                Unknown,
                None,
                Back::Unreachable,
                true,
                true,
                Some(N::UnverifiedBefore),
                None,
            ),
            (
                Act::Remove,
                Unknown,
                None,
                Back::Unreachable,
                true,
                true,
                Some(N::UnverifiedBefore),
                None,
            ),
            (
                Act::Remove,
                Made,
                None,
                Back::Read,
                false,
                false,
                None,
                None,
            ),
            // What the member check found is said beside the failed read.
            (
                Act::Add,
                Made,
                None,
                Back::Unreachable,
                true,
                false,
                Some(N::MadeUnread),
                Some(N::Dropped(1)),
            ),
            (
                Act::Add,
                Made,
                None,
                Back::Unreachable,
                true,
                false,
                Some(N::MadeUnread),
                Some(N::MembersUnchecked),
            ),
        ];
        for (act, outcome, refusal, back, kept, form, notice, also) in rows {
            let label = format!("{act:?} {outcome:?} {refusal:?} {back:?} {also:?}");
            let mut s = showing(vec![group("a", None)], "a");
            s.follow_read(false).unwrap();
            match act {
                Act::Edit => {
                    let d = s.general.clone().unwrap();
                    s.edit_request("Night Crew", &d.description, d.parent.clone(), d.share)
                        .unwrap();
                }
                Act::Add => {
                    assert!(s.begin_picker());
                    s.toggle_chosen("u-wren");
                    s.add_request().unwrap();
                }
                Act::Remove => {
                    s.member = Some("u-wren".into());
                    s.remove_request().unwrap();
                }
            }
            let failed = |f| AdminGroupDetail {
                account_id: ME.into(),
                group_id: "a".into(),
                group: None,
                failure: Some(f),
            };
            let detail = match back {
                Back::Read => detail(group("a", None)),
                Back::Unreachable => failed(AdminReadFailure::Unreachable),
                Back::NotFound => failed(AdminReadFailure::NotFound),
                Back::NotAdmin => failed(AdminReadFailure::NotAdmin),
            };
            let mut answer = result(outcome, "a", Some(detail));
            answer.refusal = refusal;
            match also {
                Some(N::Dropped(n)) => answer.dropped_user_ids = vec!["u-gone".into(); n],
                Some(N::MembersUnchecked) => answer.members_unchecked = true,
                _ => {}
            }
            assert!(s.adopt_change(answer), "{label}");
            let shown = s.shown.clone();
            assert_eq!(
                shown.as_ref().is_some_and(|g| g.refresh_failed),
                kept,
                "{label}: kept as last read"
            );
            if kept {
                assert!(s.group().is_some(), "{label}: still shown");
                assert!(!s.can(GroupAction::Edit), "{label}: nothing until read");
            }
            let form_kept = match act {
                Act::Edit => s.general.is_some(),
                Act::Add => s.picker.is_some(),
                Act::Remove => s.member.is_some(),
            };
            assert_eq!(form_kept, form, "{label}: form");
            assert_eq!(
                shown.as_ref().and_then(|g| g.notice),
                notice,
                "{label}: notice"
            );
            assert_eq!(shown.and_then(|g| g.also), also, "{label}: also");
            if matches!(back, Back::NotAdmin) {
                assert!(s.not_admin, "{label}");
            }
        }
    }

    #[test]
    fn a_button_is_offered_exactly_when_its_request_would_be_made() {
        // Each way the state can be: the offer (what the button's enabled
        // state reads) agrees with the request.
        type Way = fn(&mut GroupsState);
        let ways: [(&str, Way); 6] = [
            ("as read", |_| {}),
            ("a refresh failed", |s| {
                let (g, _) = s.detail_request().unwrap();
                s.adopt_detail(
                    g,
                    AdminGroupDetail {
                        account_id: ME.into(),
                        group_id: "a".into(),
                        group: None,
                        failure: Some(AdminReadFailure::Unreachable),
                    },
                );
            }),
            ("the Users pane's change out", |s| s.busy_elsewhere = true),
            ("nobody chosen", |s| {
                s.picker.as_mut().unwrap().chosen.clear();
            }),
            ("nothing changed", |_| {}),
            ("the admin role lost", |s| s.not_admin = true),
        ];
        for (label, way) in ways {
            let mut s = showing(vec![group("a", None)], "a");
            let d = s.follow_read(false).unwrap();
            assert!(s.begin_picker());
            s.toggle_chosen("u-wren");
            s.member = Some("u-wren".into());
            way(&mut s);
            let name = if label == "nothing changed" {
                d.name.clone()
            } else {
                "Night Crew".into()
            };
            for (form, name) in [("save", name.as_str()), ("save blank", "  ")] {
                let offered = s
                    .edit_of(name, &d.description, d.parent.clone(), d.share)
                    .is_some();
                let made = s
                    .clone()
                    .edit_request(name, &d.description, d.parent.clone(), d.share)
                    .is_some();
                assert_eq!(offered, made, "{label}: {form}");
            }
            assert_eq!(
                s.add_of().is_some(),
                s.clone().add_request().is_some(),
                "{label}: add"
            );
            assert_eq!(
                s.remove_of().is_some(),
                s.clone().remove_request().is_some(),
                "{label}: remove"
            );
            assert_eq!(
                s.create_of("Night Shift", "").is_some(),
                s.clone().create_request("Night Shift", "").is_some(),
                "{label}: create"
            );
            if label == "a refresh failed" {
                assert!(
                    s.add_of().is_none(),
                    "Add is not offered over a failed read"
                );
            }
        }
    }

    #[test]
    fn a_change_not_known_is_said_by_the_first_read_of_its_group_whatever_asked_it() {
        let mut s = showing(vec![group("a", None)], "a");
        s.member = Some("u-wren".into());
        s.remove_request().unwrap();
        let (older, _) = s.change_failed().unwrap();
        // A refresh from the other section asks again before it comes.
        let (newer, _) = s.detail_request().unwrap();
        assert!(!s.adopt_detail(older, detail(group("a", None))));
        assert!(s.adopt_detail(newer, detail(group("a", None))));
        assert_eq!(
            s.shown.as_ref().unwrap().notice,
            Some(GroupNotice::OutcomeUnknown)
        );
        // Said once; another group selected forgets it.
        let (g, _) = s.detail_request().unwrap();
        s.adopt_detail(g, detail(group("a", None)));
        assert_eq!(s.shown.as_ref().unwrap().notice, None);
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        s.member = Some("u-wren".into());
        s.remove_request().unwrap();
        s.change_failed();
        let (g, _) = s.select("b".into()).unwrap();
        s.adopt_detail(g, detail(group("b", None)));
        assert_eq!(s.shown.as_ref().unwrap().notice, None);
    }

    #[test]
    fn a_delete_yes_holds_only_while_the_subgroups_still_go_where_it_said() {
        // (the parent the group has by the Yes) → still good
        for (parent, good) in [(Some("p"), true), (Some("q"), false), (None, false)] {
            let mut s = showing(
                vec![group("p", None), group("q", None), group("a", Some("p"))],
                "a",
            );
            let asked = s.ask_delete().unwrap();
            let (g, _) = s.detail_request().unwrap();
            s.adopt_detail(g, detail(group("a", parent)));
            assert_eq!(s.confirmed(&asked), good, "{parent:?}");
            assert_eq!(s.delete_request(&asked).is_some(), good, "{parent:?}");
        }
    }

    #[test]
    fn a_group_made_whose_read_fails_is_said_as_made() {
        let failed = |f| AdminGroupDetail {
            account_id: ME.into(),
            group_id: "g-new".into(),
            group: None,
            failure: Some(f),
        };
        // (the read after it) → selected, the notice, not an admin
        let rows = [
            (Some(detail(group("g-new", None))), None, false),
            (
                Some(failed(AdminReadFailure::Unreachable)),
                Some(GroupNotice::CreatedUnread),
                false,
            ),
            (None, Some(GroupNotice::CreatedUnread), false),
            (Some(failed(AdminReadFailure::NotAdmin)), None, true),
        ];
        for (back, notice, not_admin) in rows {
            let label = format!("{:?}", back.as_ref().and_then(|d| d.failure));
            let mut s = showing(vec![group("a", None)], "a");
            assert!(s.begin_create());
            s.create_request("Night Shift", "").unwrap();
            assert!(s.adopt_change(result(AdminChangeOutcome::Made, "g-new", back)));
            assert!(s.creating.is_none(), "{label}");
            assert_eq!(s.not_admin, not_admin, "{label}");
            if !not_admin {
                assert_eq!(s.selected.as_deref(), Some("g-new"), "{label}");
                assert_eq!(s.shown.as_ref().unwrap().notice, notice, "{label}");
            }
        }
    }

    /// `a` shown with its permissions read (Lamp Room's switches).
    fn with_permissions() -> GroupsState {
        use crate::views::admin::permissions::tests::{lamp_room, reply};
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        let (g, _) = s.permissions_for_shown().unwrap();
        assert!(s.adopt_permissions(g, reply("a", 100, lamp_room())));
        s
    }

    #[test]
    fn a_permissions_save_asks_first_only_when_it_turns_a_sensitive_switch_on() {
        // Not sensitive: sent at once, with only the change.
        let mut s = with_permissions();
        s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
        assert!(s.ask_permissions().is_none());
        let edit = s.permissions_save_request().unwrap();
        assert_eq!(edit.permission_changes.len(), 1);
        assert!(!s.can(GroupAction::Edit), "one change at a time");
        // Sensitive on: not sent until asked and answered Yes.
        let mut s = with_permissions();
        s.permissions
            .as_mut()
            .unwrap()
            .set(&sw("workspace.tools"), true);
        assert!(s.permissions_save_request().is_none());
        let asked = s.ask_permissions().unwrap();
        assert_eq!(asked.switches, vec![sw("workspace.tools")]);
        assert!(s.permissions_asked_request(&asked).is_some());
        // Sensitive off: not asked.
        let mut s = with_permissions();
        s.permissions
            .as_mut()
            .unwrap()
            .set(&sw("features.api_keys"), false);
        assert!(s.ask_permissions().is_none());
        assert!(s.permissions_save_request().is_some());
    }

    #[test]
    fn a_yes_is_good_only_for_the_draft_it_asked_about() {
        type Meanwhile = fn(&mut GroupsState);
        let ways: [(&str, Meanwhile, bool); 5] = [
            ("nothing", |_| {}, true),
            (
                "another switch changed",
                |s| {
                    s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
                },
                false,
            ),
            (
                "a change ended",
                |s| {
                    s.member = Some("u-wren".into());
                    s.remove_request().unwrap();
                    s.adopt_change(result(
                        AdminChangeOutcome::Made,
                        "a",
                        Some(detail(group("a", None))),
                    ));
                },
                false,
            ),
            (
                "another group selected",
                |s| {
                    s.select("b".into());
                },
                false,
            ),
            ("the admin role lost", |s| s.not_admin = true, false),
        ];
        for (label, meanwhile, good) in ways {
            let mut s = with_permissions();
            s.permissions
                .as_mut()
                .unwrap()
                .set(&sw("workspace.tools"), true);
            let asked = s.ask_permissions().unwrap();
            meanwhile(&mut s);
            assert_eq!(
                s.permissions_asked_request(&asked).is_some(),
                good,
                "{label}"
            );
        }
    }

    #[test]
    fn a_read_out_when_a_permissions_save_starts_never_changes_the_draft_before_its_answer() {
        use crate::views::admin::permissions::tests::{entry, lamp_room, reply};
        let mut s = with_permissions();
        s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
        let (old, _) = s.permissions_for_shown().unwrap();
        s.permissions_save_request().unwrap();
        let mut on = lamp_room();
        on[3] = entry("chat.edit", Some(true), false);
        assert!(!s.adopt_permissions(old, reply("a", 103, on)), "dropped");
        assert!(
            s.permissions_for_shown().is_none(),
            "no read while the save is out"
        );
        assert_eq!(
            s.permissions
                .as_ref()
                .unwrap()
                .changes
                .get(&sw("chat.edit")),
            Some(&true)
        );
    }

    #[test]
    fn a_permissions_read_for_a_group_left_is_never_taken_when_it_is_shown_again() {
        use crate::views::admin::permissions::tests::{lamp_room, reply};
        let mut s = showing(vec![group("a", None), group("b", None)], "a");
        let (old, _) = s.permissions_for_shown().unwrap();
        // Another group, then back: a's draft starts again.
        let (g, _) = s.select("b".into()).unwrap();
        s.adopt_detail(g, detail(group("b", None)));
        s.settle_drafts();
        let (g, _) = s.select("a".into()).unwrap();
        s.adopt_detail(g, detail(group("a", None)));
        s.settle_drafts();
        let (new, _) = s.permissions_for_shown().unwrap();
        assert!(
            !s.adopt_permissions(old, reply("a", 100, lamp_room())),
            "the old answer"
        );
        assert!(
            s.adopt_permissions(new, reply("a", 101, lamp_room())),
            "its own"
        );
    }

    #[test]
    fn a_notice_that_said_the_group_could_not_be_read_says_what_it_does_once_it_is() {
        // An edit answered so, its read-back failing → its notice, then the
        // notice once the group is read again
        let rows = [
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                GroupNotice::ChangedElsewhereUnread,
                Some(GroupNotice::ChangedElsewhereKept),
            ),
            (
                AdminChangeOutcome::Unknown,
                None,
                GroupNotice::UnverifiedBefore,
                Some(GroupNotice::OutcomeUnknown),
            ),
            (
                AdminChangeOutcome::Made,
                None,
                GroupNotice::MadeUnread,
                None,
            ),
        ];
        for (outcome, refusal, before, after) in rows {
            let label = format!("{outcome:?} {refusal:?}");
            let mut s = showing(vec![group("a", None)], "a");
            s.follow_read(false);
            s.edit_request("Night Crew", "", None, Some(AdminGroupShare::Members))
                .unwrap();
            let mut answer = result(
                outcome,
                "a",
                Some(AdminGroupDetail {
                    account_id: ME.into(),
                    group_id: "a".into(),
                    group: None,
                    failure: Some(AdminReadFailure::Unreachable),
                }),
            );
            answer.refusal = refusal;
            s.adopt_change(answer);
            assert_eq!(s.shown.as_ref().unwrap().notice, Some(before), "{label}");
            let (g, _) = s.detail_request().unwrap();
            assert!(s.adopt_detail(g, detail(group("a", None))));
            assert_eq!(
                s.shown.as_ref().unwrap().notice,
                after,
                "{label}: read again"
            );
        }
    }

    #[test]
    fn a_permissions_save_answered_draws_what_was_saved_and_keeps_what_was_not() {
        // (outcome, refusal) → drawn on, still to save, notice
        let rows = [
            (AdminChangeOutcome::Made, None, true, false, None),
            (
                AdminChangeOutcome::Unknown,
                None,
                false,
                false,
                Some(GroupNotice::OutcomeUnknown),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::ChangedElsewhere),
                true,
                true,
                Some(GroupNotice::ChangedElsewhereKept),
            ),
            (
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::Other),
                true,
                true,
                Some(GroupNotice::Refused),
            ),
        ];
        for (outcome, refusal, on, unsaved, notice) in rows {
            let mut s = with_permissions();
            s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
            s.permissions_save_request().unwrap();
            let mut answer = result(outcome, "a", Some(detail(group("a", None))));
            answer.refusal = refusal;
            assert!(s.adopt_change(answer));
            let d = s.permissions.as_ref().unwrap();
            let label = format!("{outcome:?} {refusal:?}");
            assert_eq!(d.value(&sw("chat.edit")), on, "{label}: drawn");
            assert_eq!(!d.changes.is_empty(), unsaved, "{label}: to save");
            assert_eq!(s.shown.as_ref().unwrap().notice, notice, "{label}");
        }
        // Made, read back at 105: another switch changed before the read
        // after it answers is saved against 105. Made but not read back: no
        // save is offered until that read, the saved switch still drawn.
        // (read back at) → the updated_at a save of another switch sends
        for (read_back, sends) in [(Some(105), Some(105)), (None, None)] {
            let mut s = with_permissions();
            s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
            s.permissions_save_request().unwrap();
            let back = read_back.map(|at| {
                let mut g = group("a", None);
                g.updated_at = at;
                detail(g)
            });
            s.adopt_change(result(AdminChangeOutcome::Made, "a", back));
            let d = s.permissions.as_mut().unwrap();
            assert!(d.value(&sw("chat.edit")), "{read_back:?}: drawn as saved");
            d.set(&sw("features.notes"), true);
            let sent = s.permissions_save_of().map(|e| e.seen_updated_at);
            assert_eq!(sent, sends, "{read_back:?}");
        }
        // Made: before the read after it answers, what was saved is what
        // Reset acts on; that read's answer then stands.
        use crate::views::admin::permissions::tests::{entry, lamp_room, reply};
        let mut s = with_permissions();
        s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
        s.permissions_save_request().unwrap();
        s.adopt_change(result(
            AdminChangeOutcome::Made,
            "a",
            Some(detail(group("a", None))),
        ));
        let d = s.permissions.as_mut().unwrap();
        d.reset_to_defaults();
        assert_eq!(
            d.changes.get(&sw("chat.edit")),
            Some(&false),
            "reset turns it off"
        );
        d.revert();
        let (g, _) = s.permissions_for_shown().unwrap();
        let mut after = lamp_room();
        after[3] = entry("chat.edit", Some(false), false);
        s.adopt_permissions(g, reply("a", 105, after));
        assert!(
            !s.permissions.as_ref().unwrap().value(&sw("chat.edit")),
            "the read stands"
        );
    }

    #[test]
    fn an_open_permissions_draft_takes_our_own_changes_to_the_group() {
        use crate::views::admin::permissions::tests::{entry, lamp_room, reply};
        // Lamp Room with chat.edit and features.notes as given.
        let switches = |edit: Option<bool>, notes: Option<bool>| {
            let mut read = lamp_room();
            read[2] = entry("features.notes", notes, true);
            read[3] = entry("chat.edit", edit, false);
            read
        };
        // chat.edit turned on here, then (a refresh's chat.edit, what came,
        // the next read's chat.edit and features.notes) → the updated_at a
        // save sends. A save may skip the changed-elsewhere refusal only
        // when nobody else has changed a switch it writes since that switch
        // was changed here.
        enum Came {
            OurRename,
            OurAdd,
            ARead,
        }
        type Row = (
            &'static str,
            Option<Option<bool>>,
            Came,
            Option<bool>,
            Option<bool>,
            i64,
        );
        let rows: [Row; 6] = [
            ("our rename", None, Came::OurRename, None, None, 105),
            ("our add", None, Came::OurAdd, None, None, 105),
            (
                "our add, the switch changed elsewhere too",
                None,
                Came::OurAdd,
                Some(false),
                None,
                100,
            ),
            (
                "our add, another switch changed elsewhere",
                None,
                Came::OurAdd,
                None,
                Some(true),
                105,
            ),
            (
                "a refresh saw the switch changed elsewhere, then our add",
                Some(Some(false)),
                Came::OurAdd,
                Some(false),
                None,
                100,
            ),
            ("a read", None, Came::ARead, None, None, 100),
        ];
        for (label, between, came, edit, notes, sends) in rows {
            let mut s = with_permissions();
            s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
            if let Some(edit) = between {
                let (g, _) = s.permissions_for_shown().unwrap();
                s.adopt_permissions(g, reply("a", 103, switches(edit, None)));
            }
            match came {
                Came::OurRename => {
                    s.follow_read(false);
                    s.edit_request("Night Crew", "", None, Some(AdminGroupShare::Members))
                        .unwrap();
                }
                Came::OurAdd => {
                    assert!(s.begin_picker());
                    s.toggle_chosen("u-wren");
                    s.add_request().unwrap();
                }
                Came::ARead => {}
            }
            if !matches!(came, Came::ARead) {
                let mut g = group("a", None);
                g.updated_at = 105;
                s.adopt_change(result(AdminChangeOutcome::Made, "a", Some(detail(g))));
            }
            let (g, _) = s.permissions_for_shown().unwrap();
            s.adopt_permissions(g, reply("a", 105, switches(edit, notes)));
            let sent = s.permissions_save_of().map(|e| e.seen_updated_at);
            assert_eq!(sent, Some(sends), "{label}");
        }
    }

    #[test]
    fn the_permissions_tab_reads_whenever_its_group_is_shown_and_unread() {
        // A group just made, shown on the Permissions tab.
        let mut s = showing(vec![group("a", None)], "a");
        s.begin_create();
        s.settle_drafts();
        assert!(!s.permissions_wanted(), "New Group shown");
        s.create_request("Night Shift", "").unwrap();
        s.adopt_change(result(
            AdminChangeOutcome::Made,
            "g-new",
            Some(detail(group("g-new", None))),
        ));
        s.settle_drafts();
        assert!(s.permissions_wanted(), "made");
        s.permissions_for_shown().unwrap();
        assert!(!s.permissions_wanted(), "being read");
        // A save whose call failed: the group is read again, then so are
        // its switches.
        let mut s = with_permissions();
        s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
        s.permissions_save_request().unwrap();
        let (g, _) = s.change_failed().unwrap();
        s.settle_drafts();
        assert!(!s.permissions_wanted(), "the group not read yet");
        s.adopt_detail(g, detail(group("a", None)));
        s.settle_drafts();
        assert!(s.permissions_wanted(), "the group read again");
        s.not_admin = true;
        assert!(!s.permissions_wanted(), "the admin role lost");
    }

    #[test]
    fn the_permissions_draft_lives_only_while_its_group_is_shown() {
        type Way = fn(&mut GroupsState);
        let ways: [(&str, Way); 3] = [
            ("another group", |s| {
                s.select("b".into());
            }),
            ("New Group in its place", |s| {
                s.begin_create();
            }),
            ("the admin role lost", |s| s.not_admin = true),
        ];
        for (label, way) in ways {
            let mut s = with_permissions();
            s.permissions.as_mut().unwrap().set(&sw("chat.edit"), true);
            s.settle_drafts();
            assert!(s.permissions.is_some(), "{label}: drawn");
            way(&mut s);
            s.settle_drafts();
            assert!(s.permissions.is_none(), "{label}");
        }
    }
}

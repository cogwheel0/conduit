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
//! | editing General | `general` = the group, the `updated_at` and values shown when editing began | Save sends only the fields changed, with that `updated_at` (the daemon refuses, sending nothing, if the group changed since) |
//! | creating | `creating` some, nothing selected | Create sends the new group |
//! | picking members | `picker` = the group and the people chosen | Add sends all chosen in one change |
//! | asking | a sheet's [`AskedDelete`] out | nothing sent until Yes, then only if [`GroupsState::confirmed`] still holds |
//! | change out | `changing` = action and group | no other change in the window; reads go on; a read of the group asked before the change is dropped |
//!
//! A change ends with its answer or its error; either way the hold goes,
//! the list and the members page are asked for again, and the group is
//! shown as the read the answer carries (or, with no answer, read again).
//! A draft lives only while its form is drawn ([`GroupsState::settle_drafts`]).

use std::collections::BTreeSet;

use conduit_protocol::{
    AdminChangeOutcome, AdminGroup, AdminGroupChangeResult, AdminGroupDetail, AdminGroupEdit,
    AdminGroupKey, AdminGroupList, AdminGroupMemberChange, AdminGroupMembersPage,
    AdminGroupMembersQuery, AdminGroupMembership, AdminGroupNew, AdminGroupShare, AdminReadFailure,
    AdminRefusal,
};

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
    /// An add left out people the server no longer has.
    Dropped(usize),
}

impl GroupNotice {
    fn refused(refusal: Option<AdminRefusal>) -> Self {
        match refusal {
            Some(AdminRefusal::NotFound) => Self::Gone,
            Some(AdminRefusal::ParentCycle) => Self::ParentCycle,
            Some(AdminRefusal::ParentNotFound) => Self::ParentGone,
            Some(AdminRefusal::ChangedElsewhere) => Self::ChangedElsewhere,
            _ => Self::Refused,
        }
    }
}

/// What a group change does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupAction {
    Create,
    Edit,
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
}

/// The New Group form.
#[derive(Clone, Default, PartialEq)]
pub struct CreateDraft {
    pub parent: Option<String>,
    pub share: Option<AdminGroupShare>,
    pub notice: Option<GroupNotice>,
}

/// Add Members: the people chosen for the group it was opened on.
#[derive(Clone, PartialEq)]
pub struct Picker {
    pub group_id: String,
    pub chosen: BTreeSet<String>,
}

/// The Delete sheet's question: good for the group it named, while no
/// change ended since.
#[derive(Clone, PartialEq)]
pub struct AskedDelete {
    pub group_id: String,
    pub name: String,
    /// The parent its subgroups move to, by name (None: the top level).
    pub parent_name: Option<String>,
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
    pub changing: Option<GroupChange>,
    /// The Users pane's change is out: no change here meanwhile.
    pub busy_elsewhere: bool,
    pub not_admin: bool,
    pub general: Option<GeneralDraft>,
    pub creating: Option<CreateDraft>,
    pub picker: Option<Picker>,
    /// The name of the group just deleted, for the pane to say so.
    pub deleted: Option<String>,
    list_generation: u64,
    detail_generation: u64,
    members_generation: u64,
    refresh: bool,
    ended: u64,
}

impl GroupsState {
    pub fn new(account_id: String) -> Self {
        Self {
            account_id,
            listing: GroupListing::Loading,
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
            creating: None,
            picker: None,
            deleted: None,
            list_generation: 0,
            detail_generation: 0,
            members_generation: 0,
            refresh: false,
            ended: 0,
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
            None => GroupListing::Groups(list.groups),
        };
        true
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
        // A form whose change is out keeps its answer: nobody else picked.
        if self.changing.as_ref().is_some_and(|c| {
            matches!(
                c.action,
                GroupAction::Create | GroupAction::Edit | GroupAction::AddMembers
            )
        }) {
            return None;
        }
        self.selected = Some(id.clone());
        self.shown = Some(ShownGroup {
            group_id: id,
            detail: None,
            notice: None,
        });
        self.creating = None;
        self.deleted = None;
        self.members = None;
        self.member = None;
        self.member_query.clear();
        self.member_page = 1;
        self.detail_request()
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
        self.shown = Some(ShownGroup {
            group_id: detail.group_id.clone(),
            detail: Some(detail),
            notice: None,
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
        match action {
            GroupAction::Create => true,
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
        let draft = GeneralDraft {
            group_id: g.id,
            seen_updated_at: g.updated_at,
            name: g.name,
            description: g.group_description,
            parent: g.parent_group_id.clone(),
            share: g.share,
            parent_now: g.parent_group_id,
            share_now: g.share,
        };
        self.general = Some(draft.clone());
        Some(draft)
    }

    /// Save: only the fields that differ from what the form began with.
    /// The name can't be left blank.
    pub fn edit_request(
        &mut self,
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
        if name.as_deref().is_some_and(str::is_empty)
            || (name.is_none() && description.is_none() && !moved && share.is_none())
        {
            return None;
        }
        self.start(GroupAction::Edit, Some(draft.group_id.clone()));
        Some(AdminGroupEdit {
            account_id: self.account_id.clone(),
            group_id: draft.group_id,
            seen_updated_at: draft.seen_updated_at,
            name,
            group_description: description,
            r#move: moved,
            parent_group_id: if moved { parent } else { None },
            share,
        })
    }

    pub fn cancel_general(&mut self) {
        self.general = None;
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
        self.deleted = None;
        self.creating = Some(CreateDraft::default());
        true
    }

    pub fn cancel_create(&mut self) {
        self.creating = None;
    }

    pub fn create_request(&mut self, name: &str, description: &str) -> Option<AdminGroupNew> {
        let draft = self.creating.clone()?;
        let name = name.trim();
        if name.is_empty() || !self.can(GroupAction::Create) {
            return None;
        }
        self.start(GroupAction::Create, None);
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
        let parent_name = g
            .parent_group_id
            .as_deref()
            .and_then(|p| self.groups().iter().find(|x| x.id == p))
            .map(|p| p.name.clone());
        Some(AskedDelete {
            group_id: g.id.clone(),
            name: g.name.clone(),
            parent_name,
            ended: self.ended,
        })
    }

    pub fn confirmed(&self, asked: &AskedDelete) -> bool {
        self.ended == asked.ended
            && self.selected.as_deref() == Some(asked.group_id.as_str())
            && self.can(GroupAction::Delete)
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
        });
        true
    }

    pub fn toggle_chosen(&mut self, user_id: &str) {
        if let Some(p) = self.picker.as_mut()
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
        let picker = self.picker.clone()?;
        if picker.chosen.is_empty()
            || self.selected.as_deref() != Some(picker.group_id.as_str())
            || !self.can(GroupAction::AddMembers)
        {
            return None;
        }
        self.start(GroupAction::AddMembers, Some(picker.group_id.clone()));
        Some(AdminGroupMemberChange {
            account_id: self.account_id.clone(),
            group_id: picker.group_id,
            user_ids: picker.chosen.into_iter().collect(),
        })
    }

    pub fn remove_request(&mut self) -> Option<AdminGroupMemberChange> {
        let member = self.member.clone()?;
        let id = self.group()?.id.clone();
        if !self.can(GroupAction::RemoveMembers) {
            return None;
        }
        self.start(GroupAction::RemoveMembers, Some(id.clone()));
        Some(AdminGroupMemberChange {
            account_id: self.account_id.clone(),
            group_id: id,
            user_ids: vec![member],
        })
    }

    // ---- a change's one completion path ----

    fn start(&mut self, action: GroupAction, target: Option<String>) {
        self.changing = Some(GroupChange { action, target });
        // A read of the group still out is older than the change.
        self.detail_generation += 1;
    }

    fn end_change(&mut self) -> Option<GroupChange> {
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
        if change.action == GroupAction::Create {
            if made {
                self.creating = None;
                if !result.group_id.is_empty() {
                    self.selected = Some(result.group_id.clone());
                    self.detail_generation += 1;
                    self.shown = Some(ShownGroup {
                        group_id: result.group_id,
                        detail: result.detail,
                        notice: None,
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
        let notice = match (result.outcome, &result.detail) {
            (AdminChangeOutcome::Unknown, Some(d)) if d.group.is_some() => {
                Some(GroupNotice::OutcomeUnknown)
            }
            (AdminChangeOutcome::Unknown, _) => Some(GroupNotice::Unverified),
            (AdminChangeOutcome::Refused, _) => Some(GroupNotice::refused(result.refusal)),
            (AdminChangeOutcome::Made, _) if !result.dropped_user_ids.is_empty() => {
                Some(GroupNotice::Dropped(result.dropped_user_ids.len()))
            }
            _ => None,
        };
        match change.action {
            GroupAction::Edit if made => self.general = None,
            GroupAction::AddMembers if made => self.picker = None,
            GroupAction::RemoveMembers if made => self.member = None,
            _ => {}
        }
        // An edit refused because the group changed: the form starts over
        // from the read below.
        if result.refusal == Some(AdminRefusal::ChangedElsewhere) {
            self.general = None;
        }
        self.detail_generation += 1;
        self.shown = Some(ShownGroup {
            group_id: result.group_id,
            detail: result.detail,
            notice,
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
        if self.selected.as_deref() != Some(id.as_str()) {
            return None;
        }
        self.shown = Some(ShownGroup {
            group_id: id,
            detail: None,
            notice: Some(GroupNotice::Unverified),
        });
        self.detail_request()
    }

    pub fn take_refresh(&mut self) -> bool {
        std::mem::take(&mut self.refresh)
    }

    /// A draft lives only while its form is drawn: the General form and
    /// the picker for the group drawn, New Group while the panel is.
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
        if self.not_admin {
            self.creating = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ME: &str = "account-avery";

    fn group(id: &str, parent: Option<&str>) -> AdminGroup {
        AdminGroup {
            id: id.into(),
            name: format!("Group {id}"),
            group_description: String::new(),
            parent_group_id: parent.map(Into::into),
            share: Some(AdminGroupShare::Members),
            member_count: 1,
            updated_at: 100,
            custom_permissions: false,
        }
    }

    fn detail(g: AdminGroup) -> AdminGroupDetail {
        AdminGroupDetail {
            account_id: ME.into(),
            group_id: g.id.clone(),
            group: Some(g),
            failure: None,
        }
    }

    fn result(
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
        }
    }

    /// The list of `groups`, with `id` selected and read.
    fn showing(groups: Vec<AdminGroup>, id: &str) -> GroupsState {
        let mut s = GroupsState::new(ME.into());
        let g = s.list_request();
        let read = groups.iter().find(|x| x.id == id).cloned().unwrap();
        s.adopt_list(
            g,
            AdminGroupList {
                account_id: ME.into(),
                groups,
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
    }

    #[test]
    fn delete_is_asked_and_its_yes_is_good_only_while_it_holds() {
        // Yes as asked: sent for the group named; the pane says it went.
        let mut s = showing(vec![group("p", None), group("a", Some("p"))], "a");
        let asked = s.ask_delete().unwrap();
        assert_eq!(asked.parent_name.as_deref(), Some("Group p"));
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
            ("a read failed", |s| {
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
}

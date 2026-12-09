//! The Groups pane of the Admin window: the group tree with search, a
//! group's General form and its Members, New Group, and Add Members. What it
//! holds apart from drawing is in [`super::groups`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::focus::{ControlExt as _, Ring, on_selection};
use conduit_components::views::kit::{Button, Segment, Segmented};
use conduit_daemon::RpcError;
use conduit_protocol::{
    AdminGroupChangeResult, AdminGroupKey, AdminGroupListQuery, AdminGroupMembership,
    AdminGroupShare, AdminReadFailure, AdminUserPage, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, Role, SharedString, Window, div, px};

use super::defaults::Leave;
use super::group_permissions_view::SwitchesPane;
use super::groups::{GroupAction, GroupListing, GroupNotice, GroupRead, ReadFailed, SubgroupsGo};
use super::model_list_view;
use super::{AdminWindow, GroupTab, Section, clear, edit_field, message_pane, note, set};
use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::views::forms;
use crate::views::settings::controls::{Choice, popup};

const NO_PARENT: &str = "";
/// The members list and Add Members' people scroll inside this height
/// (about a dozen rows), so the keyboard's row can be scrolled to.
const LIST_HEIGHT: f32 = 360.;

impl AdminWindow {
    pub(super) fn read_groups(&mut self, cx: &mut Context<Self>) {
        if self.groups.not_admin {
            return;
        }
        let generation = self.groups.list_request();
        let call = self
            .rpc(cx)
            .call::<methods::AdminGroupsList>(&AdminGroupListQuery {
                account_id: self.groups.account_id.clone(),
            });
        let call = cx.background_spawn(call);
        self._groups_list = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let list = match result {
                    Ok(list) => list,
                    Err(e) => {
                        log::warn!("admin.groups.list: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        conduit_protocol::AdminGroupList {
                            account_id: this.groups.account_id.clone(),
                            groups: vec![],
                            unassigns_tasks: false,
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_list(generation, list) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    pub(super) fn read_group(
        &mut self,
        request: Option<(u64, AdminGroupKey)>,
        cx: &mut Context<Self>,
    ) {
        let Some((generation, key)) = request else {
            return;
        };
        if self.groups.not_admin {
            return;
        }
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminGroupsGet>(&key));
        self._group = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let detail = match result {
                    Ok(detail) => detail,
                    Err(e) => {
                        log::warn!("admin.groups.get: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        conduit_protocol::AdminGroupDetail {
                            account_id: key.account_id.clone(),
                            group_id: key.group_id.clone(),
                            group: None,
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_detail(generation, detail) {
                    cx.notify();
                }
            });
        }));
    }

    pub(super) fn read_members(&mut self, cx: &mut Context<Self>) {
        let request = self.groups.members_request();
        self.read_members_for(request, cx);
    }

    pub(super) fn read_members_for(
        &mut self,
        request: Option<(u64, conduit_protocol::AdminGroupMembersQuery)>,
        cx: &mut Context<Self>,
    ) {
        if self.groups.not_admin {
            return;
        }
        let Some((generation, query)) = request else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminGroupsMembers>(&query));
        self._members = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let page = match result {
                    Ok(page) => page,
                    Err(e) => {
                        log::warn!("admin.groups.members: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        conduit_protocol::AdminGroupMembersPage {
                            account_id: query.account_id.clone(),
                            group_id: query.group_id.clone(),
                            membership: query.membership,
                            query: query.query.clone(),
                            page: query.page,
                            page_size: 30,
                            total: 0,
                            direct: 0,
                            inherited: 0,
                            items: vec![],
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_members(generation, page) {
                    cx.notify();
                }
            });
        }));
    }

    /// The people Add Members offers: the server's list, searched, a page
    /// at a time (`step` moves the page; a new search starts at 1).
    fn read_people(&mut self, step: isize, cx: &mut Context<Self>) {
        let text = forms::text(&self.picker_search, cx);
        let request = self.groups.people_request(&text, step);
        self.read_people_for(request, cx);
    }

    pub(super) fn read_people_for(
        &mut self,
        request: Option<(u64, conduit_protocol::AdminUserQuery)>,
        cx: &mut Context<Self>,
    ) {
        if self.groups.not_admin {
            return;
        }
        let Some((generation, query)) = request else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminUsersList>(&query));
        self._picker = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let page = match result {
                    Ok(page) => page,
                    Err(e) => {
                        log::warn!("admin.users.list: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        AdminUserPage {
                            account_id: query.account_id.clone(),
                            query: query.query.clone(),
                            sort: query.sort,
                            descending: query.descending,
                            page: query.page,
                            page_size: 30,
                            total: 0,
                            items: vec![],
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_people(generation, page) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// The group list's own keys: the arrows, Home and End move the
    /// selection (as the Users table's), Default Permissions the row above
    /// the first group ([`GroupsState::list_step`]).
    ///
    /// [`GroupsState::list_step`]: super::groups::GroupsState::list_step
    fn group_key(
        &mut self,
        ev: &gpui_kit::KeyDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if ev.keystroke.modifiers.modified() {
            return false;
        }
        let key = ev.keystroke.key.as_str();
        match self.groups.list_step(key) {
            Some(Leave::Defaults) => {
                self.show_defaults(window, cx);
                true
            }
            Some(Leave::Group(id)) => {
                if let Some(i) = self.groups.tree().iter().position(|(g, _)| g.id == id) {
                    self.groups_scroll.scroll_to_item(i);
                }
                self.select_group(id, window, cx);
                true
            }
            _ => matches!(key, "up" | "down" | "home" | "end"),
        }
    }

    /// The members list's own keys: the arrows, Home and End move among the
    /// direct members (only they can be picked, for Remove).
    fn member_key(&mut self, ev: &gpui_kit::KeyDownEvent, cx: &mut Context<Self>) -> bool {
        if ev.keystroke.modifiers.modified() {
            return false;
        }
        let key = ev.keystroke.key.as_str();
        let ids: Vec<String> = self
            .groups
            .members
            .as_ref()
            .filter(|p| p.failure.is_none())
            .map(|p| {
                p.items
                    .iter()
                    .filter(|m| m.direct)
                    .map(|m| m.id.clone())
                    .collect()
            })
            .unwrap_or_default();
        let at = self
            .groups
            .member
            .as_ref()
            .and_then(|s| ids.iter().position(|i| i == s));
        match conduit_components::views::table::row_step(key, at, ids.len()) {
            Some(i) => {
                // Scrolled to by its place among all the rows drawn.
                let row = self
                    .groups
                    .members
                    .as_ref()
                    .and_then(|p| p.items.iter().position(|m| m.id == ids[i]));
                if let Some(row) = row {
                    self.members_scroll.scroll_to_item(row);
                }
                self.groups.member = Some(ids[i].clone());
                cx.notify();
                true
            }
            None => matches!(key, "up" | "down" | "home" | "end"),
        }
    }

    pub(super) fn select_group(&mut self, id: String, window: &mut Window, cx: &mut Context<Self>) {
        self.leaving_switches(
            Leave::Group(id.clone()),
            window,
            cx,
            move |this, window, cx| {
                this.pick_group(id, window, cx);
            },
        );
    }

    /// A new group or pane starts at its top.
    pub(super) fn detail_to_top(&self) {
        self.group_detail_scroll
            .set_offset(gpui_kit::point(px(0.), px(0.)));
    }

    /// A group's tab chosen. Permissions and Access read on each entry,
    /// keeping what they show: a change made meanwhile (a new parent) may
    /// have changed it.
    pub(super) fn enter_tab(&mut self, tab: GroupTab, cx: &mut Context<Self>) {
        self.group_tab = tab;
        match tab {
            GroupTab::Permissions => self.read_permissions(cx),
            GroupTab::Access => self.read_access(cx),
            GroupTab::General => self.ask_catalog(cx),
            _ => {}
        }
        cx.notify();
    }

    fn pick_group(&mut self, id: String, window: &mut Window, cx: &mut Context<Self>) {
        let request = self.groups.select(id);
        if request.is_some() {
            // The search ends with the query it asked.
            clear(&self.member_search, window, cx);
            self.group_tab = GroupTab::General;
            self.detail_to_top();
            self.read_members(cx);
            self.ask_catalog(cx);
        }
        self.read_group(request, cx);
        cx.notify();
    }

    /// A group change's one completion path: its answer or its error ends
    /// the hold, the list and members are asked for again. Never retried.
    pub(super) fn finish_group_change(
        &mut self,
        call: impl Future<Output = Result<AdminGroupChangeResult, RpcError>> + Send + 'static,
        method: &'static str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = cx.background_spawn(call);
        // One change at a time in the window, from this moment, not from
        // the next draw.
        self.users.busy_elsewhere = true;
        self.settings.busy_elsewhere = true;
        self._change = Some(cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                if this.ended_in(Section::Groups) {
                    let shown = this.section;
                    this.refresh_section(shown, cx);
                }
                match result {
                    Ok(result) => {
                        this.groups.adopt_change(result);
                        // A save's notice is drawn above its buttons: both
                        // in view.
                        if this.group_tab == GroupTab::Permissions
                            && this
                                .groups
                                .shown
                                .as_ref()
                                .is_some_and(|s| s.notice.is_some())
                        {
                            this.group_detail_scroll.scroll_to_bottom();
                        }
                    }
                    Err(e) => {
                        log::warn!("{method}: {}", e.code.as_str());
                        let request = this.groups.change_failed();
                        this.read_group(request, cx);
                    }
                }
                if this.groups.take_refresh() {
                    this.read_groups(cx);
                    this.read_members(cx);
                    if this.groups.permissions.is_some() {
                        this.read_permissions(cx);
                    }
                }
                this.tidy_group_forms(window, cx);
                cx.notify();
            });
        }));
        cx.notify();
    }

    fn begin_create(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.leaving_switches(Leave::NewGroup, window, cx, Self::open_create);
    }

    fn open_create(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.groups.begin_create() {
            return;
        }
        self.detail_to_top();
        clear(&self.new_group_name, window, cx);
        clear(&self.new_group_description, window, cx);
        let focus = gpui_kit::Focusable::focus_handle(self.new_group_name.read(cx), cx);
        window.focus(&focus, cx);
        cx.notify();
    }

    pub(super) fn create_group(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (name, description) = (
            forms::text(&self.new_group_name, cx),
            forms::text(&self.new_group_description, cx),
        );
        if let Some(g) = self.groups.create_request(&name, &description) {
            let call = self.rpc(cx).call::<methods::AdminGroupsCreate>(&g);
            self.finish_group_change(call, "admin.groups.create", window, cx);
        }
    }

    pub(super) fn save_general(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(draft) = self.groups.general.clone() else {
            return;
        };
        let (name, description) = (
            forms::raw(&self.group_name, cx),
            forms::raw(&self.group_description, cx),
        );
        if let Some(edit) =
            self.groups
                .edit_request(&name, &description, draft.parent_now, draft.share_now)
        {
            let call = self.rpc(cx).call::<methods::AdminGroupsUpdate>(&edit);
            self.finish_group_change(call, "admin.groups.update", window, cx);
        }
    }

    fn ask_delete_group(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(asked) = self.groups.ask_delete() else {
            return;
        };
        let l = cx.l10n().clone();
        let message = match &asked.subgroups {
            SubgroupsGo::To(parent) => l.desktop_admin_delete_group_message(parent),
            SubgroupsGo::Up => l.desktop_admin_delete_group_message_parent(),
            SubgroupsGo::Top => l.desktop_admin_delete_group_message_top(),
        };
        // Deleting a group can take edit access to folders away.
        let message = if self.groups.unassigns_tasks() {
            format!(
                "{message}\n\n{}",
                l.desktop_admin_group_change_unassigns_tasks()
            )
        } else {
            message
        };
        let spec = SheetSpec::new(
            l.desktop_admin_delete_group_title(&asked.name),
            message,
            l.delete(),
            l.cancel(),
        )
        .destructive()
        .cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if let Some(key) = this.groups.delete_request(&asked) {
                    let call = this.rpc(cx).call::<methods::AdminGroupsDelete>(&key);
                    this.finish_group_change(call, "admin.groups.delete", window, cx);
                } else if this.groups.ask_delete().is_some_and(|now| {
                    now.group_id == asked.group_id && now.subgroups != asked.subgroups
                }) {
                    // The sheet's sentence is no longer true: asked again
                    // with where the subgroups go now.
                    this.ask_delete_group(window, cx);
                }
            });
        })
        .detach();
    }

    fn open_picker(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.groups.begin_picker() {
            return;
        }
        clear(&self.picker_search, window, cx);
        self.read_people(0, cx);
        cx.notify();
    }

    pub(super) fn picker_search_changed(&mut self, cx: &mut Context<Self>) {
        if self
            .groups
            .picker
            .as_ref()
            .is_some_and(|p| p.query != forms::text(&self.picker_search, cx).trim())
        {
            self.read_people(0, cx);
        }
    }

    fn add_members(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(change) = self.groups.add_request() {
            let call = self.rpc(cx).call::<methods::AdminGroupsAddMembers>(&change);
            self.finish_group_change(call, "admin.groups.addMembers", window, cx);
        }
    }

    fn remove_member(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(change) = self.groups.remove_request() {
            let call = self
                .rpc(cx)
                .call::<methods::AdminGroupsRemoveMembers>(&change);
            self.finish_group_change(call, "admin.groups.removeMembers", window, cx);
        }
    }

    /// A pick in one of the Groups pane's pop-up buttons.
    pub(super) fn choose_group(&mut self, choice: &SettingsChoice, cx: &mut Context<Self>) -> bool {
        let share = || match choice.value.as_str() {
            "noOne" => Some(AdminGroupShare::NoOne),
            "members" => Some(AdminGroupShare::Members),
            "anyone" => Some(AdminGroupShare::Anyone),
            _ => None,
        };
        let parent = || (choice.value != NO_PARENT).then(|| choice.value.clone());
        match choice.menu.as_str() {
            "admin-group-parent" => {
                if let Some(d) = self.groups.general.as_mut() {
                    d.parent_now = parent();
                }
            }
            "admin-group-share" => {
                if let (Some(d), Some(s)) = (self.groups.general.as_mut(), share()) {
                    d.share_now = Some(s);
                }
            }
            ADD_GROUP_MODEL_MENU => {
                self.groups.add_model(&choice.value);
            }
            "admin-new-group-parent" => {
                if let Some(d) = self.groups.creating.as_mut() {
                    d.parent = parent();
                }
            }
            "admin-new-group-share" => {
                if let (Some(d), Some(s)) = (self.groups.creating.as_mut(), share()) {
                    d.share = Some(s);
                }
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    /// Before each draw: drafts live only while their form is drawn; the
    /// Permissions and Access tabs read a group shown unread; a group just made is
    /// brought into view once its row is drawn; the General form starts
    /// from the group shown; ended forms are emptied.
    pub(super) fn tidy_group_forms(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.groups.settle_drafts();
        if self.group_tab == GroupTab::Permissions && self.groups.permissions_wanted() {
            self.read_permissions(cx);
        }
        if self.groups.access_wanted() {
            self.read_access(cx);
        }
        if self.groups.defaults_wanted() {
            self.read_defaults(cx);
        }
        if let Some(i) = self.groups.reveal_row() {
            self.groups_scroll.scroll_to_item(i);
        }
        let typed = self.groups.general.as_ref().is_some_and(|d| {
            d.typed(
                &forms::raw(&self.group_name, cx),
                &forms::raw(&self.group_description, cx),
            )
        });
        if let Some(draft) = self.groups.follow_read(typed) {
            set(&self.group_name, &draft.name, window, cx);
            set(&self.group_description, &draft.description, window, cx);
        }
        if self.groups.creating.is_none() {
            clear(&self.new_group_name, window, cx);
            clear(&self.new_group_description, window, cx);
        }
        if self.groups.picker.is_none() {
            clear(&self.picker_search, window, cx);
        }
    }

    pub(super) fn groups_pane(
        &mut self,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let view = cx.entity().downgrade();
        let key = self.groups_focus.is_focused(window);
        let tree = self.groups.tree();
        let count = tree.len();
        let rows: Vec<AnyElement> = tree
            .into_iter()
            .enumerate()
            .map(|(i, (g, depth))| {
                let selected = self.groups.selected.as_deref() == Some(g.id.as_str());
                let id = g.id.clone();
                let view = view.clone();
                let kind = if g.custom_permissions {
                    l.desktop_admin_group_custom_permissions()
                } else {
                    l.desktop_admin_group_uses_defaults()
                };
                let members = l.desktop_admin_group_direct_members(g.member_count);
                list_row(
                    SharedString::from(format!("admin-group-{}", g.id)),
                    format!("{}, {members}, {kind}", g.name),
                    (i, count),
                    selected,
                    key,
                    &t,
                )
                .pl(px(8. + 16. * depth as f32))
                .pr(px(8.))
                .child(
                    div()
                        .text_size(px(m.control))
                        .text_color(on_selection(r.text, &t, selected && key))
                        .truncate()
                        .child(g.name.clone()),
                )
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(on_selection(r.text_subtle, &t, selected && key))
                        .truncate()
                        .child(format!("{members} · {kind}")),
                )
                .on_click(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| {
                        window.focus(&v.groups_focus, cx);
                        v.select_group(id.clone(), window, cx);
                    });
                })
                .into_any_element()
            })
            .collect();
        let empty = match &self.groups.listing {
            GroupListing::Failed(f) => Some(failed_pane(
                ReadFailed::of(GroupRead::List, *f),
                server,
                Rc::new({
                    let view = view.clone();
                    move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.read_groups(cx));
                    }
                }),
                &l,
                &t,
            )),
            GroupListing::Groups(g) if g.is_empty() => {
                Some(message_pane(l.desktop_admin_groups_empty(), None, &t).into_any_element())
            }
            GroupListing::Groups(_) if count == 0 => Some(
                message_pane(
                    l.desktop_admin_no_groups_match(self.groups.query.trim()),
                    None,
                    &t,
                )
                .into_any_element(),
            ),
            _ => None,
        };
        let list = div()
            .id("admin-groups-list")
            .w(px(280.))
            .flex_none()
            .h_full()
            .flex()
            .flex_col()
            .gap(px(8.))
            .px(px(12.))
            .pb(px(8.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(div().flex_1().min_w_0().child(
                        crate::views::chat::composer_panels::search_field(
                            &self.group_search,
                            l.desktop_search(),
                            &t,
                        ),
                    ))
                    .child({
                        let view = view.clone();
                        Button::new("admin-new-group", l.desktop_admin_new_group_ellipsis())
                            .disabled(!self.groups.can(GroupAction::Create))
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.begin_create(window, cx));
                            }))
                    }),
            )
            .child(super::defaults_view::defaults_row(
                self.groups.defaults.is_some(),
                key,
                &l,
                &t,
                {
                    let view = view.clone();
                    move |window, cx| {
                        let _ = view.update(cx, |v, cx| {
                            // As a group row: the list's keys go on from here.
                            window.focus(&v.groups_focus, cx);
                            v.show_defaults(window, cx);
                        });
                    }
                },
            ))
            .child(
                conduit_components::views::table::own_keys(
                    div()
                        .id("admin-groups-rows")
                        .role(Role::Table)
                        .aria_label(SharedString::from(l.desktop_admin_groups()))
                        .aria_row_count(count),
                    &self.groups_focus,
                    {
                        let view = view.clone();
                        move |ev, window, cx| {
                            view.update(cx, |v, cx| v.group_key(ev, window, cx))
                                .unwrap_or(false)
                        }
                    },
                )
                .flex_1()
                .min_h_0()
                .overflow_y_scroll()
                .track_scroll(&self.groups_scroll)
                .flex()
                .flex_col()
                .gap(px(2.))
                .children(empty)
                .children(rows),
            );
        let detail = self.group_detail(server, window, cx);
        div()
            .flex_1()
            .min_w_0()
            .h_full()
            .flex()
            .child(list)
            .child(
                div()
                    .id("admin-group-detail")
                    .role(Role::Group)
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .min_h_0()
                    .overflow_y_scroll()
                    .track_scroll(&self.group_detail_scroll)
                    .border_l_1()
                    .border_color(r.divider)
                    .px(px(16.))
                    .py(px(4.))
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    .child(detail),
            )
            .into_any_element()
    }

    fn group_detail(
        &mut self,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let busy = self.groups.changing.is_some() || self.groups.busy_elsewhere;
        let view = cx.entity().downgrade();
        if self.groups.defaults.is_some() {
            return self.defaults_pane(server, busy, cx);
        }
        if let Some(draft) = self.groups.creating.clone() {
            let parent_choices = self.parent_choices(None, &l);
            let parent = draft.parent.clone().unwrap_or_default();
            let share = draft.share.unwrap_or(AdminGroupShare::Members);
            // Create is offered exactly when it would be sent.
            let filled = self
                .groups
                .create_of(
                    &forms::text(&self.new_group_name, cx),
                    &forms::text(&self.new_group_description, cx),
                )
                .is_some();
            let cancel = view.clone();
            return div()
                .flex()
                .flex_col()
                .gap(px(10.))
                .child(conduit_components::views::kit::heading(
                    "admin-new-group-title",
                    l.desktop_admin_new_group(),
                    2,
                    t.metrics.body + 1.,
                    FontWeight::SEMIBOLD,
                    t.roles.text,
                ))
                .child(edit_field(
                    l.desktop_admin_column_name(),
                    &self.new_group_name,
                    busy,
                    window,
                    cx,
                ))
                .child(edit_field(
                    l.desktop_admin_group_description(),
                    &self.new_group_description,
                    busy,
                    window,
                    cx,
                ))
                .child(labelled(
                    l.desktop_admin_group_parent(),
                    popup(
                        "admin-new-group-parent",
                        &l.desktop_admin_group_parent(),
                        parent_choices,
                        &parent,
                        busy,
                        window,
                        cx,
                    ),
                    &t,
                ))
                .child(labelled(
                    l.desktop_admin_group_share(),
                    popup(
                        "admin-new-group-share",
                        &l.desktop_admin_group_share(),
                        share_choices(&l),
                        share_value(share),
                        busy,
                        window,
                        cx,
                    ),
                    &t,
                ))
                .child(forms::form_buttons(vec![
                    Button::new("admin-new-group-cancel", l.cancel())
                        .disabled(busy)
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = cancel.update(cx, |v, cx| {
                                v.groups.cancel_create();
                                v.tidy_group_forms(window, cx);
                                cx.notify();
                            });
                        }))
                        .into_any_element(),
                    Button::new("admin-new-group-create", l.create())
                        .primary()
                        .disabled(!filled)
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| v.create_group(window, cx));
                        }))
                        .into_any_element(),
                ]))
                .when_some(draft.notice, |d, n| {
                    d.child(note("admin-new-group-notice", notice_text(n, &l), &t))
                })
                .into_any_element();
        }
        let Some(shown) = self.groups.shown.clone() else {
            return div()
                .when_some(self.groups.deleted.clone(), |d, name| {
                    d.child(note(
                        "admin-group-deleted",
                        l.desktop_admin_group_deleted(&name),
                        &t,
                    ))
                })
                .into_any_element();
        };
        let notice = shown.notice.map(|n| notice_text(n, &l));
        let also = shown.also.map(|n| notice_text(n, &l));
        let Some(group) = self.groups.group().cloned() else {
            let failed = shown
                .detail
                .as_ref()
                .and_then(|d| d.failure)
                .map(|f| ReadFailed::of(GroupRead::Group, f));
            let retry = view.clone();
            return div()
                .flex()
                .flex_col()
                .gap(px(10.))
                .when_some(notice, |d, n| d.child(note("admin-group-notice", n, &t)))
                .when_some(failed, |d, failed| {
                    d.child(failed_pane(
                        failed,
                        server,
                        Rc::new(move |_, _, cx| {
                            let _ = retry.update(cx, |v, cx| {
                                let request = v.groups.detail_request();
                                v.read_group(request, cx);
                            });
                        }),
                        &l,
                        &t,
                    ))
                })
                .into_any_element();
        };
        let tab = Segmented::new(
            "admin-group-tab",
            group.name.clone(),
            vec![
                Segment::new(l.desktop_admin_group_general()),
                Segment::new(l.desktop_admin_group_permissions_tab()),
                Segment::new(l.desktop_admin_group_members_tab()),
                Segment::new(l.desktop_admin_group_access_tab()),
            ],
            match self.group_tab {
                GroupTab::General => 0,
                GroupTab::Permissions => 1,
                GroupTab::Members => 2,
                GroupTab::Access => 3,
            },
        )
        .on_select(Rc::new({
            let view = view.clone();
            move |i, _, cx| {
                let _ = view.update(cx, |v, cx| {
                    let tab = match i {
                        1 => GroupTab::Permissions,
                        2 => GroupTab::Members,
                        3 => GroupTab::Access,
                        _ => GroupTab::General,
                    };
                    v.enter_tab(tab, cx);
                });
            }
        }));
        let body = match self.group_tab {
            GroupTab::General => self.general_form(&group, busy, window, cx),
            GroupTab::Permissions => {
                self.permissions_form(SwitchesPane::Group, server, busy, notice.clone(), cx)
            }
            GroupTab::Members => self.members_list(server, busy, window, cx),
            GroupTab::Access => self.access_tab(server, cx),
        };
        div()
            .id("admin-group-body")
            .role(Role::Group)
            .flex()
            .flex_col()
            .gap(px(10.))
            .aria_label(SharedString::from(group.name.clone()))
            .child(conduit_components::views::kit::heading(
                "admin-group-name",
                group.name.clone(),
                2,
                t.metrics.body + 1.,
                FontWeight::SEMIBOLD,
                t.roles.text,
            ))
            .child(tab)
            .child(body)
            // On the Permissions tab, the notice is drawn by its buttons.
            .when_some(
                notice.filter(|_| self.group_tab != GroupTab::Permissions),
                |d, n| d.child(note("admin-group-notice", n, &t)),
            )
            .when_some(also, |d, n| d.child(note("admin-group-notice-also", n, &t)))
            // A refresh that failed: the group as last read, and why it
            // couldn't be read again.
            .when(shown.refresh_failed, |d| {
                d.child(failed_pane(
                    ReadFailed::Unreachable,
                    server,
                    Rc::new(move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| {
                            let request = v.groups.detail_request();
                            v.read_group(request, cx);
                        });
                    }),
                    &l,
                    &t,
                ))
            })
            .into_any_element()
    }

    fn parent_choices(&self, group_id: Option<&str>, l: &L10n) -> Vec<Choice> {
        let mut choices = vec![Choice::new(NO_PARENT, l.desktop_admin_group_no_parent())];
        let mut groups = self.groups.parent_choices(group_id);
        groups.sort_by_key(|g| g.name.to_lowercase());
        choices.extend(
            groups
                .into_iter()
                .map(|g| Choice::new(g.id.clone(), g.name.clone())),
        );
        choices
    }

    fn general_form(
        &mut self,
        group: &conduit_protocol::AdminGroup,
        busy: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let draft = self.groups.general.clone();
        let parent = draft
            .as_ref()
            .and_then(|d| d.parent_now.clone())
            .unwrap_or_default();
        let share = draft.as_ref().and_then(|d| d.share_now);
        let changed = draft.as_ref().is_some_and(|d| {
            d.typed(
                &forms::raw(&self.group_name, cx),
                &forms::raw(&self.group_description, cx),
            )
        });
        // Save is offered exactly when it would be sent.
        let saves = draft.as_ref().is_some_and(|d| {
            self.groups
                .edit_of(
                    &forms::raw(&self.group_name, cx),
                    &forms::raw(&self.group_description, cx),
                    d.parent_now.clone(),
                    d.share_now,
                )
                .is_some()
        });
        let view = cx.entity().downgrade();
        let revert = view.clone();
        let delete = view.clone();
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(edit_field(
                l.desktop_admin_column_name(),
                &self.group_name,
                busy,
                window,
                cx,
            ))
            .child(edit_field(
                l.desktop_admin_group_description(),
                &self.group_description,
                busy,
                window,
                cx,
            ))
            .child(labelled(
                l.desktop_admin_group_parent(),
                popup(
                    "admin-group-parent",
                    &l.desktop_admin_group_parent(),
                    self.parent_choices(Some(&group.id), &l),
                    &parent,
                    busy,
                    window,
                    cx,
                ),
                &t,
            ))
            // A move can take edit access to folders away (Open WebUI 0.14.0).
            .when(self.groups.unassigns_tasks(), |d| {
                d.child(note(
                    "admin-group-parent-unassigns",
                    l.desktop_admin_group_change_unassigns_tasks(),
                    &t,
                ))
            })
            .child(labelled(
                l.desktop_admin_group_share(),
                popup(
                    "admin-group-share",
                    &l.desktop_admin_group_share(),
                    share_choices(&l),
                    share.map(share_value).unwrap_or_default(),
                    busy,
                    window,
                    cx,
                ),
                &t,
            ))
            .child(self.group_models(busy, cx))
            .child(note(
                "admin-group-permissions",
                if group.custom_permissions {
                    l.desktop_admin_group_custom_permissions()
                } else {
                    l.desktop_admin_group_uses_defaults()
                },
                &t,
            ))
            .child(forms::form_buttons(vec![
                Button::new("admin-group-revert", l.cancel())
                    .disabled(busy || !changed)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = revert.update(cx, |v, cx| {
                            v.groups.cancel_general();
                            v.tidy_group_forms(window, cx);
                            cx.notify();
                        });
                    }))
                    .into_any_element(),
                Button::new("admin-group-save", l.save())
                    .primary()
                    .disabled(!saves)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.save_general(window, cx));
                    }))
                    .into_any_element(),
            ]))
            // Its own width, as every other button (the column would stretch it).
            .child(
                div().flex().child(
                    Button::new(
                        "admin-delete-group",
                        l.desktop_admin_delete_group_ellipsis(),
                    )
                    .disabled(self.groups.ask_delete().is_none())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = delete.update(cx, |v, cx| v.ask_delete_group(window, cx));
                    })),
                ),
            )
            .into_any_element()
    }

    fn members_list(
        &mut self,
        server: &str,
        busy: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let view = cx.entity().downgrade();
        if let Some(picker) = self.groups.picker.clone() {
            let people = picker.people.clone();
            let failed = people
                .as_ref()
                .and_then(|p| p.failure)
                .map(|f| ReadFailed::of(GroupRead::People, f));
            let shown: Vec<_> = people
                .as_ref()
                .filter(|p| p.failure.is_none())
                .map(|p| p.items.clone())
                .unwrap_or_default();
            // The person Tab reached is scrolled to, once.
            let focused = shown.iter().position(|u| {
                let id = gpui_kit::ElementId::Name(format!("admin-pick-{}", u.id).into());
                conduit_components::views::focus::control_focus_handle(&id, window, cx)
                    .is_focused(window)
            });
            if let Some(i) = focused
                && self.picker_revealed.as_deref() != Some(shown[i].id.as_str())
            {
                self.picker_scroll.scroll_to_item(i);
                self.picker_revealed = Some(shown[i].id.clone());
            }
            let rows: Vec<AnyElement> = shown
                .into_iter()
                .map(|u| {
                    if picker.already_in(&u.id) {
                        return member_row(&u.id, &u.name, &u.email, &l, &t);
                    }
                    let on = picker.chosen.contains(&u.id);
                    let toggle: Rc<dyn Fn(&mut gpui_kit::App)> = Rc::new({
                        let id = u.id.clone();
                        let view = view.clone();
                        move |cx| {
                            let _ = view.update(cx, |v, cx| {
                                v.groups.toggle_chosen(&id);
                                cx.notify();
                            });
                        }
                    });
                    pick_row(
                        &u.id,
                        format!("{}, {}", u.name, u.email),
                        format!("{}  {}", u.name, u.email),
                        (on, busy),
                        toggle,
                        window,
                        cx,
                    )
                    .into_any_element()
                })
                .collect();
            let range = people
                .as_ref()
                .filter(|p| p.failure.is_none())
                .map(|p| page_info(p.page, p.page_size, p.total));
            let retry = view.clone();
            let cancel = view.clone();
            let chosen = picker.chosen.len();
            return div()
                .flex()
                .flex_col()
                .gap(px(8.))
                .child(crate::views::chat::composer_panels::search_field(
                    &self.picker_search,
                    l.desktop_search(),
                    &t,
                ))
                .when_some(failed, |d, failed| {
                    d.child(failed_pane(
                        failed,
                        server,
                        Rc::new(move |_, _, cx| {
                            let _ = retry.update(cx, |v, cx| v.read_people(0, cx));
                        }),
                        &l,
                        &t,
                    ))
                })
                .child(
                    div()
                        .id("admin-pick-rows")
                        .max_h(px(LIST_HEIGHT))
                        .overflow_y_scroll()
                        .track_scroll(&self.picker_scroll)
                        .flex()
                        .flex_col()
                        .children(rows),
                )
                .when_some(range, |d, range| {
                    let (back, next) = (view.clone(), view.clone());
                    d.child(page_bar(
                        "admin-pick",
                        range,
                        Rc::new(move |_, _, cx| {
                            let _ = back.update(cx, |v, cx| v.read_people(-1, cx));
                        }),
                        Rc::new(move |_, _, cx| {
                            let _ = next.update(cx, |v, cx| v.read_people(1, cx));
                        }),
                        &l,
                        &t,
                    ))
                })
                .child(forms::form_buttons(vec![
                    div()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .when(chosen > 0, |d| {
                            d.child(l.desktop_selected_count(chosen as i64))
                        })
                        .into_any_element(),
                    Button::new("admin-pick-cancel", l.cancel())
                        .disabled(busy)
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = cancel.update(cx, |v, cx| {
                                v.groups.cancel_picker();
                                v.tidy_group_forms(window, cx);
                                cx.notify();
                            });
                        }))
                        .into_any_element(),
                    Button::new("admin-pick-add", l.desktop_admin_add_members())
                        .primary()
                        .disabled(self.groups.add_of().is_none())
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| v.add_members(window, cx));
                        }))
                        .into_any_element(),
                ]))
                .into_any_element();
        }
        let membership = self.groups.membership;
        let kind = Segmented::new(
            "admin-group-membership",
            l.desktop_admin_group_members_tab(),
            vec![
                Segment::new(l.desktop_admin_group_direct()),
                Segment::new(l.desktop_admin_group_inherited()),
            ],
            usize::from(membership == AdminGroupMembership::Inherited),
        )
        .on_select(Rc::new({
            let view = view.clone();
            move |i, _, cx| {
                let _ = view.update(cx, |v, cx| {
                    let membership = if i == 1 {
                        AdminGroupMembership::Inherited
                    } else {
                        AdminGroupMembership::Direct
                    };
                    let query = v.groups.member_query.clone();
                    let request = v.groups.view_members(membership, &query, 1);
                    v.read_members_for(request, cx);
                    cx.notify();
                });
            }
        }));
        let groups_by_id = |id: &str| {
            self.groups
                .groups()
                .iter()
                .find(|g| g.id == id)
                .map(|g| g.name.clone())
        };
        let page = self.groups.members.clone();
        let failed = page
            .as_ref()
            .and_then(|p| p.failure)
            .map(|f| ReadFailed::of(GroupRead::Members, f));
        let page = page.filter(|p| p.failure.is_none());
        let key = self.members_focus.is_focused(window);
        let items = page.as_ref().map(|p| p.items.clone()).unwrap_or_default();
        let count = items.len();
        let rows: Vec<AnyElement> = items
            .into_iter()
            .enumerate()
            .map(|(i, member)| {
                let picked = self.groups.member.as_deref() == Some(member.id.as_str());
                let through = member
                    .via_group_ids
                    .first()
                    .and_then(|g| groups_by_id(g))
                    .map(|g| l.desktop_admin_group_inherited_through(&g));
                let second = through.unwrap_or(member.email.clone());
                let id = member.id.clone();
                let direct = member.direct;
                let view = view.clone();
                list_row(
                    SharedString::from(format!("admin-member-{}", member.id)),
                    format!("{}, {second}", member.name),
                    (i, count),
                    picked,
                    key,
                    &t,
                )
                .px(px(8.))
                .when(!direct, |d| d.cursor_default())
                .child(
                    div()
                        .text_size(px(m.control))
                        .text_color(on_selection(r.text, &t, picked && key))
                        .child(member.name.clone()),
                )
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(on_selection(r.text_subtle, &t, picked && key))
                        .child(second),
                )
                .on_click(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| {
                        window.focus(&v.members_focus, cx);
                        // Only a direct member can be picked (for Remove).
                        if direct {
                            v.groups.member = Some(id.clone());
                            cx.notify();
                        }
                    });
                })
                .into_any_element()
            })
            .collect();
        let range = page
            .as_ref()
            .map(|p| page_info(p.page, p.page_size, p.total));
        let retry = view.clone();
        let (add, remove) = (view.clone(), view.clone());
        div()
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(kind)
            .child(crate::views::chat::composer_panels::search_field(
                &self.member_search,
                l.desktop_search(),
                &t,
            ))
            .when(membership == AdminGroupMembership::Inherited, |d| {
                d.child(note(
                    "admin-inherited-note",
                    l.desktop_admin_inherited_note(),
                    &t,
                ))
            })
            .when_some(failed, |d, failed| {
                d.child(failed_pane(
                    failed,
                    server,
                    Rc::new(move |_, _, cx| {
                        let _ = retry.update(cx, |v, cx| v.read_members(cx));
                    }),
                    &l,
                    &t,
                ))
            })
            .child(
                conduit_components::views::table::own_keys(
                    div()
                        .id("admin-members-rows")
                        .role(Role::Table)
                        .aria_label(SharedString::from(l.desktop_admin_group_members_tab()))
                        .aria_row_count(count),
                    &self.members_focus,
                    {
                        let view = view.clone();
                        move |ev, _, cx| {
                            view.update(cx, |v, cx| v.member_key(ev, cx))
                                .unwrap_or(false)
                        }
                    },
                )
                .max_h(px(LIST_HEIGHT))
                .overflow_y_scroll()
                .track_scroll(&self.members_scroll)
                .flex()
                .flex_col()
                .gap(px(2.))
                .children(rows),
            )
            .when_some(range, |d, range| {
                let (back, next) = (view.clone(), view.clone());
                d.child(page_bar(
                    "admin-members",
                    range,
                    Rc::new(move |_, _, cx| {
                        let _ = back.update(cx, |v, cx| {
                            let (m, q) = (v.groups.membership, v.groups.member_query.clone());
                            let page = v.groups.member_page.saturating_sub(1);
                            let request = v.groups.view_members(m, &q, page);
                            v.read_members_for(request, cx);
                        });
                    }),
                    Rc::new(move |_, _, cx| {
                        let _ = next.update(cx, |v, cx| {
                            let (m, q) = (v.groups.membership, v.groups.member_query.clone());
                            let page = v.groups.member_page + 1;
                            let request = v.groups.view_members(m, &q, page);
                            v.read_members_for(request, cx);
                        });
                    }),
                    &l,
                    &t,
                ))
            })
            .when(membership == AdminGroupMembership::Direct, |d| {
                d.child(forms::form_buttons(vec![
                    Button::new("admin-member-remove", l.desktop_admin_remove_member())
                        .disabled(self.groups.remove_of().is_none())
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = remove.update(cx, |v, cx| v.remove_member(window, cx));
                        }))
                        .into_any_element(),
                    Button::new("admin-add-members", l.desktop_admin_add_members_ellipsis())
                        .disabled(busy || !self.groups.can(GroupAction::AddMembers))
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = add.update(cx, |v, cx| v.open_picker(window, cx));
                        }))
                        .into_any_element(),
                    {
                        let import = cx.entity().downgrade();
                        let group = self.groups.group().map(|g| g.id.clone());
                        Button::new(
                            "admin-import-members",
                            l.desktop_admin_import_members_ellipsis(),
                        )
                        .disabled(busy || !self.groups.can(GroupAction::AddMembers))
                        .on_click(Rc::new(move |_, window, cx| {
                            let group = group.clone();
                            let _ = import.update(cx, |v, cx| {
                                v.open_import(
                                    conduit_protocol::AdminImportKind::Members,
                                    group,
                                    window,
                                    cx,
                                )
                            });
                        }))
                        .into_any_element()
                    },
                ]))
                // Removing a member can take edit access to folders away.
                .when(self.groups.unassigns_tasks(), |d| {
                    d.child(note(
                        "admin-member-remove-unassigns",
                        l.desktop_admin_group_change_unassigns_tasks(),
                        &t,
                    ))
                })
            })
            .into_any_element()
    }
}

/// A person in Add Members. The row is the checkbox, one control, so a
/// click, Space and VoiceOver's press each toggle once; the box only draws.
fn pick_row(
    id: &str,
    label: String,
    text: String,
    (on, disabled): (bool, bool),
    toggle: Rc<dyn Fn(&mut gpui_kit::App)>,
    window: &mut Window,
    cx: &mut gpui_kit::App,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let t = cx.conduit().clone();
    let pressed = toggle.clone();
    div()
        .id(SharedString::from(format!("admin-pick-{id}")))
        .role(Role::CheckBox)
        .aria_label(SharedString::from(label))
        .aria_toggled(if on {
            gpui_kit::Toggled::True
        } else {
            gpui_kit::Toggled::False
        })
        .px(px(6.))
        .py(px(4.))
        .rounded(t.row_radius())
        .flex()
        .items_center()
        .gap(px(8.))
        // While the add is out nobody can be chosen (the state refuses it
        // too): the rows say so.
        .when(disabled, |d| d.opacity(0.5))
        .when(!disabled, |d| d.cursor_pointer())
        .child(crate::views::settings::controls::check_mark(on, &t))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.control))
                .child(text),
        )
        .on_click(move |_, _, cx| toggle(cx))
        // Answered here, so GPUI's own answer (a pointer press at the
        // node's place) never comes as well.
        .on_a11y_action(gpui_kit::AccessibleAction::Click, move |_, _, cx| {
            pressed(cx)
        })
        .keyboard_list_item(Ring::Inset(f32::from(t.row_radius())), window, cx)
}

/// A person Add Members lists who is in the group already: said so, with
/// no box to choose them by.
fn member_row(
    id: &str,
    name: &str,
    email: &str,
    l: &L10n,
    t: &conduit_components::theme::ConduitTheme,
) -> AnyElement {
    let mark = l.desktop_admin_already_in_group();
    div()
        .id(SharedString::from(format!("admin-pick-member-{id}")))
        .role(Role::Group)
        .aria_label(SharedString::from(format!("{name}, {email}, {mark}")))
        .px(px(6.))
        .py(px(4.))
        .flex()
        .items_center()
        .gap(px(8.))
        .text_size(px(t.metrics.control))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_color(t.roles.text_subtle)
                .child(format!("{name}  {email}")),
        )
        .child(
            div()
                .flex_none()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(mark),
        )
        .into_any_element()
}

/// A row of the group or member list, as the Users table's: its selection
/// darker while the list has the keyboard, and VoiceOver told which row the
/// arrows are on.
fn list_row(
    id: SharedString,
    label: String,
    (index, count): (usize, usize),
    selected: bool,
    key: bool,
    t: &conduit_components::theme::ConduitTheme,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let fill = conduit_components::views::focus::selection_fill(t, key);
    div()
        .id(id)
        .role(Role::Row)
        .aria_label(SharedString::from(label))
        .aria_row_index(index + 1)
        .aria_row_count(count)
        .aria_selected(selected)
        .when(selected && key, |d| d.aria_active_descendant())
        .py(px(5.))
        .rounded(t.row_radius())
        .when(selected, |d| d.bg(fill))
        .when(selected && key, |d| {
            d.relative()
                .child(conduit_components::views::focus::key_selection_ring(
                    f32::from(t.row_radius()),
                    t,
                ))
        })
        .when(!selected, |d| d.hover(|s| s.bg(t.roles.hover)))
        .cursor_pointer()
        .flex()
        .flex_col()
}

/// Where a page sits in its list.
#[derive(Clone, Copy)]
struct PageInfo {
    start: usize,
    end: usize,
    total: usize,
    has_previous: bool,
    has_next: bool,
}

fn page_info(page: i64, page_size: i64, total: i64) -> PageInfo {
    let total = total.max(0) as usize;
    let page = page.max(1) as usize;
    let size = page_size.max(1) as usize;
    let (start, end) = conduit_components::views::table::page_range(page, size, total);
    PageInfo {
        start,
        end,
        total,
        has_previous: page > 1,
        has_next: page < conduit_components::views::table::last_page(size, total),
    }
}

/// "1–30 of 75" with Previous and Next, as the Users table has them.
fn page_bar(
    id: &'static str,
    p: PageInfo,
    back: conduit_components::views::kit::ClickHandler,
    next: conduit_components::views::kit::ClickHandler,
    l: &L10n,
    t: &conduit_components::theme::ConduitTheme,
) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .gap(px(8.))
        .child(
            div()
                .flex_1()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(l.desktop_admin_users_range(p.start as i64, p.end as i64, p.total as i64)),
        )
        .child(
            Button::new(
                SharedString::from(format!("{id}-previous")),
                l.desktop_admin_previous_page(),
            )
            .disabled(!p.has_previous)
            .on_click(back),
        )
        .child(
            Button::new(
                SharedString::from(format!("{id}-next")),
                l.desktop_admin_next_page(),
            )
            .disabled(!p.has_next)
            .on_click(next),
        )
}

/// A group's Default Models' Add Model… menu.
const ADD_GROUP_MODEL_MENU: &str = "admin-group-add-model";

impl AdminWindow {
    /// The General form's Default Models: the list editor ("None" while it
    /// is empty), Add Model… and the help.
    fn group_models(&self, busy: bool, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let ids = self
            .groups
            .general
            .as_ref()
            .map(|d| d.models_now.clone())
            .unwrap_or_default();
        let locked = busy || !self.groups.models_editable();
        let (moves, removes) = (cx.entity().downgrade(), cx.entity().downgrade());
        let actions = model_list_view::RowActions {
            on_move: Rc::new(move |id, by, cx| {
                let _ = moves.update(cx, |v, cx| {
                    if v.groups.move_model(id, by) {
                        cx.notify();
                    }
                });
            }),
            on_remove: Rc::new(move |id, cx| {
                let _ = removes.update(cx, |v, cx| {
                    if v.groups.remove_model(id) {
                        cx.notify();
                    }
                });
            }),
        };
        let models = self.settings.catalog();
        // One group named for the list, as on the Models page.
        let mut list = div()
            .id("admin-group-models-list")
            .role(Role::Group)
            .aria_label(SharedString::from(l.server_default_models_label()))
            .flex()
            .flex_col();
        if ids.is_empty() {
            list = list.child(
                div()
                    .py(px(4.))
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text_subtle)
                    .child(l.desktop_admin_models_none()),
            );
        }
        list = list.children(model_list_view::rows(
            "admin-group-models",
            &ids,
            models,
            locked,
            &actions,
            &l,
            cx,
        ));
        labelled(
            l.server_default_models_label(),
            list.child(div().pt(px(4.)).flex().child(model_list_view::add_button(
                ADD_GROUP_MODEL_MENU,
                &ids,
                models,
                locked,
                &l,
            )))
            .children({
                let again = cx.entity().downgrade();
                model_list_view::unread_line(
                    "admin-group-models",
                    models,
                    self.settings.saving,
                    Rc::new(move |cx| {
                        let _ = again.update(cx, |v, cx| {
                            v.read_settings(conduit_protocol::AdminSettingsObject::Models, cx)
                        });
                    }),
                    cx,
                )
            })
            .child(note(
                "admin-group-models-help",
                l.desktop_admin_group_default_models_help(),
                &t,
            )),
            &t,
        )
        .into_any_element()
    }
}

fn labelled(
    label: String,
    control: impl IntoElement,
    t: &conduit_components::theme::ConduitTheme,
) -> impl IntoElement {
    div()
        .flex()
        .flex_col()
        .gap(px(3.))
        .child(
            div()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(label),
        )
        .child(control)
}

fn share_value(share: AdminGroupShare) -> &'static str {
    match share {
        AdminGroupShare::NoOne => "noOne",
        AdminGroupShare::Anyone => "anyone",
        _ => "members",
    }
}

fn share_choices(l: &L10n) -> Vec<Choice> {
    vec![
        Choice::new("noOne", l.desktop_admin_group_share_no_one()),
        Choice::new("members", l.desktop_admin_group_share_members()),
        Choice::new("anyone", l.desktop_admin_group_share_anyone()),
    ]
}

/// A failed read in place of what it would have shown. Not-admin draws
/// nothing here: the whole panel gives way to it.
pub(super) fn failed_pane(
    failed: ReadFailed,
    server: &str,
    retry: conduit_components::views::kit::ClickHandler,
    l: &L10n,
    t: &conduit_components::theme::ConduitTheme,
) -> AnyElement {
    match failed {
        ReadFailed::NotAdmin => div().into_any_element(),
        ReadFailed::Gone => message_pane(l.desktop_admin_group_gone(), None, t).into_any_element(),
        ReadFailed::Unreachable => message_pane(
            l.desktop_admin_unreachable(server),
            Some((l.desktop_try_again(), retry)),
            t,
        )
        .into_any_element(),
    }
}

/// What a group notice says.
pub(super) fn notice_text(notice: GroupNotice, l: &L10n) -> String {
    match notice {
        GroupNotice::OutcomeUnknown => l.desktop_account_change_outcome_unknown(),
        GroupNotice::Unverified => l.desktop_account_change_unverified(),
        GroupNotice::Refused => l.desktop_admin_change_refused(),
        GroupNotice::Gone => l.desktop_admin_group_gone(),
        GroupNotice::ParentCycle => l.desktop_admin_group_parent_cycle(),
        GroupNotice::ParentGone => l.desktop_admin_group_parent_gone(),
        GroupNotice::ChangedElsewhere => l.desktop_admin_group_changed_elsewhere(),
        GroupNotice::ChangedElsewhereKept => l.desktop_admin_group_changed_elsewhere_kept(),
        GroupNotice::ChangedElsewhereUnread => l.desktop_admin_group_changed_elsewhere_unread(),
        GroupNotice::NotSent => l.desktop_admin_group_not_sent(),
        GroupNotice::MadeUnread => l.desktop_admin_group_made_unread(),
        GroupNotice::UnverifiedBefore => l.desktop_admin_group_unverified_before(),
        GroupNotice::CreatedUnread => l.desktop_admin_group_created_unread(),
        GroupNotice::Dropped(n) => l.desktop_admin_members_dropped(n as i64),
        GroupNotice::MembersUnchecked => l.desktop_admin_members_unchecked(),
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
    use gpui_kit::{Modifiers, TestAppContext, VisualTestContext, point};

    use super::*;

    /// One person in Add Members, its row 300 pt wide at (20, 20): the box
    /// at 26…42 across, the name to its right.
    struct Bench {
        toggles: Rc<Cell<usize>>,
    }

    impl Render for Bench {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let toggles = self.toggles.clone();
            div().size_full().child(
                div()
                    .absolute()
                    .top(px(20.))
                    .left(px(20.))
                    .w(px(300.))
                    .child(pick_row(
                        "u-wren",
                        "Wren Hollis, wren@example.test".into(),
                        "Wren Hollis  wren@example.test".into(),
                        (false, false),
                        Rc::new(move |_| toggles.set(toggles.get() + 1)),
                        window,
                        cx,
                    )),
            )
        }
    }

    fn draw(vcx: &mut VisualTestContext) {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
    }

    #[test]
    fn next_and_previous_come_from_the_page_and_the_total() {
        // (page, total) of 30 a page → (Previous, Next)
        let rows = [
            ((1, 0), (false, false)),
            ((1, 30), (false, false)),
            ((1, 31), (false, true)),
            ((2, 31), (true, false)),
            // The last member of page 2 removed: 30 left, page 2 empty.
            ((2, 30), (true, false)),
        ];
        for ((page, total), (previous, next)) in rows {
            let p = page_info(page, 30, total);
            assert_eq!(
                (p.has_previous, p.has_next),
                (previous, next),
                "{page} of {total}"
            );
        }
    }

    #[gpui_kit::test]
    fn each_way_of_choosing_a_person_toggles_once(cx: &mut TestAppContext) {
        type Way = fn(&mut VisualTestContext);
        let ways: [(&str, Way); 3] = [
            ("a click on the box", |vcx| {
                vcx.simulate_click(point(px(34.), px(32.)), Modifiers::none())
            }),
            ("a click on the name", |vcx| {
                vcx.simulate_click(point(px(160.), px(32.)), Modifiers::none())
            }),
            ("Space on the row", |vcx| {
                vcx.update(|window, cx| window.focus_next(cx));
                draw(vcx);
                assert!(vcx.update(|window, cx| window.focused(cx)).is_some());
                let space = gpui_kit::Keystroke::parse("space").unwrap();
                vcx.simulate_event(gpui_kit::KeyDownEvent {
                    keystroke: space.clone(),
                    is_held: false,
                    prefer_character_input: false,
                });
                vcx.simulate_event(gpui_kit::KeyUpEvent { keystroke: space });
            }),
        ];
        cx.update(|cx| {
            gpui_kit::init(cx);
            install(
                ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
                cx,
            );
        });
        for (label, way) in ways {
            let toggles: Rc<Cell<usize>> = Rc::default();
            let shared = toggles.clone();
            let (_, vcx) = cx.add_window_view(move |_, _| Bench { toggles: shared });
            draw(vcx);
            way(vcx);
            draw(vcx);
            assert_eq!(toggles.get(), 1, "{label}");
        }
    }
}

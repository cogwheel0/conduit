//! The Groups pane of the Admin window: the group tree with search, a
//! group's General form and its Members, New Group, and Add Members. What it
//! holds apart from drawing is in [`super::groups`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Segment, Segmented};
use conduit_daemon::RpcError;
use conduit_protocol::{
    AdminGroupChangeResult, AdminGroupKey, AdminGroupListQuery, AdminGroupMembership,
    AdminGroupShare, AdminReadFailure, AdminUserQuery, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, Role, SharedString, Window, div, px};

use super::groups::{GroupAction, GroupListing, GroupNotice};
use super::{AdminWindow, GroupTab, clear, edit_field, message_pane, note, set};
use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::views::forms;
use crate::views::settings::controls::{Choice, popup};

const NO_PARENT: &str = "";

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
        if self.groups.not_admin {
            return;
        }
        let Some((generation, query)) = self.groups.members_request() else {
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

    /// The people Add Members offers: the server's list, searched.
    fn read_picker(&mut self, cx: &mut Context<Self>) {
        self.picker_generation += 1;
        let generation = self.picker_generation;
        let query = AdminUserQuery {
            account_id: self.groups.account_id.clone(),
            query: forms::text(&self.picker_search, cx),
            sort: conduit_protocol::AdminUserSort::Name,
            descending: false,
            page: 1,
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminUsersList>(&query));
        self._picker = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                if generation != this.picker_generation {
                    return;
                }
                if let Ok(page) = result
                    && page.account_id == this.groups.account_id
                {
                    this.picker_people = Some(page);
                }
                cx.notify();
            });
        }));
    }

    pub(super) fn select_group(&mut self, id: String, cx: &mut Context<Self>) {
        let request = self.groups.select(id);
        if request.is_some() {
            self.group_tab = GroupTab::General;
            self.read_members(cx);
        }
        self.read_group(request, cx);
        cx.notify();
    }

    /// A group change's one completion path: its answer or its error ends
    /// the hold, the list and members are asked for again. Never retried.
    fn finish_group_change(
        &mut self,
        call: impl Future<Output = Result<AdminGroupChangeResult, RpcError>> + Send + 'static,
        method: &'static str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = cx.background_spawn(call);
        self._change = Some(cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                match result {
                    Ok(result) => {
                        this.groups.adopt_change(result);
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
                }
                this.tidy_group_forms(window, cx);
                cx.notify();
            });
        }));
        cx.notify();
    }

    fn begin_create(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.groups.begin_create() {
            return;
        }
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
        let message = match &asked.parent_name {
            Some(parent) => l.desktop_admin_delete_group_message(parent),
            None => l.desktop_admin_delete_group_message_top(),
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
        self.picker_people = None;
        self.read_picker(cx);
        cx.notify();
    }

    pub(super) fn picker_search_changed(&mut self, cx: &mut Context<Self>) {
        if self.groups.picker.is_some() {
            self.read_picker(cx);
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
    /// General form starts from the group shown; ended forms are emptied.
    pub(super) fn tidy_group_forms(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.groups.settle_drafts();
        if self.groups.general.is_none()
            && let Some(draft) = self.groups.begin_general()
        {
            set(&self.group_name, &draft.name, window, cx);
            set(&self.group_description, &draft.description, window, cx);
        }
        if self.groups.creating.is_none() {
            clear(&self.new_group_name, window, cx);
            clear(&self.new_group_description, window, cx);
        }
        if self.groups.picker.is_none() {
            clear(&self.picker_search, window, cx);
            self.picker_people = None;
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
        let rows: Vec<AnyElement> = self
            .groups
            .tree()
            .into_iter()
            .map(|(g, depth)| {
                let selected = self.groups.selected.as_deref() == Some(g.id.as_str());
                let id = g.id.clone();
                let view = view.clone();
                let kind = if g.custom_permissions {
                    l.desktop_admin_group_custom_permissions()
                } else {
                    l.desktop_admin_group_uses_defaults()
                };
                let count = l.desktop_admin_group_direct_members(g.member_count);
                div()
                    .id(SharedString::from(format!("admin-group-{}", g.id)))
                    .role(Role::Row)
                    .aria_label(SharedString::from(format!("{}, {count}, {kind}", g.name)))
                    .aria_selected(selected)
                    .pl(px(8. + 16. * depth as f32))
                    .pr(px(8.))
                    .py(px(5.))
                    .rounded(t.row_radius())
                    .when(selected, |d| {
                        d.bg(conduit_components::views::focus::selection_fill(&t, false))
                    })
                    .cursor_pointer()
                    .flex()
                    .flex_col()
                    .child(
                        div()
                            .text_size(px(m.control))
                            .text_color(r.text)
                            .truncate()
                            .child(g.name.clone()),
                    )
                    .child(
                        div()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(format!("{count} · {kind}")),
                    )
                    .on_click(move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.select_group(id.clone(), cx));
                    })
                    .into_any_element()
            })
            .collect();
        let empty = match &self.groups.listing {
            GroupListing::Failed(_) => Some(
                message_pane(
                    l.desktop_admin_unreachable(server),
                    Some((
                        l.desktop_try_again(),
                        Rc::new({
                            let view = view.clone();
                            move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.read_groups(cx));
                            }
                        }),
                    )),
                    &t,
                )
                .into_any_element(),
            ),
            GroupListing::Groups(g) if g.is_empty() => {
                Some(message_pane(l.desktop_admin_groups_empty(), None, &t).into_any_element())
            }
            _ => None,
        };
        let list = div()
            .id("admin-groups-list")
            .role(Role::List)
            .aria_label(SharedString::from(l.desktop_admin_groups()))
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
            .child(
                div()
                    .id("admin-groups-rows")
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .children(empty)
                    .children(rows),
            );
        let detail = self.group_detail(window, cx);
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

    fn group_detail(&mut self, window: &mut Window, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let busy = self.groups.changing.is_some() || self.groups.busy_elsewhere;
        let view = cx.entity().downgrade();
        if let Some(draft) = self.groups.creating.clone() {
            let parent_choices = self.parent_choices(None, &l);
            let parent = draft.parent.clone().unwrap_or_default();
            let share = draft.share.unwrap_or(AdminGroupShare::Members);
            let filled = !forms::text(&self.new_group_name, cx).is_empty();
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
                        .disabled(busy || !filled)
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
        let Some(group) = self.groups.group().cloned() else {
            let failed = shown.detail.as_ref().is_some_and(|d| d.failure.is_some());
            return div()
                .flex()
                .flex_col()
                .gap(px(10.))
                .when_some(notice, |d, n| d.child(note("admin-group-notice", n, &t)))
                .when(failed, |d| {
                    let view = view.clone();
                    d.child(message_pane(
                        l.desktop_admin_group_gone(),
                        Some((
                            l.desktop_try_again(),
                            Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| {
                                    let request = v.groups.detail_request();
                                    v.read_group(request, cx);
                                });
                            }),
                        )),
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
                Segment::new(l.desktop_admin_group_members_tab()),
            ],
            usize::from(self.group_tab == GroupTab::Members),
        )
        .on_select(Rc::new({
            let view = view.clone();
            move |i, _, cx| {
                let _ = view.update(cx, |v, cx| {
                    v.group_tab = if i == 1 {
                        GroupTab::Members
                    } else {
                        GroupTab::General
                    };
                    cx.notify();
                });
            }
        }));
        let body = match self.group_tab {
            GroupTab::General => self.general_form(&group, busy, window, cx),
            GroupTab::Members => self.members_list(busy, window, cx),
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
            .when_some(notice, |d, n| d.child(note("admin-group-notice", n, &t)))
            .into_any_element()
    }

    fn parent_choices(&self, group_id: Option<&str>, l: &L10n) -> Vec<Choice> {
        let mut choices = vec![Choice::new(NO_PARENT, l.desktop_admin_group_no_parent())];
        let mut groups = self.groups.parent_choices(group_id);
        groups.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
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
            forms::raw(&self.group_name, cx) != d.name
                || forms::raw(&self.group_description, cx) != d.description
                || d.parent_now != d.parent
                || d.share_now != d.share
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
                    .disabled(busy || !changed || !self.groups.can(GroupAction::Edit))
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.save_general(window, cx));
                    }))
                    .into_any_element(),
            ]))
            .child(
                Button::new(
                    "admin-delete-group",
                    l.desktop_admin_delete_group_ellipsis(),
                )
                .disabled(!self.groups.can(GroupAction::Delete))
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = delete.update(cx, |v, cx| v.ask_delete_group(window, cx));
                })),
            )
            .into_any_element()
    }

    fn members_list(
        &mut self,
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
            let people: Vec<AnyElement> = self
                .picker_people
                .as_ref()
                .map(|p| p.items.clone())
                .unwrap_or_default()
                .into_iter()
                .map(|u| {
                    let on = picker.chosen.contains(&u.id);
                    let id = u.id.clone();
                    let view = view.clone();
                    div()
                        .id(SharedString::from(format!("admin-pick-{}", u.id)))
                        .role(Role::CheckBox)
                        .aria_label(SharedString::from(format!("{}, {}", u.name, u.email)))
                        .aria_toggled(if on {
                            gpui_kit::Toggled::True
                        } else {
                            gpui_kit::Toggled::False
                        })
                        .px(px(6.))
                        .py(px(4.))
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .cursor_pointer()
                        .child(crate::views::settings::controls::checkbox(
                            SharedString::from(format!("admin-pick-box-{}", u.id)),
                            u.name.clone(),
                            on,
                            Rc::new({
                                let id = id.clone();
                                let view = view.clone();
                                move |_, _, cx| {
                                    let _ = view.update(cx, |v, cx| {
                                        v.groups.toggle_chosen(&id);
                                        cx.notify();
                                    });
                                }
                            }),
                            window,
                            cx,
                        ))
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .text_size(px(m.control))
                                .child(format!("{}  {}", u.name, u.email)),
                        )
                        .on_click(move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| {
                                v.groups.toggle_chosen(&id);
                                cx.notify();
                            });
                        })
                        .into_any_element()
                })
                .collect();
            let cancel = view.clone();
            return div()
                .flex()
                .flex_col()
                .gap(px(8.))
                .child(crate::views::chat::composer_panels::search_field(
                    &self.picker_search,
                    l.desktop_search(),
                    &t,
                ))
                .children(people)
                .child(forms::form_buttons(vec![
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
                        .disabled(busy || picker.chosen.is_empty())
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
                    v.groups.membership = if i == 1 {
                        AdminGroupMembership::Inherited
                    } else {
                        AdminGroupMembership::Direct
                    };
                    v.groups.member_page = 1;
                    v.groups.member = None;
                    v.read_members(cx);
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
        let rows: Vec<AnyElement> = page
            .as_ref()
            .map(|p| p.items.clone())
            .unwrap_or_default()
            .into_iter()
            .map(|member| {
                let picked = self.groups.member.as_deref() == Some(member.id.as_str());
                let through = member
                    .via_group_ids
                    .first()
                    .and_then(|g| groups_by_id(g))
                    .map(|g| l.desktop_admin_group_inherited_through(&g));
                let id = member.id.clone();
                let direct = member.direct;
                let view = view.clone();
                div()
                    .id(SharedString::from(format!("admin-member-{}", member.id)))
                    .role(Role::Row)
                    .aria_label(SharedString::from(format!(
                        "{}, {}",
                        member.name, member.email
                    )))
                    .aria_selected(picked)
                    .px(px(8.))
                    .py(px(4.))
                    .rounded(t.row_radius())
                    .when(picked, |d| {
                        d.bg(conduit_components::views::focus::selection_fill(&t, false))
                    })
                    .when(direct, |d| d.cursor_pointer())
                    .flex()
                    .flex_col()
                    .child(div().text_size(px(m.control)).child(member.name.clone()))
                    .child(
                        div()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(through.unwrap_or(member.email.clone())),
                    )
                    .on_click(move |_, _, cx| {
                        if direct {
                            let _ = view.update(cx, |v, cx| {
                                v.groups.member = Some(id.clone());
                                cx.notify();
                            });
                        }
                    })
                    .into_any_element()
            })
            .collect();
        let (start, end, total, has_next) = page
            .as_ref()
            .map(|p| {
                let (s, e) = conduit_components::views::table::page_range(
                    p.page.max(1) as usize,
                    p.page_size.max(1) as usize,
                    p.total.max(0) as usize,
                );
                (s, e, p.total.max(0) as usize, e < p.total.max(0) as usize)
            })
            .unwrap_or((0, 0, 0, false));
        let has_previous = self.groups.member_page > 1;
        let (back, next) = (view.clone(), view.clone());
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
            .children(rows)
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(l.desktop_admin_users_range(
                                start as i64,
                                end as i64,
                                total as i64,
                            )),
                    )
                    .child(
                        Button::new("admin-members-previous", l.desktop_admin_previous_page())
                            .disabled(!has_previous)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = back.update(cx, |v, cx| {
                                    v.groups.member_page =
                                        v.groups.member_page.saturating_sub(1).max(1);
                                    v.read_members(cx);
                                });
                            })),
                    )
                    .child(
                        Button::new("admin-members-next", l.desktop_admin_next_page())
                            .disabled(!has_next)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = next.update(cx, |v, cx| {
                                    v.groups.member_page += 1;
                                    v.read_members(cx);
                                });
                            })),
                    ),
            )
            .when(membership == AdminGroupMembership::Direct, |d| {
                d.child(forms::form_buttons(vec![
                    Button::new("admin-member-remove", l.desktop_admin_remove_member())
                        .disabled(busy || !self.groups.can(GroupAction::RemoveMembers))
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
                ]))
            })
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

/// What a group notice says.
fn notice_text(notice: GroupNotice, l: &L10n) -> String {
    match notice {
        GroupNotice::OutcomeUnknown => l.desktop_account_change_outcome_unknown(),
        GroupNotice::Unverified => l.desktop_account_change_unverified(),
        GroupNotice::Refused => l.desktop_admin_change_refused(),
        GroupNotice::Gone => l.desktop_admin_group_gone(),
        GroupNotice::ParentCycle => l.desktop_admin_group_parent_cycle(),
        GroupNotice::ParentGone => l.desktop_admin_group_parent_gone(),
        GroupNotice::ChangedElsewhere => l.desktop_admin_group_changed_elsewhere(),
        GroupNotice::Dropped(n) => l.desktop_admin_members_dropped(n as i64),
    }
}

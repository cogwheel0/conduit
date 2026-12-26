//! The Admin Panel: its own window, offered to an admin of the Open WebUI
//! account in use (`Capabilities.admin_panel`). A sidebar (Users; from Open
//! WebUI 0.12 Groups and, under Settings, Authentication) with the account
//! and its server at its foot; the Users pane is a table
//! of the server's people, a page at a time, with the selected person in
//! an inspector beside it.
//!
//! The window belongs to the account it was opened for: every call names
//! it, and the window closes when another account takes over or the
//! session ends. What it holds apart from drawing is in [`state`].

mod access;
mod access_view;
mod defaults;
mod defaults_view;
mod group_permissions_view;
pub mod groups;
mod groups_view;
mod import;
mod import_view;
mod model_list_view;
mod permission_labels;
pub mod permissions;
pub mod settings;
mod settings_view;
pub mod state;

use std::rc::Rc;

use chrono::Local;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::ConduitTheme;
use conduit_components::views::focus::control_focus_handle;
use conduit_components::views::kit::{Button, bare_input, field_frame};
use conduit_components::views::table::{
    self, Column, Pager, RowContent, last_page, page_range, row_step,
};
use conduit_components::window::{TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region};
use conduit_daemon::RpcError;
use conduit_protocol::{
    AdminAddResult, AdminChangeResult, AdminReadFailure, AdminRole, AdminUserDetail, AdminUserPage,
    AdminUserRef, AdminUserRow, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, Entity, FocusHandle, FontWeight, KeyDownEvent, Role,
    SharedString, Subscription, Task, Window, div, px,
};

use self::groups::GroupsState;
use self::settings::SettingsState;
use self::state::{Action, AskedChange, Listing, Notice, UsersState};
use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::session::Route;
use crate::views::dates;
use crate::views::forms;
use crate::views::settings::controls::{Choice, popup};

/// The window's size when it opens.
pub const ADMIN_SIZE: (f32, f32) = (1200., 760.);
/// The smallest it gets: the sidebar, a table whose five columns read, and
/// the inspector side by side.
pub const ADMIN_MIN_SIZE: (f32, f32) = (960., 480.);
const SIDEBAR: f32 = 200.;
const INSPECTOR: f32 = 280.;
/// The table's columns' shares of its width.
const GROWS: [f32; 5] = [2.6, 1.2, 3.4, 1.6, 2.0];
/// Seconds since a person was last seen within which they count as active
/// now (the web's rule).
const ACTIVE_NOW_SECS: i64 = 180;

/// The sidebar's sections.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Section {
    Users,
    Groups,
    /// Settings › General: the server's feature switches, limits and
    /// address, from its admin config.
    General,
    /// Settings › Authentication: who may sign up, from the admin config.
    Authentication,
    /// Settings › Models: the default and pinned models, from the models
    /// config.
    Models,
}

impl Section {
    /// The settings page the section shows, if it is one.
    fn page(self) -> Option<settings::Page> {
        match self {
            Section::General => Some(settings::Page::General),
            Section::Authentication => Some(settings::Page::Authentication),
            Section::Models => Some(settings::Page::Models),
            Section::Users | Section::Groups => None,
        }
    }

    /// The section as fresh reads go: General and Authentication show one
    /// read; Models its own.
    fn read_as(self) -> Section {
        match self {
            Section::General => Section::Authentication,
            other => other,
        }
    }
}

/// One rule for the window: a change that ended, in either section, makes
/// every read older than it stale, so the other section reads again when
/// it is next shown, or at once if it is the one on screen (the section
/// making it reads again at once). A person's groups change with a group
/// change, a group's members with a person's.
#[derive(Clone, Copy, Default)]
struct Freshness {
    users_behind: bool,
    groups_behind: bool,
    settings_behind: bool,
    models_behind: bool,
}

/// The sections the sidebar offers, in order.
fn sections(groups: bool) -> &'static [Section] {
    if groups {
        &[
            Section::Users,
            Section::Groups,
            Section::General,
            Section::Authentication,
            Section::Models,
        ]
    } else {
        &[Section::Users]
    }
}

/// The section shown when `wanted` is asked for: Groups only while offered.
fn shown_section(wanted: Section, groups: bool) -> Section {
    if sections(groups).contains(&wanted) {
        wanted
    } else {
        Section::Users
    }
}

impl Freshness {
    /// A change made in `made_in` ended while `shown` is on screen: whether
    /// `shown` must read again now (the change was made while the other
    /// section was shown); otherwise the other section is behind.
    fn change_ended(&mut self, made_in: Section, shown: Section) -> bool {
        let (made_in, shown) = (made_in.read_as(), shown.read_as());
        for section in [
            Section::Users,
            Section::Groups,
            Section::Authentication,
            Section::Models,
        ] {
            if section != made_in && section != shown {
                self.mark_behind(section);
            }
        }
        shown != made_in
    }

    /// `section`'s reads were dropped while it was hidden: it reads again
    /// when next shown.
    fn mark_behind(&mut self, section: Section) {
        match section {
            Section::Users => self.users_behind = true,
            Section::Groups => self.groups_behind = true,
            Section::General | Section::Authentication => self.settings_behind = true,
            Section::Models => self.models_behind = true,
        }
    }

    /// Whether `shown` must read again, now that it is shown.
    fn take_behind(&mut self, shown: Section) -> bool {
        std::mem::take(match shown {
            Section::Users => &mut self.users_behind,
            Section::Groups => &mut self.groups_behind,
            Section::General | Section::Authentication => &mut self.settings_behind,
            Section::Models => &mut self.models_behind,
        })
    }
}

/// A group's details' tabs.
#[derive(Clone, Copy, PartialEq, Eq)]
enum GroupTab {
    General,
    Permissions,
    Members,
    Access,
}

pub struct AdminWindow {
    stores: Stores,
    users: UsersState,
    section: Section,
    groups: GroupsState,
    /// Settings › Authentication: the admin config and the draft over it.
    settings: SettingsState,
    _settings: Option<Task<()>>,
    /// The models config's read or check out (its own, so neither object's
    /// call ends the other's).
    _models_settings: Option<Task<()>>,
    /// The page's text fields, mirrored into [`SettingsState`] as typed.
    /// The settings pages' text fields, by setting.
    settings_fields: Vec<(&'static str, Entity<InputState>)>,
    settings_scroll: gpui_kit::ScrollHandle,
    group_tab: GroupTab,
    group_search: Entity<InputState>,
    group_name: Entity<InputState>,
    group_description: Entity<InputState>,
    new_group_name: Entity<InputState>,
    new_group_description: Entity<InputState>,
    member_search: Entity<InputState>,
    picker_search: Entity<InputState>,
    /// The people Add Members offers, as the latest search answered.
    _groups_list: Option<Task<()>>,
    _group: Option<Task<()>>,
    _members: Option<Task<()>>,
    _permissions: Option<Task<()>>,
    _access: Option<Task<()>>,
    /// The CSV import pane, while it is open (it holds the window's
    /// content and its ways out: [`import_view`]).
    import: Option<self::import::ImportState>,
    _import: Option<Task<()>>,
    _defaults: Option<Task<()>>,
    _picker: Option<Task<()>>,
    search: Entity<InputState>,
    edit_name: Entity<InputState>,
    edit_email: Entity<InputState>,
    /// A password typed for someone: emptied when sent, on Cancel and when
    /// another person is selected; it goes with the window.
    password: Entity<InputState>,
    add_name: Entity<InputState>,
    add_email: Entity<InputState>,
    add_password: Entity<InputState>,
    /// The Make Admin question for Add User, while it is up: it closes
    /// (answering no) if the form goes away under it.
    add_sheet: Option<crate::shell::sheet::SheetCloser>,
    focus: FocusHandle,
    table_focus: FocusHandle,
    /// The section tabs, the group list and the members list: each one Tab
    /// stop, the arrows moving inside it (as the Users table and the
    /// Settings sidebar).
    sections_focus: FocusHandle,
    groups_focus: FocusHandle,
    members_focus: FocusHandle,
    /// The capability as last seen.
    offered: bool,
    /// Groups is offered: not on a server known to be older than 0.12
    /// (the capability's `admin_groups`, decided in the core).
    groups_offered: bool,
    _subscriptions: Vec<Subscription>,
    _list: Option<Task<()>>,
    _detail: Option<Task<()>>,
    _change: Option<Task<()>>,
    fresh: Freshness,
    /// The rows' scroll, so a row the keys select is brought into view.
    rows_scroll: gpui_kit::ScrollHandle,
    /// The group list, the members list and Add Members' people: each
    /// scrolls to the row the keyboard moves to, as the Users table does.
    groups_scroll: gpui_kit::ScrollHandle,
    /// The group or pane shown beside the list.
    group_detail_scroll: gpui_kit::ScrollHandle,
    members_scroll: gpui_kit::ScrollHandle,
    picker_scroll: gpui_kit::ScrollHandle,
    /// The person in Add Members last scrolled to as Tab reached them.
    picker_revealed: Option<String>,
}

impl AdminWindow {
    /// The window for `account_id`, the Open WebUI account in use.
    pub fn new(
        stores: Stores,
        account_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let search = cx.new(|cx| InputState::new(window, cx));
        let mut subscriptions = vec![cx.subscribe(&search, |this, input, e: &InputEvent, cx| {
            if let InputEvent::Change = e {
                let query = input.read(cx).value().to_string();
                if this.users.set_query(query) {
                    this.read_list(cx);
                }
            }
        })];
        // Another account, or none: the window goes (Settings starts its
        // panes over instead; these are another server's people).
        subscriptions.push(cx.observe_in(
            &stores.accounts,
            window,
            |this: &mut Self, accounts, window, cx| {
                if left_account(&this.users.account_id, accounts.read(cx)) {
                    close(window, cx);
                }
            },
        ));
        subscriptions.push(cx.observe_in(
            &stores.session,
            window,
            |this: &mut Self, session, window, cx| {
                let s = session.read(cx);
                // Signed out, or Hermes now in charge of the chats.
                if (s.route(cx) != Route::Main && s.route(cx) != Route::Unknown)
                    || s.hermes_only(cx)
                {
                    close(window, cx);
                    return;
                }
                // The role changed by the capability: the daemon's answer to a
                // fresh read decides (a capability read during a reconnect
                // says nothing about the role).
                let offered = s.capabilities().admin_panel;
                let groups = s.capabilities().admin_groups;
                if offered != this.offered {
                    this.offered = offered;
                    let request = this.users.admin_back();
                    this.read_list(cx);
                    this.read_detail(request, cx);
                    this.groups.admin_back();
                    this.settings.admin_back();
                    // Every Groups and Settings read out was dropped: read
                    // again now if shown, else when next shown.
                    for section in [Section::Groups, Section::Authentication, Section::Models] {
                        if this.section.read_as() == section {
                            this.refresh_section(section, cx);
                        } else {
                            this.fresh.mark_behind(section);
                        }
                    }
                }
                // The server's version, read later or changed, shows or
                // hides Groups; hidden while shown, the window shows Users.
                if groups != this.groups_offered {
                    this.groups_offered = groups;
                    // A members import can't go on: it ends as a closed
                    // one does, its rows dropped in the daemon.
                    if !groups
                        && this
                            .import
                            .as_ref()
                            .is_some_and(|i| i.kind == conduit_protocol::AdminImportKind::Members)
                    {
                        // Someone added: the group is read again when next
                        // shown.
                        if this.import.as_ref().is_some_and(|i| i.may_have_written()) {
                            this.fresh.mark_behind(Section::Groups);
                        }
                        this.drop_import(cx);
                    }
                    let shown = shown_section(this.section, groups);
                    if shown != this.section {
                        this.section = shown;
                        this.refresh_section(shown, cx);
                    }
                    cx.notify();
                }
            },
        ));
        let l = cx.l10n().clone();
        let edit_name = forms::input(l.desktop_admin_column_name(), false, window, cx);
        let edit_email = forms::input(l.desktop_admin_column_email(), false, window, cx);
        let password = forms::input(l.new_password(), true, window, cx);
        let add_name = forms::input(l.desktop_admin_column_name(), false, window, cx);
        let add_email = forms::input(l.desktop_admin_column_email(), false, window, cx);
        let add_password = forms::input(l.password(), true, window, cx);
        // Return in a form's field is that form's default button.
        for (input, form) in [
            (&edit_name, Form::Edit),
            (&edit_email, Form::Edit),
            (&password, Form::Password),
            (&add_name, Form::Add),
            (&add_email, Form::Add),
            (&add_password, Form::Add),
        ] {
            subscriptions.push(cx.subscribe_in(
                input,
                window,
                move |this: &mut Self, _, e: &InputEvent, window, cx| {
                    // Any edit of Add User's form makes a question asked about
                    // it no longer good.
                    if let (InputEvent::Change, Form::Add) = (e, form) {
                        this.users.add_changed();
                    }
                    if let InputEvent::PressEnter { .. } = e {
                        match form {
                            Form::Edit => this.save_edit(cx),
                            Form::Password => this.ask_then(Action::Password, window, cx),
                            Form::Add => this.create(window, cx),
                        }
                    }
                },
            ));
        }
        let group_search = forms::input(l.desktop_search(), false, window, cx);
        let group_name = forms::input(l.desktop_admin_column_name(), false, window, cx);
        let group_description =
            forms::input(l.desktop_admin_group_description(), false, window, cx);
        let new_group_name = forms::input(l.desktop_admin_column_name(), false, window, cx);
        let new_group_description =
            forms::input(l.desktop_admin_group_description(), false, window, cx);
        let member_search = forms::input(l.desktop_search(), false, window, cx);
        let picker_search = forms::input(l.desktop_search(), false, window, cx);
        let settings_fields: Vec<(&'static str, Entity<InputState>)> = settings_view::TEXT_FIELDS
            .iter()
            .map(|key| (*key, cx.new(|cx| InputState::new(window, cx))))
            .collect();
        for (key, input) in &settings_fields {
            let key: &'static str = key;
            subscriptions.push(cx.subscribe_in(
                input,
                window,
                move |this: &mut Self, input, e: &InputEvent, window, cx| match e {
                    InputEvent::Change => {
                        let text = input.read(cx).value().to_string();
                        this.settings_typed(key, text, cx);
                    }
                    InputEvent::PressEnter { .. } => {
                        this.save_settings(settings::page_of(key), window, cx)
                    }
                    _ => {}
                },
            ));
        }
        subscriptions.push(
            cx.subscribe(&group_search, |this, input, e: &InputEvent, cx| {
                if let InputEvent::Change = e {
                    this.groups.query = input.read(cx).value().to_string();
                    cx.notify();
                }
            }),
        );
        subscriptions.push(
            cx.subscribe(&member_search, |this, input, e: &InputEvent, cx| {
                if let InputEvent::Change = e {
                    let text = input.read(cx).value().to_string();
                    if text.trim() != this.groups.member_query {
                        let membership = this.groups.membership;
                        let request = this.groups.view_members(membership, &text, 1);
                        this.read_members_for(request, cx);
                    }
                }
            }),
        );
        subscriptions.push(cx.subscribe(&picker_search, |this, _, e: &InputEvent, cx| {
            if let InputEvent::Change = e {
                this.picker_search_changed(cx);
            }
        }));
        for (input, create) in [
            (&group_name, false),
            (&group_description, false),
            (&new_group_name, true),
            (&new_group_description, true),
        ] {
            subscriptions.push(cx.subscribe_in(
                input,
                window,
                move |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } if create => this.create_group(window, cx),
                    InputEvent::PressEnter { .. } => this.save_general(window, cx),
                    InputEvent::Change => cx.notify(),
                    _ => {}
                },
            ));
        }
        let offered = stores.session.read(cx).capabilities().admin_panel;
        let groups_offered = stores.session.read(cx).capabilities().admin_groups;
        let focus = cx.focus_handle();
        let table_focus = cx.focus_handle().tab_stop(true);
        let sections_focus = cx.focus_handle().tab_stop(true);
        let groups_focus = cx.focus_handle().tab_stop(true);
        let members_focus = cx.focus_handle().tab_stop(true);
        window.focus(&table_focus, cx);
        let mut this = Self {
            stores,
            users: UsersState::new(account_id.clone()),
            section: Section::Users,
            groups: GroupsState::new(account_id.clone()),
            settings: SettingsState::new(account_id),
            _settings: None,
            _models_settings: None,
            settings_fields,
            settings_scroll: gpui_kit::ScrollHandle::new(),
            group_tab: GroupTab::General,
            group_search,
            group_name,
            group_description,
            new_group_name,
            new_group_description,
            member_search,
            picker_search,
            _groups_list: None,
            _group: None,
            _members: None,
            _permissions: None,
            _access: None,
            import: None,
            _import: None,
            _defaults: None,
            _picker: None,
            search,
            edit_name,
            edit_email,
            password,
            add_name,
            add_email,
            add_password,
            add_sheet: None,
            focus,
            table_focus,
            sections_focus,
            groups_focus,
            members_focus,
            offered,
            groups_offered,
            _subscriptions: subscriptions,
            _list: None,
            _detail: None,
            _change: None,
            fresh: Freshness::default(),
            rows_scroll: gpui_kit::ScrollHandle::new(),
            groups_scroll: gpui_kit::ScrollHandle::new(),
            group_detail_scroll: gpui_kit::ScrollHandle::new(),
            members_scroll: gpui_kit::ScrollHandle::new(),
            picker_scroll: gpui_kit::ScrollHandle::new(),
            picker_revealed: None,
        };
        this.read_list(cx);
        this
    }

    /// The server's models, for the model lists' names and Add Model…:
    /// asked with the models config on each entry to a model list, and when
    /// a save that held the ask back ends.
    fn ask_catalog(&mut self, cx: &mut Context<Self>) {
        if self.settings.catalog_askable() {
            self.read_settings(conduit_protocol::AdminSettingsObject::Models, cx);
        }
    }

    /// A model list is on screen: the Models page, or a group's General tab.
    fn model_list_shown(&self) -> bool {
        self.section == Section::Models
            || (self.section == Section::Groups && self.group_tab == GroupTab::General)
    }

    fn rpc(&self, cx: &App) -> crate::stores::rpc::Rpc {
        self.stores.connection.read(cx).rpc()
    }

    /// Asks for the page as the search, sort and page stand. An answer to an
    /// older question is dropped ([`UsersState::adopt_page`]).
    fn read_list(&mut self, cx: &mut Context<Self>) {
        if self.users.not_admin {
            return;
        }
        let (generation, query) = self.users.list_request();
        let call = self.rpc(cx).call::<methods::AdminUsersList>(&query);
        let call = cx.background_spawn(call);
        self._list = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let page = match result {
                    Ok(page) => page,
                    Err(e) => {
                        log::warn!("admin.users.list: {}", e.code.as_str());
                        // Another account, or the session ended: the window
                        // closes through the account or session path; the
                        // server was reached, so it is not told unreachable.
                        if session_ended(&e) {
                            return;
                        }
                        failed_page(&this.users.account_id)
                    }
                };
                if this.users.adopt_page(generation, page) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// Reads the selected person (on selection, after a change, Try Again).
    fn read_detail(&mut self, request: Option<(u64, AdminUserRef)>, cx: &mut Context<Self>) {
        if let Some(task) = self.detail_task(request, cx) {
            self._detail = Some(task);
        }
    }

    fn detail_task(
        &mut self,
        request: Option<(u64, AdminUserRef)>,
        cx: &mut Context<Self>,
    ) -> Option<Task<()>> {
        let (generation, r) = request?;
        if self.users.not_admin {
            self.users.read_ended(generation);
            return None;
        }
        let call = self.rpc(cx).call::<methods::AdminUsersGet>(&r);
        let call = cx.background_spawn(call);
        cx.notify();
        Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let detail = match result {
                    Ok(detail) => detail,
                    Err(e) => {
                        log::warn!("admin.users.get: {}", e.code.as_str());
                        if session_ended(&e) {
                            this.users.read_ended(generation);
                            return;
                        }
                        failed_detail(&r)
                    }
                };
                if this.users.adopt_detail(generation, detail) {
                    if this.users.take_gone() {
                        this.read_list(cx);
                    }
                    cx.notify();
                }
            });
        }))
    }

    fn select_index(&mut self, index: usize, window: &mut Window, cx: &mut Context<Self>) {
        let request = self.users.select_index(index);
        self.read_detail(request, cx);
        self.tidy_forms(window, cx);
        cx.notify();
    }

    /// Empties the fields of a draft that ended: a password typed for one
    /// person is never left for the next, nor Add User's.
    fn tidy_forms(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.users.password_for.is_none() {
            clear(&self.password, window, cx);
        }
        if self.users.editing.is_none() {
            for input in [&self.edit_name, &self.edit_email] {
                clear(input, window, cx);
            }
        }
        if self.users.adding.is_none() {
            for input in [&self.add_name, &self.add_email, &self.add_password] {
                clear(input, window, cx);
            }
        }
    }

    /// A person change's one completion path: its answer or its error
    /// ends the hold ([`UsersState::adopt_change`], [`UsersState::change_failed`]),
    /// and the page is asked for again. Never retried.
    fn finish_change(
        &mut self,
        call: impl Future<Output = Result<AdminChangeResult, RpcError>> + Send + 'static,
        method: &'static str,
        cx: &mut Context<Self>,
    ) {
        let call = cx.background_spawn(call);
        // One change at a time in the window, from this moment, not from
        // the next draw.
        self.groups.busy_elsewhere = true;
        self.settings.busy_elsewhere = true;
        self._change = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let deleting = this
                    .users
                    .changing
                    .as_ref()
                    .filter(|c| c.action == Action::Delete)
                    .and_then(|c| c.target.clone());
                if let (Ok(r), Some(id)) = (&result, &deleting)
                    && r.outcome == conduit_protocol::AdminChangeOutcome::Made
                {
                    // Deleted: no longer chosen in Add Members.
                    this.groups.forget_person(id);
                }
                if this.ended_in(Section::Users) {
                    let shown = this.section;
                    this.refresh_section(shown, cx);
                }
                match result {
                    Ok(result) => {
                        if this.users.adopt_change(result) {
                            this.users.take_gone();
                        }
                    }
                    Err(e) => {
                        log::warn!("{method}: {}", e.code.as_str());
                        let request = this.users.change_failed();
                        this.read_detail(request, cx);
                    }
                }
                if this.users.take_refresh() {
                    this.read_list(cx);
                }
                cx.notify();
            });
        }));
        cx.notify();
    }

    /// Approve, for the person the inspector shows now.
    fn approve(&mut self, cx: &mut Context<Self>) {
        let Some(change) = self.users.approve_request() else {
            return;
        };
        let call = self.rpc(cx).call::<methods::AdminUsersSetRole>(&change);
        self.finish_change(call, "admin.users.setRole", cx);
    }

    /// A role picked in the inspector: Admin is asked first.
    fn pick_role(&mut self, role: AdminRole, window: &mut Window, cx: &mut Context<Self>) {
        if Action::Role(role).asks_first() {
            self.ask_then(Action::Role(role), window, cx);
            return;
        }
        if let Some(change) = self.users.role_request(role) {
            let call = self.rpc(cx).call::<methods::AdminUsersSetRole>(&change);
            self.finish_change(call, "admin.users.setRole", cx);
        }
    }

    /// Asks before `action` on the person shown, for this window's account
    /// (the sheet closes, answering no, if another takes over). The Yes
    /// sends only what [`UsersState::asked_request`] still allows.
    fn ask_then(&mut self, action: Action, window: &mut Window, cx: &mut Context<Self>) {
        let Some(asked) = self.users.ask(action) else {
            return;
        };
        let l = cx.l10n().clone();
        let server = self.server(cx);
        let name = asked.name.clone();
        let spec = match action {
            Action::Role(_) => SheetSpec::new(
                l.desktop_admin_make_admin_title(&name),
                l.desktop_admin_make_admin_message(&server),
                l.desktop_admin_make_admin(),
                l.cancel(),
            ),
            Action::Password => SheetSpec::new(
                l.desktop_admin_set_password_title(&name),
                l.desktop_admin_set_password_message(),
                l.desktop_admin_set_password(),
                l.cancel(),
            )
            .destructive(),
            Action::SignOut => SheetSpec::new(
                l.desktop_admin_sign_out_title(&name),
                l.desktop_admin_sign_out_message(),
                l.sign_out(),
                l.cancel(),
            )
            .destructive(),
            _ => SheetSpec::new(
                l.desktop_admin_delete_title(&name),
                l.desktop_admin_delete_message(&server),
                l.delete(),
                l.cancel(),
            )
            .destructive(),
        }
        .cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| this.send_asked(&asked, window, cx));
        })
        .detach();
    }

    fn send_asked(&mut self, asked: &state::Asked, window: &mut Window, cx: &mut Context<Self>) {
        let typed = if asked.action == Action::Password {
            forms::raw(&self.password, cx)
        } else {
            String::new()
        };
        let Some(change) = self.users.asked_request(asked, typed) else {
            return;
        };
        let rpc = self.rpc(cx);
        match change {
            AskedChange::Role(c) => {
                let call = rpc.call::<methods::AdminUsersSetRole>(&c);
                self.finish_change(call, "admin.users.setRole", cx);
            }
            AskedChange::Password(p) => {
                clear(&self.password, window, cx);
                let call = rpc.call::<methods::AdminUsersSetPassword>(&p);
                self.finish_change(call, "admin.users.setPassword", cx);
            }
            AskedChange::SignOut(r) => {
                let call = rpc.call::<methods::AdminUsersRevokeSessions>(&r);
                self.finish_change(call, "admin.users.revokeSessions", cx);
            }
            AskedChange::Delete(r) => {
                let call = rpc.call::<methods::AdminUsersDelete>(&r);
                self.finish_change(call, "admin.users.delete", cx);
            }
        }
    }

    fn begin_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some((name, email)) = self.users.begin_edit() else {
            return;
        };
        set(&self.edit_name, &name, window, cx);
        set(&self.edit_email, &email, window, cx);
        let focus = gpui_kit::Focusable::focus_handle(self.edit_name.read(cx), cx);
        window.focus(&focus, cx);
        cx.notify();
    }

    fn save_edit(&mut self, cx: &mut Context<Self>) {
        let (name, email) = (
            forms::raw(&self.edit_name, cx),
            forms::raw(&self.edit_email, cx),
        );
        if let Some(edit) = self.users.edit_request(&name, &email) {
            let call = self.rpc(cx).call::<methods::AdminUsersUpdate>(&edit);
            self.finish_change(call, "admin.users.update", cx);
        }
    }

    fn begin_password(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.users.begin_password() {
            clear(&self.password, window, cx);
            let focus = gpui_kit::Focusable::focus_handle(self.password.read(cx), cx);
            window.focus(&focus, cx);
        }
        cx.notify();
    }

    fn begin_add(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.users.begin_add() {
            return;
        }
        for input in [&self.add_name, &self.add_email, &self.add_password] {
            clear(input, window, cx);
        }
        self.tidy_forms(window, cx);
        let focus = gpui_kit::Focusable::focus_handle(self.add_name.read(cx), cx);
        window.focus(&focus, cx);
        cx.notify();
    }

    /// Create in Add User. An admin is asked first (Make Admin, naming the
    /// person typed); the Yes sends only the form it was asked about.
    fn create(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (name, email, password) = (
            forms::text(&self.add_name, cx),
            forms::text(&self.add_email, cx),
            forms::raw(&self.add_password, cx),
        );
        if let Some(asked) = self.users.add_ask(&name, &email, &password) {
            let l = cx.l10n().clone();
            let server = self.server(cx);
            let spec = SheetSpec::new(
                l.desktop_admin_make_admin_title(&asked.name),
                l.desktop_admin_make_admin_message(&server),
                l.desktop_admin_make_admin(),
                l.cancel(),
            )
            .cancel_default();
            let (ask, closer) =
                crate::views::sheet::ask_for_account_closable(&self.stores, window, spec, cx);
            self.add_sheet = Some(closer);
            cx.spawn_in(window, async move |this, cx| {
                let yes = ask.await;
                let _ = this.update_in(cx, |this, window, cx| {
                    this.add_sheet = None;
                    if !yes {
                        return;
                    }
                    // Read as they stand: the version check refuses a form
                    // changed since it was asked about.
                    let (name, email, password) = (
                        forms::text(&this.add_name, cx),
                        forms::text(&this.add_email, cx),
                        forms::raw(&this.add_password, cx),
                    );
                    if let Some(person) = this
                        .users
                        .add_asked_request(&asked, &name, &email, &password)
                    {
                        this.send_add(person, window, cx);
                    }
                });
            })
            .detach();
            return;
        }
        if let Some(person) = self.users.add_request(&name, &email, &password) {
            self.send_add(person, window, cx);
        }
    }

    /// Add User's one completion path, as a person change's.
    fn send_add(
        &mut self,
        person: conduit_protocol::AdminUserNew,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        clear(&self.add_password, window, cx);
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminUsersAdd>(&person));
        self.groups.busy_elsewhere = true;
        self.settings.busy_elsewhere = true;
        self._change = Some(cx.spawn_in(window, async move |this, cx| {
            let result: Result<AdminAddResult, RpcError> = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                if this.ended_in(Section::Users) {
                    let shown = this.section;
                    this.refresh_section(shown, cx);
                }
                match result {
                    Ok(result) => {
                        let request = this.users.adopt_add(result);
                        this.read_detail(request, cx);
                    }
                    Err(e) => {
                        log::warn!("admin.users.add: {}", e.code.as_str());
                        this.users.add_failed();
                    }
                }
                if this.users.take_refresh() {
                    this.read_list(cx);
                }
                this.tidy_forms(window, cx);
                cx.notify();
            });
        }));
        cx.notify();
    }

    /// A pick in one of the panel's pop-up buttons.
    fn choose(&mut self, choice: &SettingsChoice, window: &mut Window, cx: &mut Context<Self>) {
        if self.choose_setting(choice, cx) || self.choose_group(choice, cx) {
            return;
        }
        let role = match choice.value.as_str() {
            "admin" => AdminRole::Admin,
            "user" => AdminRole::User,
            "pending" => AdminRole::Pending,
            _ => return,
        };
        match choice.menu.as_str() {
            "admin-role" => self.pick_role(role, window, cx),
            "admin-add-role" => self.users.set_add_role(role),
            _ => {}
        }
        cx.notify();
    }

    fn sort_by(&mut self, column: usize, cx: &mut Context<Self>) {
        self.users
            .set_sort(table::next_sort(self.users.sort, column));
        self.read_list(cx);
    }

    fn turn_page(&mut self, by: isize, cx: &mut Context<Self>) {
        let next = self.users.page.saturating_add_signed(by);
        if next != self.users.page && next >= 1 {
            self.users.set_page(next);
            self.read_list(cx);
        }
    }

    fn key(&mut self, ev: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) -> bool {
        if ev.keystroke.modifiers.modified() {
            return false;
        }
        let key = ev.keystroke.key.as_str();
        if key == "enter" {
            // Return takes the keyboard to the inspector's action.
            if self.users.shows(Action::Approve) {
                let h = control_focus_handle(&ElementId::Name("admin-approve".into()), window, cx);
                window.focus(&h, cx);
                return true;
            }
            return false;
        }
        let len = self.users.rows().len();
        match row_step(key, self.users.selected_index(), len) {
            Some(i) => {
                self.select_index(i, window, cx);
                self.rows_scroll.scroll_to_item(i);
                true
            }
            None => matches!(key, "up" | "down" | "home" | "end"),
        }
    }

    fn server(&self, cx: &App) -> String {
        crate::views::sidebar::footer_account(&self.stores, cx)
            .server
            .to_string()
    }
}

/// Whether the account in charge is no longer the one the window was
/// opened for.
/// A list not loaded yet (start-up, or reset for a new daemon session on a
/// reconnect) says nothing; a loaded list says who is in charge: another
/// Open WebUI account, a LibreChat account (`librechat:…`), or none
/// (Direct only, the account removed).
fn left_account(window_account: &str, accounts: &crate::stores::accounts::AccountsStore) -> bool {
    match accounts.known_scope() {
        None => false,
        Some(scope) => scope.as_deref() != Some(window_account),
    }
}

/// The call was refused for the session (another account in use, or the
/// session ended): not a failure to reach the server.
fn session_ended(e: &conduit_daemon::RpcError) -> bool {
    e.code.as_str() == "auth.sessionExpired"
}

/// Closes the window this view is in, and lets the app forget it.
fn close(window: &mut Window, cx: &mut App) {
    if cx.has_global::<crate::AppState>() {
        cx.global_mut::<crate::AppState>().admin_window = None;
    }
    window.remove_window();
}

fn failed_page(account_id: &str) -> AdminUserPage {
    AdminUserPage {
        account_id: account_id.into(),
        query: String::new(),
        sort: conduit_protocol::AdminUserSort::Created,
        descending: false,
        page: 1,
        page_size: 30,
        total: 0,
        items: vec![],
        failure: Some(AdminReadFailure::Unreachable),
    }
}

fn failed_detail(r: &AdminUserRef) -> AdminUserDetail {
    AdminUserDetail {
        account_id: r.account_id.clone(),
        user_id: r.user_id.clone(),
        user: None,
        groups: vec![],
        is_active: false,
        is_self: false,
        failure: Some(AdminReadFailure::Unreachable),
    }
}

/// A role as the panel writes it: the three it knows in the app's words,
/// any other as the server stores it.
pub fn role_label(role: &str, l: &L10n) -> String {
    match role {
        "admin" => l.desktop_admin_role_admin(),
        "user" => l.desktop_admin_role_user(),
        "pending" => l.desktop_admin_role_pending(),
        other => other.to_string(),
    }
}

/// When a person was last seen, as the Last Active column writes it.
fn last_active(ms: i64, l: &L10n) -> String {
    let now = Local::now();
    if ms > 0 && (now.timestamp_millis() - ms) / 1000 < ACTIVE_NOW_SECS {
        return l.desktop_admin_active_now();
    }
    if ms <= 0 {
        return String::new();
    }
    dates::stamp(ms, &now, l).0
}

fn created(ms: i64, l: &L10n) -> String {
    if ms <= 0 {
        return String::new();
    }
    dates::format(ms, dates::Form::DayMonthYear, l.locale())
}

impl gpui_kit::Focusable for AdminWindow {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for AdminWindow {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l = cx.l10n().clone();
        crate::views::forms::follow_placeholder(&self.search, l.desktop_search(), window, cx);
        // The field's own placeholder: these fields are drawn bare
        // (`bare_input`), which draws no form hint.
        for (key, input) in &self.settings_fields {
            let hint = settings_view::placeholder(key, &l);
            crate::views::forms::follow_placeholder(input, hint, window, cx);
        }
        let t = cx.conduit().clone();
        let r = t.roles;
        if window.focused(cx).is_none() {
            window.focus(&self.table_focus, cx);
        }
        // A draft lives only while its form is drawn: ended here, before
        // drawing, whatever took the form away; then its fields are emptied.
        // One change at a time in the window, the Users pane's or the
        // Groups pane's; either learning the admin role is gone ends both.
        self.users.busy_elsewhere = self.groups.changing.is_some() || self.settings.saving;
        self.groups.busy_elsewhere = self.users.changing.is_some() || self.settings.saving;
        // An import's run counts too: its rows are changes.
        self.settings.busy_elsewhere = self.users.changing.is_some()
            || self.groups.changing.is_some()
            || self.import.as_ref().is_some_and(|i| i.running().is_some());
        if self.groups.not_admin || self.settings.not_admin {
            self.users.not_admin = true;
        }
        if self.users.not_admin {
            self.groups.not_admin = true;
            self.settings.not_admin = true;
        }
        self.tidy_group_forms(window, cx);
        self.users.settle_drafts();
        if self.users.adding.is_none()
            && let Some(sheet) = self.add_sheet.take()
        {
            // The form went away under its question: it answers no.
            sheet.close(cx);
        }
        self.tidy_forms(window, cx);
        let server = self.server(cx);
        let content = if self.users.not_admin {
            message_pane(l.desktop_admin_not_admin(&server), None, &t).into_any_element()
        } else if self.import.is_some() {
            self.import_pane(&server, cx)
        } else if self.section == Section::Groups {
            div()
                .flex_1()
                .min_w_0()
                .min_h_0()
                .flex()
                .child(self.groups_pane(&server, window, cx))
                .into_any_element()
        } else if let Some(page) = self.section.page() {
            self.settings_pane(page, &server, window, cx)
        } else {
            // The space under the toolbar, and no more: the table scrolls
            // inside it and the pager stays in view.
            div()
                .flex_1()
                .min_w_0()
                .min_h_0()
                .flex()
                .child(self.users_pane(&server, window, cx))
                .child(self.inspector(&server, window, cx))
                .into_any_element()
        };
        div()
            .id("admin-root")
            .role(Role::Group)
            .aria_label(SharedString::from(l.desktop_admin_panel()))
            .key_context("ConduitAdmin")
            .track_focus(&self.focus)
            .on_action(cx.listener(|this, choice: &SettingsChoice, window, cx| {
                this.choose(choice, window, cx);
            }))
            .size_full()
            .flex()
            .font_family(conduit_components::theme::ui_font())
            .text_color(r.text)
            .bg(conduit_components::views::kit::grouped_tones(&t).0)
            .child(self.sidebar(
                &t,
                &l,
                cx.entity().downgrade(),
                self.sections_focus.is_focused(window),
                cx,
            ))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .flex()
                    .flex_col()
                    .border_l_1()
                    .border_color(r.divider)
                    .child(
                        drag_region("admin-toolbar")
                            .h(px(TOOLBAR_HEIGHT))
                            .flex_none()
                            .px(px(16.))
                            .flex()
                            .items_center()
                            .child(conduit_components::views::kit::heading(
                                "admin-title",
                                match self.section {
                                    Section::Users => l.desktop_admin_users(),
                                    Section::Groups => l.desktop_admin_groups(),
                                    Section::General => l.desktop_admin_general(),
                                    Section::Authentication => l.desktop_admin_authentication(),
                                    Section::Models => l.desktop_model_menu(),
                                },
                                1,
                                t.metrics.body + 2.,
                                FontWeight::SEMIBOLD,
                                r.text,
                            )),
                    )
                    .child(content),
            )
    }
}

impl AdminWindow {
    #[allow(clippy::too_many_arguments)]
    fn section_tab(
        &self,
        id: &'static str,
        label: String,
        glyph: conduit_components::assets::IconName,
        section: Section,
        position: usize,
        key: bool,
        view: gpui_kit::WeakEntity<Self>,
        t: &ConduitTheme,
    ) -> impl IntoElement {
        let r = t.roles;
        let m = t.metrics;
        let on = self.section == section;
        let lit = on && key;
        div()
            .id(id)
            .role(Role::Tab)
            .aria_label(SharedString::from(label.clone()))
            .aria_selected(on)
            .aria_position_in_set(position)
            .aria_size_of_set(sections(self.groups_offered).len())
            // VoiceOver follows the selection as the arrows move it.
            .when(lit, |d| d.aria_active_descendant())
            .h(px(m.row_height + 2.))
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(9.))
            .rounded(t.row_radius())
            .cursor_pointer()
            .when(on, |d| {
                d.bg(conduit_components::views::focus::selection_fill(t, key))
            })
            .when(lit, |d| {
                d.relative()
                    .child(conduit_components::views::focus::key_selection_ring(
                        f32::from(t.row_radius()),
                        t,
                    ))
            })
            .child(conduit_components::assets::icon(
                glyph,
                15.,
                if lit {
                    conduit_components::views::focus::selection_ink(t)
                } else if on {
                    r.selected_icon
                } else {
                    r.text_subtle
                },
            ))
            .child(
                div()
                    .text_size(px(m.control))
                    .text_color(conduit_components::views::focus::on_selection(
                        r.sidebar_text,
                        t,
                        lit,
                    ))
                    .child(label),
            )
            .on_click(move |_, window, cx| {
                let _ = view.update(cx, |v, cx| {
                    window.focus(&v.sections_focus, cx);
                    v.choose_section(section, window, cx);
                });
            })
    }

    /// The section tabs' own keys: ↑ and Home choose Users, ↓ and End
    /// Groups (as the Settings sidebar's).
    fn section_key(
        &mut self,
        ev: &KeyDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if ev.keystroke.modifiers.modified() {
            return false;
        }
        let order = sections(self.groups_offered);
        let at = order.iter().position(|s| *s == self.section);
        match row_step(ev.keystroke.key.as_str(), at, order.len()) {
            Some(i) => {
                self.choose_section(order[i], window, cx);
                true
            }
            None => matches!(ev.keystroke.key.as_str(), "up" | "down" | "home" | "end"),
        }
    }

    fn show_section(&mut self, section: Section, cx: &mut Context<Self>) {
        let section = shown_section(section, self.groups_offered);
        if self.section == section {
            return;
        }
        self.section = section;
        if self.fresh.take_behind(section) {
            self.refresh_section(section, cx);
        } else {
            if section == Section::Groups && self.groups.groups().is_empty() {
                self.read_groups(cx);
            }
            if let Some(page) = section.page()
                && self.settings.reads_on_entry(page)
            {
                self.read_settings(page.object(), cx);
            }
            // Back on Access: an entry to it.
            self.read_access(cx);
        }
        // The server's models, on every entry to a model list, whichever
        // way the page's settings were read.
        if self.model_list_shown() {
            self.ask_catalog(cx);
        }
        cx.notify();
    }

    /// The Access tab is what the window shows: Groups, on that tab. No
    /// Access read starts otherwise.
    fn access_on_screen(&self) -> bool {
        self.section == Section::Groups && self.group_tab == GroupTab::Access
    }

    /// Everything `section` shows, read again.
    fn refresh_section(&mut self, section: Section, cx: &mut Context<Self>) {
        match section {
            Section::Groups => {
                self.read_groups(cx);
                let request = self.groups.detail_request();
                self.read_group(request, cx);
                self.read_members(cx);
                if self.groups.permissions.is_some() {
                    self.read_permissions(cx);
                }
                // Only while Access is on screen (`read_access`); a hidden
                // pane is read when it is entered.
                if self.groups.access.is_some() {
                    self.read_access(cx);
                }
                if self.groups.defaults.is_some() {
                    self.read_defaults(cx);
                }
                // Add Members' people too: one may have been deleted.
                let request = self.groups.people_again();
                self.read_people_for(request, cx);
            }
            Section::Users => {
                self.read_list(cx);
                let request = self.users.detail_request();
                self.read_detail(request, cx);
            }
            Section::General | Section::Authentication => {
                self.read_settings(conduit_protocol::AdminSettingsObject::Config, cx)
            }
            Section::Models => {
                self.read_settings(conduit_protocol::AdminSettingsObject::Models, cx)
            }
        }
    }

    /// A change made in `made_in` ended: a question asked before it is no
    /// longer good, and the sections it may have changed read again (the
    /// one shown now, the others when next shown). True when the section
    /// shown must read again now.
    fn ended_in(&mut self, made_in: Section) -> bool {
        self.settings.change_ended();
        self.fresh.change_ended(made_in, self.section)
    }

    fn sidebar(
        &self,
        t: &ConduitTheme,
        l: &L10n,
        view: gpui_kit::WeakEntity<Self>,
        key: bool,
        cx: &App,
    ) -> impl IntoElement {
        let r = t.roles;
        let m = t.metrics;
        let account = crate::views::sidebar::footer_account(&self.stores, cx);
        let keys = view.clone();
        div()
            .id("admin-sidebar")
            .role(Role::Navigation)
            .aria_label(SharedString::from(l.desktop_admin_panel()))
            .w(px(SIDEBAR))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .bg(r.sidebar)
            .child(
                drag_region("admin-sidebar-titlebar")
                    .h(px(TOOLBAR_HEIGHT))
                    .flex_none()
                    .pl(px(TRAFFIC_LIGHTS_WIDTH)),
            )
            .child(
                table::own_keys(
                    div()
                        .id("admin-sections")
                        .role(Role::TabList)
                        .aria_label(SharedString::from(l.desktop_admin_panel())),
                    &self.sections_focus,
                    move |ev, window, cx| {
                        keys.update(cx, |v, cx| v.section_key(ev, window, cx))
                            .unwrap_or(false)
                    },
                )
                .px(px(10.))
                .flex_1()
                .child(self.section_tab(
                    "admin-section-users",
                    l.desktop_admin_users(),
                    conduit_components::assets::IconName::Users,
                    Section::Users,
                    1,
                    key,
                    view.clone(),
                    t,
                ))
                .when(self.groups_offered, |d| {
                    d.child(self.section_tab(
                        "admin-section-groups",
                        l.desktop_admin_groups(),
                        conduit_components::assets::IconName::Network,
                        Section::Groups,
                        2,
                        key,
                        view.clone(),
                        t,
                    ))
                    .child(
                        div()
                            .pt(px(14.))
                            .pb(px(4.))
                            .px(px(8.))
                            .text_size(px(m.small))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(r.sidebar_text_subtle)
                            .child(l.desktop_settings_title()),
                    )
                    .child(self.section_tab(
                        "admin-section-general",
                        l.desktop_admin_general(),
                        conduit_components::assets::IconName::SlidersHorizontal,
                        Section::General,
                        3,
                        key,
                        view.clone(),
                        t,
                    ))
                    .child(self.section_tab(
                        "admin-section-authentication",
                        l.desktop_admin_authentication(),
                        conduit_components::assets::IconName::Lock,
                        Section::Authentication,
                        4,
                        key,
                        view.clone(),
                        t,
                    ))
                    .child(self.section_tab(
                        "admin-section-models",
                        l.desktop_model_menu(),
                        conduit_components::assets::IconName::Bot,
                        Section::Models,
                        5,
                        key,
                        view,
                        t,
                    ))
                }),
            )
            // Whose server this is, always in view.
            .child(
                div()
                    .id("admin-account")
                    .role(Role::Group)
                    .aria_label(account.name.clone())
                    .aria_description(account.server.clone())
                    .m(px(10.))
                    .p(px(8.))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .child(conduit_components::views::sidebar::monogram(
                        &account.initials(),
                        32.,
                        t,
                    ))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(m.control))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(r.sidebar_text)
                                    .child(account.name.clone()),
                            )
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(m.small))
                                    .text_color(r.sidebar_text_subtle)
                                    .child(account.server.clone()),
                            ),
                    ),
            )
    }

    fn users_pane(
        &mut self,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let m = t.metrics;
        let columns: Vec<Column> = [
            l.desktop_admin_column_name(),
            l.desktop_admin_column_role(),
            l.desktop_admin_column_email(),
            l.desktop_admin_column_last_active(),
            l.desktop_admin_column_created(),
        ]
        .into_iter()
        .zip(GROWS)
        .map(|(title, grow)| Column {
            title: title.into(),
            grow,
        })
        .collect();
        let view = cx.entity().downgrade();
        let header = table::header(
            "admin-users-header",
            &columns,
            self.users.sort,
            (
                l.desktop_admin_sorted_ascending().into(),
                l.desktop_admin_sorted_descending().into(),
            ),
            Rc::new(move |i, _, cx| {
                let _ = view.update(cx, |v, cx| v.sort_by(i, cx));
            }),
            window,
            cx,
        );
        let key = self.table_focus.is_focused(window);
        let selected = self.users.selected_index();
        let rows = self.users.rows();
        let count = rows.len();
        let view = cx.entity().downgrade();
        let select: table::IndexHandler = Rc::new(move |i, window, cx| {
            let _ = view.update(cx, |v, cx| {
                window.focus(&v.table_focus, cx);
                v.select_index(i, window, cx);
            });
        });
        let body: Vec<AnyElement> = rows
            .iter()
            .enumerate()
            .map(|(i, u)| {
                let content = row_content(u, &l);
                table::selects_on_press(
                    table::row(
                        ElementId::Name(format!("admin-user-{}", u.id).into()),
                        content,
                        i,
                        count,
                        selected == Some(i),
                        key,
                        &t,
                    ),
                    i,
                    select.clone(),
                )
            })
            .collect();
        let query = self.users.query.trim().to_string();
        let empty = match &self.users.listing {
            Listing::Failed(_) => {
                let view = cx.entity().downgrade();
                Some(
                    message_pane(
                        l.desktop_admin_unreachable(server),
                        Some((
                            l.desktop_try_again(),
                            Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.read_list(cx));
                            }),
                        )),
                        &t,
                    )
                    .into_any_element(),
                )
            }
            Listing::Rows { rows, .. } if rows.is_empty() && !query.is_empty() => Some(
                message_pane(l.desktop_admin_no_users_match(&query), None, &t).into_any_element(),
            ),
            _ => None,
        };
        let pager = match &self.users.listing {
            Listing::Rows {
                page,
                page_size,
                total,
                ..
            } => {
                let (start, end) = page_range(*page, *page_size, *total);
                let last = last_page(*page_size, *total);
                let (back, next) = (cx.entity().downgrade(), cx.entity().downgrade());
                Some(
                    Pager {
                        range: l
                            .desktop_admin_users_range(start as i64, end as i64, *total as i64)
                            .into(),
                        previous: l.desktop_admin_previous_page().into(),
                        next: l.desktop_admin_next_page().into(),
                        has_previous: *page > 1,
                        has_next: *page < last,
                        on_previous: Rc::new(move |_, _, cx| {
                            let _ = back.update(cx, |v, cx| v.turn_page(-1, cx));
                        }),
                        on_next: Rc::new(move |_, _, cx| {
                            let _ = next.update(cx, |v, cx| v.turn_page(1, cx));
                        }),
                    }
                    .render(cx),
                )
            }
            _ => None,
        };
        div()
            .flex_1()
            .min_w_0()
            .h_full()
            .flex()
            .flex_col()
            .px(px(12.))
            .pb(px(8.))
            .gap(px(8.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(div().flex_1().min_w_0().child(
                        crate::views::chat::composer_panels::search_field(
                            &self.search,
                            l.desktop_search(),
                            &t,
                        ),
                    ))
                    .child({
                        let view = cx.entity().downgrade();
                        Button::new("admin-add-user", l.desktop_admin_add_user_ellipsis())
                            .disabled(!self.users.can_change(Action::Add))
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.begin_add(window, cx));
                            }))
                    })
                    .child({
                        let view = cx.entity().downgrade();
                        Button::new(
                            "admin-import-users",
                            l.desktop_admin_import_users_ellipsis(),
                        )
                        .disabled(!self.users.can_change(Action::Add))
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| {
                                v.open_import(
                                    conduit_protocol::AdminImportKind::Users,
                                    None,
                                    window,
                                    cx,
                                )
                            });
                        }))
                    }),
            )
            .child(
                table::own_keys(
                    div()
                        .id("admin-users-table")
                        .role(Role::Table)
                        .aria_label(SharedString::from(l.desktop_admin_users()))
                        .aria_row_count(count)
                        .aria_column_count(columns.len()),
                    &self.table_focus,
                    {
                        let view = cx.entity().downgrade();
                        move |ev, window, cx| {
                            view.update(cx, |this, cx| this.key(ev, window, cx))
                                .unwrap_or(false)
                        }
                    },
                )
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .rounded(px(10.))
                .bg(r_content(&t))
                .child(header)
                .child(
                    div()
                        .id("admin-users-rows")
                        .flex_1()
                        .min_h_0()
                        .overflow_y_scroll()
                        .track_scroll(&self.rows_scroll)
                        .p(px(4.))
                        .flex()
                        .flex_col()
                        .children(empty)
                        .children(body),
                )
                .children(pager),
            )
            .min_h(px(m.row_height * 4.))
            .into_any_element()
    }

    fn inspector(
        &mut self,
        server: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let frame = div()
            .id("admin-inspector")
            .role(Role::Group)
            .w(px(INSPECTOR))
            .h_full()
            .flex_none()
            // Many groups, or a short window, never hide the actions: the
            // details scroll, with a change's notice right under them.
            .min_h_0()
            .overflow_y_scroll()
            .px(px(16.))
            .py(px(4.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .border_l_1()
            .border_color(r.divider);
        if let Some(draft) = self.users.adding.clone() {
            return self.add_form(frame, draft, window, cx);
        }
        let Some(shown) = self.users.shown.clone() else {
            let deleted = self.users.deleted.clone();
            return frame
                .when_some(deleted, |d, name| {
                    d.child(note("admin-deleted", l.desktop_admin_deleted(&name), &t))
                })
                .into_any_element();
        };
        let notice = shown.notice.map(|n| notice_text(n, &l));
        let retry = {
            let view = cx.entity().downgrade();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                    let _ = view.update(cx, |v, cx| {
                        let request = v.users.detail_request();
                        v.read_detail(request, cx);
                    });
                },
            )
        };
        let Some(detail) = shown.detail.as_ref() else {
            // Not read yet; after a change with no answer, it says so.
            return frame
                .when_some(notice, |d, n| d.child(note("admin-notice", n, &t)))
                .into_any_element();
        };
        let Some(user) = detail.user.as_ref() else {
            // Not read: say so, with the change's notice above it.
            return frame
                .when_some(notice, |d, n| d.child(note("admin-notice", n, &t)))
                .child(message_pane(
                    l.desktop_admin_unreachable(server),
                    Some((l.desktop_try_again(), retry)),
                    &t,
                ))
                .into_any_element();
        };
        let groups: AnyElement = if detail.groups.is_empty() {
            note("admin-no-groups", l.desktop_admin_no_groups(), &t).into_any_element()
        } else {
            div()
                .flex()
                .flex_wrap()
                .gap(px(4.))
                .children(detail.groups.iter().map(|g| {
                    div()
                        .px(px(7.))
                        .py(px(2.))
                        .rounded_full()
                        .border_1()
                        .border_color(r.border)
                        .text_size(px(m.small))
                        .child(g.name.clone())
                }))
                .into_any_element()
        };
        let active = if detail.is_active {
            l.desktop_admin_active_now()
        } else {
            last_active(user.last_active_at, &l)
        };
        let busy = self.users.changing.is_some();
        let editing = self.users.edit_shown();
        let typing_password = self.users.password_shown();
        let roles = [AdminRole::Admin, AdminRole::User, AdminRole::Pending];
        let role_offered = roles
            .iter()
            .any(|role| self.users.shows(Action::Role(*role)));
        let view = cx.entity().downgrade();
        let button = |id: &'static str,
                      label: String,
                      action: Action,
                      run: fn(&mut Self, &mut Window, &mut Context<Self>)| {
            let view = view.clone();
            Button::new(id, label)
                .disabled(!self.users.can_change(action))
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| run(v, window, cx));
                }))
        };
        let mut body = frame.aria_label(SharedString::from(user.name.clone()));
        if editing {
            body = body
                .child(edit_field(
                    l.desktop_admin_column_name(),
                    &self.edit_name,
                    busy,
                    window,
                    cx,
                ))
                .child(edit_field(
                    l.desktop_admin_column_email(),
                    &self.edit_email,
                    busy,
                    window,
                    cx,
                ))
                .child(forms::form_buttons(vec![
                    {
                        let view = view.clone();
                        Button::new("admin-edit-cancel", l.cancel())
                            .disabled(busy)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| {
                                    v.users.cancel_edit();
                                    cx.notify();
                                });
                            }))
                            .into_any_element()
                    },
                    {
                        let view = view.clone();
                        Button::new("admin-edit-save", l.save())
                            .primary()
                            .disabled(!self.users.save_offered(
                                &forms::raw(&self.edit_name, cx),
                                &forms::raw(&self.edit_email, cx),
                            ))
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.save_edit(cx));
                            }))
                            .into_any_element()
                    },
                ]));
        } else {
            body = body
                .child(conduit_components::views::kit::heading(
                    "admin-person-name",
                    user.name.clone(),
                    2,
                    m.body + 1.,
                    FontWeight::SEMIBOLD,
                    r.text,
                ))
                .child(field(
                    l.desktop_admin_column_email(),
                    user.email.clone(),
                    &t,
                ));
        }
        body = if role_offered {
            let choices = roles
                .iter()
                .map(|role| {
                    Choice::new(
                        state::role_name(*role),
                        role_label(state::role_name(*role), &l),
                    )
                })
                .collect();
            body.child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(3.))
                    .child(
                        div()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(l.desktop_admin_column_role()),
                    )
                    .child(popup(
                        "admin-role",
                        &l.desktop_admin_column_role(),
                        choices,
                        &user.role,
                        // Enabled exactly when a role picked would be sent;
                        // the current role is its checkmark, no change.
                        !self.users.role_menu_offered(),
                        window,
                        cx,
                    )),
            )
        } else {
            body.child(field(
                l.desktop_admin_column_role(),
                role_label(&user.role, &l),
                &t,
            ))
        };
        body = body
            .child(field(l.desktop_admin_column_last_active(), active, &t))
            .child(field(
                l.desktop_admin_column_created(),
                created(user.created_at, &l),
                &t,
            ))
            .child(groups);
        if self.users.shows(Action::Approve) {
            let view = view.clone();
            body = body.child(
                Button::new("admin-approve", l.desktop_admin_approve())
                    .primary()
                    .disabled(!self.users.can_change(Action::Approve))
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.approve(cx));
                    })),
            );
        }
        let mut actions: Vec<AnyElement> = Vec::new();
        if !editing && self.users.shows(Action::Edit) {
            actions.push(
                button(
                    "admin-edit",
                    l.desktop_edit_ellipsis(),
                    Action::Edit,
                    |v, w, cx| v.begin_edit(w, cx),
                )
                .into_any_element(),
            );
        }
        if typing_password {
            actions.push(
                edit_field(l.new_password(), &self.password, busy, window, cx).into_any_element(),
            );
            actions.push(
                forms::form_buttons(vec![
                    {
                        let view = view.clone();
                        Button::new("admin-password-cancel", l.cancel())
                            .disabled(busy)
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| {
                                    v.users.cancel_password();
                                    v.tidy_forms(window, cx);
                                    cx.notify();
                                });
                            }))
                            .into_any_element()
                    },
                    button(
                        "admin-password-set",
                        l.desktop_admin_set_password(),
                        Action::Password,
                        |v, w, cx| v.ask_then(Action::Password, w, cx),
                    )
                    .primary()
                    .disabled(
                        !self.users.can_change(Action::Password)
                            || forms::raw(&self.password, cx).trim().is_empty(),
                    )
                    .into_any_element(),
                ])
                .into_any_element(),
            );
        } else if self.users.shows(Action::Password) {
            actions.push(
                button(
                    "admin-password",
                    l.desktop_admin_set_password_ellipsis(),
                    Action::Password,
                    |v, w, cx| v.begin_password(w, cx),
                )
                .into_any_element(),
            );
        }
        if self.users.shows(Action::SignOut) {
            actions.push(
                button(
                    "admin-sign-out",
                    l.desktop_admin_sign_out_everywhere_ellipsis(),
                    Action::SignOut,
                    |v, w, cx| v.ask_then(Action::SignOut, w, cx),
                )
                .into_any_element(),
            );
        }
        if self.users.shows(Action::Delete) {
            actions.push(
                button(
                    "admin-delete",
                    l.desktop_admin_delete_user_ellipsis(),
                    Action::Delete,
                    |v, w, cx| v.ask_then(Action::Delete, w, cx),
                )
                .into_any_element(),
            );
        }
        body.child(
            div()
                .flex()
                .flex_col()
                .items_start()
                .gap(px(6.))
                .children(actions),
        )
        .when_some(notice, |d, n| d.child(note("admin-notice", n, &t)))
        // A refresh that failed: the person as last read, and why they
        // couldn't be read again.
        .when(shown.refresh_failed, |d| {
            d.child(message_pane(
                l.desktop_admin_unreachable(server),
                Some((l.desktop_try_again(), retry.clone())),
                &t,
            ))
        })
        .into_any_element()
    }

    /// Add User, in the inspector's place.
    fn add_form(
        &mut self,
        frame: gpui_kit::Stateful<gpui_kit::Div>,
        draft: state::AddDraft,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let busy = self.users.changing.is_some();
        let role = draft.role.unwrap_or(AdminRole::User);
        let choices = [AdminRole::Admin, AdminRole::User, AdminRole::Pending]
            .iter()
            .map(|r| Choice::new(state::role_name(*r), role_label(state::role_name(*r), &l)))
            .collect();
        // Create is enabled exactly when it would send (or ask about) them.
        let filled = self.users.create_offered(
            &forms::raw(&self.add_name, cx),
            &forms::raw(&self.add_email, cx),
            &forms::raw(&self.add_password, cx),
        );
        let view = cx.entity().downgrade();
        let cancel = view.clone();
        frame
            .aria_label(SharedString::from(l.desktop_admin_add_user()))
            .child(conduit_components::views::kit::heading(
                "admin-add-title",
                l.desktop_admin_add_user(),
                2,
                t.metrics.body + 1.,
                FontWeight::SEMIBOLD,
                t.roles.text,
            ))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(3.))
                    .child(
                        div()
                            .text_size(px(t.metrics.small))
                            .text_color(t.roles.text_subtle)
                            .child(l.desktop_admin_column_role()),
                    )
                    .child(popup(
                        "admin-add-role",
                        &l.desktop_admin_column_role(),
                        choices,
                        state::role_name(role),
                        busy,
                        window,
                        cx,
                    )),
            )
            .child(edit_field(
                l.desktop_admin_column_name(),
                &self.add_name,
                busy,
                window,
                cx,
            ))
            .child(edit_field(
                l.desktop_admin_column_email(),
                &self.add_email,
                busy,
                window,
                cx,
            ))
            .child(edit_field(
                l.password(),
                &self.add_password,
                busy,
                window,
                cx,
            ))
            .child(forms::form_buttons(vec![
                Button::new("admin-add-cancel", l.cancel())
                    .disabled(busy)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = cancel.update(cx, |v, cx| {
                            v.users.cancel_add();
                            v.tidy_forms(window, cx);
                            cx.notify();
                        });
                    }))
                    .into_any_element(),
                Button::new("admin-add-create", l.create())
                    .primary()
                    .disabled(!filled)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.create(window, cx));
                    }))
                    .into_any_element(),
            ]))
            .when_some(draft.notice, |d, n| {
                d.child(note("admin-add-notice", notice_text(n, &l), &t))
            })
            .into_any_element()
    }
}

fn r_content(t: &ConduitTheme) -> gpui_kit::Hsla {
    conduit_components::views::kit::grouped_tones(t).1
}

/// Which form a field's Return saves.
#[derive(Clone, Copy)]
enum Form {
    Edit,
    Password,
    Add,
}

fn clear(input: &Entity<InputState>, window: &mut Window, cx: &mut App) {
    if !input.read(cx).value().is_empty() {
        set(input, "", window, cx);
    }
}

fn set(input: &Entity<InputState>, text: &str, window: &mut Window, cx: &mut App) {
    let text = text.to_string();
    input.update(cx, |s, cx| s.set_value(text, window, cx));
}

/// What a notice says.
fn notice_text(notice: Notice, l: &L10n) -> String {
    match notice {
        Notice::OutcomeUnknown => l.desktop_account_change_outcome_unknown(),
        Notice::Unverified => l.desktop_account_change_unverified(),
        Notice::Refused => l.desktop_admin_change_refused(),
        Notice::EmailTaken => l.desktop_admin_email_taken(),
        Notice::InvalidEmail => l.desktop_admin_invalid_email(),
        Notice::Password => l.desktop_admin_password_refused(),
        Notice::NotSent => l.desktop_admin_import_nothing_sent(),
        Notice::AddUnknown => l.desktop_admin_add_unknown(),
        Notice::PasswordSet => l.desktop_admin_password_set(),
        Notice::SignedOut => l.desktop_admin_signed_out(),
        Notice::MadeUnread => l.desktop_admin_user_made_unread(),
    }
}

/// A label over a text field, in the inspector; no typing while a change
/// is out, so what is sent is the form as it stood.
fn edit_field(
    label: String,
    state: &Entity<InputState>,
    locked: bool,
    window: &Window,
    cx: &App,
) -> impl IntoElement {
    let t = cx.conduit();
    let focused = gpui_kit::Focusable::focus_handle(state.read(cx), cx).is_focused(window);
    div()
        .flex()
        .flex_col()
        .gap(px(3.))
        .child(
            div()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(label.clone()),
        )
        .child(
            field_frame(focused, t.metrics.control_height, cx)
                .child(bare_input(state, label, t.metrics.control).disabled(locked)),
        )
}

/// A label over its value, in the inspector.
fn field(label: String, value: String, t: &ConduitTheme) -> impl IntoElement {
    let r = t.roles;
    div()
        .flex()
        .flex_col()
        .gap(px(1.))
        .child(
            div()
                .text_size(px(t.metrics.small))
                .text_color(r.text_subtle)
                .child(label),
        )
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(r.text)
                .child(value),
        )
}

fn note(id: &'static str, text: String, t: &ConduitTheme) -> impl IntoElement {
    div()
        .id(id)
        .role(Role::Status)
        .aria_label(SharedString::from(text.clone()))
        .text_size(px(t.metrics.small))
        .text_color(t.roles.text_subtle)
        .child(text)
}

/// A line in place of a list, with Try Again when there is something to
/// try again.
fn message_pane(
    text: String,
    retry: Option<(String, conduit_components::views::kit::ClickHandler)>,
    t: &ConduitTheme,
) -> impl IntoElement {
    div()
        .flex_1()
        .p(px(24.))
        .flex()
        .flex_col()
        .items_center()
        .justify_center()
        .gap(px(10.))
        .child(
            div()
                .id("admin-message")
                .role(Role::Status)
                .aria_label(SharedString::from(text.clone()))
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(text),
        )
        .when_some(retry, |d, (label, retry)| {
            d.child(Button::new("admin-try-again", label).on_click(retry))
        })
}

/// What a row shows, and reads for VoiceOver.
fn row_content(u: &AdminUserRow, l: &L10n) -> RowContent {
    let role = role_label(&u.role, l);
    let active = last_active(u.last_active_at, l);
    let created = created(u.created_at, l);
    let spoken = [u.name.as_str(), &role, &u.email, &active]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(", ");
    RowContent {
        cells: vec![
            (GROWS[0], u.name.clone().into(), false),
            (GROWS[1], role.into(), u.role == "pending"),
            (GROWS[2], u.email.clone().into(), true),
            (GROWS[3], active.into(), true),
            (GROWS[4], created.into(), true),
        ],
        spoken: spoken.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Parent;

    impl Render for Parent {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    /// A Settings sheet with unsaved edits, counting how often Quit asks it.
    struct Edited(Rc<std::cell::Cell<u32>>);

    impl Render for Edited {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    impl crate::views::sheet::SheetBody for Edited {
        fn cancel(&mut self, _: &mut Window, _: &mut Context<Self>) {
            self.0.set(self.0.get() + 1);
        }

        fn label(&self, _: &gpui_kit::App) -> SharedString {
            "Edited".into()
        }

        fn unsaved(&self, _: &gpui_kit::App) -> bool {
            true
        }
    }

    /// The app's actions and keys, a window to hang sheets from, and the
    /// Admin Panel in front as the app's, for account "a". Questions wait
    /// for the test (`held`) or are answered No.
    fn admin_in_front(
        cx: &mut gpui_kit::TestAppContext,
        held: bool,
    ) -> (
        crate::stores::rpc::fake::FakeDaemon,
        Entity<AdminWindow>,
        gpui_kit::AnyWindowHandle,
        gpui_kit::AnyWindowHandle,
        &mut gpui_kit::VisualTestContext,
    ) {
        use crate::actions::{CloseWindow, Quit};
        use gpui_kit::KeyBinding;

        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            if held {
                cx.set_global(crate::shell::sheet::HeldAnswers::default());
            } else {
                cx.set_global(crate::shell::sheet::AutoAnswer(Some(false)));
            }
            cx.set_global(crate::shell::sheet::Beeps::default());
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::install_state_for_test(stores.clone(), cx);
            crate::register_actions(cx);
            cx.bind_keys([
                KeyBinding::new("cmd-q", Quit, None),
                KeyBinding::new("cmd-w", CloseWindow, None),
            ]);
            stores
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let parent = cx
            .update(|cx| cx.open_window(Default::default(), |_, cx| cx.new(|_| Parent)))
            .unwrap()
            .into();
        let (view, vcx) = cx
            .add_window_view(|window, cx| AdminWindow::new(stores.clone(), "a".into(), window, cx));
        let handle = vcx.update(|window, cx| {
            window.activate_window();
            let handle = window.window_handle();
            cx.global_mut::<crate::AppState>().admin_window = Some((handle, view.clone()));
            handle
        });
        vcx.run_until_parked();
        (daemon, view, handle, parent, vcx)
    }

    /// The panel is listed as the app's and its window is there.
    fn panel_open(
        handle: gpui_kit::AnyWindowHandle,
        vcx: &mut gpui_kit::VisualTestContext,
    ) -> bool {
        let listed = vcx
            .cx
            .update(|cx| cx.global::<crate::AppState>().admin_window.is_some());
        let alive = vcx.cx.update(|cx| handle.update(cx, |_, _, _| ()).is_ok());
        listed && alive
    }

    fn beeps(vcx: &mut gpui_kit::VisualTestContext) -> u32 {
        vcx.cx
            .update(|cx| cx.global::<crate::shell::sheet::Beeps>().0)
    }

    /// Switches changed in Default Permissions (shown whatever group is
    /// drawn).
    fn unsaved_switches(view: &Entity<AdminWindow>, vcx: &mut gpui_kit::VisualTestContext) {
        use crate::views::admin::defaults::DefaultsPane;
        use crate::views::admin::permissions::PermissionsDraft;
        use crate::views::admin::permissions::tests::sw;
        view.update(vcx, |v, _| {
            let mut draft = PermissionsDraft::new(String::new());
            draft.changes.insert(sw("features.notes"), false);
            v.groups.defaults = Some(DefaultsPane {
                draft,
                stock: vec![],
                notice: None,
            });
        });
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.groups.unsaved_switches()));
    }

    /// Settings › Authentication read, with sign-ups turned on and not
    /// saved.
    fn unsaved_settings(view: &Entity<AdminWindow>, vcx: &mut gpui_kit::VisualTestContext) {
        settings_drafts(view, vcx, &["ENABLE_SIGNUP"]);
    }

    /// The settings read with sign-ups (Authentication) and Notes (General)
    /// off, then each of `on` turned on in the draft.
    fn settings_drafts(
        view: &Entity<AdminWindow>,
        vcx: &mut gpui_kit::VisualTestContext,
        on: &[&str],
    ) {
        use conduit_protocol::{AdminSetting, AdminSettingValue, AdminSettings};
        let flag = |on: bool| AdminSettingValue {
            flag: Some(on),
            text: None,
            ids: None,
        };
        view.update(vcx, |v, _| {
            let (g, _) = v
                .settings
                .request(
                    conduit_protocol::AdminSettingsObject::Config,
                    v.groups.next_read(),
                )
                .unwrap();
            let read = AdminSettings {
                account_id: "a".into(),
                object: conduit_protocol::AdminSettingsObject::Config,
                settings: ["ENABLE_SIGNUP", "ENABLE_NOTES"]
                    .into_iter()
                    .map(|key| AdminSetting {
                        key: key.into(),
                        value: flag(false),
                        asks_when: None,
                    })
                    .collect(),
                groups: vec![],
                groups_unread: false,
                server_models: vec![],
                server_models_unread: false,
                failure: None,
            };
            assert!(v.settings.adopt(g, read));
            for key in on {
                assert!(v.settings.set(key, flag(true)));
            }
        });
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.settings.unsaved()));
    }

    /// ⌘Q and ⌘W with the Admin Panel in front: a key runs inside the
    /// window's own update, where it can't be updated again, and the panel
    /// still closes only by its rule (No to the question keeps it; a change
    /// out keeps it with a beep; nothing to lose closes it). The menu's
    /// Quit and Close Window, chosen with the mouse, the same.
    #[gpui_kit::test]
    fn quit_and_close_window_from_a_key_go_through_the_panels_rule(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::actions::{CloseWindow, Quit};
        use crate::views::admin::groups::GroupAction;

        let (_daemon, view, handle, _, vcx) = admin_in_front(cx, false);
        let open = |vcx: &mut gpui_kit::VisualTestContext| panel_open(handle, vcx);
        unsaved_switches(&view, vcx);
        for key in ["cmd-q", "cmd-w"] {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert!(open(vcx), "{key} closed the panel over unsaved switches");
        }
        // The menu's Quit and Close Window, chosen with the mouse.
        vcx.cx.update(|cx| cx.dispatch_action(&Quit));
        vcx.cx.update(|cx| cx.dispatch_action(&CloseWindow));
        vcx.run_until_parked();
        assert!(open(vcx), "the menu closed the panel over unsaved switches");
        // A change out: kept, with a beep.
        view.update(vcx, |v, _| {
            v.groups.defaults = None;
            v.groups.start(GroupAction::Edit, None);
        });
        for (i, key) in ["cmd-q", "cmd-w"].into_iter().enumerate() {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert!(open(vcx), "{key} closed the panel with a change out");
            assert_eq!(beeps(vcx), i as u32 + 1, "{key} did not beep");
        }
        // No switches left; a settings draft not saved holds the panel the
        // same way, and a settings save out keeps it with a beep.
        view.update(vcx, |v, _| v.groups.end_change());
        unsaved_settings(&view, vcx);
        for key in ["cmd-q", "cmd-w"] {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert!(open(vcx), "{key} closed the panel over unsaved settings");
        }
        view.update(vcx, |v, _| {
            assert!(
                v.settings
                    .start_save(super::settings::Page::Authentication, None)
                    .is_some()
            );
        });
        for (i, key) in ["cmd-q", "cmd-w"].into_iter().enumerate() {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert!(open(vcx), "{key} closed the panel with a settings save out");
            assert_eq!(beeps(vcx), i as u32 + 3, "{key} did not beep");
        }
        // Nothing to lose: ⌘Q closes the panel (then quits).
        view.update(vcx, |v, _| {
            v.settings = super::settings::SettingsState::new("a".into());
        });
        vcx.simulate_keystrokes("cmd-q");
        vcx.run_until_parked();
        assert!(!open(vcx), "⌘Q left the panel open");
    }

    /// Access reads each time the tab is entered (what it shows may have
    /// changed meanwhile, a new parent say), and never while it is hidden.
    #[gpui_kit::test]
    fn access_reads_on_each_entry_and_never_while_hidden(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::admin::groups::tests::{group, showing};
        use conduit_protocol::methods::AdminGroupsAccess;

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        let reads = || daemon.calls::<AdminGroupsAccess>().len();
        view.update(vcx, |v, cx| {
            v.groups = showing(vec![group("g", None)], "g");
            v.section = Section::Groups;
            v.enter_tab(GroupTab::Access, cx);
        });
        vcx.run_until_parked();
        assert_eq!(reads(), 1);
        view.update(vcx, |v, cx| v.enter_tab(GroupTab::General, cx));
        view.update(vcx, |v, cx| v.enter_tab(GroupTab::Access, cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 2, "entering Access again didn't read");
        // A Groups refresh with Access hidden doesn't read the preview.
        view.update(vcx, |v, cx| {
            v.enter_tab(GroupTab::Members, cx);
            v.refresh_section(Section::Groups, cx);
        });
        vcx.run_until_parked();
        assert_eq!(reads(), 2, "a refresh read Access while hidden");
        // Shown, it does.
        view.update(vcx, |v, cx| {
            v.group_tab = GroupTab::Access;
            v.refresh_section(Section::Groups, cx);
        });
        vcx.run_until_parked();
        assert_eq!(reads(), 3);
    }

    /// A read refused because the session ended starts no other by itself:
    /// the next goes out when the tab is entered again (or Try Again).
    #[gpui_kit::test]
    fn a_refused_access_read_waits_for_the_tab_to_be_entered_again(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::views::admin::groups::tests::{group, showing};
        use conduit_protocol::{ErrorCode, methods::AdminGroupsAccess};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        // Refused 20 times, then answered: a loop shows as a count, not a
        // test that never settles.
        let refused = std::sync::atomic::AtomicUsize::new(0);
        daemon.on::<AdminGroupsAccess>(move |p| {
            if refused.fetch_add(1, std::sync::atomic::Ordering::SeqCst) < 20 {
                return Err(conduit_daemon::RpcError::new(ErrorCode::SessionExpired));
            }
            Ok(serde_json::json!({"accountId": p["accountId"], "groupId": p["groupId"]}))
        });
        let reads = || daemon.calls::<AdminGroupsAccess>().len();
        view.update(vcx, |v, cx| {
            v.groups = showing(vec![group("g", None)], "g");
            v.section = Section::Groups;
            v.enter_tab(GroupTab::Access, cx);
        });
        for _ in 0..3 {
            vcx.run_until_parked();
        }
        assert_eq!(reads(), 1, "a refused read started another");
        view.update(vcx, |v, cx| {
            v.enter_tab(GroupTab::General, cx);
            v.enter_tab(GroupTab::Access, cx);
        });
        for _ in 0..3 {
            vcx.run_until_parked();
        }
        assert_eq!(reads(), 2);
        // A read out when Users is shown, refused there: nothing more while
        // Users is shown; back on Groups › Access, one read.
        let held = daemon.hold::<AdminGroupsAccess>();
        view.update(vcx, |v, cx| {
            // The server offers Groups (the fake session says nothing).
            v.groups_offered = true;
            v.enter_tab(GroupTab::General, cx);
            v.enter_tab(GroupTab::Access, cx);
            v.show_section(Section::Users, cx);
        });
        vcx.run_until_parked();
        assert_eq!(reads(), 3);
        drop(held);
        for _ in 0..3 {
            vcx.run_until_parked();
        }
        assert_eq!(reads(), 3, "a read started while Users was shown");
        view.update(vcx, |v, cx| v.show_section(Section::Groups, cx));
        for _ in 0..3 {
            vcx.run_until_parked();
        }
        assert_eq!(reads(), 4, "back on Access, one read");
    }

    /// A preview still being read when the import goes (here, with the
    /// whole window): its rows, once read, are dropped at once.
    #[gpui_kit::test]
    fn a_preview_answered_after_its_import_went_is_dropped_at_once(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_protocol::methods::{AdminImportCancel, AdminImportPreview as Preview};
        use conduit_protocol::{AdminImportKind, AdminImportPreview};

        let (daemon, view, handle, _, vcx) = admin_in_front(cx, false);
        daemon.returns::<Preview>(AdminImportPreview {
            account_id: "a".into(),
            import_id: "i9".into(),
            kind: AdminImportKind::Users,
            group_id: None,
            rows: vec![],
            failure: None,
        });
        let held = daemon.hold::<Preview>();
        view.update(vcx, |v, cx| {
            v.import = Some(import::ImportState::new(
                "a".into(),
                AdminImportKind::Users,
                None,
            ));
            v.read_import("/tmp/people.csv".into(), cx);
        });
        vcx.run_until_parked();
        // Closed while the file is read: nothing to ask, nothing to cancel yet.
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        assert!(!panel_open(handle, vcx));
        assert!(daemon.calls::<AdminImportCancel>().is_empty());
        // The answer comes: its rows are dropped.
        drop(held);
        vcx.run_until_parked();
        let cancels = daemon.calls::<AdminImportCancel>();
        assert_eq!(cancels.len(), 1, "the late preview's rows stayed held");
        assert_eq!(cancels[0]["importId"], "i9");
    }

    /// A read the daemon doesn't answer is said as not read, holds nothing,
    /// and a refused file is said as refused: each its own sentence.
    #[gpui_kit::test]
    fn a_preview_with_no_answer_says_so_and_leaves_nothing_held(cx: &mut gpui_kit::TestAppContext) {
        use conduit_daemon::RpcError;
        use conduit_protocol::ErrorCode;
        use conduit_protocol::methods::{AdminImportCancel, AdminImportPreview as Preview};
        use conduit_protocol::{AdminImportFailure, AdminImportKind, AdminImportPreview};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        // The call gave up: the daemon may still be reading, so whatever
        // the window holds or reads there is cancelled (no import id).
        daemon.once::<Preview>(Err(RpcError::new(ErrorCode::Timeout)));
        daemon.returns::<Preview>(AdminImportPreview {
            account_id: "a".into(),
            import_id: String::new(),
            kind: AdminImportKind::Users,
            group_id: None,
            rows: vec![],
            failure: Some(AdminImportFailure::TooLarge),
        });
        view.update(vcx, |v, cx| {
            v.import = Some(import::ImportState::new(
                "a".into(),
                AdminImportKind::Users,
                None,
            ));
            v.read_import("/tmp/people.csv".into(), cx);
        });
        vcx.run_until_parked();
        view.update(vcx, |v, _| {
            let import = v.import.as_ref().unwrap();
            assert!(!import.reading() && import.not_read && import.preview.is_none());
        });
        let cancels = daemon.calls::<AdminImportCancel>();
        assert_eq!(cancels.len(), 1, "a preview that gave up cancelled nothing");
        assert_eq!(cancels[0]["importId"], "");
        // The daemon's own refusal is an answer: nothing to cancel.
        daemon.once::<Preview>(Err(RpcError::new(ErrorCode::NotFound)));
        view.update(vcx, |v, cx| v.read_import("/tmp/people.csv".into(), cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<AdminImportCancel>().len(), 1);
        view.update(vcx, |v, cx| v.read_import("/tmp/people.csv".into(), cx));
        vcx.run_until_parked();
        view.update(vcx, |v, _| {
            let import = v.import.as_ref().unwrap();
            assert!(!import.not_read);
            assert_eq!(
                import.preview.as_ref().and_then(|p| p.failure),
                Some(AdminImportFailure::TooLarge)
            );
        });
        assert_eq!(daemon.calls::<AdminImportCancel>().len(), 1);
    }

    /// Import Users… ends the people's drafts and empties their fields (the
    /// password typed for Add User included), so none comes back after it.
    #[gpui_kit::test]
    fn opening_an_import_ends_the_add_user_draft_and_empties_its_fields(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_protocol::AdminImportKind;

        let (_daemon, view, _, _, vcx) = admin_in_front(cx, false);
        vcx.update(|window, cx| {
            view.update(cx, |v, cx| {
                v.begin_add(window, cx);
                for (input, text) in [
                    (&v.add_name, "Nell Brightwater"),
                    (&v.add_email, "nell@example.test"),
                    (&v.add_password, "tide-lamp-0401"),
                ] {
                    set(input, text, window, cx);
                }
                v.open_import(AdminImportKind::Users, None, window, cx);
            })
        });
        vcx.run_until_parked();
        view.update(vcx, |v, cx| {
            assert!(v.import.is_some());
            assert!(
                v.users.adding.is_none(),
                "the draft outlived the import's opening"
            );
            for input in [&v.add_name, &v.add_email, &v.add_password] {
                assert!(input.read(cx).value().is_empty(), "a field kept its text");
            }
        });
    }

    /// Groups no longer offered: a members import ends as a closed one
    /// does, its rows dropped in the daemon.
    #[gpui_kit::test]
    fn groups_going_ends_a_members_import(cx: &mut gpui_kit::TestAppContext) {
        use conduit_protocol::methods::AdminImportCancel;
        use conduit_protocol::{AdminImportKind, AdminImportPreview, AdminImportRow, Capabilities};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        let session = view.read_with(vcx, |v, _| v.stores.session.clone());
        let offer = |groups: bool, vcx: &mut gpui_kit::VisualTestContext| {
            session.update(vcx, |s, cx| {
                s.system_capabilities = Some(Capabilities {
                    admin_panel: true,
                    admin_groups: groups,
                    ..Default::default()
                });
                cx.notify();
            });
            vcx.run_until_parked();
        };
        // Something may have reached the server: a row added, one not
        // known, or one out when Groups went.
        for (n, case) in ["added", "not known", "out"].into_iter().enumerate() {
            offer(true, vcx);
            view.update(vcx, |v, _| {
                let mut s = import::ImportState::new(
                    "a".into(),
                    AdminImportKind::Members,
                    Some("g1".into()),
                );
                s.preview_request(1, "/tmp/members.csv".into());
                s.adopt_preview(
                    1,
                    AdminImportPreview {
                        account_id: "a".into(),
                        import_id: "i7".into(),
                        kind: AdminImportKind::Members,
                        group_id: Some("g1".into()),
                        rows: vec![AdminImportRow {
                            line: 2,
                            name: "Linden Marsh".into(),
                            email: "linden@example.test".into(),
                            role: None,
                            has_password: false,
                            problem: None,
                        }],
                        failure: None,
                    },
                );
                match case {
                    "added" => {
                        s.outcomes.insert(2, import::RowOutcome::Added);
                    }
                    "not known" => {
                        s.outcomes.insert(2, import::RowOutcome::NotKnown);
                    }
                    _ => {
                        let asked = s.import_of(false).unwrap();
                        s.start(&asked, false);
                        s.next_request(5);
                    }
                }
                v.import = Some(s);
                v.section = Section::Groups;
                v.fresh = Freshness::default();
            });
            offer(false, vcx);
            assert!(view.read_with(vcx, |v, _| v.import.is_none()), "{case}");
            // The group is read again when Groups is next shown.
            assert!(
                view.update(vcx, |v, _| v.fresh.take_behind(Section::Groups)),
                "{case}: Groups not behind"
            );
            let cancels = daemon.calls::<AdminImportCancel>();
            assert_eq!(cancels.len(), n + 1, "{case}");
            assert_eq!(cancels[n]["importId"], "i7");
        }
    }

    /// Someone added: the section the import was made in reads again, and
    /// the other is behind (a members import changes people's groups; a
    /// users import, Add Members' people).
    #[gpui_kit::test]
    fn an_import_that_added_someone_leaves_the_other_section_behind(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_protocol::AdminImportKind;

        let (_daemon, view, _, _, vcx) = admin_in_front(cx, false);
        for (kind, shown, other) in [
            (AdminImportKind::Members, Section::Groups, Section::Users),
            (AdminImportKind::Users, Section::Users, Section::Groups),
        ] {
            view.update(vcx, |v, cx| {
                v.fresh = Freshness::default();
                v.section = shown;
                let mut s = import::ImportState::new("a".into(), kind, None);
                s.outcomes.insert(2, import::RowOutcome::Added);
                v.import = Some(s);
                v.import_ended(cx);
                assert!(
                    v.fresh.take_behind(other),
                    "{kind:?}: the other section isn't behind"
                );
                assert!(!v.fresh.take_behind(shown));
            });
        }
    }

    /// Check Again answered no such import (the daemon's session for the
    /// window ended, or it restarted): the pane says so and offers nothing
    /// of it; a click sends nothing more. An answer that never came keeps
    /// Check Again offered.
    #[gpui_kit::test]
    fn an_import_the_daemon_no_longer_holds_is_said_and_offers_nothing(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_daemon::RpcError;
        use conduit_protocol::methods::AdminImportCheck;
        use conduit_protocol::{AdminImportKind, AdminImportPreview, AdminImportRow, ErrorCode};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        view.update(vcx, |v, _| {
            let mut s = import::ImportState::new("a".into(), AdminImportKind::Users, None);
            s.preview_request(1, "/tmp/people.csv".into());
            s.adopt_preview(
                1,
                AdminImportPreview {
                    account_id: "a".into(),
                    import_id: "i5".into(),
                    kind: AdminImportKind::Users,
                    group_id: None,
                    rows: vec![AdminImportRow {
                        line: 2,
                        name: "Nell Brightwater".into(),
                        email: "nell@example.test".into(),
                        role: None,
                        has_password: true,
                        problem: None,
                    }],
                    failure: None,
                },
            );
            let asked = s.import_of(false).unwrap();
            s.start(&asked, false);
            s.next_request(2);
            // The connection dropped: no answer.
            s.call_failed(2);
            assert!(s.check_of(false));
            v.import = Some(s);
        });
        let check = |vcx: &mut gpui_kit::VisualTestContext| {
            view.update(vcx, |v, cx| v.check_import_again(cx));
            vcx.run_until_parked();
        };
        daemon.once::<AdminImportCheck>(Err(RpcError::new(ErrorCode::ServerError)));
        check(vcx);
        view.read_with(vcx, |v, _| {
            let import = v.import.as_ref().unwrap();
            assert!(
                !import.gone && import.check_of(false),
                "no answer ended the import"
            );
        });
        let lists = daemon
            .calls::<conduit_protocol::methods::AdminUsersList>()
            .len();
        daemon.once::<AdminImportCheck>(Err(RpcError::new(ErrorCode::NotFound)));
        check(vcx);
        // A row not known may be a person made: Users, where the pane sends
        // the administrator to look, is read again.
        assert!(
            daemon
                .calls::<conduit_protocol::methods::AdminUsersList>()
                .len()
                > lists,
            "Users not read again after the import ended with a row not known"
        );
        view.read_with(vcx, |v, _| {
            let import = v.import.as_ref().unwrap();
            assert!(import.gone);
            assert!(!import.check_of(false) && import.import_of(false).is_none());
            assert_eq!(import.outcomes.get(&2), Some(&import::RowOutcome::NotKnown));
        });
        let calls = daemon.calls::<AdminImportCheck>().len();
        check(vcx);
        assert_eq!(
            daemon.calls::<AdminImportCheck>().len(),
            calls,
            "a click sent a check"
        );
        // Closing the pane over a row not known reads Users again too.
        let lists = daemon
            .calls::<conduit_protocol::methods::AdminUsersList>()
            .len();
        vcx.update(|window, cx| {
            view.update(cx, |v, cx| v.leaving_import(window, cx, |_, _, _| {}))
        });
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |v, _| v.import.is_none()));
        assert!(
            daemon
                .calls::<conduit_protocol::methods::AdminUsersList>()
                .len()
                > lists
        );
    }

    /// The settings draft and an import meet: one change at a time in the
    /// window (no import starts while a save is out on either settings
    /// page, no save on either while a row is out), and the window's close
    /// asks the import's question first, then the drafts' once, over both
    /// pages. Import Users… leaves the settings draft alone, and a page's
    /// not-known notice and Check Again outlive an import's run.
    #[gpui_kit::test]
    fn a_settings_draft_and_an_import_hold_each_other_and_close_asks_each_once(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        settings_drafts_and_an_import(cx, &["ENABLE_SIGNUP"]);
    }

    #[gpui_kit::test]
    fn a_general_settings_draft_and_an_import_hold_each_other_and_close_asks_each_once(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        settings_drafts_and_an_import(cx, &["ENABLE_NOTES"]);
    }

    #[gpui_kit::test]
    fn drafts_on_both_settings_pages_and_an_import_hold_each_other_and_close_asks_each_once(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        settings_drafts_and_an_import(cx, &["ENABLE_NOTES", "ENABLE_SIGNUP"]);
    }

    fn settings_drafts_and_an_import(cx: &mut gpui_kit::TestAppContext, on: &[&str]) {
        use super::settings::{Page, SettingsNotice, page_of};
        use conduit_protocol::methods::AdminImportCancel;
        use conduit_protocol::{AdminImportKind, AdminImportPreview, AdminImportRow};

        let (daemon, view, handle, _, vcx) = admin_in_front(cx, true);
        settings_drafts(&view, vcx, on);
        let pages: Vec<Page> = on.iter().map(|k| page_of(k)).collect();
        let drafted = || on.iter().map(|k| k.to_string()).collect::<Vec<_>>();
        // Import Users… ends the people's drafts, not the settings'.
        vcx.update(|window, cx| {
            view.update(cx, |v, cx| {
                v.open_import(AdminImportKind::Users, None, window, cx)
            })
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.import.is_some());
            assert_eq!(
                v.settings.changed(),
                drafted(),
                "Import Users… ended the settings"
            );
        });
        let import = || {
            let mut s = import::ImportState::new("a".into(), AdminImportKind::Users, None);
            s.preview_request(1, "/tmp/people.csv".into());
            let row = |line: i64| AdminImportRow {
                line,
                name: format!("Person {line}"),
                email: format!("person{line}@example.test"),
                role: None,
                has_password: true,
                problem: None,
            };
            s.adopt_preview(
                1,
                AdminImportPreview {
                    account_id: "a".into(),
                    import_id: "i8".into(),
                    kind: AdminImportKind::Users,
                    group_id: None,
                    rows: vec![row(2), row(3)],
                    failure: None,
                },
            );
            s
        };
        let questions = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.cx
                .update(|cx| cx.global::<crate::shell::sheet::HeldAnswers>().0.len())
        };
        let answer = |yes: bool, vcx: &mut gpui_kit::VisualTestContext| {
            let tx = vcx.cx.update(|cx| {
                cx.global_mut::<crate::shell::sheet::HeldAnswers>()
                    .0
                    .remove(0)
            });
            let _ = tx.send(yes);
            vcx.run_until_parked();
        };
        // A settings save out, on each page drafted: no import starts. The
        // save ends with no answer, so the page says its save isn't known.
        for page in &pages {
            view.update(vcx, |v, cx| {
                v.import = Some(import());
                assert!(v.settings.start_save(*page, None).is_some());
                cx.notify();
            });
            vcx.run_until_parked();
            view.update(vcx, |v, _| {
                let busy = v.import_window_busy();
                assert!(
                    v.import.as_ref().unwrap().import_of(busy).is_none(),
                    "an import over a {page:?} save"
                );
                v.settings.save_failed();
            });
        }
        // A row out: no save starts, on either page.
        view.update(vcx, |v, cx| {
            let i = v.import.as_mut().unwrap();
            let asked = i.import_of(false).unwrap();
            assert!(i.start(&asked, false));
            i.next_request(90);
            cx.notify();
        });
        vcx.run_until_parked();
        for page in [Page::General, Page::Authentication] {
            assert!(
                !view.read_with(vcx, |v, _| v.settings.save_offered(page)),
                "a {page:?} save over a row out"
            );
        }
        // The run may have written: each page still says its save isn't
        // known and offers Check Again (an import's row is no change to the
        // admin config, so it voids no check).
        view.update(vcx, |v, cx| v.import_ended(cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            for page in &pages {
                assert!(
                    matches!(
                        v.settings.notice_on(*page),
                        Some(SettingsNotice::NotKnown(_))
                    ),
                    "{page:?} lost its notice"
                );
                assert!(v.settings.check_offered(*page), "{page:?} lost Check Again");
            }
        });
        // The close: a row out only beeps.
        let before = beeps(vcx);
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        assert_eq!((questions(vcx), beeps(vcx)), (0, before + 1));
        // Rows unsent and settings unsaved: the import's question, then the
        // drafts'. Keeping the settings keeps the window.
        view.update(vcx, |v, _| v.import = Some(import()));
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        assert_eq!(questions(vcx), 1, "the import's question");
        answer(true, vcx);
        assert!(view.read_with(vcx, |v, _| v.import.is_none()));
        assert_eq!(daemon.calls::<AdminImportCancel>().len(), 1);
        assert_eq!(questions(vcx), 1, "the drafts' question");
        answer(false, vcx);
        assert!(panel_open(handle, vcx));
        assert_eq!(view.read_with(vcx, |v, _| v.settings.changed()), drafted());
        // Once more: only the drafts are left to ask about, once for both
        // pages; Discard drops every page's changes.
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        assert_eq!(questions(vcx), 1);
        answer(true, vcx);
        assert_eq!(questions(vcx), 0, "asked again for the other page");
        assert!(!panel_open(handle, vcx));
        assert!(!view.read_with(vcx, |v, _| v.settings.unsaved()));
    }

    /// A preview that times out after a newer one was asked sends no cancel:
    /// the newer preview already made it install nothing, and a cancel with
    /// no id would end the newer import.
    #[gpui_kit::test]
    fn an_older_preview_timing_out_leaves_the_newer_import_alone(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_daemon::RpcError;
        use conduit_protocol::methods::{AdminImportCancel, AdminImportPreview as Preview};
        use conduit_protocol::{AdminImportKind, AdminImportPreview, AdminImportRow, ErrorCode};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        // A: held, then answered as timed out.
        daemon.once::<Preview>(Err(RpcError::new(ErrorCode::Timeout)));
        daemon.returns::<Preview>(AdminImportPreview {
            account_id: "a".into(),
            import_id: "b1".into(),
            kind: AdminImportKind::Users,
            group_id: None,
            rows: vec![AdminImportRow {
                line: 2,
                name: "Nell Brightwater".into(),
                email: "nell@example.test".into(),
                role: None,
                has_password: true,
                problem: None,
            }],
            failure: None,
        });
        let held = daemon.hold_one::<Preview>(0);
        let fresh = || import::ImportState::new("a".into(), AdminImportKind::Users, None);
        view.update(vcx, |v, cx| {
            v.import = Some(fresh());
            v.read_import("/tmp/a.csv".into(), cx);
        });
        vcx.run_until_parked();
        // The pane closed and opened again; B read and answered.
        view.update(vcx, |v, cx| {
            v.import = Some(fresh());
            v.read_import("/tmp/b.csv".into(), cx);
        });
        vcx.run_until_parked();
        drop(held);
        vcx.run_until_parked();
        assert!(
            daemon.calls::<AdminImportCancel>().is_empty(),
            "A's timeout ended B"
        );
        view.read_with(vcx, |v, _| {
            let import = v.import.as_ref().unwrap();
            assert!(import.import_of(false).is_some() && !import.gone);
        });
    }

    /// Each row state says only what its answer said: a refusal only for a
    /// refused row; a row Check Again found missing, or one whose lookup
    /// couldn't be made, says that instead.
    #[gpui_kit::test]
    fn a_row_says_a_refusal_only_when_the_server_refused(cx: &mut gpui_kit::TestAppContext) {
        use conduit_protocol::{AdminImportKind, AdminRefusal};
        use import::RowOutcome;

        let (_daemon, _view, _, _, vcx) = admin_in_front(cx, false);
        let l = vcx.update(|_, cx| cx.l10n().clone());
        let import = import::ImportState::new("a".into(), AdminImportKind::Users, None);
        let state = |o: RowOutcome| import_view::row_state(None, Some(o), false, &import, &l);
        let rows = [
            (
                RowOutcome::Retry(None),
                l.desktop_admin_import_not_found_when_checked(),
            ),
            (
                RowOutcome::Retry(Some(AdminRefusal::NotSent)),
                l.desktop_admin_import_not_added(&l.desktop_admin_import_nothing_sent()),
            ),
            (
                RowOutcome::NotAdded(None),
                l.desktop_admin_import_not_added(&l.desktop_admin_change_refused()),
            ),
            (
                RowOutcome::NotAdded(Some(AdminRefusal::EmailTaken)),
                l.desktop_admin_import_not_added(&l.desktop_admin_email_taken()),
            ),
        ];
        for (outcome, said) in rows {
            assert_eq!(state(outcome), said, "{outcome:?}");
        }
        // The rows after a group that went stay not sent; the pane says
        // once why (no refusal on each).
        let mut ended = import::ImportState::new("a".into(), AdminImportKind::Members, None);
        ended.gone = true;
        ended.group_gone = true;
        assert_eq!(
            import_view::row_state(None, None, false, &ended, &l),
            l.desktop_admin_import_not_sent()
        );
    }

    /// An open import holds the window's ways out: while a row is out, ⌘W
    /// and ⌘Q only beep; with rows unsent they ask, No keeps the import,
    /// and Discard drops the daemon's rows and lets the close go on.
    #[gpui_kit::test]
    fn an_open_import_holds_the_windows_close_and_quit(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::admin::import::ImportState;
        use conduit_protocol::methods::AdminImportCancel;
        use conduit_protocol::{AdminImportKind, AdminImportPreview, AdminImportRow};

        let (daemon, view, handle, _, vcx) = admin_in_front(cx, true);
        let import = |out: bool| {
            let mut s = ImportState::new("a".into(), AdminImportKind::Users, None);
            s.preview_request(1, "/tmp/people.csv".into());
            let row = |line: i64| AdminImportRow {
                line,
                name: format!("Person {line}"),
                email: format!("person{line}@example.test"),
                role: None,
                has_password: true,
                problem: None,
            };
            s.adopt_preview(
                1,
                AdminImportPreview {
                    account_id: "a".into(),
                    import_id: "i1".into(),
                    kind: AdminImportKind::Users,
                    group_id: None,
                    rows: vec![row(2), row(3)],
                    failure: None,
                },
            );
            if out {
                let asked = s.import_of(false).unwrap();
                s.start(&asked, false);
                s.next_request(2);
            }
            s
        };
        let questions = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.cx
                .update(|cx| cx.global::<crate::shell::sheet::HeldAnswers>().0.len())
        };
        let answer = |yes: bool, vcx: &mut gpui_kit::VisualTestContext| {
            let tx = vcx.cx.update(|cx| {
                cx.global_mut::<crate::shell::sheet::HeldAnswers>()
                    .0
                    .remove(0)
            });
            let _ = tx.send(yes);
            vcx.run_until_parked();
        };
        // The section already shown, clicked: nothing to leave.
        let click_shown = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|window, cx| {
                view.update(cx, |v, cx| v.choose_section(Section::Users, window, cx))
            });
            vcx.run_until_parked();
        };
        // A row out: refused, with a beep, asking nothing.
        view.update(vcx, |v, _| v.import = Some(import(true)));
        for (i, key) in ["cmd-w", "cmd-q"].into_iter().enumerate() {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert!(panel_open(handle, vcx), "{key} closed over a row out");
            assert_eq!(questions(vcx), 0, "{key} asked over a row out");
            assert_eq!(beeps(vcx), i as u32 + 1, "{key} did not beep");
        }
        click_shown(vcx);
        assert_eq!(beeps(vcx), 2, "a click on the shown section beeped");
        // Rows unsent: asked; No keeps the import.
        view.update(vcx, |v, _| v.import = Some(import(false)));
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        assert_eq!(questions(vcx), 1, "⌘W did not ask over rows unsent");
        answer(false, vcx);
        assert!(panel_open(handle, vcx));
        assert!(view.read_with(vcx, |v, _| v.import.is_some()));
        click_shown(vcx);
        assert_eq!(questions(vcx), 0, "a click on the shown section asked");
        assert!(view.read_with(vcx, |v, _| v.import.is_some()));
        // Discard: the daemon's rows dropped, then the window closes.
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        answer(true, vcx);
        assert!(!panel_open(handle, vcx), "Discard left the panel open");
        assert_eq!(daemon.calls::<AdminImportCancel>().len(), 1);
    }

    /// While the panel asks, Quit and ⌘W beep and ask nothing more; its
    /// Discard closes it and Quit starts over, so a sheet edited meanwhile
    /// is asked about too.
    #[gpui_kit::test]
    fn a_question_up_in_the_panel_holds_quit_and_its_discard_starts_quit_over(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        let (_daemon, view, handle, parent, vcx) = admin_in_front(cx, true);
        let questions = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.cx
                .update(|cx| cx.global::<crate::shell::sheet::HeldAnswers>().0.len())
        };
        unsaved_switches(&view, vcx);
        vcx.simulate_keystrokes("cmd-q");
        vcx.run_until_parked();
        assert_eq!(questions(vcx), 1, "⌘Q did not ask");
        // A Settings sheet edited while the question waits.
        let asks = Rc::new(std::cell::Cell::new(0));
        let counted = asks.clone();
        vcx.cx
            .update(|cx| {
                parent.update(cx, |_, window, cx| {
                    crate::views::sheet::open(window, 400., cx, move |_, _| Edited(counted))
                })
            })
            .unwrap()
            .expect("the sheet opens");
        vcx.run_until_parked();
        // Quit and ⌘W meanwhile: a beep each, and nothing asked.
        for (i, key) in ["cmd-q", "cmd-w"].into_iter().enumerate() {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert_eq!(questions(vcx), 1, "{key} asked the panel again");
            assert_eq!(asks.get(), 0, "{key} asked the sheet");
            assert_eq!(beeps(vcx), i as u32 + 1, "{key} did not beep");
        }
        // Discard.
        let answer = vcx.cx.update(|cx| {
            cx.global_mut::<crate::shell::sheet::HeldAnswers>()
                .0
                .remove(0)
        });
        let _ = answer.send(true);
        vcx.run_until_parked();
        assert!(!panel_open(handle, vcx), "Discard left the panel open");
        assert_eq!(asks.get(), 1, "Quit did not start over and ask the sheet");
    }

    /// A model list entered while a save is out (the Models page, of the
    /// other settings object, or a group's General tab) asks for the models
    /// config once the save ends: its entry ask was held back (no settings
    /// read starts during a save), and the save's answer brings only the
    /// object saved, so nothing else would ever ask.
    #[gpui_kit::test]
    fn a_model_list_entered_during_a_save_asks_when_it_ends(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::admin::settings::Page;
        use conduit_protocol::methods::{AdminSettingsGet, AdminSettingsSave};

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        // Groups' server: the settings pages are offered.
        view.update(vcx, |v, _| v.groups_offered = true);
        let models_reads = || {
            daemon
                .calls::<AdminSettingsGet>()
                .iter()
                .filter(|p| p["object"] == "models")
                .count()
        };
        // Each held save is answered with an error, so the draft stays for
        // the next row.
        settings_drafts(&view, vcx, &["ENABLE_NOTES"]);
        for (name, to) in [
            ("Models", Section::Models),
            ("Groups, on General", Section::Groups),
        ] {
            let before = models_reads();
            let held = daemon.hold::<AdminSettingsSave>();
            vcx.update(|window, cx| {
                view.update(cx, |v, cx| {
                    v.section = Section::General;
                    v.group_tab = GroupTab::General;
                    v.save_settings(Page::General, window, cx);
                    v.show_section(to, cx);
                })
            });
            vcx.run_until_parked();
            assert!(view.read_with(vcx, |v, _| v.settings.saving), "{name}");
            assert_eq!(
                models_reads(),
                before,
                "{name}: a settings read started during a save"
            );
            held.release();
            for _ in 0..3 {
                vcx.run_until_parked();
            }
            assert!(!view.read_with(vcx, |v, _| v.settings.saving), "{name}");
            assert_eq!(
                models_reads(),
                before + 1,
                "{name}, entered during the save, never asked"
            );
        }
    }

    /// The model lists offer and name only the models the Open WebUI
    /// server lists, read with the models config: never the app's own
    /// models of other backends (Direct, Hermes, agents). Every entry to a
    /// model list asks again, also when Models reads again after a change
    /// elsewhere and when a list was read (the server may have added a
    /// model); a stored id the server doesn't list is not available, and
    /// can be removed.
    #[gpui_kit::test]
    fn the_model_lists_offer_only_the_servers_models_asked_on_each_entry(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::views::admin::settings::Catalog;
        use conduit_protocol::methods::{AdminSettingsGet, ModelsList};
        use conduit_protocol::{
            AdminModelRef, AdminSetting, AdminSettingValue, AdminSettings, AdminSettingsObject,
        };

        let (daemon, view, _, _, vcx) = admin_in_front(cx, false);
        // Groups' server: Models and Groups are offered.
        view.update(vcx, |v, _| v.groups_offered = true);
        // The app's own list holds a Direct, a Hermes and an agent model.
        daemon.on::<ModelsList>(|_| {
            Ok(serde_json::json!({"models": [
                {"id": "model-lark", "name": "Lark"},
                {"id": "direct-kite", "name": "Kite"},
                {"id": "hermes-gull", "name": "Gull"},
                {"id": "agent-owl", "name": "Owl"},
            ]}))
        });
        let models_reads = || {
            daemon
                .calls::<AdminSettingsGet>()
                .iter()
                .filter(|p| p["object"] == "models")
                .count()
        };
        // Nothing answers the settings: the server's models are unread.
        type Entry = fn(&mut AdminWindow, &mut Context<AdminWindow>);
        let entries: [(&str, Entry); 4] = [
            ("Models", |v, cx| {
                v.section = Section::Users;
                v.show_section(Section::Models, cx);
            }),
            ("Models after a change elsewhere", |v, cx| {
                v.section = Section::Users;
                v.ended_in(Section::Users);
                v.show_section(Section::Models, cx);
            }),
            ("Groups, on General", |v, cx| {
                v.section = Section::Users;
                v.group_tab = GroupTab::General;
                v.show_section(Section::Groups, cx);
            }),
            ("the General tab", |v, cx| {
                v.enter_tab(GroupTab::General, cx)
            }),
        ];
        for (name, entry) in entries {
            let before = models_reads();
            view.update(vcx, entry);
            vcx.run_until_parked();
            assert_eq!(models_reads(), before + 1, "{name} didn't ask");
            assert!(
                view.read_with(vcx, |v, _| v.settings.catalog() == Catalog::Unread),
                "{name}"
            );
        }
        // Answered: Default Models holds an id only the app lists.
        let answer = |server: &'static [(&'static str, &'static str)]| {
            move |p: &serde_json::Value| {
                Ok(serde_json::to_value(AdminSettings {
                    account_id: p["accountId"].as_str().unwrap_or_default().into(),
                    object: AdminSettingsObject::Models,
                    settings: vec![AdminSetting {
                        key: "DEFAULT_MODELS".into(),
                        value: AdminSettingValue {
                            flag: None,
                            text: None,
                            ids: Some(vec!["model-lark".into(), "direct-kite".into()]),
                        },
                        asks_when: None,
                    }],
                    groups: vec![],
                    groups_unread: false,
                    server_models: server
                        .iter()
                        .map(|(id, name)| AdminModelRef {
                            id: id.to_string(),
                            name: name.to_string(),
                        })
                        .collect(),
                    server_models_unread: false,
                    failure: None,
                })
                .unwrap())
            }
        };
        daemon.on::<AdminSettingsGet>(answer(&[("model-lark", "Lark")]));
        view.update(vcx, |v, cx| v.enter_tab(GroupTab::General, cx));
        vcx.run_until_parked();
        view.update(vcx, |v, cx| {
            let l = cx.l10n().clone();
            let catalog = v.settings.catalog();
            assert_eq!(
                model_list_view::addable(&[], catalog),
                [("model-lark".to_string(), "Lark".to_string())]
            );
            assert_eq!(
                model_list_view::model_label("model-lark", catalog, &l),
                "Lark"
            );
            assert_eq!(
                model_list_view::model_label("direct-kite", catalog, &l),
                l.desktop_admin_model_not_available("direct-kite")
            );
            assert!(v.settings.remove_id("DEFAULT_MODELS", "direct-kite"));
            assert_eq!(v.settings.ids("DEFAULT_MODELS"), ["model-lark"]);
        });
        // A model the server added since: offered on the next entry.
        daemon.on::<AdminSettingsGet>(answer(&[("model-lark", "Lark"), ("model-heron", "Heron")]));
        let before = models_reads();
        view.update(vcx, |v, cx| v.enter_tab(GroupTab::General, cx));
        vcx.run_until_parked();
        assert_eq!(
            models_reads(),
            before + 1,
            "not asked again with a list read"
        );
        view.read_with(vcx, |v, _| {
            assert_eq!(
                model_list_view::addable(&["model-lark".into()], v.settings.catalog()),
                [("model-heron".to_string(), "Heron".to_string())]
            );
        });
    }

    /// An unsaved settings draft asks on ⌘W and ⌘Q with the panel in front:
    /// Cancel keeps the draft and the panel, Discard closes it.
    #[gpui_kit::test]
    fn an_unsaved_settings_draft_asks_on_close_window_and_quit(cx: &mut gpui_kit::TestAppContext) {
        let (_daemon, view, handle, _, vcx) = admin_in_front(cx, true);
        let answer = |vcx: &mut gpui_kit::VisualTestContext, yes: bool| {
            let held = vcx.cx.update(|cx| {
                let held = &mut cx.global_mut::<crate::shell::sheet::HeldAnswers>().0;
                assert_eq!(held.len(), 1, "no question, or more than one");
                held.remove(0)
            });
            let _ = held.send(yes);
            vcx.run_until_parked();
        };
        unsaved_settings(&view, vcx);
        vcx.simulate_keystrokes("cmd-w");
        vcx.run_until_parked();
        answer(vcx, false);
        assert!(panel_open(handle, vcx), "Cancel closed the panel");
        assert!(
            view.read_with(vcx, |v, _| v.settings.unsaved()),
            "Cancel dropped the draft"
        );
        vcx.simulate_keystrokes("cmd-q");
        vcx.run_until_parked();
        answer(vcx, true);
        assert!(!panel_open(handle, vcx), "Discard left the panel open");
    }

    use crate::stores::accounts::AccountsStore;
    use crate::stores::accounts::tests::{account, list};
    use conduit_protocol::PrimaryAccount;

    fn store(l: Option<conduit_protocol::AccountList>) -> AccountsStore {
        let mut s = AccountsStore::new(crate::stores::rpc::fake::FakeDaemon::new().rpc());
        s.list = l;
        s
    }

    #[test]
    fn a_change_that_ended_makes_every_older_read_stale_in_every_section() {
        use Section::{Authentication, General, Groups, Models, Users};
        // (changes ended, each with where it was made and what was on
        // screen then; section shown next) → read now at the end, read
        // again when shown
        type Ended = (Section, Section);
        let rows: [(&[Ended], Section, bool, bool); 16] = [
            (&[], Users, false, false),
            (&[(Groups, Groups)], Users, false, true),
            (&[(Groups, Groups)], Groups, false, false),
            (&[(Users, Users)], Groups, false, true),
            // Made in Groups, ended with Users on screen: Users reads at
            // once, and isn't behind afterwards.
            (&[(Groups, Users)], Users, true, false),
            (&[(Users, Groups)], Groups, true, false),
            // Settings › Authentication is a section like the others: a
            // group deleted elsewhere may have been the default group.
            (&[(Groups, Groups)], Authentication, false, true),
            (&[(Authentication, Authentication)], Users, false, true),
            (&[(Authentication, Users)], Users, true, false),
            (&[(Users, Groups)], Authentication, true, true),
            // Both settings pages show one read: a save made on General
            // ended with Authentication on screen brings that read itself,
            // and a change elsewhere puts both behind.
            (&[(General, Authentication)], Authentication, false, false),
            (&[(Groups, Groups)], General, false, true),
            (&[(Users, General)], Authentication, true, false),
            // Models reads its own object: a settings save on General
            // leaves it behind, and one on Models leaves General behind.
            (&[(General, General)], Models, false, true),
            (&[(Models, Models)], General, false, true),
            (&[(Models, Models)], Models, false, false),
        ];
        for (ended, shown, now, again) in rows {
            let mut f = Freshness::default();
            let mut read_now = false;
            for (made_in, on_screen) in ended {
                read_now |= f.change_ended(*made_in, *on_screen);
            }
            assert_eq!(read_now, now, "{ended:?} then {shown:?}: now");
            assert_eq!(f.take_behind(shown), again, "{ended:?} then {shown:?}");
            assert!(!f.take_behind(shown), "read once: {ended:?} {shown:?}");
        }
        // Reads dropped while hidden (the admin role came back): read again
        // when shown.
        let mut f = Freshness::default();
        f.mark_behind(Groups);
        assert!(f.take_behind(Groups) && !f.take_behind(Users));
    }

    #[test]
    fn groups_and_settings_are_offered_only_while_the_server_is_not_known_to_be_too_old() {
        use Section::{Authentication, General, Groups, Models, Users};
        // (groups offered, asked for) → shown, the tabs
        let rows = [
            (true, Groups, Groups, 5),
            (true, Users, Users, 5),
            (true, General, General, 5),
            (true, Authentication, Authentication, 5),
            (true, Models, Models, 5),
            (false, Groups, Users, 1),
            (false, Users, Users, 1),
            (false, General, Users, 1),
            (false, Authentication, Users, 1),
            (false, Models, Users, 1),
        ];
        for (offered, asked, shown, tabs) in rows {
            assert_eq!(shown_section(asked, offered), shown, "{offered} {asked:?}");
            assert_eq!(sections(offered).len(), tabs, "{offered}");
        }
    }

    #[test]
    fn a_known_switch_away_from_the_window_account_closes_it() {
        let mine = || {
            list(vec![
                account("a", "Avery", true, true),
                account("b", "Blake", false, true),
            ])
        };
        // Still the window's account.
        assert!(!left_account("a", &store(Some(mine()))));
        // Another Open WebUI account.
        let mut other = mine();
        other.active_account_id = Some("b".into());
        assert!(left_account("a", &store(Some(other))));
        // A LibreChat account takes the chats: the Open WebUI account is
        // parked, the list names no active one.
        let mut libre = mine();
        libre.primary = PrimaryAccount::LibreChat;
        libre.active_account_id = None;
        libre.active_libre_chat_account_id = Some("librechat:c".into());
        assert!(left_account("a", &store(Some(libre))));
        // No Open WebUI account in charge any more (Direct only, removed).
        let mut none = mine();
        none.active_account_id = None;
        assert!(left_account("a", &store(Some(none))));
    }

    #[test]
    fn a_list_not_loaded_yet_or_reset_by_a_reconnect_keeps_the_window() {
        assert!(!left_account("a", &store(None)));
        let mut s = store(Some(list(vec![account("a", "Avery", true, true)])));
        s.list = None; // AccountsStore::reset on a new daemon session
        assert!(!left_account("a", &s));
    }

    #[test]
    fn a_role_the_app_does_not_know_is_written_as_the_server_stores_it() {
        let l = L10n::new("en");
        assert_eq!(role_label("superuser", &l), "superuser");
    }
}

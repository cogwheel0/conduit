//! The Admin Panel: its own window, offered to an admin of the Open WebUI
//! account in use (`Capabilities.admin_panel`). A sidebar (Users, for now)
//! with the account and its server at its foot; the Users pane is a table
//! of the server's people, a page at a time, with the selected person in
//! an inspector beside it.
//!
//! The window belongs to the account it was opened for: every call names
//! it, and the window closes when another account takes over or the
//! session ends. What it holds apart from drawing is in [`state`].

pub mod state;

use std::rc::Rc;

use chrono::Local;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::ConduitTheme;
use conduit_components::views::focus::control_focus_handle;
use conduit_components::views::kit::Button;
use conduit_components::views::table::{
    self, Column, Pager, RowContent, last_page, page_range, row_step,
};
use conduit_components::window::{TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region};
use conduit_protocol::{
    AdminReadFailure, AdminUserDetail, AdminUserPage, AdminUserRef, AdminUserRow, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, Entity, FocusHandle, FontWeight, KeyDownEvent, Role,
    SharedString, Subscription, Task, Window, div, px,
};

use self::state::{Listing, Notice, UsersState};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::session::Route;
use crate::views::dates;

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

pub struct AdminWindow {
    stores: Stores,
    users: UsersState,
    search: Entity<InputState>,
    focus: FocusHandle,
    table_focus: FocusHandle,
    /// The capability as last seen.
    offered: bool,
    _subscriptions: Vec<Subscription>,
    _list: Option<Task<()>>,
    _detail: Option<Task<()>>,
    _change: Option<Task<()>>,
    /// The rows' scroll, so a row the keys select is brought into view.
    rows_scroll: gpui_kit::ScrollHandle,
}

impl AdminWindow {
    /// The window for `account_id`, the Open WebUI account in use.
    pub fn new(
        stores: Stores,
        account_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let search =
            cx.new(|cx| InputState::new(window, cx).placeholder(cx.l10n().desktop_search()));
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
                if offered != this.offered {
                    this.offered = offered;
                    let request = this.users.admin_back();
                    this.read_list(cx);
                    this.read_detail(request, cx);
                }
            },
        ));
        let offered = stores.session.read(cx).capabilities().admin_panel;
        let focus = cx.focus_handle();
        let table_focus = cx.focus_handle().tab_stop(true);
        window.focus(&table_focus, cx);
        let mut this = Self {
            stores,
            users: UsersState::new(account_id),
            search,
            focus,
            table_focus,
            offered,
            _subscriptions: subscriptions,
            _list: None,
            _detail: None,
            _change: None,
            rows_scroll: gpui_kit::ScrollHandle::new(),
        };
        this.read_list(cx);
        this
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

    fn select_index(&mut self, index: usize, cx: &mut Context<Self>) {
        let request = self.users.select_index(index);
        self.read_detail(request, cx);
        cx.notify();
    }

    /// Approve, for the person the inspector shows now; its button is held
    /// until the change's read-back lands. Never retried.
    fn approve(&mut self, cx: &mut Context<Self>) {
        let Some(change) = self.users.approve_request() else {
            return;
        };
        let call = self.rpc(cx).call::<methods::AdminUsersSetRole>(&change);
        let call = cx.background_spawn(call);
        self._change = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(result) => {
                        if this.users.adopt_change(result) {
                            this.users.take_gone();
                            this.users.take_refresh();
                            this.read_list(cx);
                        }
                    }
                    Err(e) => {
                        log::warn!("admin.users.setRole: {}", e.code.as_str());
                        let request = this.users.approve_failed();
                        this.read_detail(request, cx);
                        if this.users.take_refresh() {
                            this.read_list(cx);
                        }
                    }
                }
                cx.notify();
            });
        }));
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
            if self.users.shows_approve() {
                let h = control_focus_handle(&ElementId::Name("admin-approve".into()), window, cx);
                window.focus(&h, cx);
                return true;
            }
            return false;
        }
        let len = self.users.rows().len();
        match row_step(key, self.users.selected_index(), len) {
            Some(i) => {
                self.select_index(i, cx);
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
        let t = cx.conduit().clone();
        let r = t.roles;
        if window.focused(cx).is_none() {
            window.focus(&self.table_focus, cx);
        }
        let server = self.server(cx);
        let content = if self.users.not_admin {
            message_pane(l.desktop_admin_not_admin(&server), None, &t).into_any_element()
        } else {
            // The space under the toolbar, and no more: the table scrolls
            // inside it and the pager stays in view.
            div()
                .flex_1()
                .min_w_0()
                .min_h_0()
                .flex()
                .child(self.users_pane(&server, window, cx))
                .child(self.inspector(&server, cx))
                .into_any_element()
        };
        div()
            .id("admin-root")
            .role(Role::Group)
            .aria_label(SharedString::from(l.desktop_admin_panel()))
            .key_context("ConduitAdmin")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .font_family(conduit_components::theme::ui_font())
            .text_color(r.text)
            .bg(conduit_components::views::kit::grouped_tones(&t).0)
            .child(self.sidebar(&t, &l, cx))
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
                                l.desktop_admin_users(),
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
    fn sidebar(&self, t: &ConduitTheme, l: &L10n, cx: &App) -> impl IntoElement {
        let r = t.roles;
        let m = t.metrics;
        let account = crate::views::sidebar::footer_account(&self.stores, cx);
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
                div()
                    .id("admin-sections")
                    .role(Role::TabList)
                    .aria_label(SharedString::from(l.desktop_admin_panel()))
                    .px(px(10.))
                    .flex_1()
                    .child(
                        div()
                            .id("admin-section-users")
                            .role(Role::Tab)
                            .aria_label(SharedString::from(l.desktop_admin_users()))
                            .aria_selected(true)
                            .aria_position_in_set(1)
                            .aria_size_of_set(1)
                            .h(px(m.row_height + 2.))
                            .px(px(8.))
                            .flex()
                            .items_center()
                            .gap(px(9.))
                            .rounded(t.row_radius())
                            .bg(conduit_components::views::focus::selection_fill(t, false))
                            .child(conduit_components::assets::icon(
                                conduit_components::assets::IconName::Users,
                                15.,
                                r.selected_icon,
                            ))
                            .child(
                                div()
                                    .text_size(px(m.control))
                                    .text_color(r.sidebar_text)
                                    .child(l.desktop_admin_users()),
                            ),
                    ),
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
                v.select_index(i, cx);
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
            .child(crate::views::chat::composer_panels::search_field(
                &self.search,
                l.desktop_search(),
                &t,
            ))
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

    fn inspector(&mut self, server: &str, cx: &mut Context<Self>) -> AnyElement {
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
            // Many groups, or a short window, never hide Approve: the details
            // scroll, with the change's notice right under the button.
            .min_h_0()
            .overflow_y_scroll()
            .px(px(16.))
            .py(px(4.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .border_l_1()
            .border_color(r.divider);
        let Some(shown) = self.users.shown.clone() else {
            return frame.into_any_element();
        };
        let notice = shown.notice.map(|n| match n {
            Notice::OutcomeUnknown => l.desktop_account_change_outcome_unknown(),
            Notice::Unverified => l.desktop_account_change_unverified(),
            Notice::Refused => l.desktop_admin_change_refused(),
        });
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
        let view = cx.entity().downgrade();
        frame
            .aria_label(SharedString::from(user.name.clone()))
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
            ))
            .child(field(
                l.desktop_admin_column_role(),
                role_label(&user.role, &l),
                &t,
            ))
            .child(field(l.desktop_admin_column_last_active(), active, &t))
            .child(field(
                l.desktop_admin_column_created(),
                created(user.created_at, &l),
                &t,
            ))
            .child(groups)
            .when(self.users.shows_approve(), |d| {
                d.child(
                    Button::new("admin-approve", l.desktop_admin_approve())
                        .primary()
                        .disabled(!self.users.can_approve())
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| v.approve(cx));
                        })),
                )
            })
            .when_some(notice, |d, n| d.child(note("admin-notice", n, &t)))
            .into_any_element()
    }
}

fn r_content(t: &ConduitTheme) -> gpui_kit::Hsla {
    conduit_components::views::kit::grouped_tones(t).1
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

    use crate::stores::accounts::AccountsStore;
    use crate::stores::accounts::tests::{account, list};
    use conduit_protocol::PrimaryAccount;

    fn store(l: Option<conduit_protocol::AccountList>) -> AccountsStore {
        let mut s = AccountsStore::new(crate::stores::rpc::fake::FakeDaemon::new().rpc());
        s.list = l;
        s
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

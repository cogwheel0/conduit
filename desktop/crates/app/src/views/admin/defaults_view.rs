//! The Default Permissions pane: its read, its save behind the "every
//! user" question, and its drawing. What it holds is in
//! [`super::defaults`].

use conduit_components::ActiveConduitTheme as _;
use conduit_protocol::{
    AdminDefaultPermissions, AdminDefaultPermissionsResult, AdminReadFailure, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, SharedString, Window, div, px};

use super::defaults::Leave;
use super::group_permissions_view::SwitchesPane;
use super::groups::GroupNotice;
use super::{AdminWindow, Section};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;

impl AdminWindow {
    /// Shows the Default Permissions pane in place of a group.
    pub(super) fn show_defaults(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.leaving_switches(Leave::Defaults, window, cx, |this, window, cx| {
            if this.groups.show_defaults() {
                this.detail_to_top();
                this.tidy_group_forms(window, cx);
            }
            cx.notify();
        });
    }

    /// Reads the defaults (their draft keeps what was changed). One
    /// completion path; an older answer is dropped.
    pub(super) fn read_defaults(&mut self, cx: &mut Context<Self>) {
        let Some((generation, query)) = self.groups.defaults_request() else {
            return;
        };
        let call = cx.background_spawn(
            self.rpc(cx)
                .call::<methods::AdminPermissionsDefaults>(&query),
        );
        self._defaults = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let reply = match result {
                    Ok(reply) => reply,
                    Err(e) => {
                        log::warn!("admin.permissions.defaults: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        AdminDefaultPermissions {
                            account_id: query.account_id.clone(),
                            version: 0,
                            entries: vec![],
                            stock: vec![],
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_defaults(generation, reply) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// Save pressed: always asked first, the Yes good only for the draft it
    /// asked about.
    pub(super) fn save_defaults(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(asked) = self.groups.ask_defaults() else {
            return;
        };
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_admin_defaults_ask_title(),
            l.desktop_admin_defaults_ask_message(&self.server(cx)),
            l.desktop_admin_defaults_ask_save(),
            l.cancel(),
        )
        .cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if let Some(edit) = this.groups.defaults_asked_request(&asked) {
                    let call = this
                        .rpc(cx)
                        .call::<methods::AdminPermissionsSaveDefaults>(&edit);
                    this.finish_defaults_change(call, window, cx);
                }
            });
        })
        .detach();
    }

    /// A defaults save's one completion path: its answer or its error ends
    /// the hold, and the defaults are read again. Never retried.
    fn finish_defaults_change(
        &mut self,
        call: impl Future<Output = Result<AdminDefaultPermissionsResult, conduit_daemon::RpcError>>
        + Send
        + 'static,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = cx.background_spawn(call);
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
                        this.groups.adopt_defaults_change(result);
                        // Its notice is drawn above the buttons: both in view.
                        if this
                            .groups
                            .defaults
                            .as_ref()
                            .is_some_and(|p| p.notice.is_some())
                        {
                            this.group_detail_scroll.scroll_to_bottom();
                        }
                    }
                    Err(e) => {
                        log::warn!("admin.permissions.saveDefaults: {}", e.code.as_str());
                        this.groups.defaults_change_failed();
                    }
                }
                // Reads out when the change ended were dropped: ask again.
                if this.groups.take_refresh() {
                    this.read_groups(cx);
                    this.read_members(cx);
                }
                this.read_defaults(cx);
                this.tidy_group_forms(window, cx);
                cx.notify();
            });
        }));
        cx.notify();
    }

    /// The pane: its heading, what the defaults are, the outcome of the
    /// last save, and the switches.
    pub(super) fn defaults_pane(
        &mut self,
        server: &str,
        busy: bool,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let notice = self
            .groups
            .defaults
            .as_ref()
            .and_then(|p| p.notice)
            .map(|n| defaults_notice_text(n, &l));
        let form = self.permissions_form(SwitchesPane::Defaults, server, busy, notice, cx);
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(conduit_components::views::kit::heading(
                SharedString::from("admin-defaults-heading"),
                l.desktop_admin_default_permissions(),
                2,
                t.metrics.control + 2.,
                FontWeight::SEMIBOLD,
                t.roles.text,
            ))
            .child(
                div()
                    .text_size(px(t.metrics.small))
                    .text_color(t.roles.text_subtle)
                    .child(l.desktop_admin_defaults_intro()),
            )
            .child(form)
            .into_any_element()
    }
}

/// What a defaults notice says: the group's words where they don't name a
/// group.
fn defaults_notice_text(notice: GroupNotice, l: &L10n) -> String {
    match notice {
        GroupNotice::ChangedElsewhereKept => l.desktop_admin_defaults_changed_elsewhere_kept(),
        GroupNotice::ChangedElsewhereUnread => l.desktop_admin_defaults_changed_elsewhere_unread(),
        GroupNotice::NotSent => l.desktop_admin_defaults_not_sent(),
        GroupNotice::MadeUnread => l.desktop_admin_defaults_made_unread(),
        n => super::groups_view::notice_text(n, l),
    }
}

/// The Default Permissions row above the group list.
pub(super) fn defaults_row(
    shown: bool,
    key: bool,
    l: &L10n,
    t: &conduit_components::theme::ConduitTheme,
    on_click: impl Fn(&mut Window, &mut gpui_kit::App) + 'static,
) -> AnyElement {
    let fill = conduit_components::views::focus::selection_fill(t, key);
    div()
        .id("admin-defaults-row")
        .role(gpui_kit::Role::Button)
        .aria_label(SharedString::from(l.desktop_admin_default_permissions()))
        .aria_selected(shown)
        .px(px(8.))
        .py(px(5.))
        .rounded(t.row_radius())
        .when(shown, |d| d.bg(fill))
        .when(shown && key, |d| {
            d.relative()
                .child(conduit_components::views::focus::key_selection_ring(
                    f32::from(t.row_radius()),
                    t,
                ))
        })
        .when(!shown, |d| d.hover(|s| s.bg(t.roles.hover)))
        .cursor_pointer()
        .text_size(px(t.metrics.control))
        .text_color(conduit_components::views::focus::on_selection(
            t.roles.text,
            t,
            shown && key,
        ))
        .child(l.desktop_admin_default_permissions())
        .on_click(move |_, window, cx| on_click(window, cx))
        .into_any_element()
}

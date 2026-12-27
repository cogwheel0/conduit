//! The Access tab's read and drawing. What it holds is in
//! [`super::access`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_protocol::{AdminAccessList, AdminGroupAccess, AdminReadFailure, methods};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, Role, SharedString, Window, div, px};

use super::AdminWindow;
use super::access::Said;
use super::groups::{GroupRead, ReadFailed};
use super::panes::failed_pane;
use crate::l10n::ActiveL10n as _;

impl AdminWindow {
    /// Reads what the shown group reaches, only while the tab is on screen
    /// ([`Self::access_on_screen`]): the server reads every model,
    /// knowledge base and tool for it. One completion path; an answer to an
    /// older read, or for another group, is dropped.
    pub(super) fn read_access(&mut self, cx: &mut Context<Self>) {
        if !self.access_on_screen() {
            return;
        }
        let Some((generation, key)) = self.groups.access_request() else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminGroupsAccess>(&key));
        self._access = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let reply = match result {
                    Ok(reply) => reply,
                    Err(e) => {
                        log::warn!("admin.groups.access: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            this.groups.access_dropped(generation);
                            cx.notify();
                            return;
                        }
                        AdminGroupAccess {
                            account_id: key.account_id.clone(),
                            group_id: key.group_id.clone(),
                            models: AdminAccessList::default(),
                            knowledge: AdminAccessList::default(),
                            tools: AdminAccessList::default(),
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_access(generation, reply) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// The tab: Loading until the first read answers; then the models,
    /// knowledge and tools the group reaches, kept (with Try Again) when a
    /// read after it fails.
    pub(super) fn access_tab(&mut self, server: &str, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let Some(pane) = self.groups.access.clone() else {
            return div().into_any_element();
        };
        let view = cx.entity().downgrade();
        let retry = Rc::new(
            move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut gpui_kit::App| {
                let _ = view.update(cx, |v, cx| v.read_access(cx));
            },
        );
        let failed = match pane.said {
            Some(Said::Failed(f)) => Some(ReadFailed::of(GroupRead::Group, f)),
            _ => None,
        };
        let unanswered_said = pane.said == Some(Said::Unanswered);
        // The session ended under the last read: said, with Try Again.
        let unanswered = |retry: conduit_components::views::kit::ClickHandler| {
            super::panes::message_pane(
                l.desktop_admin_access_unanswered(),
                Some((l.desktop_try_again(), retry)),
                &t,
            )
            .into_any_element()
        };
        let Some(read) = pane.read else {
            return match failed {
                Some(failed) => failed_pane(failed, server, retry, &l, &t),
                None if unanswered_said => unanswered(retry),
                None => {
                    super::note("admin-access-loading", l.desktop_loading(), &t).into_any_element()
                }
            };
        };
        let kinds = [
            (
                "models",
                l.workspace_models(),
                read.models,
                l.desktop_admin_access_no_models(),
            ),
            (
                "knowledge",
                l.workspace_knowledge(),
                read.knowledge,
                l.desktop_admin_access_no_knowledge(),
            ),
            (
                "tools",
                l.workspace_tools(),
                read.tools,
                l.desktop_admin_access_no_tools(),
            ),
        ];
        div()
            .flex()
            .flex_col()
            .gap(px(14.))
            .when_some(failed, |d, failed| {
                d.child(failed_pane(failed, server, retry.clone(), &l, &t))
            })
            .when(unanswered_said, |d| d.child(unanswered(retry.clone())))
            .children(kinds.into_iter().map(|(id, title, list, none)| {
                let count = if list.items.is_empty() {
                    none
                } else {
                    l.desktop_admin_access_count(list.items.len() as i64, list.total)
                };
                div()
                    .id(SharedString::from(format!("admin-access-{id}")))
                    .role(Role::Group)
                    .aria_label(SharedString::from(title.clone()))
                    .flex()
                    .flex_col()
                    .gap(px(4.))
                    .child(conduit_components::views::kit::heading(
                        SharedString::from(format!("admin-access-{id}-heading")),
                        title.clone(),
                        3,
                        t.metrics.control,
                        FontWeight::SEMIBOLD,
                        t.roles.text,
                    ))
                    // Read in the order drawn: the count, then each name.
                    .child(
                        div()
                            .id(SharedString::from(format!("admin-access-{id}-count")))
                            .role(Role::Label)
                            .aria_label(SharedString::from(count.clone()))
                            .text_size(px(t.metrics.small))
                            .text_color(t.roles.text_subtle)
                            .child(count),
                    )
                    .when(!list.items.is_empty(), |d| {
                        d.child(
                            div()
                                .id(SharedString::from(format!("admin-access-{id}-items")))
                                .role(Role::List)
                                .aria_label(SharedString::from(title.clone()))
                                .flex()
                                .flex_col()
                                .gap(px(4.))
                                .children(list.items.into_iter().map(|item| {
                                    let name = if item.name.is_empty() {
                                        item.id.clone()
                                    } else {
                                        item.name
                                    };
                                    div()
                                        .id(SharedString::from(format!(
                                            "admin-access-{id}-item-{}",
                                            item.id
                                        )))
                                        .role(Role::ListItem)
                                        .aria_label(SharedString::from(name.clone()))
                                        .text_size(px(t.metrics.control))
                                        .text_color(t.roles.text)
                                        .truncate()
                                        .child(name)
                                })),
                        )
                    })
            }))
            .into_any_element()
    }
}

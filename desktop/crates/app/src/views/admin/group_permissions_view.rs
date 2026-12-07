//! A group's Permissions tab: the switches the server returns, by
//! section, each with what its members get anyway; Reset to Defaults,
//! Cancel and Save; and the question before a save that turns on a
//! sensitive switch. What it holds apart from drawing is in
//! [`super::permissions`] and [`super::groups`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Switch};
use conduit_protocol::{AdminGroupPermissions, AdminReadFailure, methods};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, SharedString, Window, div, px};

use super::groups::{GroupRead, ReadFailed};
use super::permissions::{path, switch};
use super::{AdminWindow, permission_labels};
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::SheetSpec;
use crate::views::forms;

impl AdminWindow {
    /// Reads the shown group's permissions (its draft starts if it has
    /// none). One completion path; an older answer is dropped.
    pub(super) fn read_permissions(&mut self, cx: &mut Context<Self>) {
        let Some((generation, key)) = self.groups.permissions_for_shown() else {
            return;
        };
        let call = cx.background_spawn(self.rpc(cx).call::<methods::AdminGroupsPermissions>(&key));
        self._permissions = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let reply = match result {
                    Ok(reply) => reply,
                    Err(e) => {
                        log::warn!("admin.groups.permissions: {}", e.code.as_str());
                        if super::session_ended(&e) {
                            return;
                        }
                        AdminGroupPermissions {
                            account_id: key.account_id.clone(),
                            group_id: key.group_id.clone(),
                            updated_at: 0,
                            entries: vec![],
                            failure: Some(AdminReadFailure::Unreachable),
                        }
                    }
                };
                if this.groups.adopt_permissions(generation, reply) {
                    cx.notify();
                }
            });
        }));
        cx.notify();
    }

    /// Save pressed: sent at once, or asked about first when it turns a
    /// sensitive switch on (the Yes good only for the draft it asked about).
    fn save_permissions(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(edit) = self.groups.permissions_save_request() {
            let call = self.rpc(cx).call::<methods::AdminGroupsUpdate>(&edit);
            self.finish_group_change(call, "admin.groups.update", window, cx);
            return;
        }
        let Some(asked) = self.groups.ask_permissions() else {
            return;
        };
        let l = cx.l10n().clone();
        let group = self
            .groups
            .group()
            .map(|g| g.name.clone())
            .unwrap_or_default();
        let switches = asked
            .switches
            .iter()
            .map(|s| {
                let p = path(s);
                permission_labels::label(&l, &p).unwrap_or(p)
            })
            .collect::<Vec<_>>()
            .join(", ");
        let spec = SheetSpec::new(
            l.desktop_admin_perm_ask_title(&group),
            l.desktop_admin_perm_ask_message(&switches, &self.server(cx)),
            l.desktop_admin_perm_ask_allow(),
            l.cancel(),
        )
        .cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if let Some(edit) = this.groups.permissions_asked_request(&asked) {
                    let call = this.rpc(cx).call::<methods::AdminGroupsUpdate>(&edit);
                    this.finish_group_change(call, "admin.groups.update", window, cx);
                }
            });
        })
        .detach();
    }

    /// The Permissions tab of the group shown.
    pub(super) fn permissions_form(
        &mut self,
        server: &str,
        busy: bool,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let view = cx.entity().downgrade();
        let Some(draft) = self.groups.permissions.clone() else {
            return div().into_any_element();
        };
        let retry = {
            let view = view.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut gpui_kit::App| {
                    let _ = view.update(cx, |v, cx| v.read_permissions(cx));
                },
            )
        };
        if draft.read.is_none() {
            return match draft.failure {
                Some(f) => super::groups_view::failed_pane(
                    ReadFailed::of(GroupRead::Group, f),
                    server,
                    retry,
                    &l,
                    &t,
                ),
                None => div().into_any_element(),
            };
        }
        let mut body = div().flex().flex_col().gap(px(14.));
        let mut section: Option<String> = None;
        let mut rows: Vec<AnyElement> = Vec::new();
        let flush = |body: gpui_kit::Div, title: &Option<String>, rows: &mut Vec<AnyElement>| {
            let Some(title) = title else {
                return body;
            };
            body.child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.))
                    .child(conduit_components::views::kit::heading(
                        SharedString::from(format!("admin-perm-section-{title}")),
                        title.clone(),
                        3,
                        m.control + 0.5,
                        FontWeight::SEMIBOLD,
                        r.text,
                    ))
                    .children(std::mem::take(rows)),
            )
        };
        for (i, e) in draft.entries().to_vec().into_iter().enumerate() {
            let sw = switch(&e);
            let p = path(&sw);
            let title = permission_labels::section(&l, &e.section).unwrap_or(e.section.clone());
            if section.as_ref() != Some(&title) {
                body = flush(body, &section, &mut rows);
                section = Some(title);
            }
            let on = draft.value(&sw);
            let label = permission_labels::label(&l, &p).unwrap_or_else(|| p.clone());
            let toggle = {
                let view = view.clone();
                let sw = sw.clone();
                Rc::new(
                    move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut gpui_kit::App| {
                        let _ = view.update(cx, |v, cx| {
                            if let Some(d) = v.groups.permissions.as_mut() {
                                d.toggle(&sw);
                            }
                            cx.notify();
                        });
                    },
                )
            };
            rows.push(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        // By row: two switches may join to the same path.
                        Switch::new(SharedString::from(format!("admin-perm-{i}")), label, on)
                            .disabled(busy || draft.refresh_failed)
                            .on_click(toggle),
                    )
                    .when(e.granted, |d| {
                        d.child(
                            div()
                                .text_size(px(m.small))
                                .text_color(r.text_subtle)
                                .child(l.desktop_admin_perm_granted()),
                        )
                    })
                    .when(draft.shows_still_granted(&e), |d| {
                        d.child(
                            div()
                                .text_size(px(m.small))
                                .text_color(r.text_subtle)
                                .child(l.desktop_admin_perm_still_granted()),
                        )
                    })
                    .into_any_element(),
            );
        }
        body = flush(body, &section, &mut rows);
        let changed = !draft.changes.is_empty();
        let saves = self.groups.permissions_save_of().is_some();
        let (reset, revert, save) = (view.clone(), view.clone(), view);
        body.when(draft.refresh_failed, |d| {
            d.child(super::groups_view::failed_pane(
                ReadFailed::Unreachable,
                server,
                retry,
                &l,
                &t,
            ))
        })
        .child(forms::form_buttons(vec![
            Button::new("admin-perm-reset", l.desktop_admin_perm_reset_defaults())
                .disabled(busy || draft.refresh_failed)
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = reset.update(cx, |v, cx| {
                        if let Some(d) = v.groups.permissions.as_mut() {
                            d.reset_to_defaults();
                        }
                        cx.notify();
                    });
                }))
                .into_any_element(),
            Button::new("admin-perm-revert", l.cancel())
                .disabled(busy || !changed)
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = revert.update(cx, |v, cx| {
                        if let Some(d) = v.groups.permissions.as_mut() {
                            d.revert();
                        }
                        cx.notify();
                    });
                }))
                .into_any_element(),
            Button::new("admin-perm-save", l.save())
                .primary()
                .disabled(!saves)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = save.update(cx, |v, cx| v.save_permissions(window, cx));
                }))
                .into_any_element(),
        ]))
        .into_any_element()
    }
}

//! A group's Permissions tab: the switches the server returns, by
//! section, each with what its members get anyway; Reset to Defaults,
//! Cancel and Save; and the question before a save that turns on a
//! sensitive switch. What it holds apart from drawing is in
//! [`super::permissions`] and [`super::groups`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Switch, setting_row_notes};
use conduit_protocol::{AdminGroupPermissions, AdminReadFailure, methods};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, FontWeight, SharedString, Window, div, px};

use super::defaults::{Leave, Leaving};
use super::groups::{GroupRead, ReadFailed};
use super::permissions::{PermissionsDraft, path, row_id, switch};
use super::{AdminWindow, permission_labels};
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::SheetSpec;
use crate::views::forms;

/// Which switches a permissions form draws.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum SwitchesPane {
    Group,
    Defaults,
}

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

    /// The window's close, however asked (its button, ⌘W, Quit), by the
    /// same rule as a way out of each pane: refused with a beep while a
    /// change is out, asked first when switches or settings not saved would
    /// be lost, unless it was `told` to discard them. `closed` runs once it has gone.
    pub(crate) fn close(
        &mut self,
        told: bool,
        closed: Box<dyn FnOnce(&mut gpui_kit::App)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.window_leaving() == Leaving::Refused {
            crate::shell::sheet::beep(cx);
            return;
        }
        // An open import first (its own way out: a beep while a row is out,
        // its question while rows are unsent), then the window's drafts.
        self.leaving_import(window, cx, move |this, window, cx| {
            this.leaving_drafts(told, closed, window, cx)
        });
    }

    /// The window's drafts on its close: gone at once, or asked about once
    /// (the Groups pane's switches and the settings draft together).
    fn leaving_drafts(
        &mut self,
        told: bool,
        closed: Box<dyn FnOnce(&mut gpui_kit::App)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.window_leaving() == Leaving::Refused {
            crate::shell::sheet::beep(cx);
            return;
        }
        if told || self.window_leaving() == Leaving::Go {
            self.groups.discard_switches();
            self.settings.discard();
            window.remove_window();
            closed(cx);
            return;
        }
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_discard_changes_title(),
            l.desktop_discard_changes_message(),
            l.desktop_discard(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                // Still allowed after the question: a change may have started.
                if this.window_leaving() == Leaving::Refused {
                    return;
                }
                this.groups.discard_switches();
                this.settings.discard();
                window.remove_window();
                closed(cx);
            });
        })
        .detach();
    }

    /// What the window's close does now: refused while any pane's change
    /// is out, asked first when the switches of the Groups pane or the
    /// settings draft would be lost.
    fn window_leaving(&self) -> Leaving {
        let settings = self.settings.leaving();
        match self.groups.leaving(&Leave::Window) {
            Leaving::Refused => Leaving::Refused,
            _ if settings == super::settings::Leaving::Refused => Leaving::Refused,
            Leaving::Ask => Leaving::Ask,
            _ if settings == super::settings::Leaving::Ask => Leaving::Ask,
            Leaving::Go => Leaving::Go,
        }
    }

    /// A way out of the group or pane shown ([`GroupsState::leaving`]):
    /// nothing while it isn't allowed now; asked first, as Settings asks
    /// before closing unsaved edits, when switches would be lost (Discard
    /// goes on if it still may; Cancel keeps the switches); else at once.
    pub(super) fn leaving_switches(
        &mut self,
        to: Leave,
        window: &mut Window,
        cx: &mut Context<Self>,
        then: impl FnOnce(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) {
        match self.groups.leaving(&to) {
            Leaving::Refused => return,
            Leaving::Go => {
                then(self, window, cx);
                return;
            }
            Leaving::Ask => {}
        }
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_discard_changes_title(),
            l.desktop_discard_changes_message(),
            l.desktop_discard(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if this.groups.leaving(&to) == Leaving::Refused {
                    return;
                }
                this.groups.discard_switches();
                then(this, window, cx);
                cx.notify();
            });
        })
        .detach();
    }

    fn draft_mut(&mut self, pane: SwitchesPane) -> Option<&mut PermissionsDraft> {
        match pane {
            SwitchesPane::Group => self.groups.permissions.as_mut(),
            SwitchesPane::Defaults => self.groups.defaults.as_mut().map(|p| &mut p.draft),
        }
    }

    /// The switches of the group shown (its Permissions tab) or of the
    /// defaults (their pane), with Reset to Defaults, Cancel and Save.
    pub(super) fn permissions_form(
        &mut self,
        pane: SwitchesPane,
        server: &str,
        busy: bool,
        notice: Option<String>,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let view = cx.entity().downgrade();
        let Some(draft) = self.draft_mut(pane).cloned() else {
            return div().into_any_element();
        };
        let retry = {
            let view = view.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut gpui_kit::App| {
                    let _ = view.update(cx, |v, cx| match pane {
                        SwitchesPane::Group => v.read_permissions(cx),
                        SwitchesPane::Defaults => v.read_defaults(cx),
                    });
                },
            )
        };
        if draft.read.is_none() {
            let read = match pane {
                SwitchesPane::Group => GroupRead::Group,
                SwitchesPane::Defaults => GroupRead::List,
            };
            return match draft.failure {
                Some(f) => {
                    super::panes::failed_pane(ReadFailed::of(read, f), server, retry, &l, &t)
                }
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
        for e in draft.entries().to_vec() {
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
                            if let Some(d) = v.draft_mut(pane) {
                                d.toggle(&sw);
                            }
                            cx.notify();
                        });
                    },
                )
            };
            // As Settings draws a switch: the label leading, what its
            // members get anyway under it, the switch trailing.
            // Each note on its own line: how two sentences join differs
            // between languages.
            let notes: Vec<SharedString> = [
                e.granted.then(|| l.desktop_admin_perm_granted()),
                draft
                    .shows_still_granted(&e)
                    .then(|| l.desktop_admin_perm_still_granted()),
            ]
            .into_iter()
            .flatten()
            .map(SharedString::from)
            .collect();
            rows.push(
                setting_row_notes(
                    label.clone(),
                    notes,
                    Switch::new(SharedString::from(row_id(&sw)), label, on)
                        .disabled(busy || draft.refresh_failed)
                        .on_click(toggle),
                    cx,
                )
                .px(px(0.))
                .into_any_element(),
            );
        }
        body = flush(body, &section, &mut rows);
        let changed = !draft.changes.is_empty();
        let (saves, resets) = match pane {
            SwitchesPane::Group => (self.groups.permissions_save_of().is_some(), true),
            SwitchesPane::Defaults => (
                self.groups.defaults_save_of().is_some(),
                self.groups
                    .defaults
                    .as_ref()
                    .is_some_and(|p| !p.stock.is_empty()),
            ),
        };
        let (reset, revert, save) = (view.clone(), view.clone(), view);
        body.when(draft.refresh_failed, |d| {
            d.child(super::panes::failed_pane(
                ReadFailed::Unreachable,
                server,
                retry,
                &l,
                &t,
            ))
        })
        // A save's outcome, where Save was pressed.
        .when_some(notice, |d, n| {
            d.child(super::note("admin-perm-notice", n, &t))
        })
        .child(forms::form_buttons(vec![
            Button::new("admin-perm-reset", l.desktop_admin_perm_reset_defaults())
                .disabled(busy || draft.refresh_failed || !resets)
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = reset.update(cx, |v, cx| {
                        match pane {
                            SwitchesPane::Group => {
                                if let Some(d) = v.groups.permissions.as_mut() {
                                    d.reset_to_defaults();
                                }
                            }
                            SwitchesPane::Defaults => v.groups.reset_defaults_to_stock(),
                        }
                        cx.notify();
                    });
                }))
                .into_any_element(),
            Button::new("admin-perm-revert", l.cancel())
                .disabled(busy || !changed)
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = revert.update(cx, |v, cx| {
                        if let Some(d) = v.draft_mut(pane) {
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
                    let _ = save.update(cx, |v, cx| match pane {
                        SwitchesPane::Group => v.save_permissions(window, cx),
                        SwitchesPane::Defaults => v.save_defaults(window, cx),
                    });
                }))
                .into_any_element(),
        ]))
        .into_any_element()
    }
}

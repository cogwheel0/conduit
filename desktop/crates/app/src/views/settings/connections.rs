//! Settings › Personal Connections, the phone's page behind Advanced: the
//! account's own tool servers (OpenAPI) and terminals, kept in its Open
//! WebUI settings (`integrations.*`). Each has its switch and Edit…; Add
//! Tool Server… and Add Terminal… open the editor sheet. A chat that
//! chooses a personal tool server (the composer's tools) has its calls run
//! on this Mac, by the daemon.

use conduit_components::views::kit::settings_row;
use std::collections::BTreeMap;
use std::rc::Rc;

use conduit_components::views::kit::{Button, Switch};
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{
    NoParams, NoticeLevel, PersonalAccess, PersonalConnectionDto, PersonalConnectionSave,
    PersonalConnections, PersonalEditOp, PersonalKind, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, ElementId, SharedString, WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::leaving::Leaving;
use crate::views::forms;
use crate::views::workspace::active_account;

use super::connection_editor::{Change, ConnectionEditorSheet, OnChange};
use super::controls;

pub struct PersonalConnectionsPane {
    stores: Stores,
    pub list: Option<PersonalConnections>,
    pub loading: bool,
    /// The newest list read or change answered: an older read's answer,
    /// landing after it, is not shown.
    ticket: u64,
    /// Switches moved and not yet answered, by identity.
    pending: BTreeMap<String, bool>,
    leaving_tools: Leaving<PersonalConnectionDto>,
    leaving_terminals: Leaving<PersonalConnectionDto>,
    /// Why the last switch or delete was refused.
    pub error: Option<String>,
}

/// The message boxes of the main window and of Quick Ask read their tools again, so a
/// tool server added, switched or deleted here is offered (or not) at once, as on the
/// phone. Deferred: this runs inside a Settings update.
pub(in crate::views) fn refresh_composer_tools(cx: &mut App) {
    cx.defer(|cx| {
        let main = (cx.try_global::<crate::AppState>()).and_then(|s| s.main_view.clone());
        let quick = (cx.try_global::<crate::desktop::Desktop>()).and_then(|d| d.quick_ask.clone());
        let main = main.map(|view| {
            let pane = view.read(cx).chat_pane.clone();
            pane.read(cx).composer_store.clone()
        });
        let quick = quick.map(|(_, view)| view.read(cx).composer_store.clone());
        for store in main.into_iter().chain(quick) {
            store.update(cx, |c, cx| c.refresh_options(cx));
        }
    });
}

/// A save's refusal in the phone's words.
pub fn save_error(e: &RpcError, l10n: &L10n) -> String {
    match e.args.get("reason").map(String::as_str) {
        // Gone, or changed since the editor opened it: the same words.
        Some("notFound" | "changed") => l10n.personal_connections_not_found(),
        Some("duplicate") => l10n.personal_connections_duplicate(),
        Some("rejected") => l10n.personal_connections_save_rejected(),
        Some("accountChanged") => l10n.personal_connections_owner_changed(),
        _ => l10n.personal_connections_save_failed(),
    }
}

impl PersonalConnectionsPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let mut this = Self {
            stores,
            list: None,
            loading: false,
            ticket: 0,
            pending: BTreeMap::new(),
            leaving_tools: Leaving::default(),
            leaving_terminals: Leaving::default(),
            error: None,
        };
        this.refresh(cx);
        let _ = window;
        this
    }

    fn rpc(&self, cx: &App) -> crate::stores::rpc::Rpc {
        self.stores.connection.read(cx).rpc()
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.ticket += 1;
        let ticket = self.ticket;
        self.loading = true;
        cx.notify();
        let call = self.rpc(cx).call::<methods::IntegrationsList>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.ticket != ticket {
                    return;
                }
                s.loading = false;
                match result {
                    Ok(list) => s.take(list),
                    Err(e) => {
                        log::warn!("integrations.list: {e}");
                        s.list = Some(PersonalConnections {
                            access: PersonalAccess::Allowed,
                            failed: true,
                            ..Default::default()
                        });
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub fn adopt(&mut self, list: PersonalConnections, cx: &mut Context<Self>) {
        // Newer than any read still out.
        self.ticket += 1;
        self.loading = false;
        self.take(list);
        refresh_composer_tools(cx);
        cx.notify();
    }

    /// `list` as it is shown: without what is being deleted.
    fn take(&mut self, list: PersonalConnections) {
        self.list = Some(list);
        self.hide_leaving();
    }

    fn hide_leaving(&mut self) {
        if let Some(list) = &mut self.list {
            (self.leaving_tools).hide(&mut list.tool_servers, |entry| &entry.identity);
            (self.leaving_terminals).hide(&mut list.terminals, |entry| &entry.identity);
        }
    }

    fn leaving(&mut self, kind: PersonalKind) -> &mut Leaving<PersonalConnectionDto> {
        match kind {
            PersonalKind::ToolServer => &mut self.leaving_tools,
            _ => &mut self.leaving_terminals,
        }
    }

    /// Deletes `entry`: gone from the list at once, and back in its place where that is
    /// refused, which the pane says, or a notice once it is gone.
    fn delete(
        pane: &WeakEntity<Self>,
        stores: Stores,
        owner: String,
        entry: PersonalConnectionDto,
        cx: &mut App,
    ) {
        let first = pane.update(cx, |p, cx| {
            p.error = None;
            let first = p.leaving(entry.kind).leave(&entry.identity);
            p.hide_leaving();
            cx.notify();
            first
        });
        if !first.unwrap_or(true) {
            return;
        }
        let call = (stores.connection.read(cx).rpc()).call::<methods::IntegrationsSave>(
            &PersonalConnectionSave {
                owner,
                kind: entry.kind,
                op: PersonalEditOp::Remove,
                identity: Some(entry.identity.clone()),
                draft: None,
                enabled: None,
                fingerprint: None,
            },
        );
        let account = active_account(&stores, cx);
        let pane = pane.clone();
        cx.spawn(async move |cx: &mut AsyncApp| {
            let result = call.await;
            let refused = result.as_ref().err().map(|e| {
                log::warn!("integrations.save remove: {e}");
                e.clone()
            });
            let _ = pane.update(cx, |p, cx| match result {
                Ok(list) => {
                    p.leaving(entry.kind).gone(&entry.identity);
                    p.adopt(list, cx);
                }
                Err(_) => {
                    let (leaving, rows) = match entry.kind {
                        PersonalKind::ToolServer => (
                            &mut p.leaving_tools,
                            p.list.as_mut().map(|l| &mut l.tool_servers),
                        ),
                        _ => (
                            &mut p.leaving_terminals,
                            p.list.as_mut().map(|l| &mut l.terminals),
                        ),
                    };
                    if let Some(rows) = rows {
                        leaving.back(&entry.identity, rows, |entry| &entry.identity);
                    }
                    leaving.gone(&entry.identity);
                    cx.notify();
                }
            });
            let Some(e) = refused else {
                return;
            };
            cx.update(|cx| {
                if active_account(&stores, cx) != account {
                    return;
                }
                let l10n = cx.l10n().clone();
                let why = save_error(&e, &l10n);
                let text = format!("{}\n{why}", l10n.delete_refused(&entry.name));
                let said = pane.update(cx, |p, cx| {
                    p.error = Some(text.clone());
                    cx.notify();
                });
                if said.is_err() {
                    (stores.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
                }
            });
        })
        .detach();
    }

    /// A row's switch, as it is pressed.
    pub fn press_switch(
        &mut self,
        entry: &PersonalConnectionDto,
        on: bool,
        cx: &mut Context<Self>,
    ) {
        self.set_enabled(entry, on, cx);
    }

    /// Moves the switch at once and saves; a refusal puts it back and says
    /// why.
    fn set_enabled(&mut self, entry: &PersonalConnectionDto, on: bool, cx: &mut Context<Self>) {
        let Some(list) = &self.list else {
            return;
        };
        if self.pending.contains_key(&entry.identity) {
            return;
        }
        self.pending.insert(entry.identity.clone(), on);
        self.error = None;
        cx.notify();
        let identity = entry.identity.clone();
        let call = self
            .rpc(cx)
            .call::<methods::IntegrationsSave>(&PersonalConnectionSave {
                owner: list.owner.clone(),
                kind: entry.kind,
                op: PersonalEditOp::SetEnabled,
                identity: Some(identity.clone()),
                draft: None,
                enabled: Some(on),
                fingerprint: None,
            });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.pending.remove(&identity);
                match result {
                    Ok(list) => {
                        if list.saved_for_previous_account {
                            s.error =
                                Some(cx.l10n().personal_connections_saved_for_previous_account());
                        }
                        s.ticket += 1;
                        s.loading = false;
                        s.take(list);
                        refresh_composer_tools(cx);
                    }
                    Err(e) => {
                        log::warn!("integrations.save: {e}");
                        s.error = Some(save_error(&e, &cx.l10n().clone()));
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn clear_notice(&mut self, cx: &mut Context<Self>) {
        let call = self
            .rpc(cx)
            .call::<methods::IntegrationsClearNotice>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Ok(list) = call.await {
                let _ = this.update(cx, |s, cx| s.adopt(list, cx));
            }
        })
        .detach();
    }

    /// Add Tool Server… / Add Terminal… (no entry) or Edit… on one.
    pub fn open_editor(
        &mut self,
        kind: PersonalKind,
        entry: Option<PersonalConnectionDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(list) = &self.list else {
            return;
        };
        // A switch still saving: the editor would open on the entry as it
        // was and save that back.
        if entry
            .as_ref()
            .is_some_and(|e| self.pending.contains_key(&e.identity))
        {
            return;
        }
        let pane = cx.entity().downgrade();
        let (stores, owner) = (self.stores.clone(), list.owner.clone());
        let on_change: OnChange = Rc::new(move |change, cx| match change {
            Change::List(list) => {
                let _ = pane.update(cx, |p, cx| p.adopt(list, cx));
            }
            Change::Delete(entry) => Self::delete(&pane, stores.clone(), owner.clone(), entry, cx),
        });
        ConnectionEditorSheet::open(
            self.stores.clone(),
            list.owner.clone(),
            kind,
            entry,
            on_change,
            window,
            cx,
        );
    }

    fn section(
        &self,
        kind: PersonalKind,
        entries: &[PersonalConnectionDto],
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let tool = kind == PersonalKind::ToolServer;
        let prefix = if tool {
            "personal-tool"
        } else {
            "personal-terminal"
        };
        let view = cx.entity().downgrade();
        let mut rows: Vec<AnyElement> = vec![];
        if entries.is_empty() {
            rows.push(
                settings_row(
                    None,
                    if tool {
                        l10n.personal_connections_empty_tool_servers()
                    } else {
                        l10n.personal_connections_empty_terminals()
                    },
                    Some(
                        if tool {
                            l10n.personal_connections_empty_tool_servers_hint()
                        } else {
                            l10n.personal_connections_empty_terminals_hint()
                        }
                        .into(),
                    ),
                    div(),
                    cx,
                )
                .into_any_element(),
            );
        }
        for (i, entry) in entries.iter().enumerate() {
            let pending = self.pending.get(&entry.identity).copied();
            let on = pending.unwrap_or(entry.enabled);
            let switch = {
                let view = view.clone();
                let entry = entry.clone();
                Switch::new(
                    ElementId::NamedInteger(format!("{prefix}-switch").into(), i as u64),
                    entry.name.clone(),
                    on,
                )
                .disabled(pending.is_some())
                .on_click(Rc::new(move |_, _, cx| {
                    let entry = entry.clone();
                    let _ = view.update(cx, |v, cx| v.set_enabled(&entry, !on, cx));
                }))
            };
            let edit = {
                let view = view.clone();
                let entry = entry.clone();
                Button::new(
                    ElementId::NamedInteger(format!("{prefix}-edit").into(), i as u64),
                    l10n.desktop_edit_ellipsis(),
                )
                .disabled(pending.is_some())
                .on_click(Rc::new(move |_, window, cx| {
                    let entry = entry.clone();
                    let _ = view.update(cx, |v, cx| {
                        v.open_editor(entry.kind, Some(entry), window, cx)
                    });
                }))
            };
            let subtitle: SharedString = if entry.editable {
                entry.endpoint.clone().into()
            } else {
                l10n.personal_connections_unsupported().into()
            };
            let name = if entry.name.trim().is_empty() {
                l10n.tool_server()
            } else {
                entry.name.clone()
            };
            rows.push(
                settings_row(
                    None,
                    name,
                    Some(subtitle),
                    div()
                        .flex()
                        .items_center()
                        .gap(px(10.))
                        .child(edit)
                        .child(switch),
                    cx,
                )
                .into_any_element(),
            );
        }
        let add = {
            let view = view.clone();
            Button::new(
                format!("{prefix}-add"),
                if tool {
                    l10n.desktop_add_tool_server_ellipsis()
                } else {
                    l10n.desktop_add_terminal_ellipsis()
                },
            )
            .on_click(Rc::new(move |_, window, cx| {
                let _ = view.update(cx, |v, cx| v.open_editor(kind, None, window, cx));
            }))
        };
        rows.push(
            controls::buttons(vec![add.into_any_element()])
                .p(px(10.))
                .into_any_element(),
        );
        let footer = (!tool && entries.len() > 1)
            .then(|| SharedString::from(l10n.personal_connections_terminal_one_active()));
        settings_section(
            if tool {
                l10n.tool_servers()
            } else {
                l10n.personal_connections_terminals()
            },
            footer,
            rows,
            cx,
        )
        .into_any_element()
    }
}

impl Render for PersonalConnectionsPane {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let Some(list) = self.list.clone() else {
            return div().child(controls::lead(l10n.desktop_loading(), cx));
        };
        let blocked = match list.access {
            PersonalAccess::Allowed | PersonalAccess::MovedToTether | PersonalAccess::Unknown => {
                None
            }
            PersonalAccess::NoAccount => Some(l10n.personal_connections_no_account()),
            PersonalAccess::ServerDisabled => Some(l10n.personal_connections_unavailable_server()),
            PersonalAccess::NoPermission => {
                Some(l10n.personal_connections_unavailable_permission())
            }
        };
        if let Some(text) = blocked {
            return div().child(controls::lead(text, cx));
        }
        let view = cx.entity().downgrade();
        if list.failed {
            return div()
                .flex()
                .flex_col()
                .gap(px(12.))
                .child(controls::lead(l10n.personal_connections_load_failed(), cx))
                .child(controls::buttons(vec![
                    Button::new("personal-connections-retry", l10n.retry())
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| v.refresh(cx));
                        }))
                        .into_any_element(),
                ]));
        }
        if list.access == PersonalAccess::MovedToTether {
            return moved(&list, &l10n, cx);
        }
        let account = crate::views::privacy::name(&list.account_name, cx);
        let server = crate::views::privacy::host(&list.server_name, cx);
        let mut sections: Vec<AnyElement> = vec![
            div()
                .flex()
                .flex_col()
                .gap(px(4.))
                .child(controls::lead(
                    l10n.personal_connections_stored_on(&account, &server),
                    cx,
                ))
                .child(controls::lead(
                    l10n.personal_connections_key_storage_note(),
                    cx,
                ))
                .into_any_element(),
        ];
        if !list.cleared.is_empty() {
            let names = list
                .cleared
                .iter()
                .map(|n| {
                    if n.is_empty() {
                        l10n.tool_server()
                    } else {
                        n.clone()
                    }
                })
                .collect::<Vec<_>>()
                .join(", ");
            let view = view.clone();
            sections.push(
                settings_section(
                    SharedString::default(),
                    None,
                    vec![
                        settings_row(
                            None,
                            l10n.personal_connections_selection_cleared(&names),
                            None,
                            Button::new("personal-connections-cleared-ok", l10n.ok()).on_click(
                                Rc::new(move |_, _, cx| {
                                    let _ = view.update(cx, |v, cx| v.clear_notice(cx));
                                }),
                            ),
                            cx,
                        )
                        .into_any_element(),
                    ],
                    cx,
                )
                .into_any_element(),
            );
        }
        sections.push(self.section(PersonalKind::ToolServer, &list.tool_servers, &l10n, cx));
        sections.push(self.section(PersonalKind::Terminal, &list.terminals, &l10n, cx));
        if let Some(error) = &self.error {
            sections.push(
                forms::form_error("personal-connections-error", error.clone(), cx)
                    .into_any_element(),
            );
        }
        div().flex().flex_col().gap(px(22.)).children(sections)
    }
}

/// A server that moved personal connections to Tether (Open WebUI 0.13.4):
/// why they no longer apply, and the saved ones as they are, to read only.
fn moved(list: &PersonalConnections, l10n: &L10n, cx: &App) -> gpui_kit::Div {
    let mut sections: Vec<AnyElement> = vec![
        controls::lead(l10n.personal_connections_moved_to_tether(), cx)
            .debug_selector(|| "personal-connections-moved".into())
            .into_any_element(),
    ];
    if !list.tool_servers.is_empty() || !list.terminals.is_empty() {
        sections.push(
            controls::lead(l10n.personal_connections_saved_list_unused(), cx).into_any_element(),
        );
    }
    for (title, entries) in [
        (l10n.tool_servers(), &list.tool_servers),
        (l10n.personal_connections_terminals(), &list.terminals),
    ] {
        if entries.is_empty() {
            continue;
        }
        let rows = entries
            .iter()
            .map(|entry| {
                let name = if entry.name.trim().is_empty() {
                    l10n.tool_server()
                } else {
                    entry.name.clone()
                };
                let place = if entry.editable {
                    entry.endpoint.clone()
                } else {
                    l10n.personal_connections_unsupported()
                };
                let subtitle = if entry.enabled {
                    place
                } else {
                    format!("{place} \u{b7} {}", l10n.disabled())
                };
                settings_row(None, name, Some(subtitle.into()), div(), cx).into_any_element()
            })
            .collect();
        sections.push(settings_section(title, None, rows, cx).into_any_element());
    }
    div().flex().flex_col().gap(px(22.)).children(sections)
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_protocol::{PersonalConnectionDto, PersonalConnections, PersonalKind, methods};
    use gpui_kit::{AppContext as _, Entity, VisualTestContext};
    use serde_json::json;

    use super::PersonalConnectionsPane;
    use crate::stores::Stores;
    use crate::views::settings::connection_editor::ConnectionEditorSheet;
    use crate::views::sheet::{self, bench::bench};

    fn named(name: &str) -> PersonalConnections {
        let entry: PersonalConnectionDto = serde_json::from_value(json!({
            "kind": "toolServer",
            "identity": "conduit-1",
            "name": name,
            "url": "https://tools.example.com",
            "enabled": true,
        }))
        .unwrap();
        PersonalConnections {
            owner: "p1".into(),
            tool_servers: vec![entry],
            ..Default::default()
        }
    }

    fn pane(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<PersonalConnectionsPane> {
        let stores = stores.clone();
        vcx.update(|window, cx| cx.new(|cx| PersonalConnectionsPane::new(stores, window, cx)))
    }

    /// A server that moved them to Tether says so, and lists the saved ones
    /// with no way to change them: no owner was handed out.
    #[gpui_kit::test]
    fn a_server_that_moved_them_to_tether_says_so(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let mut moved = named("Tide tables");
        moved.access = conduit_protocol::PersonalAccess::MovedToTether;
        moved.owner = String::new();
        daemon.returns::<methods::IntegrationsList>(moved);
        let (_pane, vcx) =
            vcx.add_window_view(move |window, cx| PersonalConnectionsPane::new(stores, window, cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        assert!(vcx.debug_bounds("personal-connections-moved").is_some());
    }

    /// A read that lands after a newer one is not shown over it.
    #[gpui_kit::test]
    fn an_older_read_never_replaces_a_newer_list(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.once::<methods::IntegrationsList>(Ok(named("Seed catalogue")));
        daemon.once::<methods::IntegrationsList>(Ok(named("Seed swap")));
        let held = daemon.hold_one::<methods::IntegrationsList>(0);
        let pane = pane(&stores, vcx);
        vcx.run_until_parked();
        pane.update(vcx, |p, cx| p.refresh(cx));
        vcx.run_until_parked();
        drop(held);
        vcx.run_until_parked();
        let shown = pane.read_with(vcx, |p, _| {
            p.list.as_ref().map(|l| l.tool_servers[0].name.clone())
        });
        assert_eq!(shown.as_deref(), Some("Seed swap"));
    }

    /// Edit waits for a switch still saving: the editor would open on the
    /// entry as it was and save that back.
    #[gpui_kit::test]
    fn edit_waits_for_a_switch_still_saving(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::IntegrationsList>(named("Seed catalogue"));
        let pane = pane(&stores, vcx);
        vcx.run_until_parked();
        let entry = pane.read_with(vcx, |p, _| p.list.as_ref().unwrap().tool_servers[0].clone());
        let _held = daemon.hold::<methods::IntegrationsSave>();
        pane.update(vcx, |p, cx| p.press_switch(&entry, false, cx));
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                p.open_editor(PersonalKind::ToolServer, Some(entry.clone()), window, cx)
            })
        });
        vcx.run_until_parked();
        assert!(
            vcx.update(|_, cx| sheet::current::<ConnectionEditorSheet>(cx))
                .is_none(),
            "the editor opened on the entry its switch was still saving"
        );
    }

    /// A connection deleted is out of its list at once, over one read meanwhile too, and
    /// back in its place where that is refused, which the page says. Without the page, a
    /// notice does.
    #[gpui_kit::test]
    fn a_connection_deleted_is_gone_at_once(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let entry =
            |kind: &str, id: &str| serde_json::json!({"kind": kind, "identity": id, "name": id});
        let list: PersonalConnections = serde_json::from_value(serde_json::json!({
            "access": "allowed", "owner": "p1",
            "toolServers": [entry("toolServer", "loom"), entry("toolServer", "kiln")],
            "terminals": [entry("terminal", "dock"), entry("terminal", "shed")],
        }))
        .unwrap();
        daemon.returns::<methods::IntegrationsList>(list.clone());
        let s = stores.clone();
        let pane =
            vcx.update(|window, cx| cx.new(|cx| PersonalConnectionsPane::new(s, window, cx)));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.read_with(vcx, |p, _| {
                let list = p.list.as_ref().unwrap();
                let names: Vec<_> = (list.tool_servers.iter().chain(&list.terminals))
                    .map(|e| e.name.clone())
                    .collect();
                names.join(" ")
            })
        };
        for (entry, left) in [
            (list.tool_servers[0].clone(), "kiln dock shed"),
            (list.terminals[0].clone(), "loom kiln shed"),
        ] {
            daemon.once::<methods::IntegrationsSave>(Err(RpcError::internal("no")));
            let held = daemon.hold::<methods::IntegrationsSave>();
            let name = entry.name.clone();
            vcx.update(|_, cx| {
                let pane = pane.downgrade();
                PersonalConnectionsPane::delete(&pane, stores.clone(), "p1".into(), entry, cx)
            });
            assert_eq!(shown(vcx), left);
            pane.update(vcx, |p, cx| p.refresh(cx));
            vcx.run_until_parked();
            assert_eq!(shown(vcx), left, "a list read meanwhile");
            drop(held);
            vcx.run_until_parked();
            assert_eq!(shown(vcx), "loom kiln dock shed", "refused");
            let told = pane.read_with(vcx, |p, _| p.error.clone());
            assert!(told.is_some_and(|t| t.contains(&name)), "{name}");
            stores
                .toasts
                .read_with(vcx, |t, _| assert!(t.toasts.is_empty(), "told twice"));
        }
        daemon.once::<methods::IntegrationsSave>(Err(RpcError::internal("no")));
        vcx.update(|_, cx| {
            let gone = gpui_kit::WeakEntity::new_invalid();
            let entry = list.terminals[1].clone();
            PersonalConnectionsPane::delete(&gone, stores.clone(), "p1".into(), entry, cx)
        });
        vcx.run_until_parked();
        let told =
            (stores.toasts).read_with(vcx, |t, _| t.toasts.last().map(|t| t.message.clone()));
        assert!(told.is_some_and(|t| t.contains("shed")));
    }
}

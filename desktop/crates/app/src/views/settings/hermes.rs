//! Settings › Hermes, the phone's Hermes Agent pages in one pane:
//!
//! * **Enable Hermes Agent**, the switch (connections are kept off);
//! * **Connections**: the saved connections, the one in use checked.
//!   Clicking another puts it in use (Hermes's chats, jobs and servers
//!   follow); Edit… opens its editor ([`crate::views::hermes_connection`]),
//!   and Add Connection… a new one;
//! * for the connection in use: **Server Status** (reachable, what it can
//!   do, what it reports), **Scheduled Agents** (Review Schedules opens
//!   them in the main window), **Skills** and **Toolsets** (the catalog),
//!   and last, on a Desktop Gateway, the gateway's own **Chat**, **Safety**
//!   and **Archiving** settings ([`super::hermes_agent`]) and **MCP Servers**:
//!   test, sign in, an API key, tools on or off, remove (asked first), add
//!   one of the user's own or from Hermes's catalog.
//!
//! The pane reads what it shows when it first draws, and again on
//! `hermes.changed` ([`crate::stores::hermes_admin`]).

use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::focus::{ControlExt as _, Ring, pressed_fill};
use conduit_components::views::kit::{Button, Switch};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    AppSettingsPatch, HermesConnectionDto, HermesMcpCatalogAdd, HermesMcpCatalogAdded,
    HermesMcpRef, HermesStatus, NoParams, NoticeLevel, methods,
};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, AsyncApp, ElementId, Role, SharedString, Window, div, px};

use crate::actions::SettingsChoice;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::app_settings::AppSettingsStore;
use crate::stores::hermes_admin::mcp_catalog::McpCatalogOffer;
use crate::stores::hermes_admin::{self, Loaded, follow::tell};

use super::controls::{self, buttons, value};

/// The `SettingsChoice` menu an MCP server's row menu sends.
pub const MCP_MENU: &str = "hermes-mcp";
/// Adds catalog entry `name` (one that asks for nothing) to the connection
/// the catalog was read for: the daemon refuses it once another is in use.
fn add_from_catalog(
    stores: &Stores,
    name: &str,
    oauth: bool,
    read_for: Option<String>,
    cx: &mut App,
) {
    let name = name.to_string();
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::HermesMcpAddFromCatalog>(&HermesMcpCatalogAdd {
        name: name.clone(),
        credentials: Default::default(),
        connection: read_for,
    });
    // Its answer is taken in the order it was asked.
    let ticket = stores.hermes_admin.update(cx, |a, _| a.ask_mcp());
    let opened = stores.hermes_admin.read(cx).opened();
    let stores_done = stores.clone();
    let admin = stores.hermes_admin.downgrade();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(added) => catalog_added(&stores_done, &name, oauth, added, ticket, cx),
            Err(e) => {
                log::info!("hermes.mcp.addFromCatalog: {e}");
                let text = cx.l10n().desktop_hermes_mcp_action_failed();
                tell(&stores_done, &opened, NoticeLevel::Error, text, cx);
                // Listed again even when a step after the install failed.
                let _ = admin.update(cx, |a, cx| a.refresh_mcp_after(ticket, cx));
            }
        });
    })
    .detach();
}

/// The `SettingsChoice` menu Add from Catalog sends.
pub const CATALOG_MENU: &str = "hermes-mcp-catalog";
/// The pane's sections.
pub fn sections(
    stores: &Stores,
    agent_fields: &gpui_kit::Entity<super::hermes_agent::AgentFields>,
    window: &mut Window,
    cx: &mut App,
) -> Vec<AnyElement> {
    load(stores, cx);
    let l = cx.l10n().clone();
    let (connections, active, status) = {
        let admin = stores.hermes_admin.read(cx);
        (
            admin.connections.clone(),
            admin.active().cloned(),
            admin.status.clone(),
        )
    };
    let Some(list) = connections else {
        // Not read, or it failed: said, with Retry.
        let row = if stores.hermes_admin.read(cx).connections_failed() {
            let admin = stores.hermes_admin.clone();
            settings_row(
                None,
                l.desktop_action_failed(),
                None,
                div()
                    .debug_selector(|| "hermes-connections-retry".into())
                    .child(
                        Button::new("hermes-connections-retry", l.retry()).on_click(Rc::new(
                            move |_, _, cx| admin.update(cx, |a, cx| a.refresh_connections(cx)),
                        )),
                    ),
                cx,
            )
            .into_any_element()
        } else {
            controls::note_row(l.loading_short(), cx)
        };
        return vec![
            settings_section(SharedString::default(), None, vec![row], cx).into_any_element(),
        ];
    };
    let mut out = vec![switch_section(stores, list.enabled, &l, cx)];
    out.push(connections_section(
        stores,
        &list.connections,
        &l,
        window,
        cx,
    ));
    let mut add = Button::new("hermes-add-connection", l.desktop_add_connection_ellipsis())
        .icon(IconName::Plus)
        .disabled(!list.can_add);
    {
        let stores = stores.clone();
        add = add.on_click(Rc::new(move |_, window, cx| {
            crate::views::hermes_connection::open(&stores, None, window, cx);
        }));
    }
    out.push(buttons(vec![add.into_any_element()]).into_any_element());

    let usable = list.enabled
        && active.as_ref().is_some_and(|c| {
            c.mode != "desktop"
                || match c.desktop_auth_kind.as_str() {
                    "nativePkce" => c.desktop_signed_in,
                    "dashboardCookie" => c.dashboard_signed_in,
                    _ => true,
                }
        });
    if !usable {
        if list.enabled && active.is_some() {
            out.push(signed_out_section(stores, &l, cx));
        }
        return out;
    }
    // Whether it is reachable, in one row whatever is known; then what is
    // managed on it (schedules, conversations) and what the agent brings
    // (skills, toolsets). What has to be read stands below, where it moves
    // nothing: what the server can do and its own report, and the agent's own
    // settings, which are read slowest.
    out.push(status_section(stores, status.as_ref(), &l, window, cx));
    let jobs = status
        .as_ref()
        .and_then(Loaded::ready)
        .is_none_or(|s| s.capabilities.jobs);
    if jobs {
        out.push(schedules_section(stores, &l, cx));
    }
    out.push(conversations_section(stores, &l, cx));
    out.push(capabilities_link(stores, &l, window, cx));
    if let Some(status) = status
        .as_ref()
        .and_then(Loaded::ready)
        .filter(|s| s.reachable)
    {
        let mut rows = vec![capabilities_row(status, &l, cx)];
        rows.extend(detail_rows(status).into_iter().map(|(key, shown)| {
            settings_row(None, key, None, value(shown, cx), cx).into_any_element()
        }));
        out.push(
            settings_section(l.hermes_server_status_title(), None, rows, cx).into_any_element(),
        );
    }
    let gateway = active.is_some_and(|c| c.mode == "desktop");
    if gateway {
        out.extend(super::hermes_agent::sections(
            stores,
            agent_fields,
            &l,
            window,
            cx,
        ));
    }
    out
}

/// Reads what the pane shows that has not been read yet.
fn load(stores: &Stores, cx: &mut App) {
    let admin = stores.hermes_admin.read(cx);
    // A read that failed is asked again on Retry, never on a redraw.
    let want_connections = admin.connections.is_none() && !admin.connections_failed();
    let usable = admin
        .connections
        .as_ref()
        .is_some_and(|l| l.enabled && l.active_id.is_some());
    let want_status = usable && admin.status.is_none();
    if !(want_connections || want_status) {
        return;
    }
    let store = stores.hermes_admin.clone();
    cx.defer(move |cx| {
        store.update(cx, |a, cx| {
            if want_connections {
                a.refresh_connections(cx);
            }
            if want_status {
                a.refresh_status(cx);
            }
        })
    });
}

/// Reads what the Capabilities page shows that has not been read yet: the
/// skills and toolsets, and on a Desktop Gateway its MCP servers.
pub(crate) fn load_capabilities(stores: &Stores, cx: &mut App) {
    let admin = stores.hermes_admin.read(cx);
    // A read that failed is asked again on showing the page and on Retry,
    // never on a redraw.
    let want_connections = admin.connections.is_none() && !admin.connections_failed();
    let usable = admin
        .connections
        .as_ref()
        .is_some_and(|l| l.enabled && l.active_id.is_some());
    let want_catalog = usable && admin.catalog.is_none();
    let want_mcp =
        usable && admin.mcp.is_none() && admin.active().is_some_and(|c| c.mode == "desktop");
    // Asked beside the servers: once for each connection.
    let want_offer = usable
        && admin.mcp_catalog_offer == McpCatalogOffer::Unasked
        && admin.active().is_some_and(|c| c.mode == "desktop");
    if !(want_connections || want_catalog || want_mcp || want_offer) {
        return;
    }
    let store = stores.hermes_admin.clone();
    cx.defer(move |cx| {
        store.update(cx, |a, cx| {
            if want_connections {
                a.refresh_connections(cx);
            }
            if want_offer {
                a.probe_mcp_catalog(cx);
            }
            if want_catalog {
                a.refresh_catalog(cx);
            }
            if want_mcp {
                a.refresh_mcp(cx);
            }
        })
    });
}

/// Skills, toolsets and MCP servers are on the main window's Capabilities
/// page: a row that opens it.
fn capabilities_link(stores: &Stores, l: &L10n, window: &mut Window, cx: &mut App) -> AnyElement {
    let navigation = stores.navigation.clone();
    conduit_components::views::kit::nav_row(
        "hermes-capabilities-link",
        IconName::Blocks,
        l.desktop_hermes_capabilities_link().into(),
        None,
        window,
        cx,
    )
    .debug_selector(|| "hermes-capabilities-link".into())
    .on_click(move |_, _, cx| {
        navigation.update(cx, |n, cx| {
            n.open_item(crate::stores::navigation::AreaItem::HermesCapabilities, cx)
        });
        crate::desktop::show_main(cx);
    })
    .into_any_element()
}

fn switch_section(stores: &Stores, enabled: bool, l: &L10n, cx: &mut App) -> AnyElement {
    let stores = stores.clone();
    let toggle = Switch::new("hermes-enabled", l.hermes_enable_title(), enabled).on_click(Rc::new(
        move |_, _, cx| hermes_admin::set_enabled(&stores, !enabled, cx),
    ));
    settings_section(
        SharedString::default(),
        Some(l.hermes_enable_subtitle().into()),
        vec![
            settings_row(
                Some(IconName::Bot),
                l.hermes_enable_title(),
                None,
                toggle,
                cx,
            )
            .into_any_element(),
        ],
        cx,
    )
    .into_any_element()
}

/// "Desktop Gateway · 127.0.0.1", as the phone summarises a connection.
/// [`connection_summary`] as Settings draws it: the host masked like
/// every server's under `--shots` ([`crate::views::privacy::host`]). The
/// shared case keeps the plain one.
pub fn connection_summary_shown(c: &HermesConnectionDto, l: &L10n, cx: &App) -> String {
    summary_with(c, l, |host| crate::views::privacy::host(host, cx))
}

pub fn connection_summary(c: &HermesConnectionDto, l: &L10n) -> String {
    summary_with(c, l, str::to_string)
}

/// The summary with its host as `host` shows it.
fn summary_with(c: &HermesConnectionDto, l: &L10n, show_host: impl Fn(&str) -> String) -> String {
    let mode = if c.mode == "desktop" {
        l.hermes_desktop_gateway()
    } else {
        l.desktop_hermes_mode_api()
    };
    // As the core gives it: the host alone, an IPv6 one without its
    // brackets, none for an address with no scheme.
    let host = url::Url::parse(&c.base_url)
        .ok()
        .and_then(|u| u.host_str().map(|h| h.trim_matches(['[', ']']).to_string()))
        .unwrap_or_default();
    let mut parts = vec![mode];
    if !host.is_empty() {
        parts.push(show_host(&host));
    }
    if c.plain_http {
        parts.push(l.hermes_not_encrypted());
    }
    parts.join(" · ")
}

fn connections_section(
    stores: &Stores,
    connections: &[HermesConnectionDto],
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let rows: Vec<AnyElement> = if connections.is_empty() {
        vec![
            settings_row(
                None,
                l.hermes_no_connections_title(),
                Some(l.hermes_no_connections_subtitle().into()),
                div(),
                cx,
            )
            .into_any_element(),
        ]
    } else {
        connections
            .iter()
            .map(|c| connection_row(stores, c, l, window, cx))
            .collect()
    };
    settings_section(
        l.hermes_connections_section_title(),
        (!connections.is_empty()).then(|| l.desktop_hermes_connections_footer().into()),
        rows,
        cx,
    )
    .into_any_element()
}

fn connection_row(
    stores: &Stores,
    c: &HermesConnectionDto,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let summary = connection_summary_shown(c, l, cx);
    let marked = stores.hermes_admin.read(cx).is_marked(&c.id);
    let subtitle = if marked {
        format!("{} · {summary}", l.hermes_active_connection())
    } else {
        summary
    };
    let edit = {
        let stores = stores.clone();
        let id = c.id.clone();
        Button::new(
            ElementId::Name(format!("hermes-edit-connection-{}", c.id).into()),
            l.desktop_edit_ellipsis(),
        )
        .on_click(Rc::new(move |_, window, cx| {
            // Not the row's click too (which would switch to it).
            cx.stop_propagation();
            crate::views::hermes_connection::open(&stores, Some(id.clone()), window, cx);
        }))
    };
    let spoken = format!("{}, {subtitle}", c.name);
    let pressed = pressed_fill(r.hover, &t);
    let row = div()
        .id(ElementId::Name(
            format!("hermes-connection-{}", c.id).into(),
        ))
        .role(Role::Button)
        .aria_label(SharedString::from(spoken))
        .aria_selected(marked)
        .w_full()
        .min_h(px(t.metrics.row_height + 16.))
        .px(px(12.))
        .py(px(8.))
        .flex()
        .items_center()
        .gap(px(10.))
        .child(
            div()
                .w(px(16.))
                .flex_none()
                .when(marked, |d| d.child(icon(IconName::Check, 14., r.text))),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap(px(2.))
                .child(
                    div()
                        .truncate()
                        .text_size(px(t.metrics.control))
                        .text_color(r.text)
                        .child(SharedString::from(c.name.clone())),
                )
                .child(
                    div()
                        .truncate()
                        .text_size(px(t.metrics.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(subtitle)),
                ),
        )
        .child(edit);
    if marked {
        return row.into_any_element();
    }
    let stores = stores.clone();
    let id = c.id.clone();
    let name = c.name.clone();
    row.cursor_pointer()
        .hover(|s| s.bg(r.hover))
        .active(|s| s.bg(pressed))
        .keyboard_shadow(cx)
        .tip(l.hermes_use_connection(), None)
        .on_click(move |_, _, cx| {
            hermes_admin::use_connection(&stores, &id, &name, cx);
        })
        .keyboard_list_item(Ring::Inset(6.), window, cx)
        .into_any_element()
}

/// The connection in use needs its sign-in, which can be done from here.
fn signed_out_section(stores: &Stores, l: &L10n, cx: &mut App) -> AnyElement {
    use crate::views::hermes_sign_in;
    let said = l.hermes_error_gateway_sign_in();
    let state = div()
        .id("hermes-status-value")
        .role(Role::Status)
        .aria_label(SharedString::from(said.clone()))
        .child(value(said, cx));
    let offered = hermes_sign_in::way(stores.hermes_admin.read(cx)).is_some();
    let row = settings_row(
        Some(IconName::Wifi),
        l.desktop_hermes_status(),
        None,
        div()
            .flex()
            .items_center()
            .gap(px(10.))
            .child(state)
            .when(offered, |d| {
                d.child(hermes_sign_in::button("hermes-status-sign-in", stores, cx))
            }),
        cx,
    )
    .into_any_element();
    settings_section(SharedString::default(), None, vec![row], cx).into_any_element()
}

fn status_section(
    stores: &Stores,
    status: Option<&Loaded<HermesStatus>>,
    l: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let refresh = {
        let store = stores.hermes_admin.clone();
        Button::new("hermes-status-refresh", l.desktop_hermes_refresh()).on_click(Rc::new(
            move |_, _, cx| store.update(cx, |a, cx| a.refresh_shown(cx)),
        ))
    };
    let _ = window;
    let mut rows = vec![];
    match status {
        // As high as the row that follows, so nothing below it moves.
        None | Some(Loaded::Loading) => rows.push(
            settings_row(
                Some(IconName::Wifi),
                l.desktop_hermes_status(),
                None,
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .child(value(l.loading_short(), cx))
                    .child(refresh.disabled(true)),
                cx,
            )
            .into_any_element(),
        ),
        Some(Loaded::Failed(_)) => rows.push(
            settings_row(None, l.desktop_server_status_failed(), None, refresh, cx)
                .into_any_element(),
        ),
        Some(Loaded::Ready(status)) => {
            let (dot, said) = if status.reachable {
                (t.roles.success, l.connected_to_server())
            } else {
                (t.roles.danger, l.desktop_hermes_unreachable())
            };
            let state = div()
                .id("hermes-status-value")
                .role(Role::Status)
                .aria_label(SharedString::from(said.clone()))
                .flex()
                .items_center()
                .gap(px(6.))
                .child(div().size(px(8.)).rounded_full().bg(dot))
                .child(value(said, cx));
            rows.push(
                settings_row(
                    Some(IconName::Wifi),
                    l.desktop_hermes_status(),
                    None,
                    div()
                        .flex()
                        .items_center()
                        .gap(px(10.))
                        .child(state)
                        .child(refresh),
                    cx,
                )
                .into_any_element(),
            );
        }
    }
    settings_section(SharedString::default(), None, rows, cx).into_any_element()
}

/// What the server can do, as chips.
fn capabilities_row(status: &HermesStatus, l: &L10n, cx: &App) -> AnyElement {
    let t = cx.conduit();
    let c = &status.capabilities;
    let chips = [
        (l.hermes_capability_approval(), c.run_approval),
        (l.hermes_capability_skills(), c.skills),
        (l.hermes_capability_toolsets(), c.toolsets),
        (l.hermes_capability_jobs(), c.jobs),
        (l.hermes_capability_sessions(), c.sessions),
    ];
    div()
        .px(px(12.))
        .py(px(10.))
        .flex()
        .flex_col()
        .gap(px(8.))
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text)
                .child(l.hermes_capabilities_title()),
        )
        .child(
            div().flex().flex_wrap().gap(px(6.)).children(
                chips
                    .into_iter()
                    .map(|(label, on)| capability_chip(label, on, l, cx)),
            ),
        )
        .into_any_element()
}

fn capability_chip(label: String, on: bool, l: &L10n, cx: &App) -> AnyElement {
    let t = cx.conduit();
    let r = t.roles;
    let color = if on { r.text } else { r.text_subtle };
    let spoken = format!(
        "{label}, {}",
        if on {
            l.enabled_label()
        } else {
            l.disabled_label()
        }
    );
    div()
        .id(ElementId::Name(format!("hermes-capability-{label}").into()))
        .role(Role::Status)
        .aria_label(SharedString::from(spoken))
        .px(px(8.))
        .py(px(3.))
        .flex()
        .items_center()
        .gap(px(4.))
        .rounded_full()
        .bg(conduit_components::theme::with_alpha(color, 0.12))
        .text_size(px(t.metrics.small))
        .text_color(conduit_components::theme::legible_text(
            color,
            r.text,
            t.surfaces.window,
            4.5,
        ))
        .child(icon(
            if on { IconName::Check } else { IconName::Minus },
            11.,
            color,
        ))
        .child(SharedString::from(label))
        .into_any_element()
}

/// The server's own report, as the phone lists it: each text or number,
/// its key in words ("gateway_state" → "Gateway state"). Yes-or-no flags
/// are the server's internals and stay out.
pub fn detail_rows(status: &HermesStatus) -> Vec<(String, String)> {
    let mut out = vec![];
    let Some(details) = status.details.as_object() else {
        return out;
    };
    for (key, value) in details {
        let shown = match value {
            serde_json::Value::String(s) if !s.trim().is_empty() => s.clone(),
            serde_json::Value::Number(n) => n.to_string(),
            _ => continue,
        };
        let mut words = key.replace('_', " ");
        if let Some(first) = words.get(0..1) {
            words = first.to_uppercase() + &words[1..];
        }
        out.push((words, shown));
        if out.len() == 8 {
            break;
        }
    }
    out
}

fn schedules_section(stores: &Stores, l: &L10n, cx: &mut App) -> AnyElement {
    let navigation = stores.navigation.clone();
    let review = Button::new(
        "hermes-review-schedules",
        l.desktop_hermes_review_schedules(),
    )
    .on_click(Rc::new(move |_, _, cx| {
        navigation.update(cx, |n, cx| {
            n.open_item(crate::stores::navigation::AreaItem::HermesJobs, cx)
        });
        crate::desktop::show_main(cx);
    }));
    settings_section(
        l.hermes_scheduled_agents_title(),
        Some(l.desktop_hermes_scheduled_agents_footer().into()),
        vec![
            settings_row(
                Some(IconName::CalendarClock),
                l.hermes_scheduled_agents_title(),
                None,
                review,
                cx,
            )
            .into_any_element(),
        ],
        cx,
    )
    .into_any_element()
}

/// Turns Show Scheduled Runs on or off, from Settings or the sidebar's
/// Show: one the daemon refuses is said, and the switch keeps the value the
/// daemon kept.
pub fn set_show_scheduled_runs(stores: &Stores, on: bool, cx: &mut App) {
    let patch = AppSettingsPatch {
        hermes_show_scheduled_sessions: Some(on),
        ..Default::default()
    };
    save_list_switch(
        stores,
        patch,
        |s| &mut s.scheduled_runs_writes,
        L10n::hermes_show_scheduled_runs,
        cx,
    );
}

/// Turns Group by Project on or off, as [`set_show_scheduled_runs`] does.
pub fn set_group_by_project(stores: &Stores, on: bool, cx: &mut App) {
    let patch = AppSettingsPatch {
        hermes_group_by_project: Some(on),
        ..Default::default()
    };
    save_list_switch(
        stores,
        patch,
        |s| &mut s.group_by_project_writes,
        L10n::hermes_group_by_project,
        cx,
    );
}

/// Saves `patch`, one switch's; `writes` counts the changes of that switch.
fn save_list_switch(
    stores: &Stores,
    patch: AppSettingsPatch,
    writes: fn(&mut AppSettingsStore) -> &mut u64,
    title: fn(&L10n) -> String,
    cx: &mut App,
) {
    let (write, answer) = stores.app_settings.update(cx, |s, cx| {
        *writes(s) += 1;
        let write = *writes(s);
        (write, s.save(patch, cx))
    });
    let settings = stores.app_settings.downgrade();
    let toasts = stores.toasts.downgrade();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !matches!(answer.await, Ok(false)) {
            return;
        }
        // A newer change of the setting says its own outcome.
        let newest = settings
            .update(cx, |s, _| *writes(s) == write)
            .unwrap_or(false);
        if newest {
            let _ = toasts.update(cx, |t, cx| {
                let l10n = cx.l10n();
                let text = l10n.desktop_hermes_setting_save_failed(&title(l10n));
                t.show(NoticeLevel::Error, text, cx)
            });
        }
    })
    .detach();
}

/// Conversations: Show Scheduled Runs, as on a phone (each run of a
/// scheduled agent starts its own chat; off, they leave the Hermes list,
/// pinned ones kept); and Group by Project, for a gateway that can.
fn conversations_section(stores: &Stores, l: &L10n, cx: &mut App) -> AnyElement {
    let on = stores
        .app_settings
        .read(cx)
        .settings()
        .hermes_show_scheduled_sessions;
    let stores_click = stores.clone();
    let note = l.hermes_show_scheduled_runs_description();
    let switch = Switch::new(
        "hermes-show-scheduled-runs",
        l.hermes_show_scheduled_runs(),
        on,
    )
    .description(note.clone())
    .on_click(Rc::new(move |_, _, cx| {
        set_show_scheduled_runs(&stores_click, !on, cx);
    }));
    let projects = group_by_project_row(stores, l, cx);
    settings_section(
        l.hermes_conversations_title(),
        None,
        vec![
            settings_row(
                Some(IconName::Eye),
                l.hermes_show_scheduled_runs(),
                Some(note.into()),
                switch,
                cx,
            )
            .into_any_element(),
            projects,
        ],
        cx,
    )
    .into_any_element()
}

/// Group by Project: off limits, and why, where the connection can't say which
/// project a conversation is in.
fn group_by_project_row(stores: &Stores, l: &L10n, cx: &mut App) -> AnyElement {
    let on = stores
        .app_settings
        .read(cx)
        .settings()
        .hermes_group_by_project;
    let hermes = stores.areas.read(cx).hermes.as_ref();
    let can = hermes.is_none_or(|h| h.can_group_by_project);
    let note = if !can {
        l.hermes_group_by_project_needs_gateway()
    } else if hermes.is_some_and(|h| h.projects_too_old) {
        l.hermes_projects_too_old()
    } else {
        l.hermes_group_by_project_description()
    };
    let stores = stores.clone();
    let switch = Switch::new("hermes-group-by-project", l.hermes_group_by_project(), on)
        .description(note.clone())
        .disabled(!can)
        .on_click(Rc::new(move |_, _, cx| {
            set_group_by_project(&stores, !on, cx);
        }));
    settings_row(
        Some(IconName::Folder),
        l.hermes_group_by_project(),
        Some(note.into()),
        switch,
        cx,
    )
    .into_any_element()
}

/// "Hermes is still installing …": a status row, announced as it appears.
pub(crate) fn installing_row(name: &str, text: String, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .id(ElementId::Name(
            format!("hermes-mcp-installing-{name}").into(),
        ))
        .role(Role::Status)
        .aria_label(SharedString::from(text.clone()))
        .px(px(12.))
        .py(px(10.))
        .flex()
        .items_center()
        .gap(px(8.))
        .child(icon(IconName::ClockFading, 14., t.roles.text_subtle))
        .child(
            div()
                .flex_1()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(text),
        )
        .into_any_element()
}

/// Add from Catalog: a native menu of the servers Hermes offers.
pub(crate) fn show_catalog(stores: &Stores, window: &mut Window, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    // The answer is shown only while the connection it was asked of is in use.
    let asked = stores.hermes_admin.read(cx).ask_catalog();
    let call = rpc.call::<methods::HermesMcpCatalog>(&NoParams);
    let (stores, opened) = (stores.clone(), stores.hermes_admin.read(cx).opened());
    let admin = stores.hermes_admin.downgrade();
    let handle = window.window_handle();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        let l = cx.update(|cx| cx.l10n().clone());
        let entries = match result {
            // Opened before the page knew: the row goes.
            Ok(catalog) if catalog.removed => {
                let _ = admin.update(cx, |a, cx| a.mcp_catalog_gone(&asked, cx));
                return;
            }
            Ok(catalog) => catalog.entries,
            Err(e) => {
                log::info!("hermes.mcp.catalog: {e}");
                let text = l.desktop_hermes_mcp_catalog_failed();
                cx.update(|cx| tell(&stores, &opened, NoticeLevel::Error, text, cx));
                return;
            }
        };
        if entries.is_empty() {
            let text = l.desktop_hermes_mcp_catalog_empty();
            cx.update(|cx| tell(&stores, &opened, NoticeLevel::Info, text, cx));
            return;
        }
        if !admin
            .update(cx, |a, _| a.take_catalog(&asked, entries.clone()))
            .unwrap_or(false)
        {
            return;
        }
        let _ = handle.update(cx, |_, window, cx| {
            let mut native = NativeMenu::new();
            for entry in entries {
                let mut label = if entry.description.trim().is_empty() {
                    entry.name.clone()
                } else {
                    format!("{} — {}", entry.name, first_sentence(&entry.description))
                };
                // It asks for values first: a sheet follows.
                if !entry.credentials.is_empty() && entry.can_add {
                    label.push('…');
                }
                // One that needs what this connection cannot send is
                // listed, dimmed, as on a phone.
                native = native.menu_with_disabled(
                    label,
                    !entry.can_add,
                    Box::new(SettingsChoice {
                        menu: CATALOG_MENU.into(),
                        value: entry.name,
                    }),
                );
            }
            native.show(window.mouse_position(), window, cx);
        });
    })
    .detach();
}

fn first_sentence(text: &str) -> String {
    let text = text.trim();
    let cut = text.find(". ").map(|i| i + 1).unwrap_or(text.len()).min(90);
    let mut out: String = text.chars().take(cut).collect();
    if out.len() < text.len() && !out.ends_with('.') {
        out.push('…');
    }
    out
}

/// A pick from an MCP server's row menu or Add from Catalog.
pub fn choose(stores: &Stores, menu: &str, value: &str, window: &mut Window, cx: &mut App) {
    let l = cx.l10n().clone();
    let rpc = stores.connection.read(cx).rpc();
    // The connection in use, as the daemon names it: what is asked of one
    // server is refused once another is in use.
    let connection = stores.hermes_admin.read(cx).connection();
    let server = |name: &str| HermesMcpRef {
        name: name.to_string(),
        connection: connection.clone(),
    };
    if menu == CATALOG_MENU {
        // A pick from a menu of another connection's catalog (one came into
        // use since it was shown) adds nothing: the catalog in use now is
        // shown instead.
        let Some((entry, read_for)) = stores.hermes_admin.read(cx).catalog_entry(value) else {
            show_catalog(stores, window, cx);
            return;
        };
        // An entry that asks for values opens a sheet asking for them.
        if !entry.credentials.is_empty() {
            crate::views::hermes_mcp::open_catalog(stores, entry, window, cx);
            return;
        }
        let name = value.to_string();
        if !entry.runs_on_host {
            add_from_catalog(stores, &name, entry.oauth, read_for, cx);
            return;
        }
        // One that runs something on Hermes's computer is asked first; a
        // Yes holds only for the connection and profile it was asked under.
        let spec = crate::views::hermes_mcp::runs_on_host_sheet(&entry, &l);
        let ask = present_sheet(window, spec, cx);
        let opened = stores.hermes_admin.read(cx).opened();
        let stores = stores.clone();
        cx.spawn(async move |cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            cx.update(|cx| {
                if stores
                    .hermes_admin
                    .read(cx)
                    .still_in_use_on_profile(&opened)
                    && opened.connection == read_for
                {
                    add_from_catalog(&stores, &name, entry.oauth, read_for, cx);
                }
            });
        })
        .detach();
        return;
    }
    let Some((action, name)) = value.split_once(':') else {
        return;
    };
    let name = name.to_string();
    // A server's busy mark and list are the connection in use's: a test or
    // sign-in answered after a switch leaves them alone.
    let generation = stores.hermes_admin.read(cx).generation();
    let busy = |stores: &Stores, on: bool, cx: &mut App| {
        let name = name.clone();
        stores
            .hermes_admin
            .update(cx, |a, cx| a.set_mcp_busy(&name, on, cx));
    };
    match action {
        "test" => {
            busy(stores, true, cx);
            let call = rpc.call::<methods::HermesMcpTest>(&server(&name));
            let admin = stores.hermes_admin.downgrade();
            let (stores, opened) = (stores.clone(), stores.hermes_admin.read(cx).opened());
            cx.spawn(async move |cx: &mut AsyncApp| {
                let result = call.await;
                let l = cx.update(|cx| cx.l10n().clone());
                let (level, text) = match result {
                    Ok(r) if r.ok => (NoticeLevel::Success, l.desktop_hermes_mcp_test_ok(&name)),
                    _ => (NoticeLevel::Error, l.desktop_hermes_mcp_test_failed(&name)),
                };
                cx.update(|cx| tell(&stores, &opened, level, text, cx));
                let _ = admin.update(cx, |a, cx| {
                    if !a.is_current(generation) {
                        return;
                    }
                    a.set_mcp_busy(&name, false, cx);
                    // The tools a test found show in the row.
                    a.refresh_mcp(cx);
                });
            })
            .detach();
        }
        "signIn" => sign_in(stores, &name, false, cx),
        "key" => crate::views::hermes_mcp::open_key(stores, &name, window, cx),
        "enable" | "disable" => {
            let on = action == "enable";
            stores
                .hermes_admin
                .update(cx, |a, cx| a.set_mcp_enabled(stores, &name, on, cx));
        }
        "remove" => {
            let spec = SheetSpec::new(
                l.desktop_hermes_mcp_remove_title(&name),
                l.desktop_hermes_mcp_remove_message(),
                l.desktop_settings_remove_server(),
                l.cancel(),
            )
            .destructive();
            let ask = present_sheet(window, spec, cx);
            let stores = stores.clone();
            // The server asked about is the connection in use now's.
            let opened = stores.hermes_admin.read(cx).opened();
            cx.spawn(async move |cx: &mut AsyncApp| {
                if !ask.await {
                    return;
                }
                cx.update(|cx| {
                    // Asked under another connection, or another profile of
                    // this one: nothing is removed.
                    if !stores
                        .hermes_admin
                        .read(cx)
                        .still_in_use_on_profile(&opened)
                    {
                        return;
                    }
                    let admin = stores.hermes_admin.clone();
                    admin.update(cx, |a, cx| a.remove_mcp(&stores, &name, cx));
                });
            })
            .detach();
        }
        _ => {}
    }
}

/// Signs in to MCP server `name` with OAuth in the browser (its row's Sign
/// In, or straight after a catalog add, `after_add`, whose failure says the
/// server was added all the same).
fn sign_in(stores: &Stores, name: &str, after_add: bool, cx: &mut App) {
    // One browser sign-in at a time per server.
    if stores.hermes_admin.read(cx).mcp_busy.contains(name) {
        return;
    }
    let l = cx.l10n().clone();
    let name = name.to_string();
    let rpc = stores.connection.read(cx).rpc();
    // The connection in use: refused once another is; its busy mark and
    // list are left alone after a switch.
    let (opened, generation) = {
        let admin = stores.hermes_admin.read(cx);
        (admin.opened(), admin.generation())
    };
    stores
        .hermes_admin
        .update(cx, |a, cx| a.set_mcp_busy(&name, true, cx));
    stores.toasts.update(cx, |t, cx| {
        t.show(
            NoticeLevel::Info,
            l.desktop_hermes_mcp_signing_in(&name),
            cx,
        )
    });
    let call = rpc.call::<methods::HermesMcpAuthenticate>(&HermesMcpRef {
        name: name.clone(),
        connection: opened.connection.clone(),
    });
    let stores = stores.clone();
    let admin = stores.hermes_admin.downgrade();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        let l = cx.update(|cx| cx.l10n().clone());
        // Still waiting on the browser past the call's limit: the
        // list follows when the daemon says it is done.
        if let Err(e) = &result
            && e.code.as_str() == "rpc.timeout"
        {
            let _ = admin.update(cx, |a, cx| {
                if a.is_current(generation) {
                    a.set_mcp_busy(&name, false, cx);
                }
            });
            return;
        }
        let ok = result.is_ok();
        let text = match (ok, after_add) {
            (true, _) => l.desktop_hermes_mcp_signed_in(&name),
            (false, true) => l.hermes_mcp_added_sign_in_unfinished(&name),
            (false, false) => l.desktop_hermes_mcp_sign_in_failed(&name),
        };
        let level = if ok {
            NoticeLevel::Success
        } else {
            NoticeLevel::Error
        };
        cx.update(|cx| tell(&stores, &opened, level, text, cx));
        let _ = admin.update(cx, |a, cx| {
            if !a.is_current(generation) {
                return;
            }
            a.set_mcp_busy(&name, false, cx);
            a.refresh_mcp(cx);
        });
    })
    .detach();
}

/// What follows a catalog add: the servers now; "still installing" said
/// until it is listed; or Added, then OAuth sign-in when it signs in so.
/// `ticket` is the add's, asked when it was sent: made under another
/// connection than the one in use now, nothing more of it happens here.
pub fn catalog_added(
    stores: &Stores,
    name: &str,
    oauth: bool,
    added: HermesMcpCatalogAdded,
    ticket: hermes_admin::Ticket,
    cx: &mut App,
) {
    let HermesMcpCatalogAdded {
        servers,
        still_installing,
        sign_in: signs_in,
    } = added;
    let current = stores.hermes_admin.update(cx, |a, cx| {
        let current = a.is_current(ticket.generation());
        a.answer_mcp(ticket, servers, cx);
        if current && still_installing {
            a.set_installing(name, oauth, cx);
        }
        current
    });
    if !current {
        return;
    }
    let opened = stores.hermes_admin.read(cx).opened();
    if still_installing {
        let text = if oauth {
            cx.l10n().hermes_mcp_still_installing_sign_in(name)
        } else {
            cx.l10n().hermes_mcp_still_installing(name)
        };
        tell(stores, &opened, NoticeLevel::Info, text, cx);
        return;
    }
    let text = cx.l10n().desktop_hermes_mcp_added(name);
    tell(stores, &opened, NoticeLevel::Success, text, cx);
    if signs_in {
        sign_in(stores, name, true, cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A refusal is said even when the settings are read again while the
    /// change waits for its answer, and not for a change a newer one
    /// replaced.
    #[gpui_kit::test]
    fn a_refusal_is_said_through_a_refresh_and_only_for_the_newest_change(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let refusal = || {
            Err(conduit_daemon::protocol::error(
                "rpc.unavailable",
                "preference changes are unavailable",
            ))
        };
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        cx.run_until_parked();
        let toasts =
            |cx: &mut gpui_kit::TestAppContext| cx.read(|cx| stores.toasts.read(cx).toasts.len());
        let before = toasts(cx);
        daemon.once::<methods::SettingsSet>(refusal());
        let held = daemon.hold::<methods::SettingsSet>();
        cx.update(|cx| set_show_scheduled_runs(&stores, false, cx));
        cx.run_until_parked();
        stores.app_settings.update(cx, |s, cx| s.refresh(cx));
        held.release();
        cx.run_until_parked();
        assert_eq!(toasts(cx), before + 1, "the refresh dropped the refusal");

        // Two changes: the older one's refusal is not said. (The notice
        // said above is cleared: the same notice twice in a row is one.)
        stores.toasts.update(cx, |t, _| t.toasts.clear());
        let before = toasts(cx);
        daemon.once::<methods::SettingsSet>(refusal());
        daemon.once::<methods::SettingsSet>(refusal());
        let held = daemon.hold::<methods::SettingsSet>();
        cx.update(|cx| {
            set_show_scheduled_runs(&stores, false, cx);
            set_show_scheduled_runs(&stores, true, cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        assert_eq!(toasts(cx), before + 1);
    }

    /// A Show Scheduled Runs change the daemon refuses is said, from
    /// Settings and from the sidebar's Show alike.
    #[gpui_kit::test]
    fn a_refused_show_scheduled_runs_change_is_said(cx: &mut gpui_kit::TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::SettingsSet>(Err(conduit_daemon::protocol::error(
            "rpc.unavailable",
            "preference changes are unavailable",
        )));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        cx.run_until_parked();
        let before = cx.read(|cx| stores.toasts.read(cx).toasts.len());
        cx.update(|cx| set_show_scheduled_runs(&stores, false, cx));
        cx.run_until_parked();
        cx.read(|cx| {
            assert_eq!(
                stores.toasts.read(cx).toasts.len(),
                before + 1,
                "the refusal was not said"
            );
            assert!(
                stores
                    .app_settings
                    .read(cx)
                    .settings()
                    .hermes_show_scheduled_sessions,
                "the switch shows a value the daemon did not keep"
            );
        });
    }
}

#[cfg(test)]
mod shown_summary_tests {
    use super::*;

    /// Under `--shots` a Hermes connection's line shows a stand-in host,
    /// never the real one, as servers' and Direct connections' do.
    #[gpui_kit::test]
    fn a_hermes_line_masks_its_host_in_screenshots(cx: &mut gpui_kit::TestAppContext) {
        let c: HermesConnectionDto = serde_json::from_value(serde_json::json!({
            "id": "h1",
            "name": "Harbour Hermes",
            "baseUrl": "https://private-gateway.harbour.internal:8642",
        }))
        .expect("a synthetic connection");
        let l = L10n::new("en");
        cx.update(|cx| {
            cx.set_global(crate::views::privacy::Redact(true));
            let shown = connection_summary_shown(&c, &l, cx);
            assert!(!shown.contains("harbour.internal"), "{shown}");
            assert!(shown.contains("example"), "{shown}");
            cx.set_global(crate::views::privacy::Redact(false));
            assert!(
                connection_summary_shown(&c, &l, cx).contains("private-gateway.harbour.internal")
            );
        });
    }
}

#[cfg(test)]
mod late_group_tests {
    use conduit_protocol::{HermesSettingDto, HermesSettingsDto};

    use super::*;
    use crate::stores::hermes_agent_settings::{Section, flag, items, keys, text};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::settings::hermes_agent::AgentFields;

    /// Settings › Hermes as a whole.
    struct Page(Stores, gpui_kit::Entity<AgentFields>);

    impl Render for Page {
        fn render(
            &mut self,
            window: &mut Window,
            cx: &mut gpui_kit::Context<Self>,
        ) -> impl IntoElement {
            div()
                .flex()
                .flex_col()
                .children(sections(&self.0, &self.1, window, cx))
        }
    }

    /// The server's status and the agent's settings, a row each until they are
    /// read, leave the rest of the page in place; so does a status that can't
    /// be read.
    #[gpui_kit::test]
    fn what_is_read_leaves_the_rest_of_the_page_in_place(cx: &mut gpui_kit::TestAppContext) {
        for reached in [true, false] {
            stays_in_place(reached, cx);
        }
    }

    fn stays_in_place(reached: bool, cx: &mut gpui_kit::TestAppContext) {
        let daemon = FakeDaemon::new();
        if reached {
            daemon.returns::<methods::HermesStatus>(
                serde_json::from_value(serde_json::json!({
                    "configured": true,
                    "reachable": true,
                    "capabilities": {"runApproval": true, "skills": true, "toolsets": true,
                        "jobs": true, "sessions": true},
                    "details": {"version": "0.23.0"},
                }))
                .expect("a synthetic status"),
            );
        } else {
            daemon.on::<methods::HermesStatus>(|_| {
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
        }
        let status = daemon.hold::<methods::HermesStatus>();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesGatewaySettingsGet>(HermesSettingsDto {
            available: true,
            settings: [
                (keys::CHECKPOINTS, flag(false)),
                (keys::ALLOWED_COMMANDS, items(vec!["ls".into()])),
                (keys::SERVICE_TIER, text("")),
            ]
            .map(|(key, value)| HermesSettingDto {
                key: key.into(),
                value,
                choices: vec![],
            })
            .into(),
        });
        daemon.returns::<methods::HermesGatewayModelGet>(
            serde_json::from_value(serde_json::json!({
                "available": true,
                "current": {"provider": "custom", "model": "demo-model"},
                "options": [{"choice": {"provider": "custom", "model": "demo-model"},
                    "name": "Demo Model", "providerName": "Custom", "fast": true}],
            }))
            .expect("a synthetic model"),
        );
        let model = daemon.hold::<methods::HermesGatewayModelGet>();
        let held = daemon.hold::<methods::HermesGatewaySettingsGet>();
        let connections = serde_json::from_value(serde_json::json!({
            "enabled": true,
            "activeId": "shed",
            "connection": "0a1b2c3d:shed",
            "connections": [{
                "id": "shed", "name": "Potting shed", "active": true,
                "baseUrl": "http://127.0.0.1:20401", "mode": "desktop",
            }],
        }))
        .expect("a synthetic connection");
        stores
            .hermes_admin
            .update(cx, |a, cx| a.adopt_connections(connections, cx));
        let stores_ = stores.clone();
        let (_, vcx) = cx.add_window_view(|window, cx| {
            let fields = cx.new(|cx| AgentFields::new(stores_.clone(), window, cx));
            Page(stores_, fields)
        });
        let link = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.run_until_parked();
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx);
            });
            vcx.debug_bounds("hermes-capabilities-link")
                .expect("the way to Capabilities")
        };
        let section = |vcx: &gpui_kit::VisualTestContext| {
            stores
                .hermes_admin
                .read_with(vcx, |a, _| a.agent.section.clone())
        };
        let before = link(vcx);
        assert!(matches!(section(vcx), None | Some(Section::Loading)));
        status.release();
        assert_eq!(link(vcx), before, "reached: {reached}");
        stores.hermes_admin.read_with(vcx, |a, _| match &a.status {
            Some(Loaded::Ready(s)) => assert!(reached && s.reachable),
            Some(Loaded::Failed(_)) => assert!(!reached),
            _ => panic!("the status was not read"),
        });
        held.release();
        assert_eq!(link(vcx), before);
        assert!(matches!(section(vcx), Some(Section::Ready)));

        // The model, read on its own, brings rows of its own.
        let commands = vcx.debug_bounds("hermes-command-add-row").expect("Safety");
        model.release();
        link(vcx);
        stores
            .hermes_admin
            .read_with(vcx, |a, _| assert!(a.model.verified_option().is_some()));
        assert_eq!(vcx.debug_bounds("hermes-command-add-row"), Some(commands));
    }
}

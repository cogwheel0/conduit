//! Settings › Tailscale and shared Tailscale device picker / routing helpers
//! for server and connection forms.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Segment, Segmented, Switch};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{NoticeLevel, TailscaleConfigPatchDto, TailscalePeerDto};
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, ClipboardItem, Context, Entity, SharedString,
    Subscription, WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::views::forms;

use super::controls::{buttons, value};

/// Per-server routing overrides in the segmented control's order.
pub const SERVER_ROUTING_MODES: [&str; 3] = ["auto", "always", "never"];

/// Called with the chosen routing mode or the picked device's URL.
pub type OnPick = Rc<dyn Fn(String, &mut Window, &mut App)>;

/// Reusable per-server Tailscale routing override row (`Automatic` / `Always` /
/// `Direct only`) for Open WebUI, Direct, and Hermes forms. `locked` (a save
/// of the form is out) dims it and takes no choice. Without the Tailscale
/// library, `Always` is shown but cannot be chosen; the note under the row
/// says why, or what `Always` does when it is the choice.
pub fn server_routing_row(
    id: impl Into<SharedString>,
    current: &str,
    locked: bool,
    on_select: OnPick,
    cx: &mut App,
) -> AnyElement {
    let l10n = cx.l10n().clone();
    let in_build = cx.try_global::<crate::AppState>().is_none_or(|app| {
        app.stores
            .tailscale
            .read(cx)
            .snapshot
            .status
            .native_available
    });
    let idx = SERVER_ROUTING_MODES
        .iter()
        .position(|m| *m == current)
        .unwrap_or(0);
    let unavailable: SharedString = l10n.tailscale_unavailable_description().into();
    let note: Option<SharedString> = if !in_build {
        Some(unavailable.clone())
    } else if current == "always" {
        Some(l10n.tailscale_always_note().into())
    } else {
        None
    };
    let mut control = Segmented::new(
        id.into(),
        l10n.tailscale_server_routing_label(),
        vec![
            Segment::new(l10n.tailscale_server_routing_auto()),
            Segment::new(l10n.tailscale_server_routing_always())
                .disabled(!in_build)
                .reason(Some(unavailable)),
            Segment::new(l10n.tailscale_server_routing_never()),
        ],
        idx,
    );
    if !locked {
        control = control.on_select(Rc::new(move |i, window, cx| {
            if let Some(mode) = SERVER_ROUTING_MODES.get(i) {
                on_select((*mode).to_string(), window, cx);
            }
        }));
    }
    let control = div().when(locked, |d| d.opacity(0.45)).child(control);
    settings_row(
        Some(IconName::Split),
        l10n.tailscale_server_routing_label(),
        note,
        control,
        cx,
    )
    .into_any_element()
}

/// Device chips the picker shows before its Show All chip.
const PEER_PICKER_SHOWN: usize = 6;

/// Renders a compact Tailscale device picker row for Add/Edit Server forms
/// when inbuilt Tailscale is connected and peers are available.
pub fn peer_picker_bar(
    stores: &Stores,
    on_pick: OnPick,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let snap = stores.tailscale.read(cx).snapshot.clone();
    if !snap.status.native_available {
        return None;
    }
    if snap.status.state != "connected" {
        return Some(
            div()
                .flex()
                .items_center()
                .justify_between()
                .gap(px(8.))
                .child(
                    div()
                        .text_size(px(11.))
                        .text_color(t.roles.text_subtle)
                        .child(l10n.tailscale_title()),
                )
                .child(
                    Button::new("ts-configure-shortcut", l10n.tailscale_configure_button())
                        .on_click(Rc::new(|_, _, cx| {
                            crate::open_settings(Some(crate::views::settings::Tab::Tailscale), cx);
                        })),
                )
                .into_any_element(),
        );
    }
    let peers: Vec<TailscalePeerDto> = snap
        .status
        .peers
        .into_iter()
        .filter(|p| p.preferred_server_url.is_some())
        .collect();
    if peers.is_empty() {
        return None;
    }
    let show_all = window.use_keyed_state("ts-peer-picker-all", cx, |_, _| false);
    let all = *show_all.read(cx);
    let overflow = peers.len() > PEER_PICKER_SHOWN;
    let shown = if all { peers.len() } else { PEER_PICKER_SHOWN };
    let mut chips = Vec::new();
    for (idx, peer) in peers.into_iter().take(shown).enumerate() {
        let Some(url) = peer.preferred_server_url.clone() else {
            continue;
        };
        let label = if !peer.host_name.trim().is_empty() {
            peer.host_name.clone()
        } else if !peer.dns_name.trim().is_empty() {
            peer.dns_name.clone()
        } else {
            peer.id.clone()
        };
        let on_pick = on_pick.clone();
        chips.push(
            Button::new(format!("ts-peer-chip-{idx}"), label)
                .on_click(Rc::new(move |_, window, cx| {
                    on_pick(url.clone(), window, cx);
                }))
                .into_any_element(),
        );
    }
    if overflow {
        let label = if all {
            l10n.markdown_show_less()
        } else {
            l10n.desktop_show_all()
        };
        chips.push(
            Button::new("ts-peer-chip-all", label)
                .on_click(Rc::new(move |_, _, cx| {
                    show_all.update(cx, |all, cx| {
                        *all = !*all;
                        cx.notify();
                    });
                }))
                .into_any_element(),
        );
    }
    Some(
        div()
            .flex()
            .flex_col()
            .gap(px(6.))
            .child(
                div()
                    .text_size(px(11.))
                    .text_color(t.roles.text_subtle)
                    .child(l10n.tailscale_pick_device()),
            )
            .child(div().flex().flex_wrap().gap(px(6.)).children(chips))
            .into_any_element(),
    )
}

/// Settings › Tailscale pane.
pub struct TailscalePane {
    stores: Stores,
    hostname: Entity<InputState>,
    control_url: Entity<InputState>,
    auth_key: Entity<InputState>,
    seeded: bool,
    saving: bool,
    save_failed: bool,
    _sub: Subscription,
}

impl TailscalePane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l10n = cx.l10n().clone();
        let hostname = forms::input(l10n.tailscale_hostname_hint(), false, window, cx);
        let control_url = forms::input(l10n.tailscale_control_url_hint(), false, window, cx);
        let auth_key = forms::input(l10n.tailscale_auth_key_hint(), true, window, cx);
        let sub = cx.observe(&stores.tailscale, |_, _, cx| cx.notify());
        stores.tailscale.update(cx, |s, cx| s.refresh(cx));
        Self {
            stores,
            hostname,
            control_url,
            auth_key,
            seeded: false,
            saving: false,
            save_failed: false,
            _sub: sub,
        }
    }

    fn seed_if_ready(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.seeded {
            return;
        }
        let store = self.stores.tailscale.read(cx);
        if !store.loaded {
            return;
        }
        self.seeded = true;
        let cfg = store.snapshot.config.clone();
        self.hostname
            .update(cx, |i, cx| i.set_value(cfg.hostname, window, cx));
        self.control_url
            .update(cx, |i, cx| i.set_value(cfg.control_url, window, cx));
    }

    fn save_fields(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let hostname = self.hostname.read(cx).value().trim().to_string();
        let control_url = self.control_url.read(cx).value().trim().to_string();
        let auth_key =
            Some(self.auth_key.read(cx).value().trim().to_string()).filter(|k| !k.is_empty());
        let sent_key = auth_key.is_some();
        let patch = TailscaleConfigPatchDto {
            hostname: Some(hostname),
            control_url: Some(control_url),
            auth_key,
            ..Default::default()
        };
        self.saving = true;
        self.save_failed = false;
        cx.notify();
        let saved = self
            .stores
            .tailscale
            .update(cx, |s, cx| s.configure(patch, cx));
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = saved.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    s.saving = false;
                    if result.is_err() {
                        s.save_failed = true;
                    } else {
                        if sent_key {
                            s.auth_key.update(cx, |i, cx| i.set_value("", window, cx));
                        }
                        let msg = cx.l10n().tailscale_settings_saved();
                        s.stores
                            .toasts
                            .update(cx, |t, cx| t.show(NoticeLevel::Success, msg, cx));
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Signs out, and drops the key in the field: saved later, it would sign
    /// the node in again. A local reset that failed keeps it, and says so in
    /// the status; a key typed meanwhile stays too.
    fn sign_out(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let typed = self.auth_key.read(cx).value().to_string();
        self.save_failed = false;
        cx.notify();
        let signing_out = self.stores.tailscale.update(cx, |s, cx| s.logout(cx));
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = signing_out.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    match result {
                        Err(_) => s.save_failed = true,
                        Ok(snapshot) => {
                            if snapshot.status.state != "error"
                                && s.auth_key.read(cx).value() == typed.as_str()
                            {
                                s.auth_key.update(cx, |i, cx| i.set_value("", window, cx));
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }
}

impl Render for TailscalePane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.seed_if_ready(window, cx);

        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let (snap, busy) = {
            let s = self.stores.tailscale.read(cx);
            (s.snapshot.clone(), s.busy)
        };
        let cfg = &snap.config;
        let st = &snap.status;

        let (dot_color, status_text) = status_badge(&st.state, &l10n, &t);
        let status_indicator = div()
            .flex()
            .items_center()
            .gap(px(6.))
            .child(div().size(px(8.)).rounded_full().bg(dot_color))
            .child(value(status_text, cx));

        let ts_toggle = self.stores.tailscale.clone();
        let next_enabled = !cfg.enabled;
        let enabled_switch = Switch::new(
            "tailscale-enabled",
            l10n.tailscale_enable_label(),
            cfg.enabled,
        )
        .disabled(!st.native_available || busy)
        .on_click(Rc::new(move |_, _, cx| {
            ts_toggle.update(cx, |s, cx| {
                s.configure(
                    TailscaleConfigPatchDto {
                        enabled: Some(next_enabled),
                        ..Default::default()
                    },
                    cx,
                )
                .detach();
            });
        }));

        let mut status_rows = vec![
            settings_row(
                Some(IconName::Network),
                l10n.tailscale_enable_label(),
                Some(SharedString::from(if st.native_available {
                    l10n.tailscale_enable_description()
                } else {
                    l10n.tailscale_unavailable_description()
                })),
                enabled_switch,
                cx,
            )
            .into_any_element(),
            settings_row(
                Some(IconName::Wifi),
                l10n.account_status(),
                None,
                status_indicator,
                cx,
            )
            .into_any_element(),
        ];

        if let Some(tailnet) = st.tailnet_name.as_deref().filter(|s| !s.is_empty()) {
            status_rows.push(
                settings_row(
                    Some(IconName::Globe),
                    l10n.tailscale_tailnet_label(),
                    None,
                    value(tailnet.to_string(), cx),
                    cx,
                )
                .into_any_element(),
            );
        }
        if let Some(ip) = st.self_ip.as_deref().filter(|s| !s.is_empty()) {
            status_rows.push(
                settings_row(
                    Some(IconName::Hash),
                    l10n.tailscale_ip_label(),
                    None,
                    value(ip.to_string(), cx),
                    cx,
                )
                .into_any_element(),
            );
        }
        if let Some(dns) = st.self_dns_name.as_deref().filter(|s| !s.is_empty()) {
            status_rows.push(
                settings_row(
                    Some(IconName::Laptop),
                    l10n.tailscale_hostname_label(),
                    None,
                    value(dns.to_string(), cx),
                    cx,
                )
                .into_any_element(),
            );
        }
        if cfg.enabled && st.native_available {
            let ts_refresh = self.stores.tailscale.clone();
            status_rows.push(
                settings_row(
                    None,
                    SharedString::default(),
                    st.error_message.clone().map(SharedString::from),
                    Button::new("tailscale-refresh", l10n.retry())
                        .disabled(busy)
                        .on_click(Rc::new(move |_, _, cx| {
                            ts_refresh.update(cx, |s, cx| s.refresh_live(cx));
                        })),
                    cx,
                )
                .into_any_element(),
            );
        } else if let Some(warning) = off_note(&snap, &l10n) {
            status_rows.push(
                settings_row(
                    None,
                    SharedString::default(),
                    Some(warning.into()),
                    div(),
                    cx,
                )
                .into_any_element(),
            );
        }

        let routing_note = st
            .native_available
            .then(|| SharedString::from(l10n.tailscale_routing_description()));
        let mut sections: Vec<AnyElement> = vec![
            settings_section(l10n.tailscale_title(), routing_note, status_rows, cx)
                .into_any_element(),
        ];

        if let Some(auth_url) = st.auth_url.clone().filter(|u| !u.is_empty()) {
            let open_url = auth_url.clone();
            let copy_url = auth_url;
            let toasts = self.stores.toasts.clone();
            let copied_msg = l10n.tailscale_sign_in_url_copied();
            let auth_controls = buttons(vec![
                Button::new("tailscale-open-auth", l10n.tailscale_sign_in_button())
                    .primary()
                    .on_click(Rc::new(move |_, _, cx| {
                        cx.open_url(&open_url);
                    }))
                    .into_any_element(),
                Button::new("tailscale-copy-auth", l10n.tailscale_copy_sign_in_url())
                    .on_click(Rc::new(move |_, _, cx| {
                        cx.write_to_clipboard(ClipboardItem::new_string(copy_url.clone()));
                        toasts.update(cx, |t, cx| {
                            t.show(NoticeLevel::Info, copied_msg.clone(), cx)
                        });
                    }))
                    .into_any_element(),
            ]);
            sections.push(
                settings_section(
                    l10n.tailscale_status_needs_login(),
                    None,
                    vec![
                        settings_row(
                            Some(IconName::User),
                            l10n.tailscale_sign_in_button(),
                            None,
                            auth_controls,
                            cx,
                        )
                        .into_any_element(),
                    ],
                    cx,
                )
                .into_any_element(),
            );
        }

        // Node & Authentication section
        let locked = !self.seeded || self.saving;
        let this_save = cx.entity().downgrade();
        let mut action_buttons = vec![
            Button::new("tailscale-save", l10n.tailscale_save_settings())
                .primary()
                .disabled(busy || locked)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = this_save.update(cx, |this, cx| this.save_fields(window, cx));
                }))
                .into_any_element(),
        ];
        if cfg.has_auth_key {
            let ts_clear = self.stores.tailscale.clone();
            action_buttons.push(
                Button::new("tailscale-clear-key", l10n.tailscale_clear_auth_key())
                    .disabled(busy)
                    .on_click(Rc::new(move |_, _, cx| {
                        ts_clear.update(cx, |s, cx| {
                            s.configure(
                                TailscaleConfigPatchDto {
                                    clear_auth_key: true,
                                    ..Default::default()
                                },
                                cx,
                            )
                            .detach();
                        });
                    }))
                    .into_any_element(),
            );
        }
        if cfg.enabled || st.state == "connected" || cfg.has_auth_key || cfg.has_saved_node {
            let this_logout = cx.entity().downgrade();
            action_buttons.push(
                Button::new("tailscale-logout", l10n.tailscale_sign_out_button())
                    .danger()
                    .disabled(busy)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = this_logout.update(cx, |this, cx| this.sign_out(window, cx));
                    }))
                    .into_any_element(),
            );
        }
        let auth_subtitle = if cfg.has_auth_key {
            Some(SharedString::from(l10n.tailscale_auth_key_saved()))
        } else {
            None
        };
        let node_rows = vec![
            forms::field_locked(
                l10n.tailscale_hostname_label(),
                &self.hostname,
                None,
                None,
                locked,
                window,
                cx,
            )
            .into_any_element(),
            forms::field_locked(
                l10n.tailscale_control_url_label(),
                &self.control_url,
                None,
                None,
                locked,
                window,
                cx,
            )
            .into_any_element(),
            forms::field_locked(
                l10n.tailscale_auth_key_label(),
                &self.auth_key,
                None,
                None,
                locked,
                window,
                cx,
            )
            .into_any_element(),
            settings_row(
                None,
                SharedString::default(),
                auth_subtitle,
                buttons(action_buttons),
                cx,
            )
            .into_any_element(),
        ];
        // Text fields in a form's own rows (labels at its 12 pt inset): the
        // form's rules, not the glyph column's.
        sections.push(
            conduit_components::views::settings::settings_form_section(
                l10n.tailscale_auth_section_title(),
                Some(l10n.tailscale_control_url_helper().into()),
                node_rows,
                cx,
            )
            .into_any_element(),
        );
        if self.save_failed {
            sections.push(
                forms::form_error("tailscale-save-error", l10n.error_message(), cx)
                    .into_any_element(),
            );
        }

        // Tailnet devices section
        if st.state == "connected" {
            let peer_rows: Vec<AnyElement> = if st.peers.is_empty() {
                vec![
                    settings_row(None, l10n.tailscale_devices_empty(), None, div(), cx)
                        .into_any_element(),
                ]
            } else {
                st.peers
                    .iter()
                    .enumerate()
                    .map(|(idx, peer)| {
                        let title = if !peer.host_name.trim().is_empty() {
                            peer.host_name.clone()
                        } else if !peer.dns_name.trim().is_empty() {
                            peer.dns_name.clone()
                        } else {
                            peer.id.clone()
                        };
                        let mut parts = Vec::new();
                        if !peer.dns_name.is_empty() {
                            parts.push(peer.dns_name.clone());
                        }
                        if let Some(ip) = peer.tailscale_ips.first() {
                            parts.push(ip.clone());
                        }
                        if !peer.os.is_empty() {
                            parts.push(peer.os.clone());
                        }
                        let subtitle = if parts.is_empty() {
                            None
                        } else {
                            Some(SharedString::from(parts.join(" · ")))
                        };
                        let state_dot = if peer.online {
                            t.roles.success
                        } else {
                            t.roles.text_subtle
                        };
                        let state_label = if peer.online {
                            l10n.tailscale_device_online()
                        } else {
                            l10n.tailscale_device_offline()
                        };
                        let mut right = div()
                            .flex()
                            .items_center()
                            .gap(px(8.))
                            .child(div().size(px(8.)).rounded_full().bg(state_dot))
                            .child(value(state_label, cx));
                        if let Some(url) = peer.preferred_server_url.clone() {
                            let toasts = self.stores.toasts.clone();
                            let copied = l10n.tailscale_address_copied();
                            right = right.child(
                                Button::new(format!("ts-copy-peer-{idx}"), l10n.copy()).on_click(
                                    Rc::new(move |_, _, cx| {
                                        cx.write_to_clipboard(ClipboardItem::new_string(
                                            url.clone(),
                                        ));
                                        toasts.update(cx, |t, cx| {
                                            t.show(NoticeLevel::Info, copied.clone(), cx)
                                        });
                                    }),
                                ),
                            );
                        }
                        settings_row(None, title, subtitle, right, cx).into_any_element()
                    })
                    .collect()
            };
            sections.push(
                settings_section(l10n.tailscale_devices_section_title(), None, peer_rows, cx)
                    .into_any_element(),
            );
        }

        sections.push(
            div()
                .text_size(px(11.))
                .text_color(t.roles.text_subtle)
                .child(l10n.tailscale_privacy_note_here())
                .into_any_element(),
        );

        div().flex().flex_col().gap(px(18.)).children(sections)
    }
}

/// What is said while Tailscale is off, or not in this build. Off, only a
/// sign-out leaves an error: it could not tell the tailnet, or could not
/// remove what was stored.
fn off_note(snap: &conduit_protocol::TailscaleSnapshotDto, l10n: &L10n) -> Option<String> {
    let error = (snap.status.error_message.clone()).filter(|e| !e.is_empty())?;
    Some(if snap.config.enabled {
        error
    } else {
        l10n.tailscale_sign_out_unfinished()
    })
}

fn status_badge(
    state: &str,
    l10n: &L10n,
    theme: &conduit_components::ConduitTheme,
) -> (gpui_kit::Hsla, String) {
    match state {
        "connected" => (theme.roles.success, l10n.tailscale_status_connected()),
        "starting" | "connecting" | "stopping" => {
            (theme.roles.text_subtle, l10n.tailscale_status_connecting())
        }
        "needs_login" => (theme.roles.text_subtle, l10n.tailscale_status_needs_login()),
        "error" => (theme.roles.danger, l10n.tailscale_status_error()),
        "unavailable" => (theme.roles.text_subtle, l10n.tailscale_status_unavailable()),
        _ => (theme.roles.text_subtle, l10n.tailscale_status_disabled()),
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        ErrorCode, NoticeLevel, RpcError, TailscaleConfigDto, TailscaleSnapshotDto,
        TailscaleStatusDto, methods,
    };
    use gpui_kit::{AppContext as _, VisualTestContext};

    use super::TailscalePane;
    use crate::views::sheet::bench::bench;

    /// A refused save keeps the typed auth key and shows the error, with no
    /// "saved" toast; the next save, accepted, clears the key and says so.
    #[gpui_kit::test]
    fn a_refused_save_keeps_the_key_and_shows_the_error(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.once::<methods::TailscaleConfigure>(Err(RpcError::new(ErrorCode::Internal)));
        daemon.once::<methods::TailscaleConfigure>(Ok(TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        }));
        let s = stores.clone();
        let pane = vcx.update(|window, cx| cx.new(|cx| TailscalePane::new(s, window, cx)));
        pane.update_in(vcx, |p, window, cx| {
            p.auth_key
                .update(cx, |i, cx| i.set_value("tskey-auth-k", window, cx))
        });
        let save = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.save_fields(window, cx));
            vcx.run_until_parked();
            let (key, failed) = pane.read_with(vcx, |p, cx| {
                (p.auth_key.read(cx).value().to_string(), p.save_failed)
            });
            let saved = stores.toasts.read_with(vcx, |t, _| {
                t.toasts
                    .iter()
                    .filter(|t| t.level == NoticeLevel::Success)
                    .count()
            });
            (key, failed, saved)
        };

        assert_eq!(save(vcx), ("tskey-auth-k".to_string(), true, 0));
        assert_eq!(save(vcx), (String::new(), false, 1));
        let sent = daemon.calls::<methods::TailscaleConfigure>();
        assert_eq!(sent.len(), 2);
        assert!(sent.iter().all(|p| p["authKey"] == "tskey-auth-k"));
    }

    /// A sign-out clears the typed key only once the reset is done: a
    /// refused one says so, and one that could not remove what was stored
    /// says so in the status.
    #[gpui_kit::test]
    fn a_sign_out_clears_the_key_only_when_it_resets(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let signed_out = TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        };
        let kept = TailscaleSnapshotDto {
            status: TailscaleStatusDto {
                state: "error".into(),
                ..signed_out.status.clone()
            },
            ..signed_out.clone()
        };
        daemon
            .once::<methods::TailscaleLogout>(Err(RpcError::new(ErrorCode::Internal)))
            .once::<methods::TailscaleLogout>(Ok(kept))
            .once::<methods::TailscaleLogout>(Ok(signed_out));
        let pane = vcx.update(|window, cx| cx.new(|cx| TailscalePane::new(stores, window, cx)));
        pane.update_in(vcx, |p, window, cx| {
            p.auth_key
                .update(cx, |i, cx| i.set_value("tskey-auth-k", window, cx))
        });
        let sign_out = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.sign_out(window, cx));
            vcx.run_until_parked();
            pane.read_with(vcx, |p, cx| {
                (p.auth_key.read(cx).value().to_string(), p.save_failed)
            })
        };

        assert_eq!(sign_out(vcx), ("tskey-auth-k".to_string(), true));
        assert_eq!(sign_out(vcx), ("tskey-auth-k".to_string(), false));
        assert_eq!(sign_out(vcx), (String::new(), false));
    }

    /// While Save is out the key takes no typing: its answer clears the
    /// field, which would drop a key typed meanwhile unsent.
    #[gpui_kit::test]
    fn a_save_out_takes_no_typing(cx: &mut gpui_kit::TestAppContext) {
        let mut app = cx.clone();
        let (daemon, stores, _) = bench(cx);
        let snapshot = TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        };
        daemon.returns::<methods::TailscaleGet>(snapshot.clone());
        daemon.returns::<methods::TailscaleConfigure>(snapshot);
        let (pane, pcx) = app.add_window_view(|window, cx| TailscalePane::new(stores, window, cx));
        pcx.run_until_parked();
        pane.update_in(pcx, |p, window, cx| {
            p.auth_key.update(cx, |i, cx| {
                i.set_value("tskey-a", window, cx);
                i.focus(window, cx);
            })
        });
        let typed = |pcx: &mut VisualTestContext| {
            pcx.update(|window, cx| window.draw(cx).clear(cx));
            pcx.simulate_input("b");
            pcx.run_until_parked();
            pane.read_with(pcx, |p, cx| p.auth_key.read(cx).value().to_string())
        };
        assert_eq!(typed(pcx), "tskey-ab");

        let held = daemon.hold::<methods::TailscaleConfigure>();
        pane.update_in(pcx, |p, window, cx| p.save_fields(window, cx));
        pcx.run_until_parked();
        assert_eq!(typed(pcx), "tskey-ab", "typing went in while Save was out");
        drop(held);
        pcx.run_until_parked();
        let sent = daemon.calls::<methods::TailscaleConfigure>();
        assert_eq!(sent[0]["authKey"], "tskey-ab");
    }

    /// What a sign-out leaves is said in the app's words; an error while
    /// Tailscale is on keeps its own.
    #[test]
    fn an_unfinished_sign_out_is_said_in_the_apps_words() {
        let l10n = crate::l10n::L10n::new("en");
        let mut snap = TailscaleSnapshotDto {
            config: TailscaleConfigDto::default(),
            status: TailscaleStatusDto::default(),
        };
        assert_eq!(super::off_note(&snap, &l10n), None);
        snap.status.error_message = Some("Bad state: logout".into());
        let said = super::off_note(&snap, &l10n);
        assert_eq!(said, Some(l10n.tailscale_sign_out_unfinished()));
        snap.config.enabled = true;
        let said = super::off_note(&snap, &l10n);
        assert_eq!(said.as_deref(), Some("Bad state: logout"));
    }
}

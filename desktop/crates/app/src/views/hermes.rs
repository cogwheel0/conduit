//! The Hermes Agent connection: `hermes.settings/saveSettings/test`, and for
//! a desktop gateway, `hermes.signIn` (native PKCE: the daemon asks the
//! window to open the gateway's page with `shell.openUrl`) and
//! `hermes.signOut`. Onboarding and Settings › Hermes share it.
//!
//! A plain-HTTP address off this device is refused until the user agreed to
//! send its credentials unencrypted; the consent then goes through the
//! connection editor's own requests (`hermes.connections.*`).

use std::rc::Rc;

use conduit_components::views::kit::{Button, Segment, Segmented, Switch, grouped, setting_row};
use conduit_daemon::RpcError;
use conduit_protocol::{
    HermesConnectionEdit, HermesSettings, HermesSettingsEdit, HermesSignInRequest,
    HermesTestResult, NoParams, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, AsyncApp, AsyncWindowContext, ClickEvent, Context, Entity, Role, WeakEntity, Window, div,
    px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::views::forms::{
    self, field, form_buttons, form_error, form_group, form_note, form_row, normalize_url,
};
use crate::views::words;

/// `HermesSettings.mode`: the API server (with a key) or the desktop
/// gateway (with a sign-in).
pub const MODES: [&str; 2] = ["responses", "desktop"];

#[derive(Clone, Debug, PartialEq)]
pub enum HermesNote {
    Tested(HermesTestResult),
    Saved,
    SignInStarted,
}

/// The daemon refused to send credentials unencrypted without the user's
/// consent.
pub(crate) fn is_plain_http(e: &RpcError) -> bool {
    e.args.get("reason").map(String::as_str) == Some("plainHttpConsent")
}

/// The question that asks for it.
pub(crate) fn plain_http_question(l: &L10n) -> SheetSpec {
    SheetSpec::new(
        l.direct_mcp_insecure_credentials_title(),
        l.hermes_insecure_credentials_message(),
        l.direct_mcp_insecure_credentials_confirm(),
        l.cancel(),
    )
}

/// `edit` as the connection editor sends it once the user agreed, for the
/// connection in use (`id`; none is the first one).
fn agreed(edit: &HermesSettingsEdit, id: Option<String>) -> HermesConnectionEdit {
    HermesConnectionEdit {
        id,
        name: None,
        base_url: edit.base_url.clone(),
        mode: edit.mode.clone(),
        desktop_auth_kind: edit.desktop_auth_kind.clone(),
        desktop_profile: edit.desktop_profile.clone(),
        api_key: edit.api_key.clone(),
        legacy_token: edit.legacy_token.clone(),
        allow_self_signed_certificates: edit.allow_self_signed_certificates,
        tailscale_routing: edit.tailscale_routing.clone(),
        allow_plain_http: true,
        access_headers: None,
        memory_key: edit.session_key.clone(),
    }
}

pub struct HermesView {
    stores: Stores,
    pub onboarding: bool,
    pub saved: Option<HermesSettings>,
    pub mode: &'static str,
    pub base_url: Entity<InputState>,
    pub api_key: Entity<InputState>,
    pub profile: Entity<InputState>,
    pub self_signed: bool,
    pub busy: bool,
    pub error: Option<String>,
    pub note: Option<HermesNote>,
}

impl HermesView {
    pub fn new(
        stores: Stores,
        onboarding: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let l10n = cx.l10n().clone();
        let base_url = forms::input("http://127.0.0.1:8642", false, window, cx);
        // The API server takes a key only when it was set up with one.
        let api_key = forms::input(l10n.desktop_optional(), true, window, cx);
        let profile = forms::input("default", false, window, cx);
        // Return is Save's (while it is on); typing may turn it on.
        for input in [&base_url, &api_key, &profile] {
            cx.subscribe_in(
                input,
                window,
                |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } if this.can_save(cx) => this.save(window, cx),
                    InputEvent::Change => cx.notify(),
                    _ => {}
                },
            )
            .detach();
        }
        // Sign In waits for the connection in use to be known.
        cx.observe(&stores.hermes_admin, |_, _, cx| cx.notify())
            .detach();
        cx.observe(&stores.session, |this: &mut Self, session, cx| {
            let fresh = session.read(cx).hermes.clone();
            if fresh.is_some() && fresh != this.saved {
                this.saved = fresh;
                cx.notify();
            }
        })
        .detach();
        let mut this = Self {
            stores,
            onboarding,
            saved: None,
            mode: MODES[0],
            base_url,
            api_key,
            profile,
            self_signed: false,
            busy: false,
            error: None,
            note: None,
        };
        this.load(window, cx);
        this
    }

    /// Fills the form from `hermes.settings`.
    pub fn load(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesSettings>(&NoParams);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if let Ok(saved) = result {
                        s.mode = if saved.mode == "desktop" {
                            MODES[1]
                        } else {
                            MODES[0]
                        };
                        s.self_signed = saved.allow_self_signed_certificates;
                        let (url, profile) =
                            (saved.base_url.clone(), saved.desktop_profile.clone());
                        s.base_url.update(cx, |i, cx| i.set_value(url, window, cx));
                        s.profile
                            .update(cx, |i, cx| i.set_value(profile, window, cx));
                        s.saved = Some(saved);
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Whether Save (and Test) can go: not busy, and an address typed.
    pub fn can_save(&self, cx: &App) -> bool {
        !self.busy && forms::filled(&[&self.base_url], cx)
    }

    fn edit(&mut self, cx: &mut Context<Self>) -> Option<HermesSettingsEdit> {
        let l10n = cx.l10n().clone();
        let Some(base_url) = normalize_url(&forms::text(&self.base_url, cx)) else {
            self.error = Some(l10n.desktop_invalid_server_address());
            cx.notify();
            return None;
        };
        let key = forms::raw(&self.api_key, cx);
        let profile = forms::text(&self.profile, cx);
        Some(HermesSettingsEdit {
            enabled: true,
            base_url,
            mode: self.mode.to_string(),
            api_key: (!key.is_empty()).then_some(key),
            session_key: None,
            desktop_profile: if profile.is_empty() {
                "default".into()
            } else {
                profile
            },
            desktop_auth_kind: if self.mode == "desktop" {
                "nativePkce".into()
            } else {
                self.saved
                    .as_ref()
                    .map(|s| s.desktop_auth_kind.clone())
                    .unwrap_or_else(|| "legacyToken".into())
            },
            // Kept as saved: this form signs in natively.
            legacy_token: None,
            allow_self_signed_certificates: self.self_signed,
            tailscale_routing: self
                .saved
                .as_ref()
                .map(|s| s.tailscale_routing.clone())
                .unwrap_or_else(|| "auto".into()),
            // Onboarding's choice makes Hermes the backend the app is used
            // through (the core's preferred backend), as on a phone.
            onboarding: self.onboarding,
        })
    }

    fn run<T: Send + 'static>(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
        call: impl std::future::Future<Output = Result<T, RpcError>> + Send + 'static,
        done: impl FnOnce(&mut Self, Result<T, RpcError>, &L10n, &mut Window, &mut Context<Self>)
        + 'static,
    ) {
        self.busy = true;
        self.error = None;
        cx.notify();
        let session = self.stores.session.clone();
        let l10n = cx.l10n().clone();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                session.update(cx, |s, cx| s.refresh(cx));
                let _ = this.update_in(cx, |s, window, cx| {
                    s.busy = false;
                    done(s, result, &l10n, window, cx);
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// After a failed Test or Save: the field to fix, its text selected (a
    /// refused key the key, anything else the address).
    fn focus_invalid(&mut self, error: Option<&RpcError>, window: &mut Window, cx: &mut App) {
        let field = match error {
            Some(e) if words::is_unauthorized(e) => &self.api_key,
            _ => &self.base_url,
        };
        forms::focus_invalid(&field.clone(), window, cx);
    }

    pub fn test(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(edit) = self.edit(cx) else {
            self.focus_invalid(None, window, cx);
            return;
        };
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesTest>(&edit);
        self.run(window, cx, call, move |s, r, l10n, window, cx| match r {
            Err(e) if is_plain_http(&e) => {
                s.ask_plain_http(window, cx, |s, w, cx| s.test_agreed(edit, w, cx))
            }
            r => s.tested(r, l10n, window, cx),
        });
    }

    fn tested(
        &mut self,
        result: Result<HermesTestResult, RpcError>,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match result {
            Ok(r) => self.note = Some(HermesNote::Tested(r)),
            Err(e) => {
                self.error = Some(words::connect_error(&e, l10n));
                self.focus_invalid(Some(&e), window, cx);
            }
        }
    }

    /// The test the user agreed to send unencrypted: this one alone, as it
    /// was asked about. Connect asks for itself.
    fn test_agreed(
        &mut self,
        edit: HermesSettingsEdit,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let rpc = self.stores.connection.read(cx).rpc();
        let call = async move {
            let list = rpc
                .call::<methods::HermesConnectionsList>(&NoParams)
                .await?;
            let r = rpc
                .call::<methods::HermesConnectionsTest>(&agreed(&edit, list.active_id))
                .await?;
            Ok(HermesTestResult {
                ok: r.ok,
                reason: r.reason,
            })
        };
        self.run(window, cx, call, |s, r, l10n, window, cx| {
            s.tested(r, l10n, window, cx)
        });
    }

    /// Asks before credentials go unencrypted; `then` goes on when the user
    /// agreed. A cancel leaves the form as it is.
    fn ask_plain_http(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
        then: impl FnOnce(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) {
        let ask = present_sheet(window, plain_http_question(cx.l10n()), cx);
        let handle = window.window_handle();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let _ = handle.update(cx, |_, window, cx| {
                let _ = this.update(cx, |s, cx| then(s, window, cx));
            });
        })
        .detach();
    }

    pub fn save(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(edit) = self.edit(cx) else {
            self.focus_invalid(None, window, cx);
            return;
        };
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesSaveSettings>(&edit);
        self.run(window, cx, call, move |s, r, l10n, window, cx| match r {
            Err(e) if is_plain_http(&e) => {
                s.ask_plain_http(window, cx, |s, w, cx| s.save_agreed(edit, w, cx))
            }
            r => s.saved(r, l10n, window, cx),
        });
    }

    fn saved(
        &mut self,
        result: Result<HermesSettings, RpcError>,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match result {
            Ok(saved) => {
                self.saved = Some(saved);
                self.note = Some(HermesNote::Saved);
            }
            // The editor's save takes no API server without its key.
            Err(e) if e.args.get("reason").map(String::as_str) == Some("keyRequired") => {
                self.error = Some(l10n.desktop_hermes_test_key_required());
                forms::focus_invalid(&self.api_key.clone(), window, cx);
            }
            Err(e) => {
                self.error = Some(words::connect_error(&e, l10n));
                self.focus_invalid(Some(&e), window, cx);
            }
        }
    }

    /// The form the user agreed to send unencrypted, as it was asked about:
    /// saved with the consent, then the same save again, which the daemon
    /// takes now. One task: saving can end the first run, and this view.
    fn save_agreed(
        &mut self,
        edit: HermesSettingsEdit,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let rpc = self.stores.connection.read(cx).rpc();
        let call = async move {
            let list = rpc
                .call::<methods::HermesConnectionsList>(&NoParams)
                .await?;
            rpc.call::<methods::HermesConnectionsSave>(&agreed(&edit, list.active_id))
                .await?;
            rpc.call::<methods::HermesSaveSettings>(&edit).await
        };
        self.run(window, cx, call, |s, r, l10n, window, cx| {
            s.saved(r, l10n, window, cx)
        });
    }

    /// Native PKCE: the gateway's page opens in the browser.
    /// For the connection in use as this window knows it: another
    /// window's switch meanwhile is refused, not signed in to. Until the
    /// window knows which connection is in use (its list is being read
    /// again after a change), nothing is sent.
    pub fn sign_in(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(connection) = self.stores.hermes_admin.read(cx).connection() else {
            return;
        };
        let connection = Some(connection);
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesSignIn>(&HermesSignInRequest { connection });
        self.note = Some(HermesNote::SignInStarted);
        self.run(window, cx, call, |s, r, l10n, _, _| match r {
            Ok(saved) => {
                s.saved = Some(saved);
                s.note = None;
            }
            Err(e) => {
                s.note = None;
                s.error = Some(match e.code.as_str() {
                    "rpc.unauthorized" => l10n.desktop_hermes_test_unauthorized(),
                    _ => words::connect_error(&e, l10n),
                })
            }
        });
    }

    pub fn sign_out(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesSignOut>(&NoParams);
        self.run(window, cx, call, |s, r, _, _, _| {
            if let Ok(saved) = r {
                s.saved = Some(saved);
            }
        });
    }
}

impl Render for HermesView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let this = cx.entity().downgrade();
        let act = |f: fn(&mut HermesView, &mut Window, &mut Context<HermesView>)| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = this.update(cx, |s, cx| f(s, window, cx));
            })
        };
        let desktop = self.mode == "desktop";
        let mode = Segmented::new(
            "hermes-mode",
            l10n.desktop_hermes_mode(),
            vec![
                Segment::new(l10n.desktop_hermes_mode_api()),
                Segment::new(l10n.hermes_desktop_gateway()),
            ],
            usize::from(desktop),
        )
        .on_select({
            let this = this.clone();
            Rc::new(move |i, _, cx| {
                let _ = this.update(cx, |s, cx| {
                    s.mode = MODES[i];
                    cx.notify();
                });
            })
        });
        let toggle = {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                let _ = this.update(cx, |s, cx| {
                    s.self_signed = !s.self_signed;
                    cx.notify();
                });
            })
        };
        let saved = self.saved.clone().unwrap_or_default();
        let note = self.note.as_ref().map(|n| match n {
            HermesNote::Tested(r) if r.ok => (l10n.desktop_hermes_test_ok(), true),
            HermesNote::Tested(r) => (
                match r.reason.as_deref() {
                    Some("unauthorized") => l10n.desktop_hermes_test_unauthorized(),
                    Some("keyRequired") => l10n.desktop_hermes_test_key_required(),
                    _ => l10n.desktop_hermes_test_unreachable(),
                },
                false,
            ),
            HermesNote::Saved if desktop && !saved.desktop_signed_in => {
                (l10n.desktop_hermes_sign_in_to_finish(), false)
            }
            HermesNote::Saved => (l10n.saved(), true),
            HermesNote::SignInStarted => (l10n.desktop_hermes_signing_in(), false),
        });
        // Only when there is something to say: an empty line would add a
        // second gap above the buttons.
        let status = saved
            .usable
            .then(|| form_note(l10n.desktop_hermes_ready(), true, cx));
        // The connection type over its fields, in one group.
        let mut fields = vec![
            form_row(l10n.desktop_hermes_mode(), mode, cx).into_any_element(),
            field(
                l10n.desktop_server_address(),
                &self.base_url,
                None,
                None,
                window,
                cx,
            )
            .into_any_element(),
        ];
        if desktop {
            fields.push(
                field(
                    l10n.hermes_profile_label(),
                    &self.profile,
                    None,
                    None,
                    window,
                    cx,
                )
                .into_any_element(),
            );
        } else {
            fields.push(
                field(
                    l10n.desktop_api_key(),
                    &self.api_key,
                    saved
                        .has_api_key
                        .then(|| l10n.personal_connections_key_kept().into()),
                    None,
                    window,
                    cx,
                )
                .into_any_element(),
            );
        }
        let sign_in_row = desktop.then(|| {
            setting_row(
                l10n.desktop_sign_in_with_hermes(),
                Some(
                    if saved.desktop_signed_in {
                        l10n.desktop_mcp_signed_in()
                    } else {
                        l10n.desktop_mcp_not_signed_in()
                    }
                    .into(),
                ),
                if saved.desktop_signed_in {
                    Button::new("hermes-sign-out", l10n.desktop_sign_out_of_hermes())
                        .disabled(self.busy)
                        .on_click(act(|s, w, cx| s.sign_out(w, cx)))
                } else {
                    Button::new("hermes-sign-in", l10n.desktop_sign_in_with_hermes())
                        .disabled(
                            self.busy
                                || saved.base_url.is_empty()
                                || self.stores.hermes_admin.read(cx).connection().is_none(),
                        )
                        .on_click(act(|s, w, cx| s.sign_in(w, cx)))
                },
                cx,
            )
            .into_any_element()
        });
        div()
            .id("hermes-form")
            .role(Role::Form)
            .aria_label(l10n.desktop_hermes_agent())
            .flex()
            .flex_col()
            .gap(px(14.))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.))
                    .child(form_group(fields, cx))
                    // What the chosen connection type means, under it (both
                    // in the first run and in Settings).
                    .child(forms::group_footer(
                        if desktop {
                            l10n.desktop_hermes_mode_gateway_help()
                        } else {
                            l10n.desktop_hermes_mode_api_help()
                        },
                        cx,
                    )),
            )
            .child(grouped(
                [
                    Some(
                        setting_row(
                            l10n.desktop_allow_unverified_certificate(),
                            None,
                            Switch::new(
                                "hermes-self-signed",
                                l10n.desktop_allow_unverified_certificate(),
                                self.self_signed,
                            )
                            .on_click(toggle),
                            cx,
                        )
                        .into_any_element(),
                    ),
                    sign_in_row,
                ]
                .into_iter()
                .flatten()
                .collect(),
                cx,
            ))
            .children(status)
            .when_some(self.error.clone(), |d, e| {
                d.child(form_error("hermes-error", e, cx))
            })
            .when_some(note, |d, (text, ok)| d.child(form_note(text, ok, cx)))
            .child(form_buttons(vec![
                Button::new("hermes-test", l10n.desktop_test_connection())
                    .disabled(!self.can_save(cx))
                    .on_click(act(|s, w, cx| s.test(w, cx)))
                    .into_any_element(),
                // First run: one verb on every connection form ("Connect");
                // in Settings it saves an edit.
                Button::new(
                    "hermes-save",
                    match (self.busy, self.onboarding) {
                        (true, true) => l10n.desktop_connecting(),
                        (true, false) => l10n.desktop_saving(),
                        (false, true) => l10n.desktop_connect(),
                        (false, false) => l10n.save(),
                    },
                )
                .primary()
                .disabled(!self.can_save(cx))
                .on_click(act(|s, w, cx| s.save(w, cx)))
                .into_any_element(),
            ]))
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{HermesConnections, HermesSettings, methods};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::HermesView;
    use crate::l10n::ActiveL10n as _;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Until the window knows which connection is in use (the list read
    /// again after a change), Sign In sends nothing: a request without one
    /// would sign in to whichever connection another window put in use.
    #[gpui_kit::test]
    fn sign_in_waits_for_the_connection_in_use(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesSettings>(
            serde_json::from_value::<HermesSettings>(json!({
                "baseUrl": "http://127.0.0.1:20401", "mode": "desktop",
            }))
            .unwrap(),
        );
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let admin = stores.hermes_admin.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| HermesView::new(stores, true, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.sign_in(window, cx));
        vcx.run_until_parked();
        assert!(
            daemon.calls::<methods::HermesSignIn>().is_empty(),
            "Sign In went out naming no connection"
        );
        admin.update(vcx, |a, cx| {
            a.adopt_connections(
                serde_json::from_value::<HermesConnections>(json!({
                    "enabled": true, "activeId": "a", "connection": "0a1b2c3d:7",
                    "connections": [{"id": "a", "name": "Potting shed",
                        "baseUrl": "http://127.0.0.1:20401", "mode": "desktop", "active": true}],
                }))
                .unwrap(),
                cx,
            )
        });
        view.update_in(vcx, |v, window, cx| v.sign_in(window, cx));
        vcx.run_until_parked();
        let calls = daemon.calls::<methods::HermesSignIn>();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0]["connection"], "0a1b2c3d:7");
    }

    /// Test, for a server set to Always use Tailscale while Tailscale isn't
    /// connected, says so: `hermes.test` fails with the refusal.
    #[gpui_kit::test]
    fn test_says_why_a_server_set_to_always_was_not_reached(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesSettings>(
            serde_json::from_value::<HermesSettings>(json!({
                "baseUrl": "https://agent.internal.lan:8642", "mode": "responses",
                "tailscaleRouting": "always",
            }))
            .unwrap(),
        );
        daemon.once::<methods::HermesTest>(Err(conduit_daemon::RpcError {
            code: conduit_protocol::ErrorCode::TailscaleNotConnected,
            args: [("reason", "notInBuild"), ("routing", "always")]
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .into(),
            debug_message: None,
            retryable: true,
        }));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| HermesView::new(stores, true, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.base_url.update(cx, |i, cx| {
                i.set_value("https://agent.internal.lan:8642", window, cx)
            });
            v.test(window, cx);
        });
        vcx.run_until_parked();
        let words = vcx.update(|_, cx| cx.l10n().tailscale_always_not_in_build());
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error.as_deref(), Some(words.as_str()))
        });
    }

    /// The first-run form at a plain address, the daemon refusing it until
    /// the consent went through the editor's requests; `answer` answers the
    /// question.
    fn first_run<'a>(
        mode: &'static str,
        answer: bool,
        cx: &'a mut TestAppContext,
    ) -> (
        FakeDaemon,
        gpui_kit::Entity<HermesView>,
        &'a mut gpui_kit::VisualTestContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesSettings>(HermesSettings::default());
        let refusal = || -> conduit_daemon::RpcError {
            serde_json::from_value(
                json!({"code": "rpc.invalidParams", "args": {"reason": "plainHttpConsent"}}),
            )
            .unwrap()
        };
        daemon.once::<methods::HermesSaveSettings>(Err(refusal()));
        daemon.on::<methods::HermesSaveSettings>(|_| Ok(json!({"enabled": true})));
        daemon.once::<methods::HermesTest>(Err(refusal()));
        daemon.on::<methods::HermesConnectionsList>(|_| Ok(json!({"activeId": "a"})));
        daemon.on::<methods::HermesConnectionsSave>(|_| Ok(json!({"activeId": "a"})));
        daemon.on::<methods::HermesConnectionsTest>(|_| Ok(json!({"ok": true})));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(answer)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| HermesView::new(stores, true, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.mode = mode;
            v.base_url.update(cx, |i, cx| {
                i.set_value("http://greenhouse.invalid:9120", window, cx)
            });
            v.api_key
                .update(cx, |i, cx| i.set_value("an-invented-key", window, cx));
        });
        (daemon, view, vcx)
    }

    /// Connect over plain HTTP asks, then saves with the consent (to the
    /// connection in use, as first run edits that one) and finishes.
    #[gpui_kit::test]
    fn connect_over_plain_http_asks_and_goes_on(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("desktop", true, cx);
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        let agreed = daemon.calls::<methods::HermesConnectionsSave>();
        assert_eq!(agreed.len(), 1);
        assert_eq!(agreed[0]["allowPlainHttp"], json!(true));
        assert_eq!(
            agreed[0]["baseUrl"],
            json!("http://greenhouse.invalid:9120")
        );
        assert_eq!(agreed[0]["id"], json!("a"));
        let saves = daemon.calls::<methods::HermesSaveSettings>();
        assert_eq!(saves.len(), 2, "the first run was not finished");
        assert_eq!(saves[1]["onboarding"], json!(true));
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error, None);
            assert!(!v.busy);
        });
    }

    /// An API server without its key, refused once the user agreed, asks for
    /// the key rather than blaming the address.
    #[gpui_kit::test]
    fn a_missing_key_is_asked_for_after_the_consent(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("responses", true, cx);
        daemon.once::<methods::HermesConnectionsSave>(Err(serde_json::from_value(
            json!({"code": "rpc.invalidParams", "args": {"reason": "keyRequired"}}),
        )
        .unwrap()));
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 1);
        let words = vcx.update(|_, cx| cx.l10n().desktop_hermes_test_key_required());
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error.as_deref(), Some(words.as_str()))
        });
    }

    /// Cancel sends and saves nothing, for Connect and for Test.
    #[gpui_kit::test]
    fn cancelling_the_consent_sends_and_saves_nothing(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("responses", false, cx);
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 1);
        assert_eq!(daemon.calls::<methods::HermesTest>().len(), 1);
        assert!(daemon.calls::<methods::HermesConnectionsSave>().is_empty());
        assert!(daemon.calls::<methods::HermesConnectionsTest>().is_empty());
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error, None, "a cancel reads as a failure");
            assert!(!v.busy);
        });
    }

    /// Agreeing to a Test sends that test alone: Connect asks for itself.
    #[gpui_kit::test]
    fn a_test_over_plain_http_agrees_to_nothing_else(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("responses", true, cx);
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        vcx.run_until_parked();
        let tests = daemon.calls::<methods::HermesConnectionsTest>();
        assert_eq!(tests.len(), 1);
        assert_eq!(tests[0]["allowPlainHttp"], json!(true));
        assert_eq!(tests[0]["apiKey"], json!("an-invented-key"));
        assert!(daemon.calls::<methods::HermesConnectionsSave>().is_empty());
        view.read_with(vcx, |v, _| {
            assert!(matches!(&v.note, Some(super::HermesNote::Tested(r)) if r.ok))
        });
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(false))));
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesConnectionsSave>().is_empty());
    }
}

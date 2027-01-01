//! The Hermes Agent connection: `hermes.settings/saveSettings/test`, and for
//! a desktop gateway, `hermes.signIn` (native PKCE: the daemon asks the
//! window to open the gateway's page with `shell.openUrl`) and
//! `hermes.signOut`. Onboarding and Settings › Hermes share it.
//!
//! A plain-HTTP address off this device is refused until the user agreed to
//! send its credentials unencrypted; the same request then goes again with
//! `allowPlainHttp`.

use std::rc::Rc;

use conduit_components::views::kit::{Button, Segment, Segmented, Switch, grouped, setting_row};
use conduit_daemon::RpcError;
use conduit_protocol::{
    HermesSettings, HermesSettingsEdit, HermesSignInRequest, HermesTestResult, NoParams, methods,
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
    self, field, form_buttons, form_error, form_group, form_note, form_note_answered, form_row,
    normalize_url,
};
use crate::views::onboarding::{OnboardingView, Step};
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

/// The question that asks for it. Return never answers it with a yes: it is
/// the key that sent the form.
pub(crate) fn plain_http_question(l: &L10n) -> SheetSpec {
    SheetSpec::new(
        l.direct_mcp_insecure_credentials_title(),
        l.hermes_insecure_credentials_message(),
        l.direct_mcp_insecure_credentials_confirm(),
        l.cancel(),
    )
    .cancel_default()
}

pub struct HermesView {
    stores: Stores,
    pub onboarding: bool,
    /// The first run this form is a step of. It keeps the form when the
    /// person goes Back.
    pub host: Option<WeakEntity<OnboardingView>>,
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
            host: None,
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
        let edit = self.form(cx);
        if edit.is_none() {
            self.error = Some(cx.l10n().desktop_invalid_server_address());
            cx.notify();
        }
        edit
    }

    /// What the form says now; none while its address isn't one.
    fn form(&self, cx: &App) -> Option<HermesSettingsEdit> {
        let base_url = normalize_url(&forms::text(&self.base_url, cx))?;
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
            allow_plain_http: false,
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
        crate::views::sheet::asked(cx);
        let Some(edit) = self.edit(cx) else {
            self.focus_invalid(None, window, cx);
            return;
        };
        self.send_test(edit, window, cx);
    }

    fn send_test(&mut self, edit: HermesSettingsEdit, window: &mut Window, cx: &mut Context<Self>) {
        let connection = self.stores.hermes_admin.read(cx).connection();
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesTest>(&edit);
        self.run(window, cx, call, move |s, r, l10n, window, cx| match r {
            Ok(r) => s.note = Some(HermesNote::Tested(r)),
            Err(e) if is_plain_http(&e) && !edit.allow_plain_http => {
                s.ask_plain_http(edit, connection, Self::send_test, window, cx)
            }
            Err(e) => {
                s.error = Some(words::connect_error(&e, l10n));
                s.focus_invalid(Some(&e), window, cx);
            }
        });
    }

    /// Asks before `edit`'s credentials go unencrypted, and has `send` send
    /// it again once the user agreed, for this request alone. A form changed
    /// since `edit` was sent, or another `connection` put in use by another
    /// window, is not what was refused: nothing is asked or sent, and the
    /// button is there to press again.
    fn ask_plain_http(
        &mut self,
        mut edit: HermesSettingsEdit,
        connection: Option<String>,
        send: fn(&mut Self, HermesSettingsEdit, &mut Window, &mut Context<Self>),
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.still(&edit, &connection, cx) {
            return;
        }
        let ask = present_sheet(window, plain_http_question(cx.l10n()), cx);
        let handle = window.window_handle();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let _ = handle.update(cx, |_, window, cx| {
                let _ = this.update(cx, |s, cx| {
                    if s.still(&edit, &connection, cx) {
                        edit.allow_plain_http = true;
                        send(s, edit, window, cx);
                    }
                });
            });
        })
        .detach();
    }

    /// Whether the form still says `edit`, for the connection in use then
    /// (when this window knew it), and is still the step shown.
    fn still(&self, edit: &HermesSettingsEdit, connection: &Option<String>, cx: &App) -> bool {
        let host = self.host.as_ref().and_then(|h| h.upgrade());
        host.is_none_or(|h| h.read(cx).step == Step::Hermes)
            && self.form(cx).as_ref() == Some(edit)
            && (connection.is_none()
                || *connection == self.stores.hermes_admin.read(cx).connection())
    }

    pub fn save(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        crate::views::sheet::asked(cx);
        let Some(edit) = self.edit(cx) else {
            self.focus_invalid(None, window, cx);
            return;
        };
        self.send_save(edit, window, cx);
    }

    fn send_save(&mut self, edit: HermesSettingsEdit, window: &mut Window, cx: &mut Context<Self>) {
        let connection = self.stores.hermes_admin.read(cx).connection();
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesSaveSettings>(&edit);
        self.run(window, cx, call, move |s, r, l10n, window, cx| match r {
            Ok(saved) => {
                s.saved = Some(saved);
                s.note = Some(HermesNote::Saved);
            }
            Err(e) if is_plain_http(&e) && !edit.allow_plain_http => {
                s.ask_plain_http(edit, connection, Self::send_save, window, cx)
            }
            Err(e) => {
                s.error = Some(words::connect_error(&e, l10n));
                s.focus_invalid(Some(&e), window, cx);
            }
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
        crate::views::sheet::asked(cx);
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
            .when_some(note, |d, (text, ok)| {
                d.child(form_note_answered(text, ok, 0, cx))
            })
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

    use super::{HermesView, OnboardingView, Step};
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

    /// The first-run form filled in for a plain address off this device,
    /// which the daemon refuses until the request says the user agreed.
    fn first_run<'a>(
        mode: &'static str,
        cx: &'a mut TestAppContext,
    ) -> (
        FakeDaemon,
        gpui_kit::Entity<HermesView>,
        &'a mut gpui_kit::VisualTestContext,
    ) {
        let (daemon, stores) = refusing(cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| HermesView::new(stores, true, window, cx));
        fill(&view, mode, vcx);
        (daemon, view, vcx)
    }

    fn refusing(cx: &mut TestAppContext) -> (FakeDaemon, Stores) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesSettings>(HermesSettings::default());
        let unless_agreed = |answer: serde_json::Value| {
            move |params: &serde_json::Value| {
                if params["allowPlainHttp"] == json!(true) {
                    return Ok(answer.clone());
                }
                Err(serde_json::from_value(
                    json!({"code": "rpc.invalidParams", "args": {"reason": "plainHttpConsent"}}),
                )
                .unwrap())
            }
        };
        daemon.on::<methods::HermesSaveSettings>(unless_agreed(json!({"enabled": true})));
        daemon.on::<methods::HermesTest>(unless_agreed(json!({"ok": true})));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::HeldAnswers::default());
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        (daemon, stores)
    }

    fn fill(
        view: &gpui_kit::Entity<HermesView>,
        mode: &'static str,
        vcx: &mut gpui_kit::VisualTestContext,
    ) {
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.mode = mode;
            v.base_url.update(cx, |i, cx| {
                i.set_value("http://greenhouse.invalid:9120", window, cx)
            });
            v.api_key
                .update(cx, |i, cx| i.set_value("an-invented-key", window, cx));
        });
    }

    /// Answers the question that is up; none up fails.
    fn answer(vcx: &mut gpui_kit::VisualTestContext, yes: bool) {
        vcx.run_until_parked();
        let asked = vcx.update(|_, cx| {
            std::mem::take(&mut cx.global_mut::<crate::shell::sheet::HeldAnswers>().0)
        });
        assert_eq!(asked.len(), 1, "questions up");
        for tx in asked {
            let _ = tx.send(yes);
        }
        vcx.run_until_parked();
    }

    fn no_question(vcx: &mut gpui_kit::VisualTestContext) {
        vcx.run_until_parked();
        assert_eq!(
            vcx.update(|_, cx| cx.global::<crate::shell::sheet::HeldAnswers>().0.len()),
            0,
            "a question is up"
        );
    }

    /// Connect over plain HTTP asks, then sends its one request again with
    /// the consent, and nothing else.
    #[gpui_kit::test]
    fn connect_over_plain_http_asks_and_goes_on(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("desktop", cx);
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        answer(vcx, true);
        let saves = daemon.calls::<methods::HermesSaveSettings>();
        assert_eq!(saves.len(), 2);
        assert_eq!(saves[0]["allowPlainHttp"], json!(false));
        let mut agreed = saves[0].clone();
        agreed["allowPlainHttp"] = json!(true);
        assert_eq!(saves[1], agreed);
        assert!(daemon.calls::<methods::HermesConnectionsSave>().is_empty());
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error, None);
            assert_eq!(v.note, Some(super::HermesNote::Saved));
            assert!(!v.busy);
        });
        no_question(vcx);
    }

    /// Cancel sends nothing more, for Connect and for Test.
    #[gpui_kit::test]
    fn cancelling_the_consent_sends_nothing(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("responses", cx);
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        answer(vcx, false);
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        answer(vcx, false);
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 1);
        assert_eq!(daemon.calls::<methods::HermesTest>().len(), 1);
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error, None, "a cancel reads as a failure");
            assert!(!v.busy);
        });
    }

    /// Agreeing to a Test sends that test alone: Connect asks for itself.
    #[gpui_kit::test]
    fn a_test_over_plain_http_agrees_to_nothing_else(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("responses", cx);
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        answer(vcx, true);
        let tests = daemon.calls::<methods::HermesTest>();
        assert_eq!(tests.len(), 2);
        assert_eq!(tests[1]["allowPlainHttp"], json!(true));
        view.read_with(vcx, |v, _| {
            assert!(matches!(&v.note, Some(super::HermesNote::Tested(r)) if r.ok))
        });
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        answer(vcx, false);
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 1);
    }

    /// A form changed while the request was out is not what was refused, nor
    /// is one whose connection another window replaced: no question, and
    /// nothing goes to the old address.
    #[gpui_kit::test]
    fn a_refusal_of_what_has_changed_since_asks_nothing(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = first_run("desktop", cx);
        let held = daemon.hold::<methods::HermesSaveSettings>();
        view.update_in(vcx, |v, window, cx| {
            v.save(window, cx);
            v.base_url.update(cx, |i, cx| {
                i.set_value("http://potting-shed.invalid:9120", window, cx)
            });
        });
        drop(held);
        no_question(vcx);

        let admin = view.read_with(vcx, |v, _| v.stores.hermes_admin.clone());
        let put_in_use = |vcx: &mut gpui_kit::VisualTestContext, name: &str| {
            admin.update(vcx, |a, cx| {
                a.adopt_connections(
                    serde_json::from_value::<HermesConnections>(json!({"connection": name}))
                        .unwrap(),
                    cx,
                )
            })
        };
        put_in_use(vcx, "0a1b2c3d:7");
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        put_in_use(vcx, "0a1b2c3d:8");
        answer(vcx, true);
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 2);
        view.read_with(vcx, |v, _| assert!(!v.busy));
    }

    /// Back while Connect or Test is out, or while the question is up: what
    /// was refused is not asked over the chooser, nor sent. The form is
    /// kept, and asks again once the person is back on it.
    #[gpui_kit::test]
    fn going_back_drops_what_was_refused(cx: &mut TestAppContext) {
        let (daemon, stores) = refusing(cx);
        let (first_run, vcx) =
            cx.add_window_view(move |window, cx| OnboardingView::new(stores, window, cx));
        let go = |vcx: &mut gpui_kit::VisualTestContext, step| {
            first_run.update_in(vcx, |o, window, cx| o.go(step, window, cx))
        };
        go(vcx, Step::Hermes);
        let view = first_run.read_with(vcx, |o, _| o.hermes_view().unwrap());
        fill(&view, "responses", vcx);

        let held = daemon.hold::<methods::HermesSaveSettings>();
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        go(vcx, Step::Choose);
        drop(held);
        no_question(vcx);

        go(vcx, Step::Hermes);
        let held = daemon.hold::<methods::HermesTest>();
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        go(vcx, Step::Choose);
        drop(held);
        no_question(vcx);

        go(vcx, Step::Hermes);
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        go(vcx, Step::Choose);
        answer(vcx, true);
        assert_eq!(daemon.calls::<methods::HermesSaveSettings>().len(), 2);
        assert_eq!(daemon.calls::<methods::HermesTest>().len(), 1);
        view.read_with(vcx, |v, _| assert!(!v.busy));
    }

    /// Return, which sends the form, never agrees to send it unencrypted.
    #[gpui_kit::test]
    fn return_does_not_agree(cx: &mut TestAppContext) {
        let l10n = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.l10n().clone()
        });
        assert!(super::plain_http_question(&l10n).cancel_default);
    }
}

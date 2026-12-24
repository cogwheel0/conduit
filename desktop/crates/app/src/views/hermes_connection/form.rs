//! What the connection editor's form holds, and how it is filled with the
//! connection as saved.

use conduit_protocol::HermesConnectionDto;
use gpui_kit::{Context, Window};

use super::{Auth, HermesConnectionSheet, Profiles};
use crate::l10n::ActiveL10n as _;
use crate::views::forms;

/// What the form holds, to tell an edited form from an untouched one.
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Form {
    pub(super) name: String,
    pub(super) url: String,
    pub(super) desktop: bool,
    pub(super) auth: Auth,
    pub(super) api_key: String,
    pub(super) memory_key: String,
    pub(super) memory_cleared: bool,
    pub(super) token: String,
    pub(super) profile: String,
    pub(super) headers: Vec<(String, String)>,
    pub(super) self_signed: bool,
    pub(super) tailscale_routing: String,
}

impl HermesConnectionSheet {
    /// Shows `c` as it is saved, with nothing typed: when the form opens, and
    /// again once a Save of it answered.
    pub(super) fn fill(
        &mut self,
        c: HermesConnectionDto,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = cx.l10n().clone();
        self.desktop = c.mode == "desktop";
        self.auth = Auth::from_kind(&c.desktop_auth_kind);
        self.self_signed = c.allow_self_signed_certificates;
        self.tailscale_routing = c.tailscale_routing.clone();
        self.profile = c.desktop_profile.clone();
        for (input, value) in [(&self.name, &c.name), (&self.url, &c.base_url)] {
            let value = value.clone();
            input.update(cx, |i, cx| i.set_value(value, window, cx));
        }
        // Secrets stay in the daemon, and are kept while their field is blank.
        for (input, kept, hint) in [
            (&self.api_key, c.has_api_key, l.hermes_api_key_placeholder()),
            (&self.memory_key, c.has_memory_key, l.desktop_optional()),
            (
                &self.token,
                c.has_legacy_token,
                l.hermes_legacy_session_token_hint(),
            ),
        ] {
            input.update(cx, |i, cx| i.set_value("", window, cx));
            let kept = kept.then(|| l.hermes_configured_replace_placeholder());
            forms::set_hint(input, kept.unwrap_or(hint), cx);
        }
        self.memory_cleared = false;
        self.headers.clear();
        self.header_saved.clear();
        for name in &c.access_header_names {
            self.show_header(name, window, cx);
        }
        self.existing = Some(c);
        self.initial = self.form(cx);
        // A read still out was asked of the form before.
        self.profiles_turn += 1;
        self.profiles_asked = None;
        self.profiles = Profiles::default();
    }

    /// A row for the saved header `name`: its value stays in the daemon and
    /// is kept while the field is left blank.
    fn show_header(&mut self, name: &str, window: &mut Window, cx: &mut Context<Self>) {
        let hint = cx.l10n().hermes_configured_replace_placeholder();
        let row = self.header_row(window, cx);
        let shown = name.to_string();
        row.name.update(cx, |i, cx| i.set_value(shown, window, cx));
        forms::set_hint(&row.value, hint, cx);
        self.headers.push(row);
        self.header_saved.push(Some(name.to_string()));
    }
}

//! What the connection editor's form holds, and what of it shows the
//! connection as saved.

use conduit_protocol::HermesConnectionDto;
use gpui_kit::{Context, EntityId, Window};

use super::{Auth, HermesConnectionSheet};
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

impl Form {
    /// What counts as saved once a Save of `sent` answered: a field as it
    /// shows now (`now`) where it was not touched while the Save was out
    /// (`before` still equals `sent`), else what was sent, so words typed
    /// meanwhile stay to save.
    pub(super) fn saved(sent: &Form, before: &Form, now: Form) -> Form {
        fn pick<T: PartialEq + Clone>(sent: &T, before: &T, now: T) -> T {
            if before == sent { now } else { sent.clone() }
        }
        Form {
            name: pick(&sent.name, &before.name, now.name),
            url: pick(&sent.url, &before.url, now.url),
            desktop: pick(&sent.desktop, &before.desktop, now.desktop),
            auth: pick(&sent.auth, &before.auth, now.auth),
            api_key: pick(&sent.api_key, &before.api_key, now.api_key),
            memory_key: pick(&sent.memory_key, &before.memory_key, now.memory_key),
            memory_cleared: pick(
                &sent.memory_cleared,
                &before.memory_cleared,
                now.memory_cleared,
            ),
            token: pick(&sent.token, &before.token, now.token),
            profile: pick(&sent.profile, &before.profile, now.profile),
            headers: pick(&sent.headers, &before.headers, now.headers),
            self_signed: pick(&sent.self_signed, &before.self_signed, now.self_signed),
            tailscale_routing: pick(
                &sent.tailscale_routing,
                &before.tailscale_routing,
                now.tailscale_routing,
            ),
        }
    }
}

impl HermesConnectionSheet {
    /// A row for the saved header `name`: its value stays in the daemon and
    /// is kept while the field is left blank.
    pub(super) fn show_header(&mut self, name: &str, window: &mut Window, cx: &mut Context<Self>) {
        let hint = cx.l10n().hermes_configured_replace_placeholder();
        let row = self.header_row(window, cx);
        let shown = name.to_string();
        row.name.update(cx, |i, cx| i.set_value(shown, window, cx));
        forms::set_hint(&row.value, hint, cx);
        self.headers.push(row);
        self.header_saved.push(Some(name.to_string()));
    }

    /// After a Save of `sent`: a field untouched since shows what is saved,
    /// which another window may have changed. Left as it was, it would read
    /// as a change of this window's at the next Save.
    pub(super) fn show_saved(
        &mut self,
        saved: &HermesConnectionDto,
        sent: &Form,
        sent_rows: &[(EntityId, String, String)],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let now = self.form(cx);
        if now.desktop == sent.desktop {
            self.desktop = saved.mode == "desktop";
        }
        if now.auth == sent.auth {
            self.auth = Auth::from_kind(&saved.desktop_auth_kind);
        }
        if now.profile == sent.profile {
            self.profile = saved.desktop_profile.clone();
        }
        if now.self_signed == sent.self_signed {
            self.self_signed = saved.allow_self_signed_certificates;
        }
        if now.tailscale_routing == sent.tailscale_routing {
            self.tailscale_routing = saved.tailscale_routing.clone();
        }
        if now.name == sent.name && !now.name.is_empty() && now.name != saved.name {
            let name = saved.name.clone();
            self.name.update(cx, |i, cx| i.set_value(name, window, cx));
        }
        if now.url == sent.url
            && forms::normalize_url(&now.url) != forms::normalize_url(&saved.base_url)
        {
            let url = saved.base_url.clone();
            self.url.update(cx, |i, cx| i.set_value(url, window, cx));
        }
        for name in &saved.access_header_names {
            let mut here = sent_rows
                .iter()
                .map(|(_, sent, _)| sent)
                .chain(now.headers.iter().map(|(name, _)| name));
            if !here.any(|h| h.trim().eq_ignore_ascii_case(name)) {
                self.show_header(name, window, cx);
            }
        }
    }
}

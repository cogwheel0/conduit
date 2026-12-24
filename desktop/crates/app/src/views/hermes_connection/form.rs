//! What the connection editor's form holds, and what of it shows the
//! connection as saved.

use conduit_protocol::HermesConnectionDto;
use gpui_kit::{App, Context, EntityId, Window};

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

/// The header `saved` holds under `name`, as it spells it: names are the same
/// in any case.
fn saved_header(saved: &HermesConnectionDto, name: &str) -> Option<String> {
    let held = &saved.access_header_names;
    held.iter().find(|h| h.eq_ignore_ascii_case(name)).cloned()
}

impl HermesConnectionSheet {
    /// Whom the profiles are read from: the server, the route to it, the
    /// sign-in and the headers by name.
    fn profiles_from(&self, cx: &App) -> (bool, Option<String>, String, Auth, Vec<String>) {
        let names = self.headers.iter().map(|r| forms::raw(&r.name, cx));
        (
            self.desktop,
            forms::normalize_url(&forms::text(&self.url, cx)),
            self.tailscale_routing.clone(),
            self.auth,
            names.map(|n| n.trim().to_ascii_lowercase()).collect(),
        )
    }

    /// The connection as saved: its secrets now kept, so their fields are
    /// emptied and say so, and its headers' values too -- each only while
    /// it still holds what `sent` saved (a value typed since stays).
    pub(super) fn adopt_saved(
        &mut self,
        saved: HermesConnectionDto,
        sent: &Form,
        sent_rows: &[(EntityId, String, String)],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = cx.l10n().clone();
        let asked = self.profiles_from(cx);
        for (input, kept, was) in [
            (self.api_key.clone(), saved.has_api_key, &sent.api_key),
            (
                self.memory_key.clone(),
                saved.has_memory_key,
                &sent.memory_key,
            ),
            (self.token.clone(), saved.has_legacy_token, &sent.token),
        ] {
            let now = forms::raw(&input, cx);
            if kept && !now.is_empty() && &now == was {
                input.update(cx, |i, cx| i.set_value("", window, cx));
                forms::set_hint(&input, l.hermes_configured_replace_placeholder(), cx);
            }
        }
        // The Save carried the clear: the saved key went, or a replacement
        // typed after Clear took its place. Either way it is done, so a
        // later Save leaves the key as saved. (Clear can't be pressed while
        // a Save is out, and a Gateway Save never has one: switching to a
        // Gateway discards it.)
        if sent.memory_cleared {
            self.memory_cleared = false;
        }
        // Each row is followed by its identity (the row, not its name): a
        // row the Save sent now stands for the header saved under the name
        // it was sent as, however it was renamed before or since. Unchanged
        // since, it shows the saved state (dropped when the daemon did not
        // keep it); edited since, it stays as it is, still to save. A row
        // added since stands for what it did.
        let rows = std::mem::take(&mut self.headers);
        let stood_for = std::mem::take(&mut self.header_saved);
        let mut kept = vec![];
        for (row, was) in rows.into_iter().zip(stood_for) {
            let now = (forms::raw(&row.name, cx), forms::raw(&row.value, cx));
            let Some((_, name, value)) = sent_rows
                .iter()
                .find(|(id, _, _)| *id == row.name.entity_id())
            else {
                let was = was.and_then(|name| saved_header(&saved, &name));
                kept.push((row, was));
                continue;
            };
            let held = saved_header(&saved, name.trim());
            let unchanged = &now.0 == name && &now.1 == value;
            if unchanged && held.is_none() {
                continue;
            }
            // Another window may have respelled it.
            if let Some(held) = held.clone().filter(|h| unchanged && h != name) {
                row.name.update(cx, |i, cx| i.set_value(held, window, cx));
            }
            if unchanged && !now.1.is_empty() {
                row.value.update(cx, |i, cx| i.set_value("", window, cx));
                forms::set_hint(&row.value, l.hermes_configured_replace_placeholder(), cx);
            }
            kept.push((row, held));
        }
        self.header_saved = kept.iter().map(|(_, n)| n.clone()).collect();
        self.headers = kept.into_iter().map(|(r, _)| r).collect();
        self.show_saved(&saved, sent, sent_rows, window, cx);
        self.existing = Some(saved);
        self.profiles_asked = Some(self.profiles_asker(cx));
        // Taken over from another window, not only emptied: what was asked for
        // the form before is not this one's.
        if self.profiles_from(cx) != asked {
            self.profiles_asked = Some(String::new());
            self.profiles_changed(window, cx);
        }
    }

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
    fn show_saved(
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
        if now.profile == sent.profile && self.profile != saved.desktop_profile {
            self.profile = saved.desktop_profile.clone();
            // As a pick: a read asked before leaves it alone.
            self.profile_picks += 1;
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

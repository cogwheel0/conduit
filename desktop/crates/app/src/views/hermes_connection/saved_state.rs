//! The editor when its connection is saved otherwise by something else than
//! its own Save, and what is saved for another server than the address typed.

use conduit_daemon::RpcError;
use conduit_protocol::ErrorCode;
use gpui_kit::{App, Context};

use super::{Auth, HermesConnectionSheet};
use crate::l10n::ActiveL10n as _;
use crate::views::{forms, words};

impl HermesConnectionSheet {
    /// Says why Save, Test or a profile read was refused. A conflict has the
    /// connections read again: the editor is reopened from them.
    pub(super) fn refused(&mut self, e: &RpcError, cx: &mut Context<Self>) {
        self.error = Some(words::connection_error(e, cx.l10n()));
        if e.code == ErrorCode::Conflict {
            self.stores
                .hermes_admin
                .update(cx, |a, cx| a.refresh_connections(cx));
        }
    }

    /// Whether the address names another server than the saved one.
    pub(super) fn moved(&self, cx: &App) -> bool {
        let typed = forms::text(&self.url, cx);
        self.existing
            .as_ref()
            .is_some_and(|c| forms::another_server(&typed, &c.base_url))
    }

    /// The saved headers and session token another server does not get: those
    /// whose field is left blank, named as the form names them. The token goes
    /// whichever sign-in is chosen now.
    pub(crate) fn not_sent(&self, cx: &App) -> Vec<String> {
        let Some(saved) = self.existing.as_ref().filter(|_| self.moved(cx)) else {
            return vec![];
        };
        // A token typed is sent only when the sign-in uses it.
        let sent = self.desktop
            && self.auth == Auth::Token
            && !forms::text(&self.token, cx).is_empty();
        let token = saved.has_legacy_token && !sent;
        self.headers
            .iter()
            .zip(&self.header_saved)
            .filter(|(row, _)| forms::raw(&row.value, cx).is_empty())
            .filter_map(|(_, saved)| saved.clone())
            .chain(token.then(|| cx.l10n().hermes_legacy_session_token()))
            .collect()
    }

    /// Signing out of Hermes took the saved token and headers along: that is
    /// how the connection is saved now, and what the form was filled with.
    pub(super) fn signed_out(&mut self, token_hint: String, cx: &mut Context<Self>) {
        let Some(c) = &mut self.existing else {
            return;
        };
        c.has_legacy_token = false;
        c.access_header_names.clear();
        forms::set_hint(&self.token, token_hint, cx);
        // A saved header's row goes, whatever it is called now, unless a new
        // value was typed; a row added here stays.
        let mut saved = std::mem::take(&mut self.header_saved).into_iter();
        self.headers
            .retain(|r| saved.next().flatten().is_none() || !forms::raw(&r.value, cx).is_empty());
        self.header_saved = vec![None; self.headers.len()];
        self.initial.headers.clear();
        cx.notify();
    }
}

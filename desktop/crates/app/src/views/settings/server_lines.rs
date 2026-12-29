//! The rows of Settings › Connections for the servers accounts are on: Open
//! WebUI's and LibreChat's.

use std::rc::Rc;

use conduit_components::views::primitives::{ConnectionRow, Status};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, SharedString};

use super::SettingsView;
use crate::l10n::ActiveL10n as _;
use crate::stores::accounts::AccountsStore;
use crate::views::{accounts, forms, privacy};

/// A server's line on Settings › Connections.
#[derive(Clone, Debug, Default)]
pub(super) struct ServerLine {
    /// Its row's, the same whichever account on it is in use.
    pub id: String,
    /// What its sheet is opened by.
    pub opens: String,
    pub name: String,
    pub url: String,
    pub email: String,
    /// The account in charge is on this server.
    pub active: bool,
    /// …and its session is there.
    pub active_session: bool,
    /// Some account on it still has a session.
    pub any_session: bool,
    /// An account change on it is running.
    pub busy: bool,
}

/// What a server's row says about it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ServerState {
    SigningIn,
    Connected,
    Disconnected,
    /// Every account on it needs signing in again.
    SignedOut,
}

/// A server's state for its row: an account change running on it; the
/// server in use connected or not (`connected`, from `socket.health`,
/// `None` while unknown); or every session on it gone. A server that is
/// neither in use nor signed out says nothing (its state isn't known).
pub(super) fn server_status(line: &ServerLine, connected: Option<bool>) -> Option<ServerState> {
    if line.busy {
        return Some(ServerState::SigningIn);
    }
    if line.active && !line.active_session {
        return Some(ServerState::SignedOut);
    }
    if line.active {
        return connected.map(|c| {
            if c {
                ServerState::Connected
            } else {
                ServerState::Disconnected
            }
        });
    }
    (!line.any_session).then_some(ServerState::SignedOut)
}

/// The LibreChat servers, in the order their first account is listed; each
/// is known by an account on it, the one in use where there is one.
pub(super) fn libre_chat(store: &AccountsStore, busy: Option<&str>) -> Vec<ServerLine> {
    let mut servers: Vec<ServerLine> = vec![];
    for a in store.libre_chat_accounts() {
        let known = servers.iter().position(|s| s.url == a.base_url);
        let at = known.unwrap_or_else(|| {
            servers.push(ServerLine {
                id: a.base_url.clone(),
                ..Default::default()
            });
            servers.len() - 1
        });
        let row = &mut servers[at];
        if known.is_none() || a.is_active {
            row.opens = a.id.clone();
            row.name = a.title.clone();
            row.url = a.base_url.clone();
            row.email = (a.user.as_ref())
                .and_then(|u| u.email.clone())
                .unwrap_or_default();
            row.active = a.is_active;
            row.active_session = a.has_session;
        }
        row.any_session |= a.has_session;
        // Only an Open WebUI account is listed while it is being added.
        row.busy |= accounts::signing_in(&a.id, a.is_active, a.has_session, busy, false);
    }
    servers
}

impl SettingsView {
    /// `line`'s row, `mark` its backend's two letters, opening the server's
    /// sheet. `connected` is what is known of the server in use.
    pub(super) fn server_row(
        &self,
        line: ServerLine,
        mark: &'static str,
        connected: Option<bool>,
        cx: &Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let name = privacy::name(&line.name, cx);
        let host = privacy::host(&forms::host_of(&line.url), cx);
        let email = privacy::email(&line.email, cx);
        let meta = [host.clone(), email]
            .into_iter()
            .filter(|p| !p.trim().is_empty())
            .collect::<Vec<_>>()
            .join(" \u{b7} ");
        let shown = if name.trim().is_empty() { host } else { name };
        let mut row = ConnectionRow::new(
            SharedString::from(format!("connection-server-{}", line.id)),
            mark,
            shown,
        )
        .meta(meta);
        match server_status(&line, connected) {
            Some(ServerState::SigningIn) => {
                row = row.status(Status::Working, l10n.desktop_signing_in())
            }
            Some(ServerState::Connected) => {
                row = row.status(Status::Connected, l10n.socket_connected())
            }
            Some(ServerState::Disconnected) => {
                row = row.status(Status::Failed, l10n.socket_disconnected())
            }
            // A word, not the sentence: it must leave the name room.
            Some(ServerState::SignedOut) => {
                row = row.status(Status::Failed, l10n.desktop_sign_in_again())
            }
            None => {}
        }
        let view = cx.entity().downgrade();
        let opens = line.opens;
        row.on_click(Rc::new(move |_, window, cx| {
            let _ = view.update(cx, |v, cx| v.open_server(&opens, window, cx));
        }))
        .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::accounts::tests::list;
    use conduit_protocol::AccountList;

    /// A LibreChat server has one line, by the account in use on it, and says
    /// when that one needs a sign-in, also while an Open WebUI account is being
    /// added. Another account in use there leaves the row what it is.
    #[gpui_kit::test]
    fn each_libre_chat_server_has_a_line(cx: &mut gpui_kit::TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let account = |id: &str, server: &str, active: bool, session: bool| {
            serde_json::from_value(serde_json::json!({
                "id": id, "baseUrl": format!("https://{server}.example.test"), "title": server,
                "user": {"id": id, "name": id, "email": format!("{id}@example.test")},
                "isActive": active, "hasSession": session,
            }))
            .expect("a synthetic account")
        };
        let mut accounts = list(vec![]);
        accounts.libre_chat_accounts = vec![
            account("wren", "quay", false, true),
            account("lark", "pier", false, false),
            account("fern", "quay", true, false),
        ];
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            crate::stores::Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        accounts.adding_account = true;
        let mut lines = |accounts: &AccountList| {
            (stores.accounts).update(cx, |a, cx| a.adopt(accounts.clone(), cx));
            stores.accounts.read_with(cx, |a, _| libre_chat(a, None))
        };
        let before = lines(&accounts);
        let said: Vec<_> = before
            .iter()
            .map(|l| (l.name.as_str(), l.opens.as_str(), server_status(l, None)))
            .collect();
        let signed_out = Some(ServerState::SignedOut);
        assert_eq!(
            said,
            [("quay", "fern", signed_out), ("pier", "lark", signed_out)]
        );

        accounts.libre_chat_accounts[0].is_active = true;
        accounts.libre_chat_accounts[2].is_active = false;
        let after = lines(&accounts);
        assert_eq!(after[0].opens, "wren");
        assert_eq!(after[0].id, before[0].id);
    }
}

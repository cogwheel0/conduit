//! The bottom bar's caption with Hermes alone: the connection in use and
//! whether it answers, as its latest finished read said. Moved out of
//! `sidebar.rs` whole.

use gpui_kit::{App, Context};

use super::*;

/// The bottom bar's caption with Hermes alone: the connection in use, and
/// whether it answers as its status last said.
pub fn hermes_caption(connection: &str, reachable: Option<bool>, l: &L10n) -> SyncState {
    let detail = match reachable {
        Some(true) => l.desktop_hermes_caption_connected(connection),
        Some(false) => l.desktop_hermes_caption_unreachable(connection),
        None => connection.to_string(),
    };
    SyncState::Connection {
        detail: detail.into(),
        reachable,
    }
}

impl SidebarView {
    /// With Hermes alone, the bottom bar's caption says whether the
    /// connection answers: its status, read once a connection is in use
    /// (again only after a switch forgets it).
    pub(super) fn ask_hermes_status(&self, cx: &mut Context<Self>) {
        if crate::views::account_menu::setup(&self.stores, cx)
            != crate::views::account_menu::MenuSetup::Hermes
        {
            return;
        }
        let admin = self.stores.hermes_admin.read(cx);
        if admin.status.is_none() && admin.active().is_some() {
            self.stores
                .hermes_admin
                .update(cx, |a, cx| a.refresh_status(cx));
        }
    }

    /// Whether the Hermes connection answers, as the footer says it.
    pub fn hermes_reach(&self, _cx: &App) -> Option<bool> {
        self.hermes_reach.0
    }

    /// Takes what the latest finished read says: a status answer, or the
    /// conversations read (or not). A read under way says nothing.
    pub(super) fn follow_hermes_reads(&mut self, cx: &App) {
        use crate::stores::hermes_admin::Loaded;
        let admin = self.stores.hermes_admin.read(cx);
        // Another connection in use: what the last one answered is not this
        // one's, nor are the reads already counted.
        let connection = admin.connection();
        if connection != self.hermes_reach_for {
            // What the stores already hold for this connection (a sidebar
            // made after its checks finished, as when the window reopens):
            // the newer of its status and its conversations read. A switch
            // forgets the status, and the reads before it are another's.
            let (listed, ok) = self.stores.areas.read(cx).hermes_answers;
            let known = if listed > admin.status_answers {
                Some(ok)
            } else {
                match &admin.status {
                    Some(Loaded::Ready(s))
                        if s.connection.is_none() || s.connection == connection =>
                    {
                        Some(s.reachable)
                    }
                    Some(Loaded::Failed(_)) => Some(false),
                    _ => None,
                }
            };
            self.hermes_reach_for = connection;
            self.hermes_reach = (known, admin.status_answers, listed);
            return;
        }
        let (status_seen, list_seen) = (self.hermes_reach.1, self.hermes_reach.2);
        if admin.status_answers != status_seen {
            self.hermes_reach.1 = admin.status_answers;
            self.hermes_reach.0 = match &admin.status {
                Some(Loaded::Ready(s)) => Some(s.reachable),
                Some(Loaded::Failed(_)) => Some(false),
                _ => self.hermes_reach.0,
            };
        }
        let (answers, ok) = self.stores.areas.read(cx).hermes_answers;
        if answers != list_seen {
            self.hermes_reach.2 = answers;
            self.hermes_reach.0 = Some(ok);
        }
    }
}

//! A Hermes session's menu commands, from the sidebar's rows.

use conduit_protocol::HermesSessionRef;
use gpui_kit::{Context, Window};

use super::SidebarView;
use crate::views::hermes_sessions::{self, HermesCommand};

impl SidebarView {
    /// Carries out `command` on `session`: Rename in its row, the rest
    /// through the daemon.
    pub fn run_hermes(
        &mut self,
        session: &HermesSessionRef,
        command: HermesCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if command != HermesCommand::Rename {
            return hermes_sessions::run(&self.stores, session, command, window, cx);
        }
        self.start_rename_hermes(&session.id, window, cx);
        if let Some(rename) = &mut self.renaming {
            rename.connection = session.connection.clone();
        }
    }
}

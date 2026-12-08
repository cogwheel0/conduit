//! A terminal server's pane: [`crate::views::terminal::pane`], kept alive
//! per server by [`super::AreaPane`] so a shell survives a trip to a chat.
//! With no server to open, the Terminal row's page says why, as the old
//! Terminal section did.

use std::rc::Rc;

use conduit_components::theme::ConduitTheme;
use gpui_kit::{AnyElement, App, Entity, IntoElement as _};

use crate::l10n::L10n;
use crate::stores::Stores;
use crate::stores::navigation::Area;
use crate::views::sidebar_model::TerminalRow;
use crate::views::terminal::pane::TerminalPane;

/// The pane for a server, drawn.
pub fn pane(pane: &Entity<TerminalPane>) -> AnyElement {
    pane.clone().into_any_element()
}

/// The Terminal page with no server open: the servers are being read,
/// could not be read (Try Again reads them again), or none opens outside
/// a chat.
pub fn servers_state(stores: &Stores, t: &ConduitTheme, l: &L10n, cx: &App) -> AnyElement {
    match crate::views::sidebar::terminal_state(stores, cx) {
        TerminalRow::Failed => {
            let areas = stores.areas.downgrade();
            super::state_page(
                "terminal-failed",
                l.desktop_action_failed(),
                Some(Rc::new(move |_, _, cx| {
                    let _ = areas.update(cx, |a, cx| a.refresh(Area::Terminal, cx));
                })),
                t,
                l,
            )
        }
        TerminalRow::NoneToOpen => super::state_page(
            "terminal-none",
            l.terminal_no_servers_configured(),
            None,
            t,
            l,
        ),
        // Opens: shown as the server a frame later (the pane settles it).
        TerminalRow::Reading | TerminalRow::Opens(_) => {
            super::state_page("terminal-loading", l.loading_short(), None, t, l)
        }
    }
}

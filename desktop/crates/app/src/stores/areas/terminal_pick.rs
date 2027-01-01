//! The terminal picked for chats, shown before the daemon has answered.

use conduit_protocol::TerminalServers;
use gpui_kit::Context;

use super::AreasStore;
use crate::stores::navigation::Area;

/// Presses still out, or none.
#[derive(Default)]
pub(super) struct TerminalPick {
    presses: u64,
    /// What was picked before the first of them, while one is out.
    before: Option<Option<String>>,
}

/// What is picked where a press was refused, if the daemon could say.
pub type Refused = Option<Option<String>>;

impl AreasStore {
    /// Terminal `id` (or none) is picked: the number is for [`Self::terminal_picked`].
    pub fn pick_terminal(&mut self, id: Option<String>, cx: &mut Context<Self>) -> u64 {
        let before = std::mem::replace(&mut self.terminal_selected, id);
        self.terminal_pick.before.get_or_insert(before);
        self.terminal_pick.presses += 1;
        self.changed(cx);
        self.terminal_pick.presses
    }

    /// Press `number` was answered, with the servers when it was taken. Refused, what the
    /// daemon then says is picked shows, unless something was picked since: a list it
    /// answers while a press is out names the one pressed.
    pub fn terminal_picked(
        &mut self,
        number: u64,
        answer: Result<TerminalServers, Refused>,
        cx: &mut Context<Self>,
    ) {
        let last = self.terminal_pick.presses == number;
        let before = if last {
            self.terminal_pick.before.take()
        } else {
            None
        };
        match answer {
            Ok(servers) => self.set_terminals(servers, cx),
            Err(now) => {
                if let Some(before) = before {
                    self.terminal_selected = now.unwrap_or(before);
                    self.changed(cx);
                }
            }
        }
    }

    /// The daemon says that `selected` is picked: shown, unless a press is out.
    pub(super) fn terminal_said(&mut self, selected: Option<String>) {
        if self.terminal_pick.before.is_none() {
            self.terminal_selected = selected;
        }
    }

    pub(super) fn forget_terminal_pick(&mut self) {
        self.terminal_pick.before = None;
        self.terminal_selected = None;
    }

    /// The terminal servers and the selection, as `terminal.select`
    /// answered them.
    pub fn set_terminals(&mut self, servers: TerminalServers, cx: &mut Context<Self>) {
        // A list read asked before this answer is older: it must not put
        // the last pick back.
        self.fetches.remove(&Area::Terminal);
        // The list is read, whichever call brought it.
        self.failed.remove(&Area::Terminal);
        self.terminals = Some(servers.servers);
        self.terminal_said(servers.selected_id);
        self.changed(cx);
    }
}

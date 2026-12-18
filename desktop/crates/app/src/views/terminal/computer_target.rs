//! Which terminal a Computer window shows: a chat's (the chat header's
//! Computer), or a terminal pane's, whose listening ports open in the
//! machine's own browser where the server has no port proxy (Open WebUI
//! 0.14.2 and later).

use conduit_protocol::{ComputerOpen, ComputerScope, ComputerSurfaceKind, ComputerTabRef};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ComputerTarget {
    /// A saved chat's selected terminal.
    Chat(String),
    /// A terminal pane's handle (`terminal.attach`).
    Terminal(String),
}

impl ComputerTarget {
    /// The chat whose response drives the screen; empty for a pane's.
    pub fn chat_id(&self) -> &str {
        match self {
            Self::Chat(id) => id,
            Self::Terminal(_) => "",
        }
    }

    /// Whether `chat_id`'s response drives this screen.
    pub fn driven_by(&self, chat_id: &str) -> bool {
        matches!(self, Self::Chat(id) if id == chat_id)
    }

    fn terminal_handle(&self) -> Option<String> {
        match self {
            Self::Chat(_) => None,
            Self::Terminal(handle) => Some(handle.clone()),
        }
    }

    /// `computer.status` and `computer.tabs`.
    pub fn scope(&self) -> ComputerScope {
        ComputerScope {
            chat_id: self.chat_id().to_owned(),
            terminal_handle: self.terminal_handle(),
        }
    }

    /// `computer.closeTab`.
    pub fn tab_ref(&self, tab_id: String) -> ComputerTabRef {
        ComputerTabRef {
            chat_id: self.chat_id().to_owned(),
            terminal_handle: self.terminal_handle(),
            tab_id,
        }
    }

    /// `computer.open` of `surface`: a browser tab to select (`tab`), a new
    /// one, or else the tab at `port`. The daemon refuses a port beside a
    /// tab or on the desktop, so it goes only alone. With none of those a
    /// pane's window asks again for the tab it `shown` last: its browser has
    /// no current tab to find without a listing.
    pub fn open(
        &self,
        surface: ComputerSurfaceKind,
        tab: Option<String>,
        new_tab: bool,
        port: Option<u16>,
        shown: Option<String>,
    ) -> ComputerOpen {
        let browser = surface == ComputerSurfaceKind::Browser;
        let port = port.filter(|_| browser && tab.is_none() && !new_tab);
        let tab = match self {
            Self::Terminal(_) if browser && !new_tab && port.is_none() => tab.or(shown),
            _ => tab,
        };
        ComputerOpen {
            chat_id: self.chat_id().to_owned(),
            terminal_handle: self.terminal_handle(),
            surface,
            tab_id: tab,
            new_tab,
            port: port.map(i64::from),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use ComputerSurfaceKind::{Browser, Desktop};

    /// A port goes alone, to the browser: the daemon refuses it beside a tab
    /// to select or make, and on the desktop.
    #[test]
    fn a_port_is_asked_for_only_alone_and_in_the_browser() {
        let pane = ComputerTarget::Terminal("h1".into());
        let open = pane.open(Browser, None, false, Some(5173), None);
        assert_eq!(open.port, Some(5173));
        assert_eq!(open.terminal_handle.as_deref(), Some("h1"));
        assert_eq!(open.chat_id, "");
        for open in [
            pane.open(Browser, Some("tab-2".into()), false, Some(5173), None),
            pane.open(Browser, None, true, Some(5173), None),
            pane.open(Desktop, None, false, Some(5173), None),
        ] {
            assert_eq!(open.port, None, "{open:?}");
        }
    }

    /// A pane's window opens again the tab it showed last (Reconnect,
    /// Retry), not the browser's current one, which needs a listing; its
    /// port, a new tab or a tab it names go first, and a chat's window
    /// still finds the current tab.
    #[test]
    fn a_panes_window_opens_its_shown_tab_again() {
        let pane = ComputerTarget::Terminal("h1".into());
        let shown = || Some("tab-7".to_string());
        assert_eq!(
            pane.open(Browser, None, false, None, shown())
                .tab_id
                .as_deref(),
            Some("tab-7")
        );
        assert_eq!(
            pane.open(Browser, None, false, Some(5173), shown()).tab_id,
            None
        );
        assert_eq!(pane.open(Browser, None, true, None, shown()).tab_id, None);
        assert_eq!(pane.open(Desktop, None, false, None, shown()).tab_id, None);
        let chat = ComputerTarget::Chat("chat-1".into());
        assert_eq!(chat.open(Browser, None, false, None, shown()).tab_id, None);
    }

    /// Only a chat's own response drives its screen: a pane's has none, even
    /// for a new chat whose id is still empty.
    #[test]
    fn only_its_chat_drives_a_screen() {
        let chat = ComputerTarget::Chat("chat-1".into());
        assert!(chat.driven_by("chat-1"));
        assert!(!chat.driven_by("chat-2"));
        let pane = ComputerTarget::Terminal("h1".into());
        assert!(!pane.driven_by(""));
        assert_eq!(pane.scope().terminal_handle.as_deref(), Some("h1"));
        assert_eq!(chat.scope().terminal_handle, None);
    }
}

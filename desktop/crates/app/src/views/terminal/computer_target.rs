//! Which terminal a Computer window shows: a chat's (the chat header's
//! Computer), or a terminal pane's, whose listening ports open in the
//! machine's own browser where the server has no port proxy (Open WebUI
//! 0.14.2 and later).

use conduit_protocol::{
    ComputerOpen, ComputerScope, ComputerStatus, ComputerSurfaceKind, ComputerTabRef,
};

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

    /// Whether the window shows only its port's tab: a pane's window while
    /// the daemon says the Computer setting is off (the maintainer's rule).
    /// It then has no Tabs menu and no New Tab; the daemon leaves the
    /// desktop out of its status.
    pub fn port_only(&self, status: &ComputerStatus) -> bool {
        matches!(self, Self::Terminal(_)) && !status.enabled
    }

    /// Whether the window asks for the browser's tab list: a chat's only. A
    /// pane's window names the tabs it shows, and its Tabs menu offers New
    /// Tab and Close Tab, which need no listing (Open Terminal 0.19 has
    /// none; #1867).
    pub fn lists_tabs(&self) -> bool {
        matches!(self, Self::Chat(_))
    }

    /// Whether to open the browser again when the terminal's status is read
    /// anew: a pane's window whose setting was turned off. The daemon has
    /// ended its views of more than its ports' tabs (the desktop, a new
    /// tab), and offers no desktop now.
    pub fn reopen_after(&self, was: &ComputerStatus, now: &ComputerStatus) -> bool {
        matches!(self, Self::Terminal(_)) && was.enabled && !now.enabled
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
    /// one, or else what the window's `browser` remembers: a pane's port
    /// still to show, then the tab it showed last (its browser has no current
    /// tab to find without a listing). The daemon refuses a port beside a tab
    /// or on the desktop, so it goes only alone.
    pub fn open(
        &self,
        surface: ComputerSurfaceKind,
        tab: Option<String>,
        new_tab: bool,
        browser: &BrowserMemory,
    ) -> ComputerOpen {
        let on_browser = surface == ComputerSurfaceKind::Browser;
        let port = browser
            .port
            .filter(|_| on_browser && tab.is_none() && !new_tab);
        let tab = match self {
            Self::Terminal(_) if on_browser && !new_tab && port.is_none() => {
                tab.or_else(|| browser.shown.clone())
            }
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

/// What a window's browser opens again (Retry, Reconnect, a surface
/// switch): a pane's port until its tab is live, since the user may then
/// take the tab elsewhere, on or off the port; then the tab shown last,
/// until it is closed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BrowserMemory {
    port: Option<u16>,
    shown: Option<String>,
}

impl BrowserMemory {
    /// A window opened for `port` (a click on a port row), or for none.
    pub fn for_port(port: Option<u16>) -> Self {
        Self { port, shown: None }
    }

    /// A click on a port row: its tab is what to show.
    pub fn click(&mut self, port: u16) {
        self.port = Some(port);
    }

    /// `tab` is live: the port's request is answered.
    pub fn showing(&mut self, tab: String) {
        self.port = None;
        self.shown = Some(tab);
    }

    /// The user picked another tab, or a new one.
    pub fn chose(&mut self) {
        self.port = None;
    }

    /// `tab` was closed; `on_screen`: it was the one shown.
    pub fn closed(&mut self, tab: &str, on_screen: bool) {
        if on_screen {
            self.port = None;
        }
        if self.shown.as_deref() == Some(tab) {
            self.shown = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use ComputerSurfaceKind::{Browser, Desktop};

    fn at_port(port: u16) -> BrowserMemory {
        BrowserMemory::for_port(Some(port))
    }

    /// A port goes alone, to the browser: the daemon refuses it beside a tab
    /// to select or make, and on the desktop.
    #[test]
    fn a_port_is_asked_for_only_alone_and_in_the_browser() {
        let pane = ComputerTarget::Terminal("h1".into());
        let open = pane.open(Browser, None, false, &at_port(5173));
        assert_eq!(open.port, Some(5173));
        assert_eq!(open.terminal_handle.as_deref(), Some("h1"));
        assert_eq!(open.chat_id, "");
        for open in [
            pane.open(Browser, Some("tab-2".into()), false, &at_port(5173)),
            pane.open(Browser, None, true, &at_port(5173)),
            pane.open(Desktop, None, false, &at_port(5173)),
        ] {
            assert_eq!(open.port, None, "{open:?}");
        }
    }

    /// A port's open is asked for again until its tab is live (Retry after
    /// a failure); then the window opens the tab it showed again, wherever
    /// the user took it, not a new one at the port; once that tab is closed,
    /// it names nothing, and the daemon answers an empty browser.
    #[test]
    fn a_ports_request_ends_once_its_tab_is_live() {
        let pane = ComputerTarget::Terminal("h1".into());
        let mut browser = at_port(5173);
        assert_eq!(pane.open(Browser, None, false, &browser).port, Some(5173));
        browser.showing("tab-7".into());
        let again = pane.open(Browser, None, false, &browser);
        assert_eq!((again.port, again.tab_id.as_deref()), (None, Some("tab-7")));
        browser.closed("tab-7", true);
        let empty = pane.open(Browser, None, false, &browser);
        assert_eq!((empty.port, empty.tab_id), (None, None));
    }

    /// A pane's window opens again the tab it showed last, not the
    /// browser's current one, which needs a listing; a new tab or a tab it
    /// names go first, and a chat's window still finds the current tab.
    #[test]
    fn a_panes_window_opens_its_shown_tab_again() {
        let pane = ComputerTarget::Terminal("h1".into());
        let mut shown = BrowserMemory::default();
        shown.showing("tab-7".into());
        assert_eq!(
            pane.open(Browser, None, false, &shown).tab_id.as_deref(),
            Some("tab-7")
        );
        assert_eq!(pane.open(Browser, None, true, &shown).tab_id, None);
        assert_eq!(pane.open(Desktop, None, false, &shown).tab_id, None);
        let chat = ComputerTarget::Chat("chat-1".into());
        assert_eq!(chat.open(Browser, None, false, &shown).tab_id, None);
    }

    fn status(enabled: bool) -> ComputerStatus {
        ComputerStatus {
            enabled,
            desktop: enabled,
            browser: true,
        }
    }

    /// With the setting off a pane's window shows its port's tab only, and
    /// turning it off opens its browser again; a chat's window is not ruled
    /// by this. Neither asks for a tab list but a chat's.
    #[test]
    fn a_panes_window_follows_the_computer_setting() {
        let pane = ComputerTarget::Terminal("h1".into());
        let chat = ComputerTarget::Chat("chat-1".into());
        assert!(pane.port_only(&status(false)));
        assert!(!pane.port_only(&status(true)));
        assert!(!chat.port_only(&status(false)));
        assert!(pane.reopen_after(&status(true), &status(false)));
        assert!(!pane.reopen_after(&status(false), &status(true)));
        assert!(!pane.reopen_after(&status(false), &status(false)));
        assert!(!chat.reopen_after(&status(true), &status(false)));
        assert!(chat.lists_tabs());
        assert!(!pane.lists_tabs());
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

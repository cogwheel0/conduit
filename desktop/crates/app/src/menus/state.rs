//! What the menu bar follows.

use super::ZoomState;
use crate::stores::navigation::Area;

/// The open chat, as the Chat menu acts on it.
#[derive(Clone, Debug, PartialEq)]
pub struct ChatMenuState {
    pub pinned: bool,
    pub archived: bool,
    pub folder_id: Option<String>,
    /// It has an unread dot (Mark as Read offered instead).
    pub unread: bool,
    /// What its menus offer, by the core's rule for its backend (Share,
    /// Duplicate, Move To, Mark as Unread, Generate Title, Export): the
    /// sidebar's context menu reads the same.
    pub offered: conduit_protocol::ChatMenuAbilities,
    /// Show Branches…: the open chat's versions live on the server (the
    /// core's branch rule, from the chat's detail once loaded).
    pub branches: bool,
}

/// What View › Show or Hide Side Pane acts on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SidePaneToggle {
    /// The pane beside the chat on screen.
    Chats { open: bool },
    /// The page opened from the Artifacts page's list, on screen now.
    Page,
    /// Neither is on screen: another area, that list with no page beside it (one
    /// opens from its row), or a status screen.
    Nothing,
}

impl SidePaneToggle {
    pub fn open(self) -> bool {
        matches!(self, Self::Chats { open: true } | Self::Page)
    }
}

/// What the menu bar follows.
#[derive(Clone, Debug, PartialEq)]
pub struct MenuState {
    /// The Go menu's sections: the areas the sidebar shows, in
    /// [`crate::stores::areas::go_order`] (⌘1 the first). Empty without the
    /// main frame.
    pub areas: Vec<Area>,
    pub can_go_back: bool,
    pub can_go_forward: bool,
    pub sidebar_visible: bool,
    /// View › Show or Hide Side Pane; `None` where the side pane is not
    /// offered (off the Mac).
    pub side_pane: Option<SidePaneToggle>,
    pub full_screen: bool,
    /// The open chat, when it takes changes (not another user's).
    pub chat: Option<ChatMenuState>,
    /// The open chat is another user's, and may still be exported.
    pub read_only_export: bool,
    /// But as a transcript alone.
    pub read_only_transcripts: bool,
    /// The open Hermes session, whose commands the Chat menu has instead.
    pub hermes: Option<conduit_protocol::HermesSessionDto>,
    /// Chats are chosen in the sidebar: Archive, Move to and Delete… act
    /// on them, and the commands for one chat are off
    /// (`SidebarView::on_selection`).
    pub choosing: bool,
    /// Delete… acts: the open chat, or every chosen one, may be deleted.
    pub deletes: bool,
    /// Folders a chat may be filed in: `(id, name)`, by name.
    pub folders: Vec<(String, String)>,
    /// The View menu's zoom items.
    pub zoom: ZoomState,
    /// Chat › Chat Settings… and Tool Settings… have something to show.
    pub chat_settings: bool,
    pub tool_settings: bool,
    /// No New Temporary Chat: the account may not start one with any model.
    pub no_temporary: bool,
    /// Chat › Save Chat: a temporary chat with messages is open.
    pub save_chat: bool,
    /// The open chat is a Hermes session: Chat › Context & Usage….
    pub hermes_context: bool,
    /// The open chat is an Open WebUI chat its server compacts: Chat ›
    /// Compact Chat.
    pub compact: bool,
    /// The open Hermes chat's checkpoints can be looked at and restored:
    /// Chat › Checkpoints….
    pub hermes_checkpoints: bool,
    /// The Hermes connection in use is a Desktop Gateway: its sessions
    /// offer Export Chat….
    pub hermes_gateway: bool,
    /// The account may dictate to the model shown: Chat › Start Dictation.
    pub dictation: bool,
    /// The composer is dictating: Chat › Stop Dictation.
    pub dictating: bool,
    /// Hermes's list filters, ticked or not, while Hermes is set up: View's
    /// checkmark items, the keyboard's way to them (the funnel on the
    /// Conversations heading is a Tab stop only with Full Keyboard Access).
    pub hermes_filters: Vec<(crate::views::sidebar::HermesFilter, bool)>,
    /// The main window shows a chat whose composer takes Chat › Ask
    /// Conduit's selection: a temporary or Hermes chat too, not a read-only
    /// one (`ChatPane::can_ask_conduit`).
    pub ask_conduit: bool,
    /// The main window shows a chat to read from (Chat › Read Aloud): a
    /// read-only, temporary or Hermes chat too.
    pub read_aloud: bool,
    /// Something is being read aloud (Chat › Stop Speaking).
    pub speaking: bool,
    /// A voice call is on (Chat › End Voice Call).
    pub in_call: bool,
    /// A call can start in the open chat (Chat › Start Voice Call): the
    /// composer's call button is ready, and the window online.
    pub call_ready: bool,
    /// The account in use is an admin on its Open WebUI server: Admin
    /// Panel… after Settings….
    pub admin_panel: bool,
}

impl Default for MenuState {
    fn default() -> Self {
        Self {
            hermes_filters: vec![],
            areas: vec![],
            can_go_back: false,
            can_go_forward: false,
            sidebar_visible: true,
            side_pane: None,
            full_screen: false,
            chat: None,
            read_only_export: false,
            read_only_transcripts: false,
            hermes: None,
            choosing: false,
            deletes: false,
            folders: vec![],
            zoom: ZoomState::default(),
            chat_settings: false,
            tool_settings: false,
            no_temporary: false,
            save_chat: false,
            hermes_context: false,
            compact: false,
            hermes_checkpoints: false,
            hermes_gateway: false,
            dictation: true,
            dictating: false,
            ask_conduit: false,
            read_aloud: false,
            speaking: false,
            in_call: false,
            call_ready: false,
            admin_panel: false,
        }
    }
}

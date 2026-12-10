//! The main window's sidebar over [`ChatListStore`].
//!
//! * **Rows.** The list is sorted by [`sidebar_model`] and flattened into
//!   rows that a GPUI Kit virtual list draws, so only what is on screen is
//!   laid out (5,000 chats scroll as smoothly as 50). Rows follow the
//!   density's height; the flat list is rebuilt only when the store, the
//!   density or the day changes.
//! * **Rows act.** A click opens the chat ([`NavigationStore::open`]);
//!   hover shows "…" in the date's place; a right click opens a native menu
//!   ([`ChatMenu`]) with pin, rename, share, move to folder, archive, select
//!   and delete; a row dragged onto a folder moves it there (onto a date
//!   section, out of any folder). Rename is inline; delete asks with a
//!   native sheet.
//! * **Folders** are made, renamed and deleted here, as Finder's: New Folder
//!   (File menu, the Folders heading's "+", or a folder's New Subfolder)
//!   adds a row whose name is edited in place and made on Return; Rename…
//!   (or Return on a selected folder) edits the name in place; Delete
//!   Folder… (or ⌘⌫) asks first, and says the chats in it are kept. Another
//!   user's folder offers only what its grant allows.
//! * **Multiple selection** (when the server supports `chats.bulk`), as
//!   Mail's and Finder's lists: ⌘-click adds or removes a chat, ⇧-click (or
//!   ⇧↑/⇧↓) takes in the range from the anchor; the selected rows draw as
//!   the selection, and the bar above the list, their context menu, ⌘⌫ and
//!   the Chat menu's Archive and Delete… act on all of them. "Select Chats…"
//!   is the same selection with a checkbox on every row (the fallback for
//!   anyone not using modifier keys).
//! * **Search** replaces the list with `chats.search` hits as you type,
//!   on the list's own rows, the matched words marked as the palette marks
//!   them.
//! * **Edges.** The list fades out under the search field and into the
//!   footer's rule instead of cutting rows off: on the translucent sidebar
//!   by a Core Animation mask on the window's content (`ListEdges`),
//!   which shows the real material through; on a solid one, by painting its
//!   colour.
//! * The open chat is highlighted, and its folders open and the list
//!   scrolls to it when it is chosen elsewhere (the palette).
//! * **Areas.** With more than one area to show (an Open WebUI account
//!   with notes or channels, Hermes beside chats), each is a section under
//!   a Finder-style heading: Chats (all of the above), Hermes, Notes,
//!   Terminal, Channels, Workspace, Calendar and Scheduled Tasks, in the
//!   phone's tab order with the Mac's own sections after. A heading closes
//!   its section (the chevron shows on hover, ← and → close and open it),
//!   and what is closed is kept per account ([`SectionsStore`]). A long
//!   list shows its first few and Show All. An item opens its area's pane
//!   ([`crate::views::panes`]).
//!
//! Every row and control carries an AccessKit role and label.
//!
//! [`SectionsStore`]: crate::stores::sections::SectionsStore
//!
//! [`ChatListStore`]: crate::stores::chat_list::ChatListStore
//! [`NavigationStore::open`]: crate::stores::navigation::NavigationStore::open
//! [`sidebar_model`]: super::sidebar_model

#[cfg(target_os = "macos")]
use std::cell::RefCell;
use std::collections::BTreeSet;
use std::rc::Rc;
use std::time::Duration;

use chrono::{DateTime, Local, NaiveDate};
use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::{ConduitTheme, SidebarStyle, with_alpha};
use conduit_components::views::focus::{SelectionExt as _, on_selection, selection_fill};
use conduit_components::views::kit::{Button, ClickHandler, IconButton, bare_input};
use conduit_components::views::model::{Account, Backend, ChatRow, SyncState};
use conduit_components::views::palette::{find_words, match_highlight};
use conduit_components::views::primitives::{TreePlace, heading_turn};
use conduit_components::views::sidebar::{
    AccountBadge, BOTTOM_FADE, BackendSlot, BackendSwitcher, FaceLine, FolderLine, GROUP_GAP,
    ItemLine, ROW_ACTION_SLOT, ROW_CONTENT_INSET, ROW_STATUS_GUTTER, RowAction, RowState,
    SidebarFrame, chat_row, face_row, folder_row, heading_row, item_row, item_row_at, more_row,
    spoken_selection,
};
use conduit_protocol::{
    BulkChatAction, ChatSearchHit, ChatSummary, FolderSummary, HermesBotDto, HermesRoomDto,
    HermesSessionDto, NoticeLevel,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::component::{VirtualListScrollHandle, v_virtual_list};
use gpui_kit::prelude::*;
use gpui_kit::{
    Action, AnyElement, App, ClickEvent, Context, DragMoveEvent, ElementId, Entity, FocusHandle,
    FontWeight, KeyDownEvent, MouseButton, MouseDownEvent, Pixels, Point, Role, ScrollStrategy,
    SharedString, Size, StyledText, Subscription, Task, Toggled, WeakEntity, Window, div, px, size,
};

use super::dates;
use super::sidebar_keys::{
    KeyRow, ListKey, ListMove, Pick, Picked, go_landing, index_of, initial_cursor, navigate,
    navigate_all, pick, row_of_selection, selection_row,
};
use super::sidebar_model::{
    AreaHint, AreaLists, AreaRow, ChatParts, ChatsShown, DateBucket, HermesGroup, Hint, History,
    ListGroup, Section, SidebarItem, TerminalRow, TopRow, area_rows, beside_new_folder,
    build_sidebar, collapse, compose, flatten, folder_path_to, folder_rows, hermes_dated,
    histories, history_areas, list_areas, list_now, model_rows, parse_snippet, section_of,
    shown_history, terminal_row, top_rows, with_new_folder, workspace_target,
};
use crate::actions::{DeleteChat, FocusComposer, NewChat};

/// What Hermes's filter menu sets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HermesFilter {
    /// The archived sessions, in their own section (this connection's).
    Archived,
    /// Scheduled agents' runs among the conversations (the app's setting,
    /// as Settings › Hermes Agent and the phone have it).
    ScheduledRuns,
}

/// A choice of the Chats heading's menu: which chats the account's Chats
/// section shows.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct ShowChats {
    pub shown: ChatsShown,
}

/// Select Chats…, from the Chats heading's menu.
#[derive(Clone, Debug, PartialEq, Default, gpui_kit::Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct SelectChats;

/// Mark All as Read, from the Chats heading's menu.
#[derive(Clone, Debug, PartialEq, Default, gpui_kit::Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct MarkAllChatsRead;

/// An item of the Chats heading's menu, in its order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChatsMenuItem {
    /// A choice of which chats show, ticked while in force.
    Shown(ChatsShown, bool),
    Separator,
    MarkAllRead,
    SelectChats,
}

/// A Hermes filter menu item: `filter` on or off.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct HermesListFilter {
    pub filter: HermesFilter,
    pub on: bool,
}
use crate::l10n::{ActiveL10n as _, L10n};
use crate::menus::{ChatCommandSlot, SIDEBAR_LIST_CONTEXT};
#[cfg(target_os = "macos")]
use crate::shell::macos::{EdgeBand, ListEdges};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::areas::{visible_areas, workspace_sections};
use crate::stores::chat_list::{ChatAction, ChatListEvent, ChatListStore, SideSearch};
use crate::stores::hermes_rooms::HermesRoomsStore;
use crate::stores::navigation::{Area, AreaItem, NavigationEvent, Selection, WorkspaceSection};
use crate::stores::session;
use crate::views::accounts::account_row;
use crate::views::forms::host_of;
use crate::views::privacy;
use conduit_components::views::focus::ControlExt as _;

/// A chat-row command, from the context menu or a hover button.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChatCommand {
    Pin,
    Unpin,
    Rename,
    Archive,
    Unarchive,
    Delete,
    Share,
    /// File it in this folder.
    MoveTo(String),
    RemoveFromFolder,
    /// Start selection mode with this chat chosen.
    Select,
    /// Mark as Unread, and back (Mark as Read).
    MarkUnread,
    MarkRead,
    GenerateTitle,
    /// Tags…: the chat's tags, to add and take off.
    Tags,
    /// Export › Backup (JSON)… or Transcript (Markdown)….
    Export(conduit_protocol::ChatExportFormat),
    /// Duplicate Chat: a LibreChat chat copied whole, on its server.
    Duplicate,
}

/// The context menu's action: `command` on `chat_id`.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct ChatMenu {
    pub chat_id: String,
    pub command: ChatCommand,
}

/// A folder's right-click menu command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FolderCommand {
    /// A new chat, filed in the folder once its first message is sent.
    NewChat,
    /// Open or close it.
    Toggle,
    /// A new folder inside it, named in place.
    NewSubfolder,
    /// Its name, edited in place.
    Rename,
    /// Delete it (and its subfolders), after asking; the chats are kept.
    Delete,
    /// Its settings sheet: name, icon, prompt, models, knowledge.
    Settings,
    /// Who may read or edit it.
    Share,
}

/// A folder's context menu action: `command` on `folder_id`.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct FolderMenu {
    pub folder_id: String,
    pub command: FolderCommand,
}

/// Selection mode's "Move to…" menu: the folder, or none.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct MoveSelected {
    pub folder_id: Option<String>,
}

/// The selected chats' context menu: archive them, or delete them (after
/// asking).
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct ActOnSelected {
    pub action: BulkChatAction,
}

/// A chat being dragged (with the rest of the selection, when it is one of
/// the checked chats), and its drag preview.
#[derive(Clone, Debug)]
pub struct DraggedChat {
    pub chat_id: String,
    pub title: SharedString,
    pub folder_id: Option<String>,
    /// Every chat the drag moves: this one, or the whole selection.
    pub chat_ids: Vec<String>,
    /// Where the pointer took hold, from the row's top-left corner (the
    /// preview hangs off the pointer from there).
    pub grab: Point<Pixels>,
}

/// The drag image's place from the pointer: just below and to the right,
/// as Finder's and Mail's drag images hang off the pointer.
pub const DRAG_IMAGE_OFFSET: (f32, f32) = (4., 4.);

/// How strongly the drag image's row draws: a snapshot of the row,
/// slightly lifted off the list, on an opaque card so nothing under it
/// shows through.
pub const DRAG_IMAGE_OPACITY: f32 = 0.85;

impl Render for DraggedChat {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let count = self.chat_ids.len();
        // GPUI draws the drag view at the pointer less `grab`: padding by
        // `grab` puts its corner on the pointer, and the offset beyond it.
        let (dx, dy) = DRAG_IMAGE_OFFSET;
        // The row itself, lifted: its glyph and title at a row's height and
        // radius, on the opaque menu surface with a soft shadow (the rows
        // beneath never show through it), the content at 85%; and how many
        // chats move when there are several.
        div()
            .debug_selector(|| "drag-image".into())
            .pl(self.grab.x + px(dx))
            .pt(self.grab.y + px(dy))
            .child(
                div()
                    .relative()
                    .pt(px(6.))
                    .pr(px(8.))
                    .child(
                        div()
                            // A sidebar row's width (the list's 10 pt
                            // margins taken off).
                            .w(px(crate::views::main_window::SidebarWidth::of(cx) - 20.))
                            .h(px(m.row_height))
                            .px(px(ROW_CONTENT_INSET))
                            .flex()
                            .items_center()
                            .gap(px(7.))
                            .rounded(t.row_radius())
                            .bg(r.overlay)
                            .border_1()
                            .border_color(r.border_strong)
                            .shadow(conduit_components::views::kit::overlay_shadow(&t))
                            // Whole over the list's faded ends.
                            .relative()
                            .child(conduit_components::views::overlays::overlay_marker())
                            .child(
                                div()
                                    .flex()
                                    .flex_1()
                                    .min_w_0()
                                    .items_center()
                                    .gap(px(7.))
                                    .opacity(DRAG_IMAGE_OPACITY)
                                    .child(icon(IconName::MessageSquare, 14., r.text_subtle))
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_w_0()
                                            .truncate()
                                            .text_size(px(m.control))
                                            .text_color(r.text)
                                            .child(self.title.clone()),
                                    ),
                            ),
                    )
                    .when(count > 1, |d| {
                        d.child(
                            div()
                                .absolute()
                                .top_0()
                                .right_0()
                                .min_w(px(18.))
                                .h(px(18.))
                                .px(px(5.))
                                .rounded_full()
                                .bg(r.primary)
                                .flex()
                                .items_center()
                                .justify_center()
                                .text_size(px(11.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(r.primary_foreground)
                                .child(SharedString::from(count.to_string())),
                        )
                    }),
            )
    }
}

/// What the flat rows were built from.
#[derive(Clone, Debug, PartialEq)]
struct RowsKey {
    /// The history the list shows (with Hermes beside the account).
    history: Option<History>,
    revision: u64,
    /// The other areas' lists.
    areas_revision: u64,
    /// Hermes's bots and rooms.
    hermes_rooms: u64,
    /// Hermes's connections and jobs (the switcher and jobs rows).
    hermes_admin: u64,
    /// Bumped when a section opens or closes, or shows all.
    sections: u64,
    /// The areas the list holds.
    areas: Vec<Area>,
    row_height: f32,
    today: NaiveDate,
    /// The sidebar has a server to sync (the empty hint differs).
    has_account: bool,
    /// A folder being made, and where (`Some(None)`: the top level).
    new_folder: Option<Option<String>>,
    /// The destination rows at the list's top.
    top: Vec<TopRow>,
}

/// A note opened before the notes were listed, waiting to be revealed.
#[derive(Clone, Debug, PartialEq)]
struct PendingNote {
    /// The account it was opened in.
    account: Option<String>,
    id: String,
    /// The cursor as the opening left it: a keystroke since wins.
    cursor: Option<KeyRow>,
}

/// What an inline name field edits.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NameTarget {
    Chat(String),
    Folder(String),
    /// A Hermes session, by its session id.
    HermesSession(String),
    /// A folder not made yet, in `parent` (`None`: the top level): Return
    /// (or leaving the field) makes it, Esc drops it.
    NewFolder {
        parent: Option<String>,
    },
}

/// An inline rename (or a new folder's name) in progress.
struct Rename {
    target: NameTarget,
    /// The name it started with.
    original: String,
    input: Entity<InputState>,
    /// Where focus was before the field took it, and goes back to.
    restore: Option<gpui_kit::FocusHandle>,
    _subscription: Subscription,
}

/// What the Terminal row and its page can do now: open a server, or say
/// the servers are being read, could not be read, or none opens outside a
/// chat.
pub fn terminal_state(stores: &Stores, cx: &App) -> TerminalRow {
    let areas = stores.areas.read(cx);
    terminal_row(
        areas.terminals.as_deref(),
        areas.failed.contains(&Area::Terminal),
        stores.sections.read(cx).last_terminal(),
    )
}

/// The workspace section the Workspace row opens, once the sections the
/// account may manage are known.
pub fn workspace_shown(stores: &Stores, cx: &App) -> Option<WorkspaceSection> {
    let allowed = workspace_sections(&stores.session.read(cx).capabilities());
    let remembered = stores
        .sections
        .read(cx)
        .last_workspace()
        .and_then(WorkspaceSection::from_id);
    workspace_target(remembered, &allowed)
}

/// An area's name, as its heading, the Go menu and its pane say it.
pub fn area_label(area: Area, l: &L10n) -> String {
    match area {
        Area::Chats => l.sidebar_chats_tab(),
        Area::Hermes => l.sidebar_hermes_tab(),
        Area::Notes => l.sidebar_notes_tab(),
        Area::Terminal => l.sidebar_terminal_tab(),
        Area::Channels => l.sidebar_channels_tab(),
        Area::Workspace => l.workspace_title(),
        Area::Calendar => l.calendar_title(),
        Area::Automations => l.scheduled_tasks_title(),
    }
}

/// A top row's name, as Go names it too.
pub fn top_label(row: TopRow, l: &L10n) -> String {
    match (row, row.area()) {
        (TopRow::HermesCapabilities, _) => l.hermes_capabilities_title(),
        (TopRow::HermesJobs, _) => l.hermes_scheduled_agents_title(),
        (TopRow::HermesHidden, _) => l.hermes_hidden_chats_title(),
        (_, Some(area)) => area_label(area, l),
        (_, None) => String::new(),
    }
}

/// A top row's glyph.
pub fn top_icon(row: TopRow) -> IconName {
    match row {
        TopRow::Notes => IconName::FileText,
        TopRow::Workspace => IconName::LayoutGrid,
        TopRow::Calendar => IconName::Calendar,
        TopRow::ScheduledTasks => IconName::CalendarClock,
        TopRow::Terminal => IconName::SquareTerminal,
        TopRow::Channels => IconName::Hash,
        TopRow::HermesCapabilities => item_icon(&AreaItem::HermesCapabilities),
        TopRow::HermesJobs => item_icon(&AreaItem::HermesJobs),
        TopRow::HermesHidden => item_icon(&AreaItem::HermesHidden),
    }
}

/// A workspace section's name.
pub fn workspace_label(section: WorkspaceSection, l: &L10n) -> String {
    match section {
        WorkspaceSection::Models => l.workspace_models(),
        WorkspaceSection::Knowledge => l.workspace_knowledge(),
        WorkspaceSection::Prompts => l.workspace_prompts(),
        WorkspaceSection::Tools => l.workspace_tools(),
        WorkspaceSection::Skills => l.workspace_skills(),
    }
}

/// An area item's glyph, as the phone draws its tab or section.
pub fn item_icon(item: &AreaItem) -> IconName {
    match item {
        AreaItem::AllNotes => IconName::NotebookPen,
        AreaItem::Note(_) => IconName::FileText,
        AreaItem::Channel(_) => IconName::Hash,
        AreaItem::HermesSession(_) => IconName::Sparkles,
        AreaItem::HermesHidden => IconName::EyeOff,
        AreaItem::HermesBot(_) => IconName::Bot,
        AreaItem::HermesRoom(_) => IconName::Users,
        AreaItem::HermesJobs => IconName::CalendarClock,
        AreaItem::HermesCapabilities => IconName::Blocks,
        AreaItem::WorkspaceSections => IconName::LayoutGrid,
        AreaItem::Workspace(WorkspaceSection::Models) => IconName::Network,
        AreaItem::Workspace(WorkspaceSection::Knowledge) => IconName::LibraryBig,
        AreaItem::Workspace(WorkspaceSection::Prompts) => IconName::TextQuote,
        AreaItem::Workspace(WorkspaceSection::Tools) => IconName::Wrench,
        AreaItem::Workspace(WorkspaceSection::Skills) => IconName::WandSparkles,
        AreaItem::Terminal(_) | AreaItem::TerminalServers => IconName::SquareTerminal,
        AreaItem::Calendar => IconName::Calendar,
        AreaItem::Automations => IconName::CalendarClock,
    }
}

/// An area item's name: its own, or what the account's lists call it, or
/// "Untitled" (a note or session with none, or one not listed yet).
pub fn item_title(item: &AreaItem, listed: Option<&str>, l: &L10n) -> String {
    let named = listed.map(str::trim).filter(|t| !t.is_empty());
    match item {
        AreaItem::Workspace(section) => workspace_label(*section, l),
        AreaItem::WorkspaceSections => l.workspace_title(),
        AreaItem::TerminalServers => l.sidebar_terminal_tab(),
        AreaItem::Calendar => l.desktop_calendar_upcoming(),
        AreaItem::Automations => l.desktop_scheduled_tasks_all(),
        AreaItem::HermesHidden => l.hermes_hidden_chats_title(),
        AreaItem::AllNotes => l.desktop_all_notes(),
        AreaItem::HermesJobs => l.hermes_scheduled_agents_title(),
        AreaItem::HermesCapabilities => l.hermes_capabilities_title(),
        AreaItem::HermesSession(_) => named
            .map(String::from)
            .unwrap_or_else(|| l.hermes_session_untitled()),
        AreaItem::Note(_)
        | AreaItem::Channel(_)
        | AreaItem::Terminal(_)
        | AreaItem::HermesBot(_)
        | AreaItem::HermesRoom(_) => named.map(String::from).unwrap_or_else(|| l.untitled()),
    }
}

/// The scope the sidebar's sections are kept under: the Open WebUI account
/// by id, or the setup in use (Direct, Hermes, the demo).
pub fn sections_scope(stores: &Stores, cx: &App) -> String {
    let accounts = stores.accounts.read(cx);
    if accounts.libre_chat_in_charge()
        && let Some(account) = accounts.libre_chat_active()
    {
        return format!("account:{}", account.id);
    }
    if let Some(account) = accounts.active() {
        return format!("account:{}", account.id);
    }
    match stores.session.read(cx).backend(cx) {
        Some(session::Backend::Direct) => "direct".into(),
        Some(session::Backend::Hermes) => "hermes".into(),
        Some(session::Backend::Demo) => "demo".into(),
        Some(session::Backend::OpenWebUi | session::Backend::LibreChat) | None => "none".into(),
    }
}

/// A chat's title, or "New Chat" for one still untitled.
fn display_title(title: &str, l10n: &L10n) -> SharedString {
    if title.trim().is_empty() {
        l10n.new_chat().into()
    } else {
        title.to_string().into()
    }
}

/// A folder name not yet taken beside `siblings`: `base`, else `base 2`,
/// `base 3`… (as Finder numbers "untitled folder 2").
pub fn unused_folder_name<'a>(
    base: &str,
    siblings: impl Iterator<Item = &'a str> + Clone,
) -> String {
    let taken = |name: &str| {
        siblings
            .clone()
            .any(|s| s.to_lowercase() == name.to_lowercase())
    };
    if !taken(base) {
        return base.to_string();
    }
    (2..)
        .map(|n| format!("{base} {n}"))
        .find(|name| !taken(name))
        .unwrap_or_else(|| base.to_string())
}

/// The footer's sync state.
pub fn sync_state(store: &ChatListStore, l: &L10n) -> SyncState {
    match &store.sync {
        Some(s) if !s.online => SyncState::Offline {
            detail: l.desktop_sync_offline().into(),
        },
        Some(s) if s.running => SyncState::Syncing {
            detail: match s.progress {
                Some(p) => l.desktop_syncing_percent((p * 100.).round() as i64),
                None => l.desktop_syncing(),
            }
            .into(),
        },
        Some(s) if s.last_error.is_some() => SyncState::Offline {
            detail: l.desktop_sync_failed().into(),
        },
        _ => SyncState::Synced {
            detail: l.desktop_synced().into(),
        },
    }
}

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

/// What the footer's row is, for its tooltip and VoiceOver's description,
/// where it is not the account's: with Hermes alone, the connection
/// switcher. `None`: the account's (the frame's own word).
pub fn footer_role(stores: &Stores, cx: &App) -> Option<String> {
    (crate::views::account_menu::setup(stores, cx) == crate::views::account_menu::MenuSetup::Hermes)
        .then(|| cx.l10n().hermes_connections_section_title())
}

/// What the account button at the sidebar's top shows: an account's
/// initials (Open WebUI, LibreChat); with Hermes alone, the connection's
/// first letter on a plate; the app's mark where there is no account
/// (Direct alone, Demo Mode, nothing set up yet).
pub fn account_badge(stores: &Stores, cx: &App) -> AccountBadge {
    badge_for(
        crate::views::account_menu::setup(stores, cx),
        &footer_account(stores, cx),
    )
}

/// [`account_badge`] for `setup`, the account button standing for
/// `account`.
pub fn badge_for(setup: crate::views::account_menu::MenuSetup, account: &Account) -> AccountBadge {
    use crate::views::account_menu::MenuSetup;
    match setup {
        MenuSetup::OpenWebUi | MenuSetup::LibreChat => {
            let initials = account.initials();
            if initials.is_empty() {
                AccountBadge::App
            } else {
                AccountBadge::Initials(initials.into())
            }
        }
        // The connection's first letter (never an address's digit), else
        // Hermes's glyph.
        MenuSetup::Hermes => match account.name.chars().find(|c| c.is_alphabetic()) {
            Some(c) => AccountBadge::Plate(c.to_uppercase().collect::<String>().into()),
            None => AccountBadge::Glyph,
        },
        MenuSetup::Direct | MenuSetup::Other => AccountBadge::App,
    }
}

/// The account the sidebar's account button stands for.
pub fn footer_account(stores: &Stores, cx: &App) -> Account {
    let l10n = cx.l10n().clone();
    let session = stores.session.read(cx);
    let accounts = stores.accounts.read(cx);
    if accounts.libre_chat_in_charge()
        && let Some(active) = accounts.libre_chat_active()
    {
        return crate::views::accounts::libre_chat_account_row(active, cx);
    }
    if let Some(active) = accounts.active() {
        return account_row(active, cx);
    }
    let (name, backend, server) = match session.backend(cx) {
        Some(session::Backend::Direct) => {
            let first = session
                .direct
                .as_ref()
                .and_then(|d| d.connections.iter().find(|c| c.enabled));
            (
                first
                    .map(|c| c.name.clone())
                    .unwrap_or_else(|| l10n.direct_connections_title()),
                Backend::Direct,
                first
                    .map(|c| privacy::host(&host_of(&c.base_url), cx))
                    .unwrap_or_default(),
            )
        }
        // Hermes alone: the row is the connection switcher, named for the
        // connection in use (before the saved connections are read, as
        // before: Hermes Agent over the host).
        Some(session::Backend::Hermes) => match stores.hermes_admin.read(cx).active() {
            Some(active) => (
                active.name.clone(),
                Backend::Hermes,
                privacy::host(&host_of(&active.base_url), cx),
            ),
            None => (
                l10n.desktop_hermes_agent(),
                Backend::Hermes,
                session
                    .hermes
                    .as_ref()
                    .map(|h| privacy::host(&host_of(&h.base_url), cx))
                    .unwrap_or_default(),
            ),
        },
        Some(session::Backend::Demo) => {
            (l10n.demo_mode_active(), Backend::OpenWebUi, String::new())
        }
        _ => ("Conduit".into(), Backend::OpenWebUi, String::new()),
    };
    Account {
        id: "app".into(),
        name: name.into(),
        email: SharedString::default(),
        server: server.into(),
        backend,
        active: true,
        needs_sign_in: false,
    }
}

/// The share link for `share_id` on the active account's server.
pub fn share_url(server: &str, share_id: &str) -> String {
    format!("{}/s/{share_id}", server.trim_end_matches('/'))
}

/// What a command does to the chosen chats ([`SidebarView::on_selection`]).
#[derive(Clone, Debug, PartialEq)]
pub enum OnSelection {
    Bulk(BulkChatAction, Option<String>),
    Nothing,
}

/// The action `command` takes on all of the chosen chats, and its folder:
/// Archive, Move to, Remove from Folder and Delete…. `None` for a command
/// for one chat, which chosen chats leave undone (and the Chat menu greys).
pub fn bulk_action(command: &ChatCommand) -> Option<(BulkChatAction, Option<String>)> {
    match command {
        ChatCommand::Archive => Some((BulkChatAction::Archive, None)),
        ChatCommand::Delete => Some((BulkChatAction::Delete, None)),
        ChatCommand::MoveTo(f) => Some((BulkChatAction::Move, Some(f.clone()))),
        ChatCommand::RemoveFromFolder => Some((BulkChatAction::Move, None)),
        _ => None,
    }
}

pub struct SidebarView {
    pub stores: Stores,
    /// The search field.
    pub search: Entity<InputState>,
    rows: Rc<Vec<SidebarItem>>,
    /// Where each row sits in the folder tree (its guide lines).
    places: Rc<Vec<Option<TreePlace>>>,
    sizes: Rc<Vec<Size<Pixels>>>,
    key: Option<RowsKey>,
    scroll: VirtualListScrollHandle,
    /// The row under the pointer (a chat or folder id).
    hovered: Option<String>,
    /// The chat a context menu was opened for.
    context_target: Option<String>,
    /// The rows are under area headings (more than one area shows).
    areas_shown: bool,
    /// An area item to scroll to once the rows hold it.
    pending_reveal_item: Option<AreaItem>,
    /// It is a Hermes session opened before the list held it: its section
    /// opens once, when it arrives.
    pending_reveal_section: bool,
    /// A note opened before the notes were listed (a link), and the account
    /// it was opened in: revealed once the list says it is pinned.
    pending_note_reveal: Option<PendingNote>,
    renaming: Option<Rename>,
    /// The chosen chats (two or more, or any number with checkboxes).
    pub selecting: Option<BTreeSet<String>>,
    /// The active account the selection belongs to.
    account: Option<String>,
    /// The chosen chats show checkboxes ("Select Chats…"), rather than
    /// being drawn as selected rows (⌘- and ⇧-click).
    checkboxes: bool,
    /// Where a ⇧-click or ⇧-arrow range starts (else the open chat).
    anchor: Option<String>,
    /// A chat to scroll to once the rows hold it.
    pending_reveal: Option<String>,
    /// The archived chats' window last asked of the daemon, for the chat
    /// list it was asked for ([`ChatListStore::account`]), until the list
    /// shows it: the Chats section's filter follows it
    /// ([`Self::follow_chats_shown`]).
    archived_asked: Option<(u64, bool)>,
    /// A folder just made, to scroll to once the rows hold it.
    pending_reveal_folder: Option<String>,
    /// The new-folder row, to scroll to once the rows hold it.
    pending_new_folder: bool,
    /// The list as a keyboard stop (a source list: Tab reaches it, arrows
    /// move in it).
    pub list_focus: FocusHandle,
    /// The search field is open under the top row (the search button,
    /// Edit › Find, or a query typed into it).
    search_open: bool,
    /// Where the keyboard was when the search field opened: Esc in an
    /// empty field closes it and gives the keyboard back there.
    search_restore: Option<FocusHandle>,
    /// The sidebar's top row, not a Tab stop: Previous Area from the list
    /// or the search field moves on from before it, out of the sidebar.
    pub head_focus: FocusHandle,
    /// The row the keyboard stands on while the list has focus: the
    /// list's selection then (a folder too, without opening it).
    cursor: Option<KeyRow>,
    /// The history chosen last in this window (a switch, or what was
    /// opened), with Hermes beside the account ([`shown_history`]).
    history: Option<History>,
    /// Each history's place while the other shows: how far the list was
    /// scrolled, and the keyboard's row.
    history_places: Vec<(History, f32, Option<KeyRow>)>,
    /// A place to scroll back to once the rows of the history just shown
    /// are laid out.
    pending_offset: Option<f32>,
    /// The history just shown kept no keyboard row: one is chosen once its
    /// rows are built, while the list has the keyboard.
    place_cursor: bool,
    /// Whether the Hermes connection answers, as its latest finished read
    /// said (status or conversations), and the reads seen so far.
    hermes_reach: (Option<bool>, u64, u64),
    /// The connection [`Self::hermes_reach`] was read for.
    hermes_reach_for: Option<String>,
    /// The list had focus when it was last drawn (its selection is drawn
    /// darker, and is the cursor's row).
    list_focused: bool,
    /// [`Self::selection`] as of this frame (worked out once per render).
    selected_row: Option<KeyRow>,
    /// The folder a dragged chat would drop into (outlined).
    drop_target: Option<String>,
    /// A closed folder held under a drag, which springs open after
    /// [`SPRING_LOAD_DELAY`] (Finder's spring-loaded folders).
    spring: Option<(String, Task<()>)>,
    /// Time spent building rows since the last [`Self::take_work`] (the
    /// perf fixture reads it).
    work: std::cell::Cell<Duration>,
    /// Set while a press of the Esc key is being dispatched. Stop
    /// Generating is a field's Esc only then: chosen from the Chat menu
    /// (or from another key bound to it) it stops the reply.
    esc_key: Rc<std::cell::Cell<bool>>,
    /// The list's faded ends on the translucent sidebar (a mask on the
    /// window's content), made once the window is known.
    #[cfg(target_os = "macos")]
    edges: Rc<RefCell<Option<ListEdges>>>,
    _ticker: Task<()>,
    _subscriptions: Vec<Subscription>,
}

impl SidebarView {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let placeholder = cx.l10n().desktop_search();
        // Esc is handled here (`escape_search`): it clears the field, then
        // leaves it, as NSSearchField's.
        let search = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        let list_focus = cx.focus_handle().tab_stop(true);
        let esc_key = Rc::new(std::cell::Cell::new(false));
        let esc_seen = cx.intercept_keystrokes({
            let esc_key = esc_key.clone();
            move |ev, _, cx| {
                if ev.keystroke.key == "escape" {
                    esc_key.set(true);
                    // Until this key's dispatch is over.
                    let esc_key = esc_key.clone();
                    cx.defer(move |_| esc_key.set(false));
                }
            }
        });
        let subscriptions = vec![
            esc_seen,
            // Coming into the list (Tab, Previous Area): the list scrolled
            // to the cursor's row, or the row the keyboard is on goes
            // undrawn (and unheard).
            cx.on_focus(&list_focus, window, |this, _, cx| {
                if let Some(ix) = this.cursor.as_ref().and_then(|c| index_of(&this.rows, c)) {
                    this.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
                    cx.notify();
                }
            }),
            cx.observe(&stores.chat_list, |_, _, cx| cx.notify()),
            cx.observe(&stores.navigation, |_, _, cx| cx.notify()),
            cx.observe(&stores.areas, |this, _, cx| {
                this.resume_note_reveal(cx);
                this.follow_hermes_reads(cx);
                cx.notify()
            }),
            cx.observe(&stores.hermes_rooms, |_, _, cx| cx.notify()),
            // A paused LibreChat reply's row is marked while its card waits.
            cx.observe(&stores.ui_requests, |_, _, cx| cx.notify()),
            cx.observe(&stores.hermes_admin, |this, _, cx| {
                this.ask_hermes_status(cx);
                this.follow_hermes_reads(cx);
                cx.notify()
            }),
            cx.observe(&stores.sections, |_, _, cx| cx.notify()),
            // Each account keeps its own sections.
            cx.observe(&stores.session, |this, _, cx| {
                this.sync_scope(cx);
                // Hermes alone may come after its connections were read.
                this.ask_hermes_status(cx);
                cx.notify()
            }),
            cx.observe(&stores.accounts, |this, accounts, cx| {
                this.sync_scope(cx);
                // Another account: nothing chosen carries over.
                let active = accounts.read(cx).scope_key();
                if active != this.account {
                    this.account = active;
                    this.selecting = None;
                    this.checkboxes = false;
                    this.anchor = None;
                    this.cursor = None;
                    // The history shown is the new account's own.
                    this.history = None;
                    this.history_places.clear();
                    this.pending_offset = None;
                    // A name being typed is the last account's: dropped
                    // unsaved, with the field that would save it.
                    this.renaming = None;
                    this.pending_note_reveal = None;
                }
                cx.notify()
            }),
            cx.subscribe_in(&search, window, |this, input, e: &InputEvent, _, cx| {
                if let InputEvent::Change = e {
                    let q = input.read(cx).value().to_string();
                    this.stores.chat_list.update(cx, |c, cx| c.set_query(q, cx));
                }
            }),
            cx.subscribe(&stores.navigation, |this, _, e: &NavigationEvent, cx| {
                // The selection follows a chat opened anywhere (the palette,
                // a new chat): the keyboard starts from there.
                let NavigationEvent::Changed(selection) = e;
                // What was opened shows in its own history's list.
                if let Some(history) = History::of_selection(selection)
                    && this.shown_history(cx).is_some()
                {
                    this.show_history(history, cx);
                }
                let top = this.listed_top(cx);
                this.cursor = row_of_selection(selection, &top, &|item| this.has_row(item, cx));
                // The Workspace and Terminal rows open what was open last.
                match selection {
                    Selection::Area(AreaItem::Workspace(section)) => {
                        let id = section.id();
                        this.stores
                            .sections
                            .update(cx, |s, cx| s.set_last_workspace(id, cx));
                    }
                    Selection::Area(AreaItem::Terminal(server)) => {
                        let server = server.clone();
                        this.stores
                            .sections
                            .update(cx, |s, cx| s.set_last_terminal(&server, cx));
                    }
                    _ => {}
                }
                // Only the newest selection is revealed once its list loads.
                this.pending_reveal = None;
                this.pending_reveal_item = None;
                this.pending_reveal_section = false;
                match selection {
                    Selection::Chat(id) => this.reveal(id.clone(), cx),
                    Selection::Area(item) => {
                        // A Hermes session opened anyhow (its row, Return, a
                        // search hit, the palette) is read again here.
                        if let AreaItem::HermesSession(id) = item {
                            this.stores
                                .areas
                                .update(cx, |a, _| a.hermes_marked_unread_here(id, false));
                        }
                        // Chosen chats are no selection for a note or channel.
                        this.end_selection(cx);
                        this.reveal_item(item.clone(), cx)
                    }
                    Selection::New { .. } => {}
                }
            }),
            cx.subscribe(&stores.chat_list, |this, _, e: &ChatListEvent, cx| {
                this.toast_failure(e, cx)
            }),
            // The chat or item on screen asked to open again (the palette,
            // a link): no navigation follows, but its history's list shows,
            // its row selected and in sight.
            cx.subscribe(
                &stores.navigation,
                |this, _, e: &crate::stores::navigation::OpenRequested, cx| {
                    if !e.already_open {
                        return;
                    }
                    let Some(history) = History::of_selection(&e.selection) else {
                        return;
                    };
                    if this.shown_history(cx).is_none_or(|h| h == history) {
                        return;
                    }
                    this.show_history(history, cx);
                    let top = this.listed_top(cx);
                    this.cursor =
                        row_of_selection(&e.selection, &top, &|item| this.has_row(item, cx));
                    match &e.selection {
                        Selection::Chat(id) => this.reveal(id.clone(), cx),
                        Selection::Area(item) => this.reveal_item(item.clone(), cx),
                        Selection::New { .. } => {}
                    }
                },
            ),
        ];
        // Relative times move on; a new day regroups the list.
        let ticker = cx.spawn(async move |this: WeakEntity<Self>, cx| {
            loop {
                cx.background_executor()
                    .timer(Duration::from_secs(60))
                    .await;
                if this.update(cx, |_, cx| cx.notify()).is_err() {
                    break;
                }
            }
        });
        // The sections are this account's before the first event can ask
        // them to remember anything.
        let scope = sections_scope(&stores, cx);
        stores.sections.update(cx, |s, cx| s.set_scope(scope, cx));
        let account = stores.accounts.read(cx).scope_key();
        Self {
            stores,
            search,
            rows: Rc::new(vec![]),
            places: Rc::new(vec![]),
            sizes: Rc::new(vec![]),
            key: None,
            scroll: VirtualListScrollHandle::new(),
            hovered: None,
            context_target: None,
            areas_shown: false,
            pending_reveal_item: None,
            pending_reveal_section: false,
            pending_note_reveal: None,
            renaming: None,
            selecting: None,
            account,
            checkboxes: false,
            anchor: None,
            pending_reveal: None,
            archived_asked: None,
            pending_reveal_folder: None,
            pending_new_folder: false,
            list_focus,
            search_open: false,
            search_restore: None,
            head_focus: cx.focus_handle(),
            cursor: None,
            history: None,
            history_places: vec![],
            pending_offset: None,
            place_cursor: false,
            hermes_reach: (None, 0, 0),
            hermes_reach_for: None,
            list_focused: false,
            selected_row: None,
            drop_target: None,
            spring: None,
            work: Default::default(),
            #[cfg(target_os = "macos")]
            edges: Rc::default(),
            _ticker: ticker,
            esc_key,
            _subscriptions: subscriptions,
        }
    }

    /// The flat rows as last drawn (tests and the E2E read them).
    pub fn rows(&self) -> &[SidebarItem] {
        &self.rows
    }

    /// Draws `chat_id` as hovered, or nothing (the fixture's AccessKit pass:
    /// hover actions exist only while hovered).
    pub fn hover(&mut self, chat_id: Option<&str>, cx: &mut Context<Self>) {
        self.hovered = chat_id.map(String::from);
        cx.notify();
    }

    /// Time spent rendering since the last call.
    pub fn take_work(&self) -> Duration {
        self.work.take()
    }

    /// The list's scroll handle (the perf pass scrolls it).
    pub fn scroll_handle(&self) -> &VirtualListScrollHandle {
        &self.scroll
    }

    fn bulk_supported(&self, cx: &App) -> bool {
        self.stores.session.read(cx).capabilities().bulk_selection
    }

    fn has_server(&self, cx: &App) -> bool {
        self.stores.accounts.read(cx).active().is_some()
    }

    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    fn toast_failure(&mut self, e: &ChatListEvent, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let retry = match e {
            ChatListEvent::Failed { retry, .. } => retry.clone(),
            ChatListEvent::PartlyFailed { .. } => None,
        };
        let text = match e {
            ChatListEvent::Failed {
                action: ChatAction::Share,
                ..
            } => l.desktop_share_failed(),
            // A fixed sentence; the reason goes to the log.
            ChatListEvent::Failed { action, error, .. } => {
                log::warn!("chat change {action:?} failed: {error}");
                l.desktop_chat_change_failed()
            }
            ChatListEvent::PartlyFailed { failed, .. } => {
                l.desktop_bulk_partly_failed(failed.len() as i64)
            }
        };
        self.stores.toasts.update(cx, |t, cx| {
            t.show_with_retry(NoticeLevel::Error, text, retry, cx)
        });
    }

    // Rows.

    /// The areas the sidebar shows now: those the account's capabilities
    /// allow, once the main frame is up.
    pub fn areas(&self, cx: &App) -> Vec<Area> {
        let session = self.stores.session.read(cx);
        if session.route(cx) != session::Route::Main {
            return vec![Area::Chats];
        }
        visible_areas(&session.capabilities())
    }

    /// The destination rows the list leads with now: none while it shows
    /// a search's hits; Channels only on the account's side (its channels
    /// are the account's), not Hermes's.
    pub fn listed_top(&self, cx: &App) -> Vec<TopRow> {
        if self.stores.chat_list.read(cx).is_searching() {
            return vec![];
        }
        let hermes_side = self.shown_history(cx) == Some(History::Hermes);
        self.top(cx)
            .into_iter()
            .filter(|row| !(hermes_side && *row == TopRow::Channels))
            .collect()
    }

    /// The destination rows the account may use.
    pub fn top(&self, cx: &App) -> Vec<TopRow> {
        top_rows(
            &self.areas(cx),
            hermes_jobs_shown(self.stores.hermes_admin.read(cx)),
            self.shown_history(cx) == Some(History::Hermes),
        )
    }

    /// What top row `row` opens: its pane's item (`None` for Channels,
    /// which opens and closes its list instead). A destination always has
    /// one: Terminal's page and the workspace say what they are waiting for
    /// when there is nothing to show yet.
    pub fn top_item(&self, row: TopRow, cx: &App) -> Option<AreaItem> {
        match row {
            TopRow::Channels => None,
            TopRow::Notes => Some(AreaItem::AllNotes),
            TopRow::Calendar => Some(AreaItem::Calendar),
            TopRow::ScheduledTasks => Some(AreaItem::Automations),
            TopRow::Workspace => Some(
                workspace_shown(&self.stores, cx)
                    .map(AreaItem::Workspace)
                    .unwrap_or(AreaItem::WorkspaceSections),
            ),
            TopRow::Terminal => Some(match terminal_state(&self.stores, cx) {
                TerminalRow::Opens(id) => AreaItem::Terminal(id),
                _ => AreaItem::TerminalServers,
            }),
            TopRow::HermesCapabilities => Some(AreaItem::HermesCapabilities),
            TopRow::HermesJobs => Some(AreaItem::HermesJobs),
            TopRow::HermesHidden => Some(AreaItem::HermesHidden),
        }
    }

    /// A destination row's click or Return: its pane opens; Channels opens
    /// or closes its list, as a folder does.
    pub fn activate_top(&mut self, row: TopRow, window: &mut Window, cx: &mut Context<Self>) {
        self.end_search(window, cx);
        if row == TopRow::Channels {
            self.toggle_area(Area::Channels, cx);
            return;
        }
        self.open_top(row, cx);
    }

    /// Opens destination `row`'s pane.
    fn open_top(&mut self, row: TopRow, cx: &mut Context<Self>) {
        if let Some(item) = self.top_item(row, cx) {
            self.open_hermes_item(item, cx);
        }
    }

    /// Go › a destination (⌘1…): its pane opened, the keyboard on its
    /// row.
    pub fn go_to_top(&mut self, row: TopRow, window: &mut Window, cx: &mut Context<Self>) {
        self.end_search(window, cx);
        // Each side leads with its own rows: the row's side shows first.
        if self.shown_history(cx).is_some() {
            self.show_history(row.history(), cx);
        }
        // Go › Channels: its list open under it.
        if row == TopRow::Channels {
            self.stores
                .sections
                .update(cx, |s, cx| s.set_collapsed(Area::Channels.id(), false, cx));
        }
        self.open_top(row, cx);
        self.list_focus.focus(window, cx);
        self.cursor = Some(KeyRow::Top(row));
        self.rebuild_if_needed(cx);
        if let Some(ix) = index_of(&self.rows, &KeyRow::Top(row)) {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
        }
        cx.notify();
    }

    /// Which chats the account's Chats section shows (its heading's menu).
    pub fn chats_shown(&self, cx: &App) -> ChatsShown {
        self.stores.sections.read(cx).chats_shown()
    }

    /// Shows `shown` in the account's Chats section, kept for the account.
    pub fn set_chats_shown(&mut self, shown: ChatsShown, cx: &mut Context<Self>) {
        // Another choice: no chat stays chosen that it may hide, as
        // flipping the history side ends a selection.
        if self.chats_shown(cx) != shown {
            self.end_selection(cx);
        }
        self.stores
            .sections
            .update(cx, |s, cx| s.set_chats_shown(shown, cx));
        self.follow_chats_shown(cx);
        cx.notify();
    }

    /// Has the daemon read the archived chats in, or leave them out, as
    /// the Chats section's filter needs: once per list and choice until the
    /// list shows it (a refused one says so, with Try Again).
    fn follow_chats_shown(&mut self, cx: &mut Context<Self>) {
        let want = self.stores.sections.read(cx).chats_shown().archived();
        let store = self.stores.chat_list.read(cx);
        let account = store.account();
        let Some(visible) = store.list.as_ref().map(|l| l.archived_visible) else {
            return;
        };
        if visible == want {
            self.archived_asked = None;
            return;
        }
        let asked = Some((account, want));
        if self.archived_asked == asked {
            return;
        }
        self.archived_asked = asked;
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.set_archived_visible(want, cx));
        task.detach();
    }

    /// The Chats heading's menu, in its order: which chats show; Select
    /// Chats….
    pub fn chats_menu_items(&self, cx: &App) -> Vec<ChatsMenuItem> {
        let shown = self.chats_shown(cx);
        let mut items: Vec<ChatsMenuItem> = ChatsShown::ALL
            .into_iter()
            .map(|c| ChatsMenuItem::Shown(c, c == shown))
            .collect();
        // Mark All as Read wherever the account keeps read state (on-device
        // chats too); Select Chats… only where chats can be chosen
        // together, as each chat's menu has it.
        let mark = self
            .stores
            .chat_list
            .read(cx)
            .offers_mark_all_read(self.mark_all_reads_on_device(cx));
        let select = self.bulk_supported(cx);
        if mark || select {
            items.push(ChatsMenuItem::Separator);
        }
        if mark {
            items.push(ChatsMenuItem::MarkAllRead);
        }
        if select {
            items.push(ChatsMenuItem::SelectChats);
        }
        items
    }

    /// The Chats heading's menu, at `position`.
    fn chats_menu(&self, position: Point<Pixels>, window: &mut Window, cx: &mut App) {
        let l = cx.l10n().clone();
        let mut menu = NativeMenu::new();
        for item in self.chats_menu_items(cx) {
            menu = match item {
                ChatsMenuItem::Shown(shown, on) => {
                    let label = match shown {
                        ChatsShown::Active => l.desktop_chats_show_active(),
                        ChatsShown::Archived => l.desktop_chats_show_archived(),
                        ChatsShown::All => l.desktop_chats_show_all(),
                    };
                    menu.menu_with_check(label, on, Box::new(ShowChats { shown }))
                }
                ChatsMenuItem::Separator => menu.separator(),
                ChatsMenuItem::MarkAllRead => {
                    menu.menu(l.desktop_mark_all_read(), Box::new(MarkAllChatsRead))
                }
                ChatsMenuItem::SelectChats => {
                    menu.menu(l.desktop_select_chats(), Box::new(SelectChats))
                }
            };
        }
        menu.show(position, window, cx);
    }

    /// Mark All as Read: the account's active chats read.
    pub fn mark_all_chats_read(&mut self, cx: &mut Context<Self>) {
        let on_device = self.mark_all_reads_on_device(cx);
        self.stores
            .chat_list
            .update(cx, |c, cx| c.mark_all_read(on_device, cx));
    }

    /// Whether Mark All as Read reads the chats kept on this device: only
    /// with no account in charge (an Open WebUI or LibreChat account's
    /// command reads that account's chats alone).
    fn mark_all_reads_on_device(&self, cx: &App) -> bool {
        !matches!(
            self.stores.session.read(cx).backend(cx),
            Some(session::Backend::OpenWebUi | session::Backend::LibreChat)
        )
    }

    /// Select Chats… from the Chats heading: what Chat › Select Chats…
    /// does, the open chat chosen when it has a row; with none open, the
    /// checkboxes with nothing chosen.
    pub fn select_chats(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.bulk_supported(cx) {
            return;
        }
        // Another person's chat (a shared folder's) is never chosen: the
        // checkboxes, with nothing chosen, as with no chat open.
        let open = self
            .stores
            .navigation
            .read(cx)
            .selected_chat()
            .map(str::to_string)
            .filter(|id| !self.is_read_only(id, cx));
        // The checkboxes are on the rows: Chats opens, also when the open
        // chat's own row is in a folder.
        self.stores
            .sections
            .update(cx, |s, cx| s.set_collapsed(Area::Chats.id(), false, cx));
        match open {
            Some(id) => self.run(&id, ChatCommand::Select, window, cx),
            None => {
                self.show_history(History::Chats, cx);
                self.end_search(window, cx);
                self.selecting = Some(BTreeSet::new());
                self.checkboxes = true;
                cx.notify();
            }
        }
    }

    /// When the Chats section's filter hides chat `id` (an archived chat
    /// under Active Chats, an active one under Archived Chats, or one not
    /// read in that may be archived), All Chats, kept as a pick from the
    /// menu is, so Rename and Select have its row, as renaming an archived
    /// Hermes session ticks Show Archived. Nothing waits for the archived
    /// chats to be read in: a chat with no row yet gets one when they
    /// are, and the command acts when it is asked again.
    fn show_hidden_chat(&mut self, id: &str, cx: &mut Context<Self>) {
        let shown = self.chats_shown(cx);
        if shown == ChatsShown::All {
            return;
        }
        let store = self.stores.chat_list.read(cx);
        let Some(list) = store.list.as_ref() else {
            return;
        };
        let hidden = match store.find(id) {
            // A pinned chat is drawn under Pinned, archived or not
            // (`build_sidebar`): the active chats' side of the filter.
            Some(chat) => (chat.archived && !chat.pinned) != (shown == ChatsShown::Archived),
            None => !list.archived_visible && list.archived_count > 0,
        };
        if !hidden {
            return;
        }
        let selecting = self.selecting.take();
        self.set_chats_shown(ChatsShown::All, cx);
        self.selecting = selecting;
    }

    /// The sections' store follows the account in use.
    fn sync_scope(&mut self, cx: &mut Context<Self>) {
        let scope = sections_scope(&self.stores, cx);
        self.stores
            .sections
            .update(cx, |s, cx| s.set_scope(scope, cx));
    }

    fn rebuild_if_needed(&mut self, cx: &mut Context<Self>) {
        self.follow_chats_shown(cx);
        let t = cx.conduit().clone();
        let has_account = self.has_server(cx);
        let shown = self.shown_history(cx);
        let areas = list_areas(
            &history_areas(&self.areas(cx), shown),
            self.stores.areas.read(cx).notes.as_deref(),
        );
        let store = self.stores.chat_list.read(cx);
        let now = list_now();
        let new_folder = match self.renaming.as_ref().map(|r| &r.target) {
            Some(NameTarget::NewFolder { parent }) => Some(parent.clone()),
            _ => None,
        };
        let key = RowsKey {
            history: shown,
            revision: store.revision(),
            areas_revision: self.stores.areas.read(cx).revision(),
            hermes_rooms: self.stores.hermes_rooms.read(cx).revision(),
            hermes_admin: self.stores.hermes_admin.read(cx).revision(),
            sections: self.stores.sections.read(cx).revision(),
            areas: areas.clone(),
            row_height: t.metrics.row_height,
            today: now.date_naive(),
            has_account,
            new_folder: new_folder.clone(),
            top: self.listed_top(cx),
        };
        if self.key.as_ref() == Some(&key) {
            return;
        }
        let sections = self.stores.sections.read(cx);
        let (mut folders, chats) =
            build_rows(store, has_account, shown, sections.chats_shown(), &now);
        let mut chats = collapse(chats, |s| sections.is_collapsed(&s.key()));
        // A folder being made shows where it will go (its parent is open).
        if let Some(parent) = &new_folder
            && !store.is_searching()
            && let Some(with) = with_new_folder(folders.clone(), parent.as_deref())
        {
            folders = with;
            chats = beside_new_folder(chats);
        }
        // Search lists chats alone; otherwise the destination rows, then
        // every section, each under its heading when there is more than one.
        let top = key.top.clone();
        // Whether the sections sit under headings: the composed sections'
        // own first row, before the destinations and Channels' channels go
        // above them.
        let mut areas_shown = false;
        let rows = if store.is_searching() {
            chats
        } else {
            let lists = self.stores.areas.read(cx);
            let failed: Vec<Area> = lists.failed.iter().copied().collect();
            let hermes_rooms = self.stores.hermes_rooms.read(cx);
            let admin = self.stores.hermes_admin.read(cx);
            let connection = admin.active().map(|c| c.name.clone());
            let connections = admin
                .connections
                .as_ref()
                .map(|l| l.connections.len())
                .unwrap_or(0);
            let area_lists = AreaLists {
                notes: lists.notes.as_deref(),
                channels: lists.channels.as_deref(),
                hermes: lists.hermes.as_ref(),
                hermes_connection: connection.as_deref().map(|name| (name, connections)),
                failed: &failed,
                bots: hermes_rooms.bot_list(),
                rooms: hermes_rooms.rooms.as_ref(),
                collapsed: sections.collapsed_keys(),
                hermes_archived: self.hermes_archived(cx),
                hermes_links: self.areas(cx).contains(&Area::Chats),
            };
            let parts = ChatParts {
                models: model_rows(&store.pinned_models),
                folders,
                chats,
            };
            let mut rows: Vec<SidebarItem> = vec![];
            for &row in &top {
                let channels = row == TopRow::Channels;
                let open = channels.then(|| !sections.is_collapsed(Area::Channels.id()));
                rows.push(SidebarItem::Top {
                    row,
                    expanded: open,
                });
                // Channels' channels, under it while it is open.
                if open == Some(true) {
                    rows.extend(area_rows(
                        Area::Channels,
                        &area_lists,
                        sections.shows_all(Area::Channels.id()),
                        &now,
                    ));
                }
            }
            let composed = compose(
                &areas,
                parts,
                |area| area_rows(area, &area_lists, sections.shows_all(area.id()), &now),
                |key| sections.is_collapsed(key),
            );
            areas_shown = matches!(
                composed.first(),
                Some(SidebarItem::AreaHeader { .. } | SidebarItem::GroupHeader { .. })
            );
            rows.extend(composed);
            rows
        };
        self.areas_shown = areas_shown;
        let mut places = super::sidebar_model::tree_places(&rows);
        // The channels under the Channels row hang off it as a folder's
        // chats hang off the folder.
        if let Some(at) = rows.iter().position(|r| {
            matches!(
                r,
                SidebarItem::Top {
                    row: TopRow::Channels,
                    ..
                }
            )
        }) {
            let channel = |r: &SidebarItem| matches!(r, SidebarItem::AreaRow(row) if row.item.area() == Area::Channels);
            let run: Vec<usize> = (at + 1..rows.len())
                .take_while(|&i| {
                    channel(&rows[i])
                        || matches!(
                            rows[i],
                            SidebarItem::Hairline
                                | SidebarItem::ShowAll { .. }
                                | SidebarItem::AreaHint { .. }
                        )
                })
                .filter(|&i| channel(&rows[i]))
                .collect();
            for (n, &i) in run.iter().enumerate() {
                places[i] = Some(TreePlace {
                    carries: vec![],
                    last: n + 1 == run.len(),
                });
            }
            // A rule between the channels' groups carries the guide on.
            if let (Some(&first), Some(&last)) = (run.first(), run.last()) {
                for i in first..last {
                    if matches!(rows[i], SidebarItem::Hairline) {
                        places[i] = Some(TreePlace {
                            carries: vec![],
                            last: false,
                        });
                    }
                }
            }
        }
        let last = rows.len().saturating_sub(1);
        // The list runs down to the footer's rule, so rows scroll under it
        // rather than being cut short of it; the last row keeps a little
        // room under it instead.
        let sizes = rows
            .iter()
            .enumerate()
            .map(|(i, item)| {
                let tail = if i == last { LIST_TAIL } else { 0. };
                let previous = i.checked_sub(1).and_then(|p| rows.get(p));
                size(px(0.), px(row_height(item, previous, &t) + tail))
            })
            .collect();
        // Rows that come or go above the first one in sight (the pinned
        // models read after the chats, a section filling in) leave it where
        // it is, as a list holds its place: by its identity, not its index.
        let anchor = self.scroll_anchor();
        self.rows = Rc::new(rows);
        self.places = Rc::new(places);
        self.sizes = Rc::new(sizes);
        self.key = Some(key);
        // The history just shown goes back to where it was left.
        if let Some(offset) = self.pending_offset.take() {
            self.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-offset)));
        } else if let Some(anchor) = anchor
            && let Some(held) = offset_holding(&self.rows, self.heights(), &anchor)
        {
            let scrolled = -f32::from(self.scroll.offset().y);
            if (held - scrolled).abs() > 0.5 {
                self.scroll
                    .base_handle()
                    .set_offset(gpui_kit::point(px(0.), px(-held)));
            }
        }
        if let Some(item) = self.pending_reveal_item.clone()
            && let Some(ix) = self.rows.iter().position(|r| r.area_item() == Some(&item))
        {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
            self.pending_reveal_item = None;
            self.pending_reveal_section = false;
        }
        // The Hermes session opened before the list held it has arrived,
        // its section closed: opened, once (a section closed after it stays
        // closed). Out of the frame being drawn.
        if self.pending_reveal_section
            && let Some(AreaItem::HermesSession(id)) = &self.pending_reveal_item
            && let Some(session) = self.stores.areas.read(cx).hermes_session(id).cloned()
            // An archived one: once Show Archived can be ticked for its
            // connection.
            && (!session.archived || self.hermes_connection_id(cx).is_some())
        {
            self.pending_reveal_section = false;
            let this = cx.entity().downgrade();
            cx.defer(move |cx| {
                this.update(cx, |s, cx| s.open_hermes_section_of(&session, cx))
                    .ok();
            });
        }
        if let Some(id) = self.pending_reveal.clone()
            && let Some(ix) = self.rows.iter().position(|r| r.chat_id() == Some(&id))
        {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
            self.pending_reveal = None;
        }
        if let Some(id) = self.pending_reveal_folder.clone()
            && let Some(ix) = self
                .rows
                .iter()
                .position(|r| matches!(r, SidebarItem::Folder { folder, .. } if folder.id == id))
        {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
            self.pending_reveal_folder = None;
        }
        if self.pending_new_folder
            && let Some(ix) = self
                .rows
                .iter()
                .position(|r| matches!(r, SidebarItem::NewFolder { .. }))
        {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
            self.pending_new_folder = false;
        }
    }

    /// The rows' heights, in order.
    fn heights(&self) -> impl Iterator<Item = f32> + '_ {
        self.sizes.iter().map(|s| f32::from(s.height))
    }

    /// While the list is scrolled, the row [`anchor_at`] holds.
    fn scroll_anchor(&self) -> Option<(KeyRow, f32)> {
        let scrolled = -f32::from(self.scroll.offset().y);
        anchor_at(&self.rows, self.heights(), scrolled)
    }

    /// Opens the area holding `item` and scrolls to its row.
    fn reveal_item(&mut self, item: AreaItem, cx: &mut Context<Self>) {
        self.pending_note_reveal = None;
        if let AreaItem::Note(id) = &item
            && self.stores.areas.read(cx).notes.is_none()
        {
            // Whether it is pinned (and has a row) is known once the notes
            // are listed.
            self.pending_note_reveal = Some(PendingNote {
                account: self.account.clone(),
                id: id.clone(),
                cursor: self.cursor.clone(),
            });
            return;
        }
        if !self.lives_in_list(&item, cx) {
            return;
        }
        let area = item.area();
        self.stores
            .sections
            .update(cx, |s, cx| s.set_collapsed(area.id(), false, cx));
        // A Hermes session shows under its own section, open; one not
        // listed yet opens it when it arrives, and an archived one whose
        // connection is not known yet, when that is.
        if let AreaItem::HermesSession(id) = &item {
            let session = self.stores.areas.read(cx).hermes_session(id).cloned();
            self.pending_reveal_section =
                !session.is_some_and(|session| self.open_hermes_section_of(&session, cx));
        }
        match self.rows.iter().position(|r| r.area_item() == Some(&item)) {
            Some(ix) => self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest),
            None => {
                // Past the area's first rows (or not listed yet): all of
                // them, so the row is there to scroll to.
                self.stores
                    .sections
                    .update(cx, |s, cx| s.set_show_all(area.id(), true, cx));
                self.pending_reveal_item = Some(item);
            }
        }
        cx.notify();
    }

    /// The notes are listed: a note opened before them is revealed if it is
    /// pinned (its row the cursor's) and still shown in the same account;
    /// otherwise the Notes row stays its place.
    fn resume_note_reveal(&mut self, cx: &mut Context<Self>) {
        if self.stores.areas.read(cx).notes.is_none() {
            return;
        }
        let Some(pending) = self.pending_note_reveal.take() else {
            return;
        };
        let item = AreaItem::Note(pending.id);
        let shown = self.stores.navigation.read(cx).selected_item() == Some(&item);
        if pending.account != self.account || !shown || !self.lives_in_list(&item, cx) {
            return;
        }
        // Only the cursor the opening set moves to the note's row: one the
        // person has moved since (Home, an arrow) stays where they put it.
        if self.cursor == pending.cursor {
            self.cursor = Some(KeyRow::Item(item.clone()));
        }
        self.reveal_item(item, cx);
    }

    /// Whether `item` has a row in the list, drawn now or once revealed:
    /// any item of a section, and a pinned note; not a pane a top row
    /// opens (every note, a note no section lists, the workspace, the
    /// calendar, scheduled tasks, a terminal).
    fn lives_in_list(&self, item: &AreaItem, cx: &App) -> bool {
        match item {
            AreaItem::Note(id) => self
                .stores
                .areas
                .read(cx)
                .note(id)
                .is_some_and(|n| n.pinned),
            // Hermes's Scheduled Agents and Hidden Chats are top rows with
            // Hermes alone, rows of its list beside an account.
            other => TopRow::of_item(other).is_none_or(|row| !self.top(cx).contains(&row)),
        }
    }

    /// Whether `item` is the cursor's own row rather than a top row's.
    fn has_row(&self, item: &AreaItem, cx: &App) -> bool {
        index_of(&self.rows, &KeyRow::Item(item.clone())).is_some() || self.lives_in_list(item, cx)
    }

    /// Go › a section (⌘1…): the area opened and scrolled to, the list
    /// focused with the keyboard where [`go_landing`] says (its heading;
    /// for Chats with every chat filed, the Folders heading, opened). The section holding the chat on screen
    /// puts the keyboard on that chat's row instead, so it stays the
    /// selection.
    pub fn go_to_area(&mut self, area: Area, window: &mut Window, cx: &mut Context<Self>) {
        // Channels is a destination row, its channels listed under it.
        if area == Area::Channels {
            self.go_to_top(TopRow::Channels, window, cx);
            return;
        }
        self.end_search(window, cx);
        // The area's history: Hermes's for Hermes, the account's for the
        // rest of the list (Chats, Notes, Channels).
        let history = if area == Area::Hermes {
            History::Hermes
        } else {
            History::Chats
        };
        self.show_history(history, cx);
        self.stores
            .sections
            .update(cx, |s, cx| s.set_collapsed(area.id(), false, cx));
        self.rebuild_if_needed(cx);
        let mut ix = go_landing(&self.rows, area);
        // Every chat group closed (and no folders): the first opens, and Go
        // lands on its first chat.
        if ix.is_none() && area == Area::Chats {
            let first = self.rows.iter().find_map(|r| match r {
                SidebarItem::Header(
                    section @ (Section::Pinned | Section::Date(_) | Section::Archived),
                    _,
                ) => Some(*section),
                _ => None,
            });
            if let Some(section) = first {
                let key = section.key();
                self.stores
                    .sections
                    .update(cx, |s, cx| s.set_collapsed(&key, false, cx));
                self.rebuild_if_needed(cx);
                ix = go_landing(&self.rows, area);
            }
        }
        // Chats' own folders, when Go lands there: open, as the area is.
        if let Some(SidebarItem::GroupHeader {
            group,
            expanded: false,
        }) = ix.and_then(|ix| self.rows.get(ix))
        {
            let key = group.key();
            self.stores
                .sections
                .update(cx, |s, cx| s.set_collapsed(key, false, cx));
            self.rebuild_if_needed(cx);
        }
        let shown = self.stores.navigation.read(cx).selection();
        let on_screen = (shown.chat_id().is_some() && shown.area() == area)
            .then(|| self.open_row(cx))
            .flatten()
            .and_then(|row| index_of(&self.rows, &row).map(|at| (at, row)));
        self.list_focus.focus(window, cx);
        if let Some(ix) = ix {
            self.cursor = KeyRow::of(&self.rows[ix]);
            self.scroll_to_top(ix);
        }
        if let Some((at, row)) = on_screen {
            self.cursor = Some(row);
            self.scroll.scroll_to_item(at, ScrollStrategy::Nearest);
        }
        cx.notify();
    }

    /// Whether `row` shows in the top half of the list, or the list is
    /// scrolled as far as it goes (the E2E checks Go with it).
    pub fn row_near_top(&self, row: &KeyRow) -> bool {
        let Some(ix) = index_of(&self.rows, row) else {
            return false;
        };
        let top: f32 = self.sizes[..ix].iter().map(|s| f32::from(s.height)).sum();
        // A heading's row starts with the gap above it, which
        // [`Self::scroll_to_top`] scrolls past.
        let previous = ix.checked_sub(1).and_then(|p| self.rows.get(p));
        let gap = self.rows.get(ix).map_or(0., |r| header_gap(r, previous));
        let scrolled = -f32::from(self.scroll.offset().y);
        let visible = f32::from(self.scroll.base_handle().bounds().size.height);
        let at_end = scrolled + 1. >= f32::from(self.scroll.max_offset().y);
        top + gap + 1. >= scrolled
            && (top < scrolled + visible / 2. || at_end && top < scrolled + visible)
    }

    /// Scrolls row `ix` to the top of the list, as Finder brings a sidebar
    /// group into view (Kit's virtual list scrolls only as far as the
    /// nearest edge, which would leave a heading at the bottom). The list
    /// keeps the offset within its bounds when it lays out.
    pub(crate) fn scroll_to_top(&mut self, ix: usize) {
        let above: f32 = self.sizes[..ix.min(self.sizes.len())]
            .iter()
            .map(|s| f32::from(s.height))
            .sum();
        // A heading's row carries the gap above it: past that gap.
        let previous = ix.checked_sub(1).and_then(|p| self.rows.get(p));
        let gap = self.rows.get(ix).map_or(0., |r| header_gap(r, previous));
        self.scroll
            .base_handle()
            .set_offset(gpui_kit::point(px(0.), px(-(above + gap))));
    }

    /// The history the list shows, with Hermes set up beside the account
    /// (or LibreChat, or Direct); `None` with one history (no switcher).
    pub fn shown_history(&self, cx: &App) -> Option<History> {
        let on_screen = History::of_selection(self.stores.navigation.read(cx).selection());
        let remembered = self
            .stores
            .sections
            .read(cx)
            .last_history()
            .and_then(History::from_id);
        shown_history(
            &histories(&self.areas(cx)),
            self.history,
            on_screen,
            remembered,
        )
    }

    /// Shows `history`'s list: the one showing keeps its place (scroll and
    /// keyboard row) for when it comes back, and `history`'s comes back to
    /// its own. Chats chosen together are no selection in the other list.
    /// The chat on screen stays.
    pub fn show_history(&mut self, history: History, cx: &mut Context<Self>) {
        if self.shown_history(cx).is_none() {
            return;
        }
        self.history = Some(history);
        self.stores
            .sections
            .update(cx, |s, cx| s.set_last_history(history.id(), cx));
        // The side whose rows are on screen, as they were built: what is
        // shown may already answer otherwise (what was opened moved it).
        let Some(on_screen) = self.key.as_ref().and_then(|k| k.history) else {
            return;
        };
        if on_screen == history {
            return;
        }
        let scrolled = -f32::from(self.scroll.offset().y);
        self.history_places.retain(|(h, _, _)| *h != on_screen);
        self.history_places
            .push((on_screen, scrolled, self.cursor.take()));
        let (offset, cursor) = self
            .history_places
            .iter()
            .find(|(h, _, _)| *h == history)
            .map(|(_, o, c)| (*o, c.clone()))
            .unwrap_or((0., None));
        self.cursor = cursor;
        self.pending_offset = Some(offset);
        // Once its rows are built, if the list has the keyboard (rule B:
        // never otherwise): the kept row while it is still listed, else
        // the row focus would start on.
        self.place_cursor = true;
        self.hovered = None;
        self.end_selection(cx);
        cx.notify();
    }

    /// With Hermes alone, the bottom bar's caption says whether the
    /// connection answers: its status, read once a connection is in use
    /// (again only after a switch forgets it).
    fn ask_hermes_status(&self, cx: &mut Context<Self>) {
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
    fn follow_hermes_reads(&mut self, cx: &App) {
        use crate::stores::hermes_admin::Loaded;
        let admin = self.stores.hermes_admin.read(cx);
        // Another connection in use: what the last one answered is not this
        // one's, nor are the reads already counted.
        let connection = admin.connection();
        if connection != self.hermes_reach_for {
            self.hermes_reach_for = connection;
            self.hermes_reach = (
                None,
                admin.status_answers,
                self.stores.areas.read(cx).hermes_answers.0,
            );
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

    /// The other history's list (the switcher, ⇧⌘]).
    pub fn switch_history(&mut self, cx: &mut Context<Self>) {
        if let Some(shown) = self.shown_history(cx) {
            self.show_history(shown.other(), cx);
        }
    }

    /// Whether chat `chat`'s row marks it: unread (its dot), or an answer
    /// waiting on a card in it.
    fn chat_marked(&self, chat: &ChatSummary, cx: &App) -> bool {
        self.shows_unread(chat, cx) || self.stores.ui_requests.read(cx).waits_in_chat(&chat.id)
    }

    /// What the switcher's dot on `history` says while that history is
    /// not shown: what its rows would mark, for every kind of row (with
    /// muted ones as their rows leave them): something working first
    /// ("Answering": a chat answering, a session running, a room's bot at
    /// work), else something unread ("Unread": a chat, also one in an open
    /// folder; a channel with news; a session; a room with news or a
    /// question). `None` while it shows, or has nothing marked.
    pub fn history_dot(&self, history: History, cx: &App) -> Option<String> {
        if self.shown_history(cx) == Some(history) {
            return None;
        }
        let (working, unread) = match history {
            History::Chats => {
                let chats = self.stores.chat_list.read(cx);
                let channels = self.areas(cx).contains(&Area::Channels)
                    && self
                        .stores
                        .areas
                        .read(cx)
                        .channels
                        .iter()
                        .flatten()
                        .any(|c| crate::views::sidebar_model::channel_unread(c) > 0);
                (
                    chats.row_chats().any(|c| c.answering),
                    channels || chats.row_chats().any(|c| self.chat_marked(c, cx)),
                )
            }
            History::Hermes => {
                let areas = self.stores.areas.read(cx);
                // The archived sessions are rows only while Show Archived is
                // ticked.
                let archived_shown = self.hermes_archived(cx);
                let sessions = areas.hermes.iter().flat_map(|h| {
                    h.sessions
                        .iter()
                        .chain(h.archived.iter().filter(move |_| archived_shown))
                });
                let rooms: Vec<(bool, bool)> = self
                    .stores
                    .hermes_rooms
                    .read(cx)
                    .rooms
                    .iter()
                    .filter(|r| r.available)
                    .flat_map(|r| r.rooms.iter())
                    .map(crate::views::sidebar_model::room_marks)
                    .collect();
                (
                    sessions.clone().any(|s| s.running) || rooms.iter().any(|(_, w)| *w),
                    sessions.clone().any(|s| self.hermes_shows_unread(s, cx))
                        || rooms.iter().any(|(u, _)| *u),
                )
            }
        };
        let l = cx.l10n();
        if working {
            Some(l.desktop_chat_running())
        } else if unread {
            Some(l.desktop_unread())
        } else {
            None
        }
    }

    /// The switcher at the bottom left, with two histories: the account's
    /// (named for its backend, as the phone names its tab) and Hermes's;
    /// the one not shown carries a dot while it has something unread or
    /// an answer running.
    fn history_switcher(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let shown = self.shown_history(cx)?;
        let l = cx.l10n().clone();
        let (chats, letters) = match self.stores.session.read(cx).backend(cx) {
            Some(session::Backend::LibreChat) => (l.libre_chat_title(), "LC"),
            Some(session::Backend::Direct) => (l.direct_connections_title(), "D"),
            _ => (l.backend_chooser_open_web_ui_title(), "OI"),
        };
        let slots = vec![
            BackendSlot {
                letters: letters.into(),
                label: chats.into(),
                dot: self.history_dot(History::Chats, cx).map(Into::into),
            },
            BackendSlot {
                letters: "H".into(),
                label: l.sidebar_hermes_tab().into(),
                dot: self.history_dot(History::Hermes, cx).map(Into::into),
            },
        ];
        let selected = match shown {
            History::Chats => 0,
            History::Hermes => 1,
        };
        let this = cx.entity().downgrade();
        Some(
            BackendSwitcher::new(
                "sidebar-history",
                l.desktop_sidebar_history(),
                slots,
                selected,
            )
            .on_select(Rc::new(move |ix, _, cx| {
                let history = if ix == 0 {
                    History::Chats
                } else {
                    History::Hermes
                };
                this.update(cx, |s, cx| s.show_history(history, cx)).ok();
            }))
            .into_any_element(),
        )
    }

    /// Opens or closes the Models or Folders section.
    pub fn toggle_group(&mut self, group: ListGroup, cx: &mut Context<Self>) {
        self.stores
            .sections
            .update(cx, |s, cx| s.toggle_collapsed(group.key(), cx));
    }

    /// Opens or closes area `area`'s section.
    pub fn toggle_area(&mut self, area: Area, cx: &mut Context<Self>) {
        self.stores
            .sections
            .update(cx, |s, cx| s.toggle_collapsed(area.id(), cx));
    }

    /// Whether area `area`'s section is closed (tests and the E2E).
    pub fn area_collapsed(&self, area: Area, cx: &App) -> bool {
        self.stores.sections.read(cx).is_collapsed(area.id())
    }

    /// Opens the folders around `chat_id` and scrolls to it.
    fn reveal(&mut self, chat_id: String, cx: &mut Context<Self>) {
        // The section holding it opens: Folders for a chat in a folder,
        // else Chats.
        let path = self
            .stores
            .chat_list
            .read(cx)
            .sections(Local::now())
            .and_then(|s| folder_path_to(&chat_id, &s.folders));
        let key = if path.is_some() {
            ListGroup::Folders.key()
        } else {
            Area::Chats.id()
        };
        self.stores
            .sections
            .update(cx, |s, cx| s.set_collapsed(key, false, cx));
        if let Some(path) = path {
            self.stores
                .chat_list
                .update(cx, |c, cx| c.reveal_folders(&path, cx));
        }
        match self.rows.iter().position(|r| r.chat_id() == Some(&chat_id)) {
            Some(ix) => self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest),
            None => self.pending_reveal = Some(chat_id),
        }
        cx.notify();
    }

    /// Opens the section (Pinned, or a dated one) whose heading
    /// `chat_id`'s row comes under, if it is closed: with [`Self::reveal`],
    /// everything that can hide a listed chat's row.
    fn open_section_of(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        let (_, chats) = build_rows(
            self.stores.chat_list.read(cx),
            self.has_server(cx),
            self.shown_history(cx),
            self.stores.sections.read(cx).chats_shown(),
            &Local::now(),
        );
        if let Some(section) = section_of(&chats, chat_id) {
            self.stores
                .sections
                .update(cx, |s, cx| s.set_collapsed(&section.key(), false, cx));
        }
    }

    fn render_rows(
        &mut self,
        range: std::ops::Range<usize>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let started = std::time::Instant::now();
        let t = cx.conduit().clone();
        let now = Local::now();
        let len = self.rows.len();
        let rows: Vec<AnyElement> = range
            .filter(move |ix| *ix < len)
            .map(|ix| {
                let height = self.sizes.get(ix).map_or(px(0.), |s| s.height);
                let item = self.rows[ix].clone();
                let previous = ix.checked_sub(1).and_then(|p| self.rows.get(p));
                let gap = header_gap(&item, previous);
                let place = self.places.get(ix).cloned().flatten();
                let el = self.render_item(&item, place.as_ref(), &now, &t, window, cx);
                div()
                    .h(height)
                    .w_full()
                    .px(px(LIST_INSET))
                    .when(gap > 0., |d| d.pt(px(gap)))
                    .child(el)
                    .into_any_element()
            })
            .collect();
        self.work.set(self.work.get() + started.elapsed());
        rows
    }

    #[allow(clippy::too_many_arguments)]
    fn render_item(
        &mut self,
        item: &SidebarItem,
        place: Option<&TreePlace>,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let r = t.roles;
        match item {
            SidebarItem::Top { row, expanded } => self.top_row(*row, *expanded, t, cx),
            SidebarItem::AreaHeader { area, expanded } => {
                self.area_heading(*area, *expanded, t, window, cx)
            }
            SidebarItem::GroupHeader { group, expanded } => {
                self.group_heading(*group, *expanded, t, window, cx)
            }
            SidebarItem::Model(model) => self.model_row(model, t, cx),
            // A rule between groups: drawn, not an item (VoiceOver passes
            // it by).
            SidebarItem::Hairline => div()
                .relative()
                .h_full()
                .flex()
                .items_center()
                .children(place.map(|p| {
                    conduit_components::views::primitives::tree_guides(
                        p,
                        ROW_CONTENT_INSET,
                        HAIRLINE_ROW,
                        t,
                    )
                }))
                .pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                .pr(px(ROW_CONTENT_INSET))
                .child(div().h(px(1.)).flex_1().bg(r.divider))
                .into_any_element(),
            SidebarItem::AreaRow(row) => self.area_row(row, place, now, t, cx),
            SidebarItem::ShowAll { area, all } => {
                let (area, all) = (*area, *all);
                let label: SharedString = if all {
                    l.markdown_show_less()
                } else {
                    l.desktop_show_all()
                }
                .into();
                let row = KeyRow::ShowAll(area);
                more_row(area.id(), &label, self.row_state(&row, area.id()), t)
                    .aria_expanded(all)
                    .when(self.is_cursor(&row), |d| d.aria_active_descendant())
                    .on_hover(self.hover_listener(format!("more-{}", area.id()), cx))
                    .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                        this.cursor = Some(KeyRow::ShowAll(area));
                        this.toggle_show_all(area, cx);
                    }))
                    .into_any_element()
            }
            SidebarItem::HermesConnection { name, count } => {
                let count = *count;
                let selected = self.is_selection(&KeyRow::HermesConnection);
                hermes_connection_row(name, count, selected, self.list_focused, t, &l)
                    .when(self.areas_shown, |d| {
                        d.pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                    })
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.cursor = Some(KeyRow::HermesConnection);
                        this.hermes_connection_menu(window, cx);
                    }))
                    .into_any_element()
            }
            SidebarItem::HermesGroup {
                group,
                count,
                expanded,
                can_create,
            } => self.hermes_group(*group, *count, *expanded, *can_create, t, window, cx),
            // The phone's row: how many runs Show Scheduled Runs leaves
            // out, and Show, which turns it back on.
            SidebarItem::HermesScheduledHidden { count } => {
                let text = l.hermes_scheduled_runs_hidden(*count as i64);
                let stores = self.stores.clone();
                // A stop for the arrows (Return shows the runs), drawn
                // selected as the other footer rows are.
                let selected = self.is_selection(&KeyRow::HermesScheduledHidden);
                div()
                    .id("hermes-scheduled-hidden")
                    .role(Role::Status)
                    .aria_label(SharedString::from(text.clone()))
                    .aria_selected(spoken_selection(selected, self.list_focused))
                    .when(selected, |d| d.aria_active_descendant())
                    .sidebar_selection(selected, self.list_focused, t)
                    .rounded(t.row_radius())
                    .h(px(t.metrics.row_height))
                    .pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                    .pr(px(ROW_CONTENT_INSET))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(t.metrics.small))
                    .text_color(r.sidebar_text_subtle)
                    .child(div().flex_1().min_w_0().truncate().child(text))
                    .child(
                        conduit_components::views::kit::Button::new(
                            "hermes-show-scheduled",
                            l.hermes_show_scheduled_runs_action(),
                        )
                        .ghost()
                        .on_click(Rc::new(move |_, _, cx| {
                            crate::views::settings::hermes::set_show_scheduled_runs(
                                &stores, true, cx,
                            );
                        })),
                    )
                    .into_any_element()
            }
            SidebarItem::AreaHint { area, hint } => {
                let text = area_hint_text(*area, *hint, &l);
                let retry = matches!(hint, AreaHint::Failed | AreaHint::ArchivedFailed);
                let area = *area;
                div()
                    .id(ElementId::Name(
                        format!("hint-{}-{}", area.id(), format!("{hint:?}").to_lowercase()).into(),
                    ))
                    .role(Role::Status)
                    .aria_label(SharedString::from(text.clone()))
                    .h(px(t.metrics.row_height))
                    .pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                    .pr(px(ROW_CONTENT_INSET))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(t.metrics.small))
                    .text_color(r.sidebar_text_subtle)
                    .child(div().flex_1().min_w_0().truncate().child(text))
                    // As the phone's archived row: Try Again.
                    .when(retry, |d| {
                        let areas = self.stores.areas.downgrade();
                        d.child(
                            conduit_components::views::kit::Button::new(
                                ElementId::Name(format!("retry-{}", area.id()).into()),
                                l.desktop_try_again(),
                            )
                            .ghost()
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = areas.update(cx, |a, cx| a.refresh(area, cx));
                            })),
                        )
                    })
                    .into_any_element()
            }
            SidebarItem::NewFolder { parent, depth } => {
                self.new_folder_row(parent.as_deref(), *depth, place, t, cx)
            }
            SidebarItem::Header(section, _) => self.header(*section, t, window, cx),
            SidebarItem::Folder {
                folder,
                depth,
                expanded,
                count,
            } => self.folder(folder, *depth, place, *expanded, *count, t, cx),
            SidebarItem::Chat { chat, depth } => self.chat(chat, *depth, place, now, t, cx),
            SidebarItem::SearchHit(hit) => self.search_hit(hit, now, t, cx),
            SidebarItem::LoadMore => {
                let (loading, reach) = {
                    let c = self.stores.chat_list.read(cx);
                    (c.more.loading, c.more.loads_on_reach())
                };
                // Reaching the end of the loaded page loads the next one,
                // but not again after a page that failed or added nothing
                // (Load More asks again).
                if reach {
                    let chat_list = self.stores.chat_list.clone();
                    cx.defer(move |cx| chat_list.update(cx, |c, cx| c.load_more(cx)));
                }
                footer_button(
                    "load-more",
                    if loading {
                        l.loading_short()
                    } else {
                        l.desktop_load_more()
                    },
                    None,
                    None,
                    self.is_selection(&KeyRow::LoadMore),
                    self.list_focused,
                    t,
                )
                // Under an area's heading, a row of that area: in at the
                // titles' column, as its sections' headers are.
                .when(self.areas_shown, |d| {
                    d.pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                })
                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                    this.stores.chat_list.update(cx, |c, cx| c.load_more(cx))
                }))
                .into_any_element()
            }
            SidebarItem::LoadMoreArchived => {
                let (loading, reach) = {
                    let c = self.stores.chat_list.read(cx);
                    (c.more_archived.loading, c.more_archived.loads_on_reach())
                };
                // As the list's own Load More.
                if reach {
                    let chat_list = self.stores.chat_list.clone();
                    cx.defer(move |cx| chat_list.update(cx, |c, cx| c.load_more_archived(cx)));
                }
                footer_button(
                    "load-more-archived",
                    if loading {
                        l.loading_short()
                    } else {
                        l.desktop_load_more()
                    },
                    None,
                    None,
                    self.is_selection(&KeyRow::LoadMoreArchived),
                    self.list_focused,
                    t,
                )
                .when(self.areas_shown, |d| {
                    d.pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
                })
                // Two Load More buttons can show: this one says it is the
                // archived chats'.
                .aria_description(SharedString::from(l.archived()))
                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                    this.stores
                        .chat_list
                        .update(cx, |c, cx| c.load_more_archived(cx))
                }))
                .into_any_element()
            }
            SidebarItem::Hint(hint) => div()
                .id(ElementId::Name(format!("hint-{hint:?}").into()))
                .role(Role::Status)
                .aria_label(SharedString::from(hint_text(*hint, &l)))
                .px(px(8.))
                .py(px(10.))
                .text_size(px(t.metrics.small))
                .text_color(r.sidebar_text_subtle)
                .child(hint_text(*hint, &l))
                .into_any_element(),
        }
    }

    /// How a row of the areas draws: selected, hovered, the list key.
    fn row_state(&self, row: &KeyRow, hover_id: &str) -> RowState {
        RowState {
            selected: self.is_selection(row),
            hovered: self.hovered.as_deref() == Some(hover_id),
            keyboard: self.list_focused,
            ..Default::default()
        }
    }

    /// Whether the keyboard stands on `row` (its AccessKit focus).
    fn is_cursor(&self, row: &KeyRow) -> bool {
        self.list_focused && self.cursor.as_ref() == Some(row)
    }

    fn hover_listener(
        &self,
        id: String,
        cx: &mut Context<Self>,
    ) -> impl Fn(&bool, &mut Window, &mut App) + 'static {
        cx.listener(move |this, on: &bool, _, cx| this.set_hovered(&id, *on, cx))
    }

    /// A destination row: a click (or Return) opens its pane; Channels
    /// opens and closes its channels' list under it ("+" makes one, for
    /// an account that may).
    fn top_row(
        &mut self,
        row: TopRow,
        expanded: Option<bool>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let key = KeyRow::Top(row);
        let id = format!("top-{}", row.id());
        let line = ItemLine {
            id: id.clone().into(),
            icon: top_icon(row),
            title: top_label(row, &l).into(),
            trailing: None,
            description: None,
            pinned: false,
            emphasized: false,
        };
        let state = self.row_state(&key, &id);
        let add = (row == TopRow::Channels && self.stores.areas.read(cx).channels_can_create).then(
            || {
                div()
                    .flex_none()
                    .when(!state.hovered && !state.selected, |d| d.invisible())
                    .child(
                        IconButton::new("new-channel", IconName::Plus, l.desktop_new_channel())
                            .size(22., 15.)
                            .on_click(Rc::new(|_, window, cx| {
                                // The row under it would open or close.
                                cx.stop_propagation();
                                window.dispatch_action(
                                    Box::new(crate::views::channels::NewChannel),
                                    cx,
                                );
                            })),
                    )
            },
        );
        let chevron = expanded.map(|e| {
            icon(
                if e {
                    IconName::ChevronDown
                } else {
                    IconName::ChevronRight
                },
                13.,
                t.roles.text_faint,
            )
            .flex_none()
        });
        item_row(&line, state, t)
            .when_some(expanded, |d, e| d.aria_expanded(e))
            .children(add)
            .children(chevron)
            .when(self.is_cursor(&key), |d| d.aria_active_descendant())
            // As the list's rows: a click leaves the keyboard where it is.
            .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
            .on_hover(self.hover_listener(id, cx))
            .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                this.cursor = Some(KeyRow::Top(row));
                this.activate_top(row, window, cx);
                cx.notify();
            }))
            .into_any_element()
    }

    /// An area's heading: a click (or ← and →) closes and opens it.
    fn area_heading(
        &mut self,
        area: Area,
        expanded: bool,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let label: SharedString = area_label(area, &l).into();
        let row = KeyRow::Area(area);
        // Chats carries its menu ("…", and a right-click on the heading):
        // which chats show, and Select Chats…, as Open WebUI's chat list
        // heading carries its filter. It shows only while the chats have no
        // heading of their own to carry it.
        let chats = area == Area::Chats;
        let more = chats.then(|| self.chats_menu_button(true, cx));
        let id = area.id();
        let turn = heading_turn(
            &ElementId::Name(format!("turn-{id}").into()),
            expanded,
            window,
            cx,
        );
        heading_row(
            id,
            &label,
            Some(expanded),
            turn,
            None,
            Some(self.row_state(&row, "")),
            t,
        )
        .children(more)
        .when(self.is_cursor(&row), |d| d.aria_active_descendant())
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            this.cursor = Some(KeyRow::Area(area));
            this.toggle_area(area, cx);
        }))
        .when(chats, |d| {
            d.on_mouse_down(
                MouseButton::Right,
                cx.listener(|this, ev: &MouseDownEvent, window, cx| {
                    cx.stop_propagation();
                    this.chats_menu(ev.position, window, cx);
                }),
            )
        })
        .into_any_element()
    }

    /// The Chats menu's "…" on a heading (`shown`: always; otherwise while
    /// the heading is hovered, in the heading's hover group).
    fn chats_menu_button(&self, shown: bool, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let this = cx.entity().downgrade();
        div()
            .flex_none()
            .when(!shown, |d| {
                d.invisible()
                    .group_hover(CHATS_HEADING_GROUP, |s| s.visible())
            })
            .child(
                IconButton::new("chats-menu", IconName::Ellipsis, l.more())
                    .size(22., 15.)
                    .on_click(Rc::new(move |e: &ClickEvent, window, cx| {
                        // The heading under it would close the section.
                        cx.stop_propagation();
                        let position = e.position();
                        this.update(cx, |s, cx| s.chats_menu(position, window, cx))
                            .ok();
                    })),
            )
            .into_any_element()
    }

    /// The Models or Folders heading: a click (or ← and →) closes and
    /// opens it. Folders carries New Folder for an account that may make
    /// one: always there, so it can be pointed at, tabbed to and named by
    /// VoiceOver.
    fn group_heading(
        &mut self,
        group: ListGroup,
        expanded: bool,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let label: SharedString = match group {
            ListGroup::Models => l.desktop_mention_models(),
            ListGroup::Folders => l.folders(),
        }
        .into();
        let row = KeyRow::Group(group);
        let add = (group == ListGroup::Folders && self.can_make_folders(cx)).then(|| {
            let this = cx.entity().downgrade();
            IconButton::new("new-folder", IconName::FolderPlus, l.desktop_new_folder())
                .size(22., 15.)
                .on_click(Rc::new(move |_, window, cx| {
                    // The heading under it would close the section.
                    cx.stop_propagation();
                    this.update(cx, |s, cx| s.start_new_folder(None, window, cx))
                        .ok();
                }))
        });
        let id = group.id();
        let turn = heading_turn(
            &ElementId::Name(format!("turn-{id}").into()),
            expanded,
            window,
            cx,
        );
        heading_row(
            id,
            &label,
            Some(expanded),
            turn,
            None,
            Some(self.row_state(&row, "")),
            t,
        )
        .children(add)
        .when(self.is_cursor(&row), |d| d.aria_active_descendant())
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            this.cursor = Some(KeyRow::Group(group));
            this.toggle_group(group, cx);
        }))
        .into_any_element()
    }

    /// A pinned model's row: a click (or Return) starts a new chat with it.
    fn model_row(
        &mut self,
        model: &conduit_protocol::ModelSummary,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let (r, m) = (t.roles, t.metrics);
        let l = cx.l10n().clone();
        let key = KeyRow::Model(model.id.clone());
        let selected = self.is_selection(&key);
        let hover_id = format!("model-{}", model.id);
        let hovered = self.hovered.as_deref() == Some(hover_id.as_str());
        // Under the keyboard the selection is the label colour, so the name
        // and the mark take its ink, as every other row's do.
        let key_selected = selected && self.list_focused;
        let ink = on_selection(r.sidebar_text, t, key_selected);
        let mark: AnyElement = match model
            .logo
            .as_deref()
            .and_then(|id| crate::views::model_logo::logo(id, 14., ink))
        {
            Some(svg) => svg.into_any_element(),
            None => conduit_components::views::kit::avatar(
                &model
                    .name
                    .chars()
                    .next()
                    .map(String::from)
                    .unwrap_or_default(),
                16.,
                // The palette's wash would vanish on the inverted fill.
                if key_selected {
                    with_alpha(ink, 0.25)
                } else {
                    r.hover
                },
                ink,
            )
            .into_any_element(),
        };
        let id = model.id.clone();
        div()
            .id(ElementId::Name(hover_id.clone().into()))
            .debug_selector({
                let id = hover_id.clone();
                move || id.clone()
            })
            .role(Role::TreeItem)
            .aria_label(SharedString::from(
                l.desktop_new_chat_with_model(&model.name),
            ))
            .aria_selected(spoken_selection(selected, self.list_focused))
            .when(self.is_cursor(&key), |d| d.aria_active_descendant())
            // An item row's columns: the mark where a note's or channel's
            // glyph is, the name where their titles start.
            .h(px(m.row_height))
            .px(px(ROW_CONTENT_INSET))
            .flex()
            .items_center()
            .gap(px(10.))
            .rounded(t.row_radius())
            .cursor_pointer()
            .when(hovered && !selected, |d| d.bg(r.hover))
            .sidebar_selection(selected, self.list_focused, t)
            .text_size(px(m.row_title))
            .text_color(ink)
            .child(
                div()
                    .size(px(conduit_components::views::sidebar::folder_glyph(t)))
                    .flex_none()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(mark),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .child(model.name.clone()),
            )
            .on_hover(self.hover_listener(hover_id, cx))
            .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                this.cursor = Some(KeyRow::Model(id.clone()));
                window.dispatch_action(
                    Box::new(crate::actions::NewChatWithModel {
                        model_id: id.clone(),
                    }),
                    cx,
                );
            }))
            .into_any_element()
    }

    /// An item of another area: a click opens it in its pane.
    fn area_row(
        &mut self,
        row: &AreaRow,
        place: Option<&TreePlace>,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        if let Some(session) = &row.session {
            return self.hermes_row(session, now, t, cx);
        }
        if let Some(bot) = &row.bot {
            return self.bot_row(bot, now, t, cx);
        }
        if let Some(room) = &row.room {
            return self.room_row(room, now, t, cx);
        }
        let l = cx.l10n().clone();
        let item = row.item.clone();
        let id = area_item_id(&item);
        let key = KeyRow::Item(item.clone());
        let (trailing, description, emphasized) = if row.unread > 0 {
            let spoken = l.desktop_unread_count(row.unread);
            (Some(row.unread.to_string()), Some(spoken), true)
        } else if let Some(ms) = row.updated_at_ms {
            let (time, spoken) = dates::stamp(ms, now, &l);
            (Some(time), Some(spoken), false)
        } else if row.dimmed {
            // A channel set to mentions only says so.
            (None, Some(l.channel_notify_mentions_only()), false)
        } else {
            (None, None, false)
        };
        let line = ItemLine {
            id: id.clone().into(),
            icon: row.icon.unwrap_or_else(|| item_icon(&item)),
            title: item_title(&item, Some(&row.title), &l).into(),
            trailing: trailing.map(Into::into),
            description: description.map(Into::into),
            pinned: row.pinned,
            emphasized,
        };
        // A channel's own menu: Mark as Read, Notifications, Edit, Leave,
        // Delete.
        let menu_item = item.clone();
        // A note's row has the note's menu (Open, Copy, Pin, Share
        // Access…, Delete…), as the list pane's rows do.
        let note = match &row.item {
            AreaItem::Note(note_id) => self.stores.areas.read(cx).note(note_id).cloned(),
            _ => None,
        };
        let menu_key = key.clone();
        item_row_at(&line, self.row_state(&key, &id), place, None, t)
            .when(row.dimmed, |d| d.opacity(0.6))
            .when(self.is_cursor(&key), |d| d.aria_active_descendant())
            .on_mouse_down(
                gpui_kit::MouseButton::Right,
                cx.listener(move |this, e: &gpui_kit::MouseDownEvent, window, cx| {
                    let AreaItem::Channel(channel_id) = &menu_item else {
                        return;
                    };
                    let Some(channel) = this.stores.areas.read(cx).channel(channel_id).cloned()
                    else {
                        return;
                    };
                    let menu = crate::views::channels::channel_menu(&channel, true, cx.l10n());
                    // Its own menu only: not the list's New Folder after it.
                    cx.stop_propagation();
                    menu.show(e.position, window, cx);
                }),
            )
            .on_hover(self.hover_listener(id, cx))
            .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                this.cursor = Some(KeyRow::Item(item.clone()));
                this.open_hermes_item(item.clone(), cx);
            }))
            .when_some(note, |d, note| {
                d.on_mouse_down(
                    MouseButton::Right,
                    cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                        cx.stop_propagation();
                        this.cursor = Some(menu_key.clone());
                        let l = cx.l10n().clone();
                        crate::views::notes::note_menu(&note, &l).show(ev.position, window, cx);
                        cx.notify();
                    }),
                )
            })
            .into_any_element()
    }

    /// A Hermes session: drawn as a chat's row (its date, its pin, a
    /// spinner while a reply is written in it), its commands on "…" and in
    /// its context menu, its name edited in place.
    fn hermes_row(
        &mut self,
        session: &HermesSessionDto,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let item = AreaItem::HermesSession(session.id.clone());
        let id = area_item_id(&item);
        let title = hermes_title(session, &l);
        let (time, spoken) = session
            .updated_at_ms
            .map(|ms| dates::stamp(ms, now, &l))
            .unwrap_or_default();
        let key = KeyRow::Item(item.clone());
        let row = ChatRow {
            id: id.clone().into(),
            title: title.clone().into(),
            time: time.into(),
            time_spoken: spoken.into(),
            pinned: session.pinned,
            streaming: session.running,
            working: session.running,
            reduce_motion: cx.reduce_motion(),
            status: Some(l.desktop_chat_running().into()),
            unread: self.hermes_shows_unread(session, cx),
            unread_spoken: Some(l.desktop_unread().into()),
            ..Default::default()
        };
        let hovered = self.hovered.as_deref() == Some(id.as_str());
        let field = self.name_field_for(&NameTarget::HermesSession(session.id.clone()), t, cx);
        let actions = if hovered && field.is_none() {
            let quoted = format!("\u{201c}{title}\u{201d}");
            let this = cx.entity().downgrade();
            let menu_id = session.id.clone();
            vec![
                RowAction::new(
                    format!("more-{id}"),
                    IconName::Ellipsis,
                    l.desktop_more_actions_for(&quoted),
                )
                .tooltip(l.more())
                .on_click(Rc::new(move |e, window, cx| {
                    // The row under the button would open the chat too.
                    cx.stop_propagation();
                    let (id, position) = (menu_id.clone(), e.position());
                    this.update(cx, |s, cx| {
                        s.hermes_context_menu(&id, vec![], position, window, cx)
                    })
                    .ok();
                })),
            ]
        } else {
            vec![]
        };
        let state = RowState {
            selected: self.is_selection(&key),
            hovered,
            context: self.context_target.as_deref() == Some(id.as_str()),
            keyboard: self.list_focused,
            ..Default::default()
        };
        let menu_id = session.id.clone();
        chat_row(&row, state, None, actions, field, t)
            .when(self.is_cursor(&key), |d| d.aria_active_descendant())
            .on_hover(self.hover_listener(id, cx))
            .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                this.cursor = Some(KeyRow::Item(item.clone()));
                this.open_hermes_item(item.clone(), cx);
            }))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                    cx.stop_propagation();
                    this.hermes_context_menu(&menu_id, vec![], ev.position, window, cx)
                }),
            )
            .into_any_element()
    }

    /// Opens a Hermes session's item; one marked unread here shows as read
    /// again once it is opened.
    fn open_hermes_item(&mut self, item: AreaItem, cx: &mut Context<Self>) {
        if let AreaItem::HermesSession(id) = &item
            && self.stores.navigation.read(cx).selected_item() == Some(&item)
            && self.stores.areas.read(cx).hermes_unread_while_open(id)
        {
            // Opened again where it is already open: no navigation change
            // reaches the daemon, so it is marked read on the gateway here.
            crate::views::hermes_sessions::mark_read(&self.stores, id, cx);
            return;
        }
        self.stores
            .navigation
            .update(cx, |n, cx| n.open_item(item, cx));
    }

    /// A Hermes session's unread dot, kept on the gateway: not on the
    /// session that is open (it is read while on screen), unless it was
    /// marked unread here.
    fn hermes_shows_unread(&self, session: &HermesSessionDto, cx: &App) -> bool {
        let open = self.stores.navigation.read(cx).selected_item()
            == Some(&AreaItem::HermesSession(session.id.clone()));
        session.unread == Some(true)
            && (!open
                || self
                    .stores
                    .areas
                    .read(cx)
                    .hermes_unread_while_open(&session.id))
    }

    /// Whether the Hermes connection in use is a Desktop Gateway, which
    /// keeps every message of a session (Export Chat…).
    pub fn hermes_gateway(&self, cx: &App) -> bool {
        hermes_gateway(&self.stores, cx)
    }

    /// A heading of Hermes's list: each opens and closes; Bots, Rooms and
    /// Archived show their counts, as the phone's; Rooms carries New Room
    /// ("+"); Conversations carries the filter menu.
    #[allow(clippy::too_many_arguments)]
    fn hermes_group(
        &mut self,
        group: HermesGroup,
        count: usize,
        expanded: bool,
        can_create: bool,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let name = match group {
            HermesGroup::Bots => l.hermes_bots_title(),
            HermesGroup::Rooms => l.hermes_rooms_title(),
            HermesGroup::Conversations => l.hermes_conversations_title(),
            HermesGroup::Archived => l.archived(),
        };
        let label: SharedString = name.into();
        // The count beside the name, as the phone's headers show it.
        let counted = (group.counted() && count > 0).then(|| SharedString::from(count.to_string()));
        let add = (group == HermesGroup::Rooms && can_create).then(|| {
            let stores = self.stores.clone();
            IconButton::new("hermes-new-room", IconName::Plus, l.hermes_room_new())
                .size(22., 15.)
                .on_click(Rc::new(move |_, window, cx| {
                    // The heading under it would close the group.
                    cx.stop_propagation();
                    crate::views::hermes_room_sheets::open_create(stores.clone(), window, cx);
                }))
                .into_any_element()
        });
        // The conversations' heading carries the list's filter menu, as
        // Hermes Desktop's Sessions heading does.
        let conversations = (group == HermesGroup::Conversations && can_create).then(|| {
            let this = cx.entity().downgrade();
            IconButton::new(
                "hermes-filter",
                IconName::Funnel,
                l.desktop_hermes_list_filter(),
            )
            .size(22., 15.)
            .on_click(Rc::new(move |e: &ClickEvent, window, cx| {
                cx.stop_propagation();
                let position = e.position();
                this.update(cx, |s, cx| s.hermes_filter_menu(position, window, cx))
                    .ok();
            }))
            .into_any_element()
        });
        let id = format!("hermes-{}", group.key().trim_start_matches("hermes."));
        let row = KeyRow::HermesGroup(group);
        let turn = heading_turn(
            &ElementId::Name(format!("turn-{id}").into()),
            expanded,
            window,
            cx,
        );
        let header = heading_row(
            &id,
            &label,
            Some(expanded),
            turn,
            counted,
            Some(self.row_state(&row, "")),
            t,
        )
        .children(add)
        .children(conversations)
        .when(self.is_cursor(&row), |d| d.aria_active_descendant());
        let header = header.on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            this.cursor = Some(KeyRow::HermesGroup(group));
            this.toggle_hermes_group(group, cx);
        }));
        if group == HermesGroup::Rooms && can_create {
            let menu_stores = self.stores.clone();
            header
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(move |_, ev: &MouseDownEvent, window, cx| {
                        cx.stop_propagation();
                        let l = cx.l10n().clone();
                        let _ = &menu_stores;
                        NativeMenu::new()
                            .menu(
                                l.desktop_hermes_new_room_menu(),
                                Box::new(crate::views::hermes_rooms::NewRoom),
                            )
                            .show(ev.position, window, cx);
                    }),
                )
                .into_any_element()
        } else {
            header.into_any_element()
        }
    }

    /// A bot: its face and name; a click (or Return) opens its Bot Chat,
    /// whose session is then the selection (the row reads as selected).
    fn bot_row(
        &mut self,
        bot: &HermesBotDto,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let item = AreaItem::HermesBot(bot.name.clone());
        let id = area_item_id(&item);
        let key = KeyRow::Item(item.clone());
        let rooms = self.stores.hermes_rooms.read(cx);
        let opening = rooms.opening_bot.as_deref() == Some(bot.name.as_str());
        let face = crate::views::hermes_faces::bot_face(bot, rooms);
        if bot.has_avatar && face.image.is_none() {
            crate::views::hermes_faces::request_avatars(
                [bot.name.as_str()],
                &self.stores.hermes_rooms,
                cx,
            );
        }
        let (time, spoken) = bot
            .last_active_ms
            .map(|ms| dates::stamp(ms, now, &l))
            .unwrap_or_default();
        let line = FaceLine {
            id: id.clone().into(),
            title: bot.title.clone().into(),
            trailing: (!time.is_empty()).then(|| time.into()),
            description: (!spoken.is_empty()).then(|| spoken.into()),
            working: opening,
            reduce_motion: cx.reduce_motion(),
            working_spoken: Some(l.loading_short().into()),
            ..Default::default()
        };
        // Its chat open: the session's selection is the bot's row.
        let state = RowState {
            selected: self.is_selection(&key),
            hovered: self.hovered.as_deref() == Some(id.as_str()),
            context: self.context_target.as_deref() == Some(id.as_str()),
            keyboard: self.list_focused,
            ..Default::default()
        };
        let name = bot.name.clone();
        let menu_name = bot.name.clone();
        let menu_target = id.clone();
        face_row(
            &line,
            crate::views::hermes_faces::face(
                ElementId::Name(format!("face-{id}").into()),
                &face,
                18.,
                false,
                true,
            ),
            state,
            vec![],
            t,
        )
        .when(self.is_cursor(&key), |d| d.aria_active_descendant())
        .on_hover(self.hover_listener(id, cx))
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            this.cursor = Some(KeyRow::Item(AreaItem::HermesBot(name.clone())));
            crate::views::hermes_rooms::open_bot(&this.stores, &name, cx);
        }))
        .on_mouse_down(
            MouseButton::Right,
            cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                cx.stop_propagation();
                this.show_context_menu(
                    menu_target.clone(),
                    crate::views::hermes_rooms::bot_menu(&menu_name, cx.l10n()),
                    ev.position,
                    window,
                    cx,
                );
            }),
        )
        .into_any_element()
    }

    /// A Group Chat: its bots' faces, its name, when it was last active;
    /// a dot when something was said since it was shown, a spinner while
    /// its bots work. A click opens it; "…" and its context menu offer
    /// Room Info…, Rename…, Stop All Work and Disband Room….
    fn room_row(
        &mut self,
        room: &HermesRoomDto,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let item = AreaItem::HermesRoom(room.id.clone());
        let id = area_item_id(&item);
        let key = KeyRow::Item(item.clone());
        let rooms = self.stores.hermes_rooms.read(cx);
        let faces: Vec<_> = HermesRoomsStore::faces(room)
            .iter()
            .map(|m| crate::views::hermes_faces::member_face(m, rooms))
            .collect();
        let (time, spoken) = room
            .updated_at_ms
            .map(|ms| dates::stamp(ms, now, &l))
            .unwrap_or_default();
        let mut description = vec![l.hermes_room_bot_count(room.members.len() as i64)];
        if !spoken.is_empty() {
            description.push(spoken);
        }
        if room.needs_you {
            description.push(l.hermes_room_needs_you());
        }
        let line = FaceLine {
            id: id.clone().into(),
            title: room.name.clone().into(),
            trailing: (!time.is_empty()).then(|| time.into()),
            description: Some(description.join(", ").into()),
            unread: crate::views::sidebar_model::room_marks(room).0,
            working: crate::views::sidebar_model::room_marks(room).1,
            reduce_motion: cx.reduce_motion(),
            unread_spoken: Some(l.desktop_unread().into()),
            working_spoken: Some(l.hermes_room_working().into()),
        };
        let hovered = self.hovered.as_deref() == Some(id.as_str());
        let actions = if hovered {
            let quoted = format!("\u{201c}{}\u{201d}", room.name);
            let this = cx.entity().downgrade();
            let (menu_id, target) = (room.id.clone(), id.clone());
            vec![
                RowAction::new(
                    format!("more-{id}"),
                    IconName::Ellipsis,
                    l.desktop_more_actions_for(&quoted),
                )
                .tooltip(l.more())
                .on_click(Rc::new(move |e, window, cx| {
                    cx.stop_propagation();
                    let (room_id, target, position) =
                        (menu_id.clone(), target.clone(), e.position());
                    this.update(cx, |s, cx| {
                        let menu = crate::views::hermes_rooms::native_menu(&s.stores, &room_id, cx);
                        s.show_context_menu(target, menu, position, window, cx)
                    })
                    .ok();
                })),
            ]
        } else {
            vec![]
        };
        let state = RowState {
            selected: self.is_selection(&key),
            hovered,
            context: self.context_target.as_deref() == Some(id.as_str()),
            keyboard: self.list_focused,
            ..Default::default()
        };
        let (menu_id, menu_target) = (room.id.clone(), id.clone());
        face_row(
            &line,
            crate::views::hermes_faces::stack(&format!("faces-{id}"), &faces, 20., true),
            state,
            actions,
            t,
        )
        .when(self.is_cursor(&key), |d| d.aria_active_descendant())
        .on_hover(self.hover_listener(id, cx))
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            this.cursor = Some(KeyRow::Item(item.clone()));
            let item = item.clone();
            this.stores
                .navigation
                .update(cx, |n, cx| n.open_item(item, cx));
        }))
        .on_mouse_down(
            MouseButton::Right,
            cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                cx.stop_propagation();
                let menu = crate::views::hermes_rooms::native_menu(&this.stores, &menu_id, cx);
                this.show_context_menu(menu_target.clone(), menu, ev.position, window, cx);
            }),
        )
        .into_any_element()
    }

    /// Shows `menu` at `position` for the row `target` (outlined while it
    /// is open).
    fn show_context_menu(
        &mut self,
        target: String,
        menu: NativeMenu,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.context_target = Some(target);
        cx.notify();
        menu.show(position, window, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
            this.update(cx, |s, cx| {
                s.context_target = None;
                cx.notify();
            })
            .ok();
        })
        .detach();
    }

    /// Opens Hermes session `session_id`'s menu at `position`, with the
    /// open chat's own items (the toolbar's More) before Delete….
    pub fn hermes_context_menu(
        &mut self,
        session_id: &str,
        open_items: Vec<(String, Box<dyn Action>)>,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(session) = self
            .stores
            .areas
            .read(cx)
            .hermes_session(session_id)
            .cloned()
        else {
            return;
        };
        let gateway = self.hermes_gateway(cx);
        let menu =
            crate::views::hermes_sessions::native_menu(&session, gateway, open_items, cx.l10n());
        let target = area_item_id(&AreaItem::HermesSession(session.id));
        self.context_target = Some(target);
        cx.notify();
        menu.show(position, window, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
            this.update(cx, |s, cx| {
                s.context_target = None;
                cx.notify();
            })
            .ok();
        })
        .detach();
    }

    /// The Hermes switcher: the saved connections, the one in use checked,
    /// then Hermes Settings…; with one connection, Settings › Hermes.
    pub fn hermes_connection_menu(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let admin = self.stores.hermes_admin.read(cx);
        let Some(list) = admin.connections.clone() else {
            return;
        };
        if list.connections.len() <= 1 {
            window.dispatch_action(Box::new(crate::actions::OpenHermesSettings), cx);
            return;
        }
        let mut menu = NativeMenu::new();
        for c in &list.connections {
            menu = menu.menu_with_check(
                c.name.clone(),
                c.active,
                Box::new(crate::actions::HermesSwitchConnection {
                    connection_id: c.id.clone(),
                }),
            );
        }
        menu.separator()
            .menu(
                l.desktop_hermes_settings_ellipsis(),
                Box::new(crate::actions::OpenHermesSettings),
            )
            .show(window.mouse_position(), window, cx);
    }

    /// Carries out `command` on Hermes session `session_id`: Rename here,
    /// in its row; the rest through the daemon.
    pub fn run_hermes(
        &mut self,
        session_id: &str,
        command: crate::views::hermes_sessions::HermesCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use crate::views::hermes_sessions::HermesCommand;
        if command == HermesCommand::Rename {
            self.start_rename_hermes(session_id, window, cx);
            return;
        }
        crate::views::hermes_sessions::run(&self.stores, session_id, command, window, cx);
    }

    /// Starts renaming Hermes session `session_id` in its row, which is
    /// shown first (its section open; Archived ticked for an archived
    /// one).
    pub fn start_rename_hermes(
        &mut self,
        session_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(session) = self
            .stores
            .areas
            .read(cx)
            .hermes_session(session_id)
            .cloned()
            .filter(|s| !s.hidden)
        else {
            return;
        };
        let item = AreaItem::HermesSession(session.id.clone());
        // Search lists chats alone, without the row the field is drawn in:
        // left first, as opening a session found leaves it.
        if !self.search.read(cx).value().is_empty() || self.stores.chat_list.read(cx).is_searching()
        {
            self.clear_search(window, cx);
        }
        // With Hermes beside the account, its own list.
        self.show_history(History::Hermes, cx);
        self.open_hermes_section_of(&session, cx);
        self.rebuild_if_needed(cx);
        // No row to draw the field in: nothing, rather than a field nobody
        // sees with the keyboard in it.
        if !self.rows.iter().any(|r| r.area_item() == Some(&item)) {
            return;
        }
        self.cursor = Some(KeyRow::Item(item.clone()));
        self.reveal_row(|r| r.area_item() == Some(&item));
        self.edit_name(
            NameTarget::HermesSession(session.id),
            session.title,
            window,
            cx,
        );
    }

    /// Opens or closes a heading of Hermes's list.
    pub fn toggle_hermes_group(&mut self, group: HermesGroup, cx: &mut Context<Self>) {
        self.stores
            .sections
            .update(cx, |s, cx| s.toggle_collapsed(group.key(), cx));
    }

    /// The Hermes connection in use, by id: Show Archived is kept per
    /// connection.
    fn hermes_connection_id(&self, cx: &App) -> Option<String> {
        self.stores
            .hermes_admin
            .read(cx)
            .active()
            .map(|c| c.id.clone())
    }

    /// Whether Hermes's list shows the archived sessions (Show Archived).
    pub fn hermes_archived(&self, cx: &App) -> bool {
        self.hermes_connection_id(cx)
            .is_some_and(|id| self.stores.sections.read(cx).shows_hermes_archived(&id))
    }

    /// What Hermes's filter menu offers and ticks, in its order. Show
    /// Archived is kept per connection: offered once the one in use is
    /// known.
    pub fn hermes_filters(&self, cx: &App) -> Vec<(HermesFilter, bool)> {
        let archived = self
            .hermes_connection_id(cx)
            .is_some()
            .then(|| (HermesFilter::Archived, self.hermes_archived(cx)));
        let runs = (
            HermesFilter::ScheduledRuns,
            self.stores
                .app_settings
                .read(cx)
                .settings()
                .hermes_show_scheduled_sessions,
        );
        archived.into_iter().chain([runs]).collect()
    }

    /// A filter menu item: Show Archived for this connection's list; Show
    /// Scheduled Runs as Settings › Hermes Agent sets it.
    pub fn set_hermes_filter(&mut self, filter: HermesFilter, on: bool, cx: &mut Context<Self>) {
        match filter {
            HermesFilter::Archived => {
                if let Some(id) = self.hermes_connection_id(cx) {
                    self.stores
                        .sections
                        .update(cx, |s, cx| s.set_hermes_archived(&id, on, cx));
                }
            }
            HermesFilter::ScheduledRuns => {
                crate::views::settings::hermes::set_show_scheduled_runs(&self.stores, on, cx)
            }
        }
    }

    /// Hermes's filter menu, under its button.
    fn hermes_filter_menu(&self, position: Point<Pixels>, window: &mut Window, cx: &mut App) {
        let l = cx.l10n().clone();
        let mut menu = NativeMenu::new();
        for (filter, on) in self.hermes_filters(cx) {
            let label = match filter {
                HermesFilter::Archived => l.desktop_hermes_show_archived(),
                HermesFilter::ScheduledRuns => l.hermes_show_scheduled_runs(),
            };
            menu = menu.menu_with_check(label, on, Box::new(HermesListFilter { filter, on: !on }));
        }
        menu.show(position, window, cx);
    }

    /// Opens what holds Hermes session `session`'s row: Pinned, or its
    /// date under Conversations; Archived, ticked, for an archived one.
    /// `false` when it cannot yet: Show Archived is kept per connection,
    /// so an archived session waits for the connection in use to be known.
    fn open_hermes_section_of(
        &mut self,
        session: &HermesSessionDto,
        cx: &mut Context<Self>,
    ) -> bool {
        if session.archived && self.hermes_connection_id(cx).is_none() {
            return false;
        }
        let keys: Vec<String> = if session.archived {
            self.set_hermes_filter(HermesFilter::Archived, true, cx);
            vec![HermesGroup::Archived.key().into()]
        } else if session.pinned {
            vec![Section::HermesPinned.key()]
        } else {
            let now = list_now();
            let date = self.stores.areas.read(cx).hermes.as_ref().and_then(|h| {
                let recent: Vec<&HermesSessionDto> =
                    h.sessions.iter().filter(|s| !s.pinned).collect();
                hermes_dated(&recent, &now)
                    .into_iter()
                    .find(|(_, list)| list.iter().any(|s| s.id == session.id))
                    .map(|(bucket, _)| Section::HermesDate(bucket).key())
            });
            std::iter::once(HermesGroup::Conversations.key().to_string())
                .chain(date)
                .collect()
        };
        self.stores.sections.update(cx, |s, cx| {
            s.set_collapsed(Area::Hermes.id(), false, cx);
            for key in &keys {
                s.set_collapsed(key, false, cx);
            }
        });
        true
    }

    /// Lists all of `area`, or its first few again.
    pub fn toggle_show_all(&mut self, area: Area, cx: &mut Context<Self>) {
        self.stores.sections.update(cx, |s, cx| {
            let all = !s.shows_all(area.id());
            s.set_show_all(area.id(), all, cx)
        });
    }

    fn header(
        &mut self,
        section: Section,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let label: SharedString = match section {
            Section::Pinned | Section::HermesPinned => l.pinned(),
            Section::Archived => l.archived(),
            Section::Date(DateBucket::Today) | Section::HermesDate(DateBucket::Today) => l.today(),
            Section::Date(DateBucket::Yesterday) | Section::HermesDate(DateBucket::Yesterday) => {
                l.yesterday()
            }
            Section::Date(DateBucket::Previous7Days)
            | Section::HermesDate(DateBucket::Previous7Days) => l.previous7_days(),
            Section::Date(DateBucket::Previous30Days)
            | Section::HermesDate(DateBucket::Previous30Days) => l.previous30_days(),
            Section::Date(DateBucket::Month { year, month })
            | Section::HermesDate(DateBucket::Month { year, month }) => {
                dates::month_title(year, month, &Local::now(), l.locale())
            }
            Section::Results => l.desktop_palette_results(),
        }
        .into();
        let date_id = |b: DateBucket| match b {
            DateBucket::Month { year, month } => format!("month-{year}-{month}"),
            b => format!("{b:?}").to_lowercase(),
        };
        let id = match section {
            Section::Date(b) => date_id(b),
            Section::HermesDate(b) => format!("hermes-{}", date_id(b)),
            Section::HermesPinned => "hermes-pinned".into(),
            other => format!("{other:?}").to_lowercase(),
        };
        let key = section.key();
        let expanded = section
            .collapsible()
            .then(|| !self.stores.sections.read(cx).is_collapsed(&key));
        let turn = heading_turn(
            &ElementId::Name(format!("turn-{id}").into()),
            expanded.unwrap_or(true),
            window,
            cx,
        );
        // The chats' own headings are the list's stops (where the Chats
        // heading stood), drawn as its selection while the keyboard is on
        // one.
        let stop =
            crate::views::sidebar_keys::chats_section(&section).then_some(KeyRow::Section(section));
        let state = stop.as_ref().map(|row| self.row_state(row, ""));
        let header = heading_row(&id, &label, expanded, turn, None, state, t)
            .when(stop.as_ref().is_some_and(|row| self.is_cursor(row)), |d| {
                d.aria_active_descendant()
            });
        // The chats' own headings carry the Chats menu ("…" on hover, and a
        // right-click) while there is no Chats heading to carry it.
        let chats_side = matches!(
            section,
            Section::Pinned | Section::Date(_) | Section::Archived
        ) && !self.rows.iter().any(|r| {
            matches!(
                r,
                SidebarItem::AreaHeader {
                    area: Area::Chats,
                    ..
                }
            )
        });
        // The first of them shows it always, so it can be found and tabbed
        // to (Full Keyboard Access); the others on hover.
        let first = chats_side
            && self
                .rows
                .iter()
                .find(|r| {
                    matches!(
                        r,
                        SidebarItem::Header(
                            Section::Pinned | Section::Date(_) | Section::Archived,
                            _
                        )
                    )
                })
                .is_some_and(|r| matches!(r, SidebarItem::Header(s, _) if *s == section));
        let header = if chats_side {
            header
                .group(CHATS_HEADING_GROUP)
                .child(self.chats_menu_button(first, cx))
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(|this, ev: &MouseDownEvent, window, cx| {
                        cx.stop_propagation();
                        this.chats_menu(ev.position, window, cx);
                    }),
                )
        } else {
            header
        };
        let header = if expanded.is_some() {
            header.on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                if crate::views::sidebar_keys::chats_section(&section) {
                    this.cursor = Some(KeyRow::Section(section));
                }
                this.stores
                    .sections
                    .update(cx, |s, cx| s.toggle_collapsed(&key, cx));
            }))
        } else {
            header
        };
        // A date section takes a chat dragged out of its folder.
        if matches!(section, Section::Date(_)) {
            let hover = t.roles.selected;
            header
                .can_drop(|d, _, _| {
                    d.downcast_ref::<DraggedChat>()
                        .is_some_and(|d| d.folder_id.is_some() || d.chat_ids.len() > 1)
                })
                .drag_over::<DraggedChat>(move |s, _, _, _| s.bg(hover))
                .on_drop(cx.listener(|this, d: &DraggedChat, _, cx| this.drop_on(None, d, cx)))
                .into_any_element()
        } else {
            header.into_any_element()
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn folder(
        &mut self,
        folder: &FolderSummary,
        depth: usize,
        place: Option<&TreePlace>,
        expanded: bool,
        count: usize,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let id = folder.id.clone();
        let row = KeyRow::Folder(folder.id.clone());
        let state = RowState {
            selected: self.is_selection(&row),
            hovered: self.hovered.as_deref() == Some(&folder.id),
            keyboard: self.list_focused,
            drop_target: self.drop_target.as_deref() == Some(folder.id.as_str()),
            ..Default::default()
        };
        let hover = with_alpha(t.roles.selected_icon, if t.dark { 0.3 } else { 0.16 });
        let (toggle_id, drop_id, hover_id, target, menu_id, move_id) = (
            id.clone(),
            id.clone(),
            id.clone(),
            id.clone(),
            id.clone(),
            id.clone(),
        );
        // A shared folder's chats load when it opens; until then its count
        // is not known. Only a folder chats may be put in takes a drop.
        let known = !folder.shared || self.stores.chat_list.read(cx).has_folder_contents(&id);
        let writable = folder.can_write;
        let cursor = self.cursor.as_ref() == Some(&row);
        let field = self.name_field_for(&NameTarget::Folder(id.clone()), t, cx);
        let renaming = field.is_some();
        folder_row(
            &FolderLine {
                id: folder.id.clone().into(),
                name: folder.name.clone().into(),
                count: known.then_some(count),
                count_label: l.desktop_chat_count(count as i64).into(),
                expanded,
                badge: folder.shared.then(|| l.shared_badge().into()),
                emoji: folder.icon.clone().map(Into::into),
            },
            place,
            state,
            field,
            t,
        )
        .aria_level(depth + 1)
        .when(cursor && self.list_focused, |d| d.aria_active_descendant())
        .on_hover(cx.listener(move |this, on: &bool, _, cx| this.set_hovered(&hover_id, *on, cx)))
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            // A click in its own name field edits the name.
            if renaming {
                return;
            }
            this.cursor = Some(KeyRow::Folder(toggle_id.clone()));
            this.stores
                .chat_list
                .update(cx, |c, cx| c.toggle_folder(&toggle_id, cx));
        }))
        .on_mouse_down(
            MouseButton::Right,
            cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                // Not the list's own menu as well.
                cx.stop_propagation();
                this.folder_menu(&menu_id, expanded, ev.position, window, cx)
            }),
        )
        .can_drop(move |d, _, _| {
            writable
                && d.downcast_ref::<DraggedChat>()
                    .is_some_and(|d| accepts(d, &target))
        })
        .drag_over::<DraggedChat>(move |s, _, _, _| s.bg(hover))
        // Track the folder under the drag: outlined, and a closed one
        // springs open after a moment.
        .on_drag_move(
            cx.listener(move |this, e: &DragMoveEvent<DraggedChat>, _, cx| {
                let over = e.bounds.contains(&e.event.position);
                let takes = writable && accepts(e.drag(cx), &move_id);
                this.drag_over_folder(&move_id, over && takes, !expanded, cx);
            }),
        )
        .on_drop(cx.listener(move |this, d: &DraggedChat, _, cx| {
            this.end_drag(cx);
            this.drop_on(Some(drop_id.clone()), d, cx)
        }))
        .into_any_element()
    }

    /// The inline name field, when `target` is what it edits: a field
    /// filling the title's place, outlined in the focus colour, as Finder
    /// edits a name.
    fn name_field_for(
        &self,
        target: &NameTarget,
        t: &ConduitTheme,
        cx: &App,
    ) -> Option<AnyElement> {
        let rename = self.renaming.as_ref().filter(|r| &r.target == target)?;
        let l = cx.l10n();
        let (placeholder, ax_id) = match target {
            NameTarget::Chat(id) => (l.desktop_rename_prompt(), format!("rename-{id}")),
            NameTarget::Folder(id) => (l.folder_name(), format!("rename-folder-{id}")),
            NameTarget::HermesSession(id) => {
                (l.hermes_session_name_hint(), format!("rename-hermes-{id}"))
            }
            NameTarget::NewFolder { .. } => (l.folder_name(), "new-folder-name".to_string()),
        };
        Some(
            div()
                .flex_1()
                .min_w_0()
                .h(px(t.metrics.row_height - 6.))
                .px(px(5.))
                .flex()
                .items_center()
                .rounded(px(5.))
                // The composer's raised tone in dark (#181818), not the
                // column's #000, which read as a hole in the sidebar.
                .bg(conduit_components::views::kit::raised_fill(t))
                .border_1()
                .border_color(t.roles.focus)
                .child(
                    bare_input(&rename.input, placeholder, t.metrics.control)
                        .accessibility_id(SharedString::from(ax_id)),
                )
                .into_any_element(),
        )
    }

    /// The row of a folder being made: a folder glyph and its name field,
    /// where the folder will be.
    fn new_folder_row(
        &mut self,
        parent: Option<&str>,
        depth: usize,
        place: Option<&TreePlace>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let target = NameTarget::NewFolder {
            parent: parent.map(String::from),
        };
        let field = self.name_field_for(&target, t, cx);
        let l = cx.l10n();
        folder_row(
            &FolderLine {
                id: "new".into(),
                name: SharedString::default(),
                count: None,
                count_label: SharedString::default(),
                expanded: false,
                badge: None,
                emoji: None,
            },
            place,
            RowState::default(),
            field,
            t,
        )
        .aria_label(SharedString::from(l.desktop_new_folder()))
        .aria_level(depth + 1)
        .into_any_element()
    }

    fn set_hovered(&mut self, id: &str, on: bool, cx: &mut Context<Self>) {
        let next = if on {
            Some(id.to_string())
        } else if self.hovered.as_deref() == Some(id) {
            None
        } else {
            return;
        };
        if self.hovered != next {
            self.hovered = next;
            cx.notify();
        }
    }

    /// Whether chat `chat`'s row shows the Unread dot: not on the chat on
    /// screen, which is being read, whichever row the keyboard stands on,
    /// unless it was marked unread here, until it is read again.
    fn shows_unread(&self, chat: &ChatSummary, cx: &App) -> bool {
        chat.unread
            && (self.stores.navigation.read(cx).selected_chat() != Some(chat.id.as_str())
                || self
                    .stores
                    .chat_list
                    .read(cx)
                    .marked_unread_here
                    .contains(&chat.id))
    }

    /// Chat `chat`'s row as the list draws it, and its state.
    fn chat_row_model(
        &self,
        chat: &ChatSummary,
        depth: usize,
        now: &DateTime<Local>,
        cx: &App,
    ) -> (ChatRow, RowState) {
        let l = cx.l10n();
        let id = chat.id.clone();
        // Dated the one way (as Notes dates its notes); under a date heading
        // (an unfiled chat's section) a date needs only its day and month.
        let dated = if depth == 0 && !chat.pinned && !chat.archived {
            dates::Dated::ByHeading
        } else {
            dates::Dated::Alone
        };
        let (time, spoken) = dates::stamp_in(chat.updated_at_ms, now, dated, l);
        // A paused reply waits on a card that shows in this chat only.
        let waits = self.stores.ui_requests.read(cx).waits_in_chat(&chat.id);
        let row = ChatRow {
            id: id.clone().into(),
            title: display_title(&chat.title, l),
            time: time.into(),
            time_spoken: spoken.into(),
            pinned: chat.pinned,
            streaming: false,
            working: false,
            reduce_motion: false,
            status: None,
            // Another user's chat in a shared folder: opened and read,
            // nothing else (the server refuses every change to it).
            note: chat.read_only.then(|| l.read_only().into()),
            unread: self.chat_marked(chat, cx),
            unread_spoken: Some(if waits {
                l.hermes_room_needs_you().into()
            } else {
                l.desktop_unread().into()
            }),
        };
        let state = RowState {
            selected: self.is_selection(&KeyRow::Chat(id.clone())),
            hovered: self.hovered.as_deref() == Some(id.as_str()),
            context: self.context_target.as_deref() == Some(id.as_str()),
            drop_target: false,
            // A read-only chat takes no bulk change either: no checkbox.
            checked: self
                .selecting
                .as_ref()
                .filter(|_| self.checkboxes && !chat.read_only)
                .map(|s| s.contains(&id)),
            keyboard: self.list_focused,
        };
        (row, state)
    }

    #[allow(clippy::too_many_arguments)]
    fn chat(
        &mut self,
        chat: &ChatSummary,
        depth: usize,
        place: Option<&TreePlace>,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let id = chat.id.clone();
        let read_only = chat.read_only;
        let (row, state) = self.chat_row_model(chat, depth, now, cx);
        let title = row.title.clone();
        let key_row = KeyRow::Chat(id.clone());
        let cursor = self.cursor.as_ref() == Some(&key_row);
        let hovered = state.hovered;
        let checked = state.checked;
        let in_selection = self.selecting.as_ref().is_some_and(|s| s.contains(&id));
        let field = self.name_field_for(&NameTarget::Chat(id.clone()), t, cx);
        // Hovering shows "…" alone, in place of the date: the commands are
        // in its menu (the row's context menu), as Mail's and Notes' rows
        // keep them, so the title keeps its room.
        let actions = if hovered && field.is_none() && !read_only {
            let quoted = format!("\u{201c}{title}\u{201d}");
            let this = cx.entity().downgrade();
            let menu_id = id.clone();
            vec![
                RowAction::new(
                    format!("more-{id}"),
                    IconName::Ellipsis,
                    l.desktop_more_actions_for(&quoted),
                )
                .tooltip(l.more())
                .on_click(Rc::new(move |e, window, cx| {
                    // The row under the button would open the chat too.
                    cx.stop_propagation();
                    let (id, position) = (menu_id.clone(), e.position());
                    this.update(cx, |s, cx| s.context_menu(&id, position, window, cx))
                        .ok();
                })),
            ]
        } else {
            vec![]
        };
        let (hover_id, click_id, menu_id) = (id.clone(), id.clone(), id.clone());
        let mut el = chat_row(&row, state, place, actions, field, t)
            .aria_level(depth + 1)
            .when(cursor && self.list_focused, |d| d.aria_active_descendant())
            .on_hover(
                cx.listener(move |this, on: &bool, _, cx| this.set_hovered(&hover_id, *on, cx)),
            )
            .on_click(cx.listener(move |this, ev: &ClickEvent, window, cx| {
                this.click(&click_id, ev, window, cx)
            }))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                    // Not the list's own menu as well.
                    cx.stop_propagation();
                    this.context_menu(&menu_id, ev.position, window, cx)
                }),
            );
        if let Some(checked) = checked {
            el = el
                .role(Role::CheckBox)
                .aria_toggled(if checked {
                    Toggled::True
                } else {
                    Toggled::False
                })
                .aria_label(SharedString::from(l.desktop_select_chat(&title)));
        }
        // A selected chat drags the whole selection along; another drags
        // alone (with checkboxes, only the checked ones drag).
        let drags_selection = in_selection;
        let may_drag = self.selecting.is_none() || !self.checkboxes || drags_selection;
        if self.renaming.is_none() && may_drag && !read_only {
            let chat_ids = if drags_selection {
                self.selecting.iter().flatten().cloned().collect()
            } else {
                vec![id.clone()]
            };
            let dragged = DraggedChat {
                chat_id: id.clone(),
                title,
                folder_id: chat.folder_id.clone(),
                chat_ids,
                grab: Point::default(),
            };
            el = el.on_drag(dragged, |d: &DraggedChat, grab: Point<Pixels>, _, cx| {
                cx.new(|_| DraggedChat { grab, ..d.clone() })
            });
        }
        el.into_any_element()
    }

    /// A search hit, on a chat row's own metrics: its height (and the
    /// list's pitch), the title where every row's title starts, the date in
    /// the same slot, and the words that matched marked as the ⌘K palette
    /// marks them. A hit whose match is in the conversation, not the title,
    /// adds the matching line under it.
    fn search_hit(
        &mut self,
        hit: &ChatSearchHit,
        now: &DateTime<Local>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let id = hit.chat_id.clone();
        let title = display_title(&hit.title, &l);
        let (time, spoken) = dates::stamp(hit.updated_at_ms, now, &l);
        let key_row = KeyRow::Chat(id.clone());
        let selected = self.is_selection(&key_row);
        let cursor = self.cursor.as_ref() == Some(&key_row);
        let snippet = visible_snippet(hit);
        let query = hit_query(self.stores.chat_list.read(cx), self.shown_history(cx));
        let label = match &snippet {
            Some((text, _)) => format!("{title}, {text}"),
            None => title.to_string(),
        };
        let click_id = id.clone();
        let key = selected && self.list_focused;
        let ink = on_selection(r.sidebar_text, t, key);
        let subtle = if selected {
            on_selection(r.selected_text_subtle, t, key)
        } else {
            r.sidebar_text_subtle
        };
        let mut mark = match_highlight(t, ink);
        if key {
            // The palette's wash would vanish on the inverted fill.
            mark.background_color = Some(with_alpha(ink, 0.25));
        }
        let marked = |text: SharedString, ranges: Vec<std::ops::Range<usize>>| {
            StyledText::new(text)
                .with_highlights(ranges.into_iter().map(|rg| (rg, mark)).collect::<Vec<_>>())
        };
        let title_marks = find_words(&title, &query);
        let fill = selection_fill(t, self.list_focused);
        // A chat row's height; a snippet adds its line (as `row_height`).
        let height = m.row_height + if snippet.is_some() { SNIPPET_LINE } else { 0. };
        // Where a chat row's title starts: past its status column.
        let text_inset = ROW_CONTENT_INSET + ROW_STATUS_GUTTER;
        div()
            .id(ElementId::Name(format!("hit-{id}").into()))
            .role(Role::TreeItem)
            .aria_label(SharedString::from(label))
            .aria_description(SharedString::from(spoken))
            .aria_selected(spoken_selection(selected, self.list_focused))
            .when(cursor && self.list_focused, |d| d.aria_active_descendant())
            .w_full()
            .h(px(height))
            .pl(px(text_inset))
            .pr(px(ROW_CONTENT_INSET))
            .flex()
            .flex_col()
            .justify_center()
            .rounded(t.row_radius())
            .sidebar_selection(selected, self.list_focused, t)
            .when(!selected, |d| d.hover(|s| s.bg(r.hover)))
            .active(|s| {
                s.bg(conduit_components::views::focus::pressed_fill(
                    if selected { fill } else { r.hover },
                    t,
                ))
            })
            .cursor_pointer()
            .child(
                div()
                    .h(px(m.row_height))
                    .flex()
                    .flex_none()
                    .items_center()
                    .gap(px(8.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(px(m.control))
                            .text_color(ink)
                            .child(marked(title.clone(), title_marks)),
                    )
                    .child(
                        div()
                            .flex_none()
                            .min_w(px(ROW_ACTION_SLOT))
                            .flex()
                            .justify_end()
                            .text_size(px(m.small))
                            .text_color(subtle)
                            .child(time),
                    ),
            )
            .when_some(snippet, |d, (text, ranges)| {
                d.child(
                    div()
                        .mt(px(-SNIPPET_LIFT))
                        .pb(px(SNIPPET_LIFT))
                        .truncate()
                        .text_size(px(m.caption))
                        .text_color(subtle)
                        .child(marked(text.into(), ranges)),
                )
            })
            .on_click(cx.listener(move |this, ev: &ClickEvent, window, cx| {
                this.click(&click_id, ev, window, cx)
            }))
            .into_any_element()
    }

    // The keyboard.

    /// Whether the keyboard is in the source list (its destination rows
    /// included).
    pub fn list_has_focus(&self, window: &Window) -> bool {
        self.list_focus.is_focused(window)
    }

    /// Next (or Previous) Area from the search field or the list: the stop
    /// after the list (or before the sidebar's top row), never one of
    /// them. Anywhere else in the sidebar (a bottom bar button) the
    /// window's own move goes on as it would.
    fn leave_sidebar(&mut self, forward: bool, window: &mut Window, cx: &mut Context<Self>) {
        let search = gpui_kit::Focusable::focus_handle(self.search.read(cx), cx);
        let from_source = search.is_focused(window) || self.list_has_focus(window);
        if !from_source {
            cx.propagate();
            return;
        }
        cx.stop_propagation();
        if forward {
            self.list_focus.clone().focus(window, cx);
            window.focus_next(cx);
        } else {
            self.head_focus.clone().focus(window, cx);
            window.focus_prev(cx);
        }
    }

    /// A key down in the list or on the top rows.
    fn on_list_key(&mut self, ev: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        // A row's name field passes on the keys it has no use for
        // (Return, ↑ and ↓, ← at its start): they are not the list's.
        if !self.list_has_focus(window) {
            return;
        }
        let k = &ev.keystroke;
        let m = &k.modifiers;
        // Switch History: the other history's list, the keyboard in it.
        if crate::keymap::pressed_is(
            k,
            &crate::keymap::area_stroke(crate::keymap::AreaKey::SwitchHistory),
        ) && self.shown_history(cx).is_some()
        {
            self.switch_history(cx);
            cx.stop_propagation();
            return;
        }
        if m.shift && !(m.platform || m.alt || m.control) {
            if let Some(key) = ListKey::from_key(&k.key) {
                self.extend(key, cx);
                cx.stop_propagation();
            }
            return;
        }
        if m.platform || m.alt || m.control || m.shift {
            return;
        }
        if let Some(key) = ListKey::from_key(&k.key) {
            self.key(key, cx);
            cx.stop_propagation();
        } else if k.key == "enter" {
            self.confirm(window, cx);
            cx.stop_propagation();
        }
    }

    /// The list's one selection: while it has focus, the row the arrows
    /// stand on (a folder or footer row too); otherwise the open chat.
    pub fn selection(&self, cx: &App) -> Option<KeyRow> {
        if self.list_focused
            && let Some(KeyRow::Top(row)) = &self.cursor
            && self.listed_top(cx).contains(row)
        {
            return self.cursor.clone();
        }
        selection_row(
            &self.rows,
            self.list_focused,
            self.cursor.as_ref(),
            self.open_row(cx).as_ref(),
        )
    }

    /// The row standing for what the main window shows.
    fn open_row(&self, cx: &App) -> Option<KeyRow> {
        let top = self.listed_top(cx);
        row_of_selection(self.stores.navigation.read(cx).selection(), &top, &|item| {
            self.has_row(item, cx)
        })
        .map(|row| {
            // A Bot Chat (a session no list shows) is its bot's row.
            match &row {
                KeyRow::Item(AreaItem::HermesSession(session))
                    if index_of(&self.rows, &row).is_none() =>
                {
                    self.stores
                        .hermes_rooms
                        .read(cx)
                        .bot_of_session(session)
                        .map(|b| KeyRow::Item(AreaItem::HermesBot(b.name.clone())))
                        .unwrap_or(row)
                }
                _ => row,
            }
        })
    }

    /// Whether `row` is drawn selected this frame: one of several selected
    /// chats, else the list's one selection.
    fn is_selection(&self, row: &KeyRow) -> bool {
        if let Some(set) = self.selecting.as_ref().filter(|_| !self.checkboxes) {
            return row.chat_id().is_some_and(|id| set.contains(id));
        }
        self.selected_row.as_ref() == Some(row)
    }

    // Dragging chats onto folders.

    /// The pointer moved over (`over`) or off folder `id` during a drag of
    /// chats it takes; a closed one (`closed`) springs open after
    /// [`SPRING_LOAD_DELAY`] under the pointer.
    fn drag_over_folder(&mut self, id: &str, over: bool, closed: bool, cx: &mut Context<Self>) {
        let here = self.drop_target.as_deref() == Some(id);
        if over && !here {
            self.drop_target = Some(id.to_string());
            self.spring = closed.then(|| {
                let folder = id.to_string();
                let task = cx.spawn(async move |this: WeakEntity<Self>, cx| {
                    cx.background_executor().timer(SPRING_LOAD_DELAY).await;
                    this.update(cx, |s, cx| s.spring_open(&folder, cx)).ok();
                });
                (id.to_string(), task)
            });
            cx.notify();
        } else if !over && here {
            self.drop_target = None;
            self.spring = None;
            cx.notify();
        }
    }

    /// The spring-load timer fired: open the folder still under the drag.
    fn spring_open(&mut self, id: &str, cx: &mut Context<Self>) {
        let still = self.drop_target.as_deref() == Some(id)
            && self.spring.as_ref().is_some_and(|(f, _)| f == id)
            && cx.has_active_drag();
        self.spring = None;
        if still && !self.stores.chat_list.read(cx).is_expanded(id) {
            self.stores
                .chat_list
                .update(cx, |c, cx| c.toggle_folder(id, cx));
        }
    }

    /// The drag ended (dropped, or let go elsewhere).
    fn end_drag(&mut self, cx: &mut Context<Self>) {
        if self.drop_target.take().is_some() | self.spring.take().is_some() {
            cx.notify();
        }
    }

    /// The folder a drag would drop into (tests and the capture read it).
    pub fn drop_target(&self) -> Option<&str> {
        self.drop_target.as_deref()
    }

    /// Moves focus into the list (Tab does too), the cursor on the open
    /// chat.
    pub fn focus_list(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.list_focus.focus(window, cx);
        self.ensure_cursor(cx);
        cx.notify();
    }

    /// Whether the search field shows: opened (the search button, Edit ›
    /// Find), or holding a query (one typed, or the palette's).
    pub fn search_shown(&self, cx: &App) -> bool {
        self.search_open || !self.search.read(cx).value().is_empty()
    }

    /// Edit › Find… (⌥⌘F): the search field opened in place, its text
    /// selected; Esc gives the keyboard back to where it was.
    pub fn focus_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let field = gpui_kit::Focusable::focus_handle(self.search.read(cx), cx);
        if !field.is_focused(window) {
            // Not a name field: it saves and goes as the search takes the
            // keyboard, so it is nowhere to come back to.
            let name_field = self
                .renaming
                .as_ref()
                .map(|r| gpui_kit::Focusable::focus_handle(r.input.read(cx), cx));
            self.search_restore = window
                .focused(cx)
                .filter(|h| name_field.as_ref() != Some(h));
        }
        self.search_open = true;
        self.search.update(cx, |s, cx| {
            s.focus(window, cx);
            s.select_all(window, cx);
        });
        cx.notify();
    }

    /// The search button: opens the field (as Find), or closes it, its
    /// query cleared.
    pub fn toggle_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.search_shown(cx) {
            self.close_search(window, cx);
        } else {
            self.focus_search(window, cx);
        }
    }

    /// Closes the search field, its query cleared, and gives the keyboard
    /// back to where it was when the field opened (the message field when
    /// that is gone).
    pub fn close_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let field = gpui_kit::Focusable::focus_handle(self.search.read(cx), cx);
        let had_keyboard = field.is_focused(window);
        self.clear_search(window, cx);
        self.search_open = false;
        let restore = self.search_restore.take();
        if had_keyboard {
            match restore.filter(|h| *h != field) {
                Some(h) => h.focus(window, cx),
                None => window.dispatch_action(Box::new(FocusComposer), cx),
            }
        }
        cx.notify();
    }

    /// Esc in the search field: clears a query, as NSSearchField's cancel
    /// does; in an empty field, closes it and gives the keyboard back.
    pub fn escape_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.search.read(cx).value().is_empty() {
            self.close_search(window, cx);
        } else {
            self.clear_search(window, cx);
        }
    }

    /// Esc while the search field has focus: [`Self::escape_search`], and
    /// the key goes no further (the app's Esc is Stop Generating, which
    /// would otherwise take it first and stop a reply).
    fn escape_search_field(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window) {
            self.escape_search(window, cx);
            cx.stop_propagation();
        }
    }

    /// Searches for `query`, as if typed in the search field.
    pub fn search_for(&mut self, query: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.search_open = true;
        self.search
            .update(cx, |s, cx| s.set_value(query.to_string(), window, cx));
        let query = query.to_string();
        self.stores
            .chat_list
            .update(cx, |c, cx| c.set_query(query, cx));
    }

    /// Going somewhere (Go, or a destination's row) ends a search: search
    /// lists chats alone, and the sections come back first.
    fn end_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let field = gpui_kit::Focusable::focus_handle(self.search.read(cx), cx);
        let had_keyboard = field.is_focused(window);
        if !self.search.read(cx).value().is_empty() || self.stores.chat_list.read(cx).is_searching()
        {
            self.clear_search(window, cx);
        }
        self.search_open = false;
        self.search_restore = None;
        // The field goes: the keyboard goes to the list acted in, never
        // stays on a field no longer drawn.
        if had_keyboard {
            self.list_focus.focus(window, cx);
        }
    }

    /// The search field's ⓧ (or Esc): empties it, the list back.
    pub fn clear_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.search.update(cx, |s, cx| s.set_value("", window, cx));
        self.stores
            .chat_list
            .update(cx, |c, cx| c.set_query(String::new(), cx));
    }

    /// The row the keyboard stands on (tests and the capture read it).
    pub fn cursor(&self) -> Option<&KeyRow> {
        self.cursor.as_ref()
    }

    fn ensure_cursor(&mut self, cx: &App) {
        let top = self.listed_top(cx);
        let listed = |row: &KeyRow, rows: &[SidebarItem]| match row {
            KeyRow::Top(t) => top.contains(t),
            row => index_of(rows, row).is_some(),
        };
        if !self.cursor.as_ref().is_some_and(|c| listed(c, &self.rows)) {
            let open = self.open_row(cx);
            self.cursor = match open {
                Some(row @ KeyRow::Top(_)) => Some(row),
                open => initial_cursor(&self.rows, open.as_ref()),
            };
        }
    }

    /// An arrow key in the list.
    pub fn key(&mut self, key: ListKey, cx: &mut Context<Self>) {
        // A plain arrow goes back to one selection, as in Finder.
        if self.has_multiple_selection() {
            self.end_selection(cx);
        }
        self.ensure_cursor(cx);
        let top = self.listed_top(cx);
        match navigate_all(&top, &self.rows, self.cursor.as_ref(), key) {
            // A destination opens as an item does; New Chat waits for
            // Return.
            ListMove::Top(row) => {
                self.cursor = Some(KeyRow::Top(row));
                self.open_top(row, cx);
                if let Some(ix) = index_of(&self.rows, &KeyRow::Top(row)) {
                    self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
                }
            }
            ListMove::Cursor(ix) => {
                let Some(row) = KeyRow::of(&self.rows[ix]) else {
                    return;
                };
                self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
                if let Some(id) = row.chat_id() {
                    match crate::stores::navigation::hermes_session_of(id) {
                        Some(session) => {
                            self.open_hermes_item(AreaItem::HermesSession(session.to_string()), cx)
                        }
                        None => {
                            let id = id.to_string();
                            self.stores.navigation.update(cx, |n, cx| n.open(id, cx));
                        }
                    }
                } else if let KeyRow::Item(item) = &row
                    // A bot's row opens its chat on Return or a click
                    // only: passing over it makes nothing.
                    && !matches!(item, AreaItem::HermesBot(_))
                {
                    self.open_hermes_item(item.clone(), cx);
                }
                self.cursor = Some(row);
            }
            ListMove::Toggle(folder) => {
                self.stores
                    .chat_list
                    .update(cx, |c, cx| c.toggle_folder(&folder, cx));
            }
            ListMove::ToggleArea(area) => self.toggle_area(area, cx),
            ListMove::ToggleGroup(group) => self.toggle_group(group, cx),
            ListMove::ToggleHermesGroup(group) => self.toggle_hermes_group(group, cx),
            ListMove::ToggleSection(section) => {
                let key = section.key();
                self.stores
                    .sections
                    .update(cx, |s, cx| s.toggle_collapsed(&key, cx));
            }
            ListMove::Stay => {}
        }
        cx.notify();
    }

    /// ⇧↑ or ⇧↓ in the list: the cursor moves to the chat before or after,
    /// and the selection runs from the anchor to it (Finder's and Mail's
    /// extend-selection keys).
    pub fn extend(&mut self, key: ListKey, cx: &mut Context<Self>) {
        if !matches!(key, ListKey::Up | ListKey::Down) || !self.bulk_supported(cx) {
            return;
        }
        self.ensure_cursor(cx);
        let Some(mut at) = self.cursor.as_ref().and_then(|c| index_of(&self.rows, c)) else {
            return;
        };
        // The range starts where the cursor stood, unless one is under way.
        if !self.has_multiple_selection() {
            self.anchor = self
                .cursor
                .as_ref()
                .and_then(|c| c.chat_id())
                .map(String::from);
        }
        // On to the next chat row, past folders and footers.
        let to = loop {
            match navigate(&self.rows, Some(at), key) {
                ListMove::Cursor(ix) => {
                    at = ix;
                    if let Some(id) =
                        KeyRow::of(&self.rows[ix]).and_then(|k| k.chat_id().map(String::from))
                    {
                        break id;
                    }
                }
                _ => return,
            }
        };
        self.scroll.scroll_to_item(at, ScrollStrategy::Nearest);
        self.cursor = Some(KeyRow::Chat(to.clone()));
        self.pick_chat(&to, Pick::Range, cx);
    }

    /// Return in the list: on to the composer from a chat; a folder's name
    /// is edited in place, as Finder renames on Return (another user's
    /// folder, which takes no rename, opens or closes instead).
    fn confirm(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.ensure_cursor(cx);
        match self.cursor.clone() {
            Some(KeyRow::Folder(id)) if self.owns_folder(&id, cx) => {
                self.start_rename_folder(&id, window, cx);
            }
            Some(KeyRow::Folder(id)) => {
                self.stores
                    .chat_list
                    .update(cx, |c, cx| c.toggle_folder(&id, cx));
            }
            Some(KeyRow::LoadMore) => {
                self.stores.chat_list.update(cx, |c, cx| c.load_more(cx));
            }
            Some(KeyRow::LoadMoreArchived) => {
                self.stores
                    .chat_list
                    .update(cx, |c, cx| c.load_more_archived(cx));
            }
            Some(KeyRow::Area(area)) => self.toggle_area(area, cx),
            Some(KeyRow::Group(group)) => self.toggle_group(group, cx),
            Some(KeyRow::HermesGroup(group)) => self.toggle_hermes_group(group, cx),
            Some(KeyRow::Section(section)) => {
                let key = section.key();
                self.stores
                    .sections
                    .update(cx, |s, cx| s.toggle_collapsed(&key, cx));
            }
            Some(KeyRow::Model(model_id)) => {
                window.dispatch_action(Box::new(crate::actions::NewChatWithModel { model_id }), cx)
            }
            Some(KeyRow::ShowAll(area)) => self.toggle_show_all(area, cx),
            Some(KeyRow::Item(AreaItem::HermesBot(name))) => {
                crate::views::hermes_rooms::open_bot(&self.stores, &name, cx);
            }
            Some(KeyRow::HermesConnection) => self.hermes_connection_menu(window, cx),
            Some(KeyRow::Top(row)) => self.activate_top(row, window, cx),
            Some(KeyRow::HermesScheduledHidden) => {
                crate::views::settings::hermes::set_show_scheduled_runs(&self.stores, true, cx);
            }
            // Opened again: one marked unread here is read.
            Some(KeyRow::Item(item @ AreaItem::HermesSession(_))) => {
                self.open_hermes_item(item, cx)
            }
            // Already shown in its pane.
            Some(KeyRow::Item(_)) => {}
            Some(KeyRow::Chat(_)) | None => {
                window.dispatch_action(Box::new(FocusComposer), cx);
            }
        }
    }

    /// Whether `folder_id` is the account's own folder (renamed and deleted
    /// by its owner only).
    fn owns_folder(&self, folder_id: &str, cx: &App) -> bool {
        self.stores
            .chat_list
            .read(cx)
            .folder(folder_id)
            .is_some_and(|f| !f.shared)
    }

    /// Whether New Folder is offered: an Open WebUI account whose server
    /// has folders on.
    pub fn can_make_folders(&self, cx: &App) -> bool {
        self.has_server(cx) && self.stores.chat_list.read(cx).folders_enabled()
    }

    /// The commands a folder's menu offers, in order (`None`: a
    /// separator), as Finder's and Mail's: new things in it, then its name
    /// and disclosure, then Delete apart at the end. Another user's folder
    /// offers only what its grant allows (a chat or subfolder in it with a
    /// write grant), never rename or delete.
    pub fn folder_menu_items(
        &self,
        folder: &FolderSummary,
        expanded: bool,
        cx: &App,
    ) -> Vec<Option<(String, FolderCommand)>> {
        let l = cx.l10n();
        let own = !folder.shared;
        let mut items = vec![];
        if folder.can_write {
            items.push(Some((l.desktop_folder_new_chat(), FolderCommand::NewChat)));
            if self.can_make_folders(cx) {
                items.push(Some((
                    l.desktop_new_subfolder(),
                    FolderCommand::NewSubfolder,
                )));
            }
            items.push(None);
        }
        // Its settings: the owner's name and icon, a writer's project
        // defaults (as mobile's folder page); sharing for the owner (the
        // sheet says when the server allows none).
        if offers_folder_settings(folder) {
            items.push(Some((
                l.desktop_folder_settings_menu(),
                FolderCommand::Settings,
            )));
        }
        if own && self.has_server(cx) {
            items.push(Some((l.desktop_share_folder_menu(), FolderCommand::Share)));
        }
        if own || folder.can_write {
            items.push(None);
        }
        if own {
            items.push(Some((l.desktop_rename_ellipsis(), FolderCommand::Rename)));
        }
        items.push(Some((
            if expanded {
                l.desktop_folder_collapse()
            } else {
                l.desktop_folder_expand()
            },
            FolderCommand::Toggle,
        )));
        if own {
            items.push(None);
            items.push(Some((
                l.desktop_delete_folder_ellipsis(),
                FolderCommand::Delete,
            )));
        }
        items
    }

    /// A folder's right-click menu ([`Self::folder_menu_items`]).
    fn folder_menu(
        &mut self,
        folder_id: &str,
        expanded: bool,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(folder) = self.stores.chat_list.read(cx).folder(folder_id).cloned() else {
            return;
        };
        let mut menu = NativeMenu::new();
        for item in self.folder_menu_items(&folder, expanded, cx) {
            menu = match item {
                Some((label, command)) => menu.menu(
                    label,
                    Box::new(FolderMenu {
                        folder_id: folder_id.to_string(),
                        command,
                    }),
                ),
                None => menu.separator(),
            };
        }
        self.cursor = Some(KeyRow::Folder(folder_id.to_string()));
        cx.notify();
        menu.show(position, window, cx);
    }

    /// The list's own menu (a right click between rows): New Folder.
    fn list_menu(&mut self, position: Point<Pixels>, window: &mut Window, cx: &mut Context<Self>) {
        if !self.can_make_folders(cx) || self.stores.chat_list.read(cx).is_searching() {
            return;
        }
        let label = cx.l10n().desktop_new_folder();
        NativeMenu::new()
            .menu(label, Box::new(crate::actions::NewFolder))
            .show(position, window, cx);
    }

    /// Carries out a folder menu command.
    pub fn run_folder(
        &mut self,
        folder_id: &str,
        command: FolderCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match command {
            FolderCommand::Toggle => {
                self.stores
                    .chat_list
                    .update(cx, |c, cx| c.toggle_folder(folder_id, cx));
            }
            FolderCommand::NewChat => {
                let folder = folder_id.to_string();
                self.stores
                    .navigation
                    .update(cx, |n, cx| n.new_chat_in_folder(folder, cx));
                window.dispatch_action(Box::new(FocusComposer), cx);
            }
            FolderCommand::NewSubfolder => {
                self.start_new_folder(Some(folder_id.to_string()), window, cx)
            }
            FolderCommand::Rename => self.start_rename_folder(folder_id, window, cx),
            FolderCommand::Delete => self.confirm_delete_folder(folder_id, window, cx),
            FolderCommand::Settings => {
                crate::views::folder_settings::open(self.stores.clone(), folder_id, window, cx)
            }
            FolderCommand::Share => {
                let name = self
                    .stores
                    .chat_list
                    .read(cx)
                    .folder(folder_id)
                    .map(|f| f.name.clone())
                    .unwrap_or_default();
                crate::views::access_sheet::open_for_folder(
                    self.stores.clone(),
                    folder_id,
                    name,
                    window,
                    cx,
                )
            }
        }
    }

    // Acting on rows.

    fn click(
        &mut self,
        chat_id: &str,
        ev: &ClickEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.is_renaming(Some(chat_id)) {
            return;
        }
        // A Hermes session a search found opens as its own; it is never
        // one of the chats chosen together.
        if let Some(session) = crate::stores::navigation::hermes_session_of(chat_id) {
            self.end_selection(cx);
            self.cursor = Some(KeyRow::Chat(chat_id.to_string()));
            self.open_hermes_item(AreaItem::HermesSession(session.to_string()), cx);
            return;
        }
        self.cursor = Some(KeyRow::Chat(chat_id.to_string()));
        // With checkboxes, any click ticks or unticks.
        if self.selecting.is_some() && self.checkboxes {
            if !self.is_read_only(chat_id, cx) {
                self.toggle_selected(chat_id, cx);
            }
            return;
        }
        let m = ev.modifiers();
        let how = if self.bulk_supported(cx) {
            Pick::of(crate::keymap::held(&m).primary, m.shift)
        } else {
            Pick::Only
        };
        self.pick_chat(chat_id, how, cx);
        // A selection gesture makes the list key, as clicking Finder's
        // does: ⌘⌫, the arrows and Esc then act on the selection. A plain
        // click leaves focus where it was (the message field).
        if how != Pick::Only {
            self.list_focus.focus(window, cx);
        }
    }

    /// Picks `chat_id` as a click with `how`'s modifiers would (the E2E and
    /// the capture call it for ⌘- and ⇧-clicks).
    pub fn pick_chat(&mut self, chat_id: &str, how: Pick, cx: &mut Context<Self>) {
        if how != Pick::Only && self.is_read_only(chat_id, cx) {
            return;
        }
        let store = self.stores.chat_list.read(cx);
        // A Hermes session a search found is opened, never chosen with
        // chats.
        let pickable = |id: &str| {
            !crate::stores::areas::is_hermes_chat(id) && store.find(id).is_none_or(|c| !c.read_only)
        };
        let picked = pick(
            &self.rows,
            self.selecting.as_ref().filter(|_| !self.checkboxes),
            self.stores.navigation.read(cx).selected_chat(),
            self.anchor.as_deref(),
            chat_id,
            how,
            &pickable,
        );
        self.apply_pick(picked, cx);
    }

    fn apply_pick(&mut self, picked: Picked, cx: &mut Context<Self>) {
        match picked {
            Picked::Open(id) => {
                self.selecting = None;
                self.anchor = None;
                self.open(&id, cx);
            }
            Picked::Many { chats, anchor } => {
                self.selecting = Some(chats);
                self.checkboxes = false;
                self.anchor = Some(anchor);
            }
            Picked::Nothing => {
                self.selecting = None;
                self.anchor = None;
            }
        }
        cx.notify();
    }

    /// The folder the keyboard is on while the list has focus: what ⌘I
    /// (Get Info) opens the settings of.
    pub fn focused_folder(&self, window: &Window) -> Option<String> {
        if !self.list_focus.is_focused(window) {
            return None;
        }
        match &self.cursor {
            Some(KeyRow::Folder(id)) => Some(id.clone()),
            _ => None,
        }
    }

    /// The folder the keyboard is on, when its menu offers its settings.
    fn settings_folder(&self, window: &Window, cx: &App) -> Option<String> {
        self.focused_folder(window).filter(|id| {
            self.stores
                .chat_list
                .read(cx)
                .folder(id)
                .is_some_and(offers_folder_settings)
        })
    }

    /// Whether chats are chosen, by rows or checkboxes: the Chat menu's
    /// commands act on them or do nothing ([`Self::on_selection`]).
    pub fn has_selection(&self) -> bool {
        self.selecting.is_some()
    }

    /// Whether several chats are selected as rows (⌘- or ⇧-click), not by
    /// checkboxes.
    pub fn has_multiple_selection(&self) -> bool {
        self.selecting.is_some() && !self.checkboxes
    }

    /// Opens `chat_id` (a row's click).
    pub fn open(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        let id = chat_id.to_string();
        self.stores.navigation.update(cx, |n, cx| n.open(id, cx));
    }

    /// Another user's chat in a shared folder, which takes no changes.
    fn is_read_only(&self, chat_id: &str, cx: &App) -> bool {
        self.stores
            .chat_list
            .read(cx)
            .find(chat_id)
            .is_some_and(|c| c.read_only)
    }

    /// Ticks or unticks `chat_id` with checkboxes ("Select Chats…",
    /// starting it).
    pub fn toggle_selected(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        if self.selecting.is_none() {
            self.checkboxes = true;
        }
        let set = self.selecting.get_or_insert_with(BTreeSet::new);
        if !set.remove(chat_id) {
            set.insert(chat_id.to_string());
        }
        cx.notify();
    }

    /// Ends the multiple selection (or the checkboxes).
    pub fn end_selection(&mut self, cx: &mut Context<Self>) {
        self.anchor = None;
        if self.selecting.take().is_some() {
            cx.notify();
        }
    }

    /// Opens the native context menu for `chat_id` at `position`.
    pub fn context_menu(
        &mut self,
        chat_id: &str,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.context_menu_with(chat_id, vec![], position, window, cx)
    }

    /// [`Self::context_menu`] with the open chat's own items (the toolbar's
    /// More menu adds Chat Settings…, Tool Settings… and Show Branches…), in
    /// a group just before Delete…, where the Chat menu has them.
    pub fn context_menu_with(
        &mut self,
        chat_id: &str,
        open_items: Vec<(String, Box<dyn Action>)>,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(chat) = self.stores.chat_list.read(cx).find(chat_id).cloned() else {
            return;
        };
        // Pin, rename, move, archive and delete all fail on another user's
        // chat; a phone offers no menu for it either.
        if chat.read_only {
            return;
        }
        // On a row of a multiple selection, the menu acts on all of it (as
        // Mail's); on another row it is that row's, and the selection goes.
        if self.has_multiple_selection() {
            if self.selecting.as_ref().is_some_and(|s| s.contains(chat_id)) {
                self.selected_menu(cx).show(position, window, cx);
                return;
            }
            self.end_selection(cx);
        }
        let menu = self.menu_for(NativeMenu::new(), &chat, open_items, cx);
        self.context_target = Some(chat_id.to_string());
        cx.notify();
        menu.show(position, window, cx);
        // The menu runs its own loop; the outline goes once it closes.
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
            this.update(cx, |s, cx| {
                s.context_target = None;
                cx.notify();
            })
            .ok();
        })
        .detach();
    }

    /// The context menu's items for `chat`: what its menus offer by the
    /// core's rule for its backend (`ChatSummary::menu`: an Open WebUI
    /// chat's server actions, a LibreChat chat's Duplicate and links, none
    /// of either for an on-device Direct chat), in the order every chat
    /// menu shares.
    pub fn menu_items(&self, chat: &ChatSummary, cx: &App) -> Vec<(String, ChatCommand)> {
        if chat.read_only {
            return vec![];
        }
        let l = cx.l10n();
        let offered = &chat.menu;
        let mut items = vec![
            if chat.pinned {
                (l.desktop_unpin_chat(), ChatCommand::Unpin)
            } else {
                (l.desktop_pin_chat(), ChatCommand::Pin)
            },
            (l.desktop_rename_ellipsis(), ChatCommand::Rename),
        ];
        if offered.duplicate {
            items.push((l.libre_chat_duplicate_chat(), ChatCommand::Duplicate));
        }
        if offered.mark_unread {
            items.push(if chat.unread {
                (l.desktop_mark_as_read(), ChatCommand::MarkRead)
            } else {
                (l.mark_as_unread(), ChatCommand::MarkUnread)
            });
        }
        if offered.generate_title {
            items.push((l.generate_title(), ChatCommand::GenerateTitle));
        }
        if offered.tags {
            items.push((
                format!("{}…", l.desktop_workspace_model_tags()),
                ChatCommand::Tags,
            ));
        }
        if offered.share {
            items.push((l.desktop_share_chat_sheet(), ChatCommand::Share));
        }
        if offered.export {
            items.push((
                format!("{}…", l.chat_export_json()),
                ChatCommand::Export(conduit_protocol::ChatExportFormat::Json),
            ));
            items.push((
                format!("{}…", l.chat_export_markdown()),
                ChatCommand::Export(conduit_protocol::ChatExportFormat::Markdown),
            ));
        }
        if offered.r#move && chat.folder_id.is_some() {
            items.push((
                l.desktop_remove_from_folder(),
                ChatCommand::RemoveFromFolder,
            ));
        }
        items.push(if chat.archived {
            (l.unarchive(), ChatCommand::Unarchive)
        } else {
            (l.desktop_archive_chat(), ChatCommand::Archive)
        });
        if self.bulk_supported(cx) {
            items.push((l.desktop_select_chats(), ChatCommand::Select));
        }
        items.push((l.desktop_delete_ellipsis(), ChatCommand::Delete));
        // The order every chat menu shares (the Chat menu's too).
        items.sort_by_key(|(_, c)| ChatCommandSlot::of(c).rank());
        items
    }

    fn menu_for(
        &self,
        menu: NativeMenu,
        chat: &ChatSummary,
        open_items: Vec<(String, Box<dyn Action>)>,
        cx: &App,
    ) -> NativeMenu {
        let mut open_items = Some(open_items);
        let l = cx.l10n();
        let action = |command: ChatCommand| -> Box<dyn Action> {
            Box::new(ChatMenu {
                chat_id: chat.id.clone(),
                command,
            })
        };
        let folders = self
            .stores
            .chat_list
            .read(cx)
            .list
            .as_ref()
            .map(|l| l.folders.clone())
            .unwrap_or_default();
        let mut menu = menu;
        // Move To where the core's rule offers it (not a LibreChat or an
        // on-device chat) and there is a folder to move to.
        let mut filed = !chat.menu.r#move || folders.is_empty();
        let mut export: Option<NativeMenu> = None;
        for (label, command) in self.menu_items(chat, cx) {
            // Export's two formats go in one submenu, in its place.
            if let ChatCommand::Export(_) = command {
                export = Some(export.unwrap_or_default().menu(label, action(command)));
                continue;
            }
            if let Some(sub) = export.take() {
                menu = menu.submenu(l.chat_export_action(), sub);
            }
            // Move To takes its place in the shared order: after Share,
            // before the folder and archive items.
            if !filed && ChatCommandSlot::of(&command).rank() > ChatCommandSlot::MoveTo.rank() {
                // Only folders chats may be put in, as on a phone.
                let mut sorted: Vec<_> = folders.iter().filter(|f| f.can_write).cloned().collect();
                sorted.sort_by_key(|f| f.name.to_lowercase());
                let mut sub = NativeMenu::new();
                for f in sorted {
                    sub = sub.menu_with_check(
                        f.name.clone(),
                        chat.folder_id.as_deref() == Some(f.id.as_str()),
                        action(ChatCommand::MoveTo(f.id.clone())),
                    );
                }
                menu = menu.submenu(l.desktop_move_to_menu(), sub);
                filed = true;
            }
            if command == ChatCommand::Delete {
                menu = menu.separator();
                let open = open_items.take().unwrap_or_default();
                if !open.is_empty() {
                    for (label, item) in open {
                        menu = menu.menu(label, item);
                    }
                    menu = menu.separator();
                }
            }
            menu = menu.menu(label, action(command));
        }
        menu
    }

    /// Carries out `command` on `chat_id`.
    pub fn run(
        &mut self,
        chat_id: &str,
        command: ChatCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A Hermes session (a search hit the keyboard is on): its own
        // commands, never the account's chat commands on an id not its own.
        if let Some(session) = crate::stores::navigation::hermes_session_of(chat_id) {
            use crate::views::hermes_sessions::HermesCommand;
            let hermes = match command {
                ChatCommand::Pin => Some(HermesCommand::Pin),
                ChatCommand::Unpin => Some(HermesCommand::Unpin),
                ChatCommand::Archive => Some(HermesCommand::Archive),
                ChatCommand::Unarchive => Some(HermesCommand::Unarchive),
                ChatCommand::Rename => Some(HermesCommand::Rename),
                ChatCommand::Delete => Some(HermesCommand::Delete),
                ChatCommand::MarkRead => Some(HermesCommand::MarkRead),
                ChatCommand::MarkUnread => Some(HermesCommand::MarkUnread),
                ChatCommand::Export(_) => Some(HermesCommand::Export),
                _ => None,
            };
            if let Some(hermes) = hermes {
                let session = session.to_string();
                self.run_hermes(&session, hermes, window, cx);
            }
            return;
        }
        if self.is_read_only(chat_id, cx) {
            return;
        }
        let id = chat_id.to_string();
        let list = self.stores.chat_list.clone();
        match command {
            ChatCommand::Pin | ChatCommand::Unpin => {
                let pin = command == ChatCommand::Pin;
                list.update(cx, |c, cx| c.set_pinned(&id, pin, cx)).detach();
            }
            ChatCommand::Archive | ChatCommand::Unarchive => {
                let archive = command == ChatCommand::Archive;
                list.update(cx, |c, cx| c.set_archived(&id, archive, cx))
                    .detach();
            }
            ChatCommand::Rename => self.start_rename(&id, window, cx),
            ChatCommand::Delete => self.confirm_delete(vec![id], window, cx),
            ChatCommand::Share => {
                crate::views::chat::share_sheet::open(id, window, cx);
            }
            ChatCommand::MarkUnread | ChatCommand::MarkRead => {
                let unread = command == ChatCommand::MarkUnread;
                list.update(cx, |c, cx| {
                    if unread {
                        c.note_marked_unread_here(&id);
                    }
                    c.mark_unread(&id, unread, cx)
                })
                .detach();
            }
            ChatCommand::GenerateTitle => self.generate_title(&id, cx),
            ChatCommand::Tags => {
                crate::views::chat::tags_sheet::open(id, window, cx);
            }
            ChatCommand::Duplicate => self.duplicate(&id, cx),
            ChatCommand::Export(format) => {
                crate::views::chat::export::export(id, format, window, cx)
            }
            ChatCommand::MoveTo(folder) => {
                list.update(cx, |c, cx| c.move_to(&id, Some(&folder), cx))
                    .detach();
            }
            ChatCommand::RemoveFromFolder => {
                list.update(cx, |c, cx| c.move_to(&id, None, cx)).detach();
            }
            ChatCommand::Select => {
                // The checkboxes are in the account's list (a switch ends
                // a selection, so first).
                self.show_history(History::Chats, cx);
                self.show_hidden_chat(&id, cx);
                // Its row is in that list, or the choice is one nobody
                // sees: a search that did not find it is left, and its
                // section and the folders around it open.
                self.rebuild_if_needed(cx);
                let listed = |s: &Self| s.rows.iter().any(|r| r.chat_id() == Some(id.as_str()));
                if !listed(self) {
                    self.end_search(window, cx);
                    self.reveal(id.clone(), cx);
                    self.open_section_of(&id, cx);
                    self.rebuild_if_needed(cx);
                }
                // No row even so (archived with Archived closed, or not
                // in the pages read yet): the checkboxes with nothing
                // chosen, never a choice with no row.
                let chosen = listed(self).then_some(id);
                self.selecting = Some(chosen.into_iter().collect());
                self.checkboxes = true;
                cx.notify();
            }
        }
    }

    /// What a Chat menu command does while chats are chosen, by rows or
    /// checkboxes: Archive, Move to, Remove from Folder and Delete… act on
    /// them; the other commands do nothing, and the Chat menu greys them.
    /// `None` with nothing chosen, when it is the open chat's. A selection
    /// never falls through to the open chat.
    pub fn on_selection(&self, command: &ChatCommand) -> Option<OnSelection> {
        self.selecting.as_ref()?;
        Some(match bulk_action(command) {
            Some((action, folder)) => OnSelection::Bulk(action, folder),
            None => OnSelection::Nothing,
        })
    }

    /// Runs a Chat menu command on the chosen chats ([`Self::on_selection`]).
    /// False when nothing is chosen: the command is the open chat's.
    pub fn run_on_selection(
        &mut self,
        command: &ChatCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        match self.on_selection(command) {
            None => false,
            Some(OnSelection::Nothing) => true,
            Some(OnSelection::Bulk(action, folder)) => {
                self.bulk(action, folder, window, cx);
                true
            }
        }
    }

    /// A chat dropped on a folder (or, `None`, on a date section).
    pub fn drop_on(&mut self, folder_id: Option<String>, d: &DraggedChat, cx: &mut Context<Self>) {
        // Several chats: moved together, as the selection bar's Move does.
        if d.chat_ids.len() > 1 {
            let ids = d.chat_ids.clone();
            self.stores
                .chat_list
                .update(cx, |c, cx| c.bulk(ids, BulkChatAction::Move, folder_id, cx))
                .detach();
            self.selecting = None;
            cx.notify();
            return;
        }
        if d.folder_id == folder_id {
            return;
        }
        let id = d.chat_id.clone();
        self.stores
            .chat_list
            .update(cx, |c, cx| c.move_to(&id, folder_id.as_deref(), cx))
            .detach();
    }

    /// Starts renaming `chat_id` in its row, which is shown first (the
    /// account's list, the folders around it).
    pub fn start_rename(&mut self, chat_id: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.show_hidden_chat(chat_id, cx);
        let Some(chat) = self.stores.chat_list.read(cx).find(chat_id).cloned() else {
            return;
        };
        self.show_history(History::Chats, cx);
        // Search lists what it found, without the row the field is drawn
        // in: left first, as renaming a Hermes session leaves it.
        self.end_search(window, cx);
        self.rebuild_if_needed(cx);
        let listed = |s: &Self| {
            s.rows
                .iter()
                .any(|r| matches!(r, SidebarItem::Chat { chat, .. } if chat.id == chat_id))
        };
        // A row already listed is renamed where it is, nothing opened
        // around it. Otherwise its section and the folders around it open.
        if !listed(self) {
            self.reveal(chat_id.to_string(), cx);
            self.open_section_of(chat_id, cx);
            self.rebuild_if_needed(cx);
            self.pending_reveal = None;
        }
        // No row to draw the field in: nothing, rather than a field nobody
        // sees with the keyboard in it.
        if !listed(self) {
            return;
        }
        self.reveal_row(|r| r.chat_id() == Some(chat_id));
        self.edit_name(
            NameTarget::Chat(chat_id.to_string()),
            chat.title,
            window,
            cx,
        );
    }

    /// Starts renaming folder `folder_id` in place (the account's own).
    pub fn start_rename_folder(
        &mut self,
        folder_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(folder) = self
            .stores
            .chat_list
            .read(cx)
            .folder(folder_id)
            .filter(|f| !f.shared)
            .cloned()
        else {
            return;
        };
        self.cursor = Some(KeyRow::Folder(folder_id.to_string()));
        self.reveal_row(
            |r| matches!(r, SidebarItem::Folder { folder: f, .. } if f.id == folder.id),
        );
        self.edit_name(NameTarget::Folder(folder.id), folder.name, window, cx);
    }

    /// File › New Folder, the Folders heading's "+", or a folder's New
    /// Subfolder: a folder row with its name field, in `parent` (opened)
    /// or at the top of the Folders section, named "New Folder" (numbered
    /// when that is taken), the name selected. Return makes it.
    pub fn start_new_folder(
        &mut self,
        parent: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.can_make_folders(cx) {
            return;
        }
        // Folders are in the account's list.
        self.show_history(History::Chats, cx);
        // Search hides the folders; the new one is made in the list.
        if self.stores.chat_list.read(cx).is_searching() {
            self.search.update(cx, |s, cx| s.set_value("", window, cx));
            self.stores
                .chat_list
                .update(cx, |c, cx| c.set_query(String::new(), cx));
        }
        let siblings: Vec<String> = self
            .stores
            .chat_list
            .read(cx)
            .list
            .iter()
            .flat_map(|l| l.folders.iter())
            .filter(|f| !f.shared && f.parent_id == parent)
            .map(|f| f.name.clone())
            .collect();
        let name = unused_folder_name(
            &cx.l10n().desktop_new_folder(),
            siblings.iter().map(String::as_str),
        );
        // Its parent open, and the folders around it.
        if let Some(id) = &parent {
            let mut path = vec![id.clone()];
            let store = self.stores.chat_list.read(cx);
            let mut cursor = store.folder(id).and_then(|f| f.parent_id.clone());
            while let Some(up) = cursor.filter(|u| !path.contains(u)) {
                cursor = store.folder(&up).and_then(|f| f.parent_id.clone());
                path.push(up);
            }
            self.stores
                .chat_list
                .update(cx, |c, cx| c.reveal_folders(&path, cx));
        }
        // Where it will be is open: the Folders section.
        self.stores.sections.update(cx, |s, cx| {
            s.set_collapsed(ListGroup::Folders.key(), false, cx)
        });
        self.edit_name(NameTarget::NewFolder { parent }, name, window, cx);
        // Scrolled to once the rows hold it (next frame).
        self.pending_new_folder = true;
    }

    /// Opens the inline name field for `target`, holding `name`, selected.
    fn edit_name(
        &mut self,
        target: NameTarget,
        name: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A second rename keeps the first one's way back.
        let restore = match self.renaming.take() {
            Some(previous) => previous.restore,
            None => window.focused(cx),
        };
        let input = cx.new(|cx| {
            let mut s = InputState::new(window, cx);
            s.set_value(name.clone(), window, cx);
            s
        });
        let subscription =
            cx.subscribe_in(&input, window, |this, _, e: &InputEvent, window, cx| {
                if let InputEvent::PressEnter { .. } | InputEvent::Blur = e {
                    this.commit_rename(window, cx)
                }
            });
        input.update(cx, |s, cx| {
            s.focus(window, cx);
            s.select_all(window, cx);
        });
        self.renaming = Some(Rename {
            target,
            original: name,
            input,
            restore,
            _subscription: subscription,
        });
        cx.notify();
    }

    /// Scrolls the list to the first row `matches` picks.
    fn reveal_row(&mut self, matches: impl Fn(&SidebarItem) -> bool) {
        if let Some(ix) = self.rows.iter().position(matches) {
            self.scroll.scroll_to_item(ix, ScrollStrategy::Nearest);
        }
    }

    /// Gives focus back after a rename. The field goes away with it, and a
    /// window with nothing focused dispatches actions (the context menu's
    /// included) to its root only, past the main window's handlers.
    fn end_rename(rename: Rename, window: &mut Window, cx: &mut Context<Self>) {
        if gpui_kit::Focusable::focus_handle(rename.input.read(cx), cx).is_focused(window)
            && let Some(focus) = rename.restore
        {
            window.focus(&focus, cx);
        }
    }

    /// Saves the name field: a chat's title, a folder's name, or a new
    /// folder by that name. An empty or unchanged name saves nothing (a new
    /// folder is then not made). A folder name another folder beside it
    /// has is refused with Finder's alert, and the field opens again.
    pub fn commit_rename(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(rename) = self.renaming.take() else {
            return;
        };
        let name = rename.input.read(cx).value().trim().to_string();
        let target = rename.target.clone();
        // A new folder keeps its suggested name; anything else unchanged
        // has nothing to save.
        let unchanged = !matches!(target, NameTarget::NewFolder { .. }) && name == rename.original;
        Self::end_rename(rename, window, cx);
        cx.notify();
        if name.is_empty() || unchanged {
            return;
        }
        let list = self.stores.chat_list.clone();
        match target {
            NameTarget::Chat(id) => {
                list.update(cx, |c, cx| c.rename(&id, &name, cx)).detach();
            }
            NameTarget::HermesSession(id) => {
                crate::views::hermes_sessions::rename(&self.stores, &id, &name, cx);
            }
            NameTarget::Folder(id) => {
                let parent = list.read(cx).folder(&id).and_then(|f| f.parent_id.clone());
                if self.folder_name_taken(&name, parent.as_deref(), Some(&id), cx) {
                    self.name_taken(NameTarget::Folder(id), name, window, cx);
                    return;
                }
                list.update(cx, |c, cx| c.rename_folder(&id, &name, cx))
                    .detach();
            }
            NameTarget::NewFolder { parent } => {
                if self.folder_name_taken(&name, parent.as_deref(), None, cx) {
                    self.name_taken(NameTarget::NewFolder { parent }, name, window, cx);
                    return;
                }
                let task = list.update(cx, |c, cx| c.create_folder(&name, parent.as_deref(), cx));
                cx.spawn(async move |this: WeakEntity<Self>, cx| {
                    let Ok(folder) = task.await else {
                        return;
                    };
                    // The new folder is selected, as Finder selects it.
                    this.update(cx, |s, cx| {
                        s.cursor = Some(KeyRow::Folder(folder.id.clone()));
                        // Scrolled to now if the rows already hold it, else
                        // once they do.
                        let id = folder.id;
                        match s.rows.iter().position(
                            |r| matches!(r, SidebarItem::Folder { folder, .. } if folder.id == id),
                        ) {
                            Some(ix) => s.scroll.scroll_to_item(ix, ScrollStrategy::Nearest),
                            None => s.pending_reveal_folder = Some(id),
                        }
                        cx.notify();
                    })
                    .ok();
                })
                .detach();
            }
        }
    }

    /// Whether a folder of the account beside `parent` is already called
    /// `name` (in any case, as Open WebUI compares), other than `except`.
    fn folder_name_taken(
        &self,
        name: &str,
        parent: Option<&str>,
        except: Option<&str>,
        cx: &App,
    ) -> bool {
        let lower = name.to_lowercase();
        self.stores
            .chat_list
            .read(cx)
            .list
            .iter()
            .flat_map(|l| l.folders.iter())
            .any(|f| {
                Some(f.id.as_str()) != except
                    && !f.shared
                    && f.parent_id.as_deref() == parent
                    && f.name.to_lowercase() == lower
            })
    }

    /// Finder's answer to a taken name: an alert, then the field again with
    /// the name as typed, selected.
    fn name_taken(
        &mut self,
        target: NameTarget,
        name: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = cx.l10n().clone();
        let spec = SheetSpec::notice(
            l.desktop_folder_name_taken(&name),
            l.desktop_folder_name_taken_message(),
            l.ok(),
        );
        let ask = present_sheet(window, spec, cx);
        let window_handle = window.window_handle();
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            ask.await;
            window_handle
                .update(cx, |_, window, cx| {
                    this.update(cx, |s, cx| s.edit_name(target, name, window, cx))
                        .ok();
                })
                .ok();
        })
        .detach();
    }

    /// Esc while a name field has focus: leaves it without saving, and the
    /// key goes no further. Whether it was a name field's.
    fn leave_name_field(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        let focused = self.renaming.as_ref().is_some_and(|r| {
            gpui_kit::Focusable::focus_handle(r.input.read(cx), cx).is_focused(window)
        });
        if focused {
            self.cancel_rename(window, cx);
            cx.stop_propagation();
        }
        focused
    }

    /// Esc in one of the sidebar's fields: a name field's, else the search
    /// field's. One field per key: leaving a name field gives the keyboard
    /// back to where it was, which can be the search field, and that Esc
    /// is not the search field's too.
    fn escape_field(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.leave_name_field(window, cx) {
            self.escape_search_field(window, cx);
        }
    }

    /// Leaves the name field without saving (a new folder is not made).
    pub fn cancel_rename(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(rename) = self.renaming.take() {
            Self::end_rename(rename, window, cx);
            cx.notify();
        }
    }

    /// Whether a chat's rename field is open (for `chat_id`, when given).
    pub fn is_renaming(&self, chat_id: Option<&str>) -> bool {
        self.renaming.as_ref().is_some_and(|r| match &r.target {
            NameTarget::Chat(id) => chat_id.is_none_or(|c| c == id),
            _ => chat_id.is_none(),
        })
    }

    /// What the open name field edits.
    pub fn name_target(&self) -> Option<&NameTarget> {
        self.renaming.as_ref().map(|r| &r.target)
    }

    /// The rename field, while one is open.
    pub fn rename_input(&self) -> Option<Entity<InputState>> {
        self.renaming.as_ref().map(|r| r.input.clone())
    }

    /// Delete Folder… (or ⌘⌫ on a folder): asks first, saying the chats in
    /// it are kept, then deletes the folder and its subfolders. The open
    /// chat stays open (it only leaves the folder).
    pub fn confirm_delete_folder(
        &mut self,
        folder_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let store = self.stores.chat_list.read(cx);
        let Some(folder) = store.folder(folder_id).filter(|f| !f.shared).cloned() else {
            return;
        };
        let has_subfolders = store
            .list
            .iter()
            .flat_map(|l| l.folders.iter())
            .any(|f| f.parent_id.as_deref() == Some(folder.id.as_str()));
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_delete_folder_title(&folder.name),
            if has_subfolders {
                l.desktop_delete_folder_with_subfolders()
            } else {
                l.desktop_delete_folder_keeps_chats()
            },
            l.delete(),
            l.cancel(),
        )
        .destructive();
        let ask = present_sheet(window, spec, cx);
        let id = folder.id;
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            if !ask.await {
                return;
            }
            this.update(cx, |s, cx| {
                if s.cursor == Some(KeyRow::Folder(id.clone())) {
                    s.cursor = None;
                }
                s.stores
                    .chat_list
                    .update(cx, |c, cx| c.delete_folder(&id, cx))
                    .detach();
                cx.notify();
            })
            .ok();
        })
        .detach();
    }

    fn confirm_delete(&mut self, ids: Vec<String>, window: &mut Window, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let spec = if ids.len() == 1 {
            SheetSpec::new(
                l.delete_chat_title(),
                l.desktop_confirm_delete(),
                l.delete(),
                l.cancel(),
            )
        } else {
            SheetSpec::new(
                l.desktop_bulk_delete_confirm(ids.len() as i64),
                l.desktop_confirm_delete(),
                l.delete(),
                l.cancel(),
            )
        }
        .destructive();
        let ask = present_sheet(window, spec, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            if !ask.await {
                return;
            }
            this.update(cx, |s, cx| {
                // The open chat goes too: show a new one instead.
                let open = s
                    .stores
                    .navigation
                    .read(cx)
                    .selected_chat()
                    .map(String::from);
                if open.is_some_and(|o| ids.contains(&o)) {
                    s.stores
                        .navigation
                        .update(cx, |n, cx| n.new_chat(false, cx));
                }
                let list = s.stores.chat_list.clone();
                if let [id] = ids.as_slice() {
                    list.update(cx, |c, cx| c.delete(id, cx)).detach();
                    // A selection of just this chat is done with too.
                    if s.selecting.as_ref().is_some_and(|sel| sel.contains(id)) {
                        s.selecting = None;
                    }
                } else {
                    list.update(cx, |c, cx| c.bulk(ids, BulkChatAction::Delete, None, cx))
                        .detach();
                    s.selecting = None;
                }
                cx.notify();
            })
            .ok();
        })
        .detach();
    }

    /// Generate Title: the server's model titles the chat; says so when it
    /// wrote none, or could not.
    fn generate_title(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.generate_title(chat_id, cx));
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let result = task.await;
            this.update(cx, |s, cx| {
                let l = cx.l10n().clone();
                match result {
                    Ok(t) if t.outcome == conduit_protocol::GenerateTitleOutcome::None => {
                        s.toast(NoticeLevel::Info, l.generate_title_none(), cx)
                    }
                    Ok(_) => {}
                    Err(_) => s.toast(NoticeLevel::Error, l.generate_title_failed(), cx),
                }
            })
            .ok();
        })
        .detach();
    }

    /// Duplicate Chat: the server copies the chat whole (`chats.clone`:
    /// Open WebUI's Clone, LibreChat's duplicate); the copy opens, as on the
    /// phone.
    fn duplicate(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<conduit_protocol::methods::ChatsClone>(&conduit_protocol::ChatRef {
            id: chat_id.to_string(),
        });
        let navigation = self.stores.navigation.clone();
        let list = self.stores.chat_list.clone();
        // The copy is the account's the command was given under: once
        // another one is in charge, it is not opened in its window.
        let accounts = self.stores.accounts.clone();
        let scope = accounts.read(cx).scope_key();
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                Ok(_) if accounts.read(cx).scope_key() != scope => {}
                Ok(copy) => {
                    list.update(cx, |l, cx| l.refresh(cx));
                    navigation.update(cx, |n, cx| n.open(copy.chat_id, cx));
                }
                Err(e) => {
                    log::warn!("chats.clone: {e}");
                    let l = cx.l10n().clone();
                    s.toast(NoticeLevel::Error, l.libre_chat_copy_failed(), cx);
                }
            });
        })
        .detach();
    }

    #[allow(dead_code)]
    fn share(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        let server = self
            .stores
            .accounts
            .read(cx)
            .active()
            .map(|a| a.connection.url.clone());
        let Some(server) = server else {
            return;
        };
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.share(chat_id, true, None, cx));
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let Ok(share) = task.await else {
                return;
            };
            let Some(share_id) = share.share_id else {
                return;
            };
            let url = share_url(&server, &share_id);
            this.update(cx, |s, cx| {
                cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(url));
                let text = cx.l10n().desktop_share_link_copied();
                s.toast(NoticeLevel::Success, text, cx);
            })
            .ok();
        })
        .detach();
    }

    // The list's ends.

    /// How far the list's ends fade, at most: about a row's height, the
    /// transcript's own fade under the toolbar.
    const LIST_FADE: f32 = 16.;

    /// What fades the list's ends instead of cutting rows off: under the
    /// search field once scrolled, and into the footer's rule while more is
    /// below, each easing in over as far as it is scrolled (up to
    /// [`Self::LIST_FADE`]), so the list at rest is whole.
    ///
    /// On the translucent sidebar, a mask on the window's content
    /// (`ListEdges`), synced from where the list was painted (a canvas
    /// filling it), with any tooltip or drag image kept whole; on a solid
    /// sidebar, its colour painted over the ends.
    fn edges(&self, window: &Window, t: &ConduitTheme, cx: &App) -> AnyElement {
        let offset = (-f32::from(self.scroll.offset().y)).max(0.);
        let max = f32::from(self.scroll.max_offset().y).max(0.);
        let fade_top = offset.min(Self::LIST_FADE);
        // Down to the bottom bar's controls, over SPEC's longer fade.
        let fade_bottom = (max - offset).clamp(0., BOTTOM_FADE);
        let material = t.prefs.sidebar == SidebarStyle::Material;
        if !material {
            self.clear_edges(window);
            let surface = t.roles.sidebar;
            let fade = |height: f32, angle: f32| {
                div()
                    .absolute()
                    .left_0()
                    .right_0()
                    .h(px(height))
                    .bg(gpui_kit::linear_gradient(
                        angle,
                        gpui_kit::linear_color_stop(surface, 0.),
                        gpui_kit::linear_color_stop(with_alpha(surface, 0.), 1.),
                    ))
            };
            return div()
                .absolute()
                .size_full()
                .top_0()
                .left_0()
                .when(fade_top > 0.5, |d| d.child(fade(fade_top, 180.).top_0()))
                .when(fade_bottom > 0.5, |d| {
                    d.child(fade(fade_bottom, 0.).bottom_0())
                })
                .into_any_element();
        }
        #[cfg(target_os = "macos")]
        {
            let edges = self.edges.clone();
            // Sliding in or out: the mask stays off until the panel has
            // stood still (it would run ahead of it; `edge_strength`).
            let moving = crate::views::main_window::SidebarReveal::of(true, cx) < 1.;
            gpui_kit::canvas(
                |_, _, _| {},
                move |bounds, _, window, cx| {
                    let keep = conduit_components::views::overlays::take_overlays(window, cx);
                    let mut edges = edges.borrow_mut();
                    let edges = edges.get_or_insert_with(ListEdges::default);
                    let (strength, coming) = edges.settle(moving, cx.reduce_motion());
                    if coming {
                        window.request_animation_frame();
                    }
                    // Nothing scrolled past either end: no mask at all.
                    let band =
                        (strength > 0. && (fade_top > 0.5 || fade_bottom > 0.5)).then(|| {
                            EdgeBand {
                                left: f32::from(bounds.left()),
                                right: f32::from(bounds.right()),
                                top: f32::from(bounds.top()),
                                bottom: f32::from(bounds.bottom()),
                                fade_top,
                                fade_bottom,
                                strength,
                            }
                        });
                    edges.sync(window, band, &keep);
                },
            )
            .absolute()
            .top_0()
            .left_0()
            .size_full()
            .into_any_element()
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (fade_top, fade_bottom, cx);
            div().into_any_element()
        }
    }

    /// Takes the list's fade off the window (the sidebar is not drawn, or
    /// is solid).
    pub fn clear_edges(&self, window: &Window) {
        #[cfg(target_os = "macos")]
        if let Some(edges) = self.edges.borrow_mut().as_mut() {
            edges.sync(window, None, &[]);
            edges.forget_rest();
        }
        #[cfg(not(target_os = "macos"))]
        let _ = window;
    }

    // Selection mode.

    /// Archives, deletes or moves the chosen chats.
    pub fn bulk(
        &mut self,
        action: BulkChatAction,
        folder_id: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ids: Vec<String> = self.selecting.iter().flatten().cloned().collect();
        if ids.is_empty() {
            return;
        }
        if action == BulkChatAction::Delete {
            self.confirm_delete(ids, window, cx);
            return;
        }
        self.stores
            .chat_list
            .update(cx, |c, cx| c.bulk(ids, action, folder_id, cx))
            .detach();
        self.selecting = None;
        cx.notify();
    }

    /// The chosen chats' "Move to" menu: No Folder, then every folder chats
    /// may be put in, by name.
    fn move_selected_menu(&self, cx: &App) -> NativeMenu {
        let mut folders: Vec<FolderSummary> = self
            .stores
            .chat_list
            .read(cx)
            .list
            .as_ref()
            .map(|l| l.folders.iter().filter(|f| f.can_write).cloned().collect())
            .unwrap_or_default();
        folders.sort_by_key(|f| f.name.to_lowercase());
        let mut menu = NativeMenu::new().menu(
            cx.l10n().desktop_no_folder(),
            Box::new(MoveSelected { folder_id: None }),
        );
        if !folders.is_empty() {
            menu = menu.separator();
        }
        for f in folders {
            menu = menu.menu(
                f.name.clone(),
                Box::new(MoveSelected {
                    folder_id: Some(f.id.clone()),
                }),
            );
        }
        menu
    }

    /// The context menu of a multiple selection: what the bar above the
    /// list does, in the chat menus' order (Mail's menu with several
    /// messages selected).
    fn selected_menu(&self, cx: &App) -> NativeMenu {
        let l = cx.l10n();
        NativeMenu::new()
            .submenu(l.desktop_move_to_menu(), self.move_selected_menu(cx))
            .menu(
                l.desktop_archive_chat(),
                Box::new(ActOnSelected {
                    action: BulkChatAction::Archive,
                }),
            )
            .separator()
            .menu(
                l.desktop_delete_ellipsis(),
                Box::new(ActOnSelected {
                    action: BulkChatAction::Delete,
                }),
            )
    }

    fn selection_bar(&mut self, t: &ConduitTheme, cx: &mut Context<Self>) -> Option<AnyElement> {
        let count = self.selecting.as_ref()?.len();
        let l = cx.l10n().clone();
        let r = t.roles;
        let this = cx.entity().downgrade();
        let act = |action: BulkChatAction| -> ClickHandler {
            let this = this.clone();
            Rc::new(move |_, window, cx| {
                this.update(cx, |s, cx| s.bulk(action, None, window, cx))
                    .ok();
            })
        };
        let move_menu: ClickHandler = {
            let this = this.clone();
            Rc::new(move |ev, window, cx| {
                let position = ev.position();
                if let Ok(menu) = this.update(cx, |s, cx| s.move_selected_menu(cx)) {
                    menu.show(position, window, cx);
                }
            })
        };
        let checkboxes = self.checkboxes;
        // ⌘⌫ deletes the selection while the list is key.
        let delete_keys = self.list_focused.then(|| {
            SharedString::from(crate::keymap::describe(
                &crate::keymap::fixed_stroke(crate::keymap::FixedCommand::DeleteChat),
                cfg!(target_os = "macos"),
            ))
        });
        let done: ClickHandler = {
            let this = this.clone();
            Rc::new(move |_, _, cx| {
                this.update(cx, |s, cx| s.end_selection(cx)).ok();
            })
        };
        let summary = l.desktop_selected_count(count as i64);
        Some(
            div()
                .id("selection-bar")
                .role(Role::Toolbar)
                .aria_label(SharedString::from(summary.clone()))
                .flex_none()
                .mx(px(10.))
                .mb(px(6.))
                .h(px(t.metrics.control_height + 4.))
                .px(px(6.))
                .flex()
                .items_center()
                .gap(px(2.))
                .rounded(t.control_radius())
                .bg(with_alpha(r.text, if t.dark { 0.08 } else { 0.05 }))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .pl(px(4.))
                        .text_size(px(t.metrics.small))
                        .text_color(r.sidebar_text)
                        .child(summary),
                )
                .child(
                    IconButton::new("bulk-archive", IconName::Archive, l.desktop_archive_chat())
                        .size(26., 16.)
                        .on_click(act(BulkChatAction::Archive)),
                )
                .child(
                    IconButton::new("bulk-move", IconName::Folder, l.desktop_move_selected())
                        .size(26., 16.)
                        .on_click(move_menu),
                )
                .child(
                    IconButton::new("bulk-delete", IconName::Trash, l.desktop_delete_ellipsis())
                        .size(26., 16.)
                        .shortcut(delete_keys)
                        .on_click(act(BulkChatAction::Delete)),
                )
                // Done in words, as Mail's Edit/Done: what ends the
                // checkboxes reads as a command, not as one more glyph beside
                // the three actions. A selection made with ⌘ or ⇧ ends as
                // Finder's does (a plain click, an arrow, Esc).
                .when(checkboxes, |d| {
                    d.child(div().w(px(4.)))
                        .child(Button::new("bulk-done", l.done()).ghost().on_click(done))
                })
                .into_any_element(),
        )
    }
}

/// How long a closed folder stays under a dragged chat before it springs
/// open (Finder waits about as long).
pub const SPRING_LOAD_DELAY: Duration = Duration::from_millis(700);

/// A folder's menu offers Folder Settings… (and ⌘I opens them): its owner's
/// folder, or one shared with a write grant.
fn offers_folder_settings(folder: &FolderSummary) -> bool {
    !folder.shared || folder.can_write
}

/// Whether folder `folder_id` takes the dragged chats: several always, one
/// unless it is already there.
fn accepts(d: &DraggedChat, folder_id: &str) -> bool {
    d.chat_ids.len() > 1 || d.folder_id.as_deref() != Some(folder_id)
}

/// A button row under the list ("Load more", "Archived"), selected when
/// the arrows stand on it.
fn footer_button(
    id: &'static str,
    label: String,
    expanded: Option<bool>,
    trailing: Option<String>,
    selected: bool,
    list_key: bool,
    t: &ConduitTheme,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let r = t.roles;
    let m = t.metrics;
    let fill = selection_fill(t, list_key);
    // The phone's Archived row: a section-style label, its count, and a
    // disclosure chevron at the trailing edge.
    div()
        .id(id)
        .role(Role::TreeItem)
        .aria_label(SharedString::from(label.clone()))
        .aria_selected(spoken_selection(selected, list_key))
        .when(selected, |d| d.aria_active_descendant())
        .when_some(expanded, |d, e| d.aria_expanded(e))
        .h(px(m.row_height))
        .px(px(conduit_components::views::sidebar::ROW_CONTENT_INSET))
        .flex()
        .items_center()
        .gap(px(6.))
        .rounded(t.row_radius())
        .cursor_pointer()
        .sidebar_selection(selected, list_key, t)
        .when(!selected, |d| d.hover(|s| s.bg(r.hover)))
        .active(|s| {
            s.bg(conduit_components::views::focus::pressed_fill(
                if selected { fill } else { r.hover },
                t,
            ))
        })
        .text_size(px(m.small))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(on_selection(r.sidebar_text_subtle, t, selected && list_key))
        .child(div().flex_1().child(label))
        .when_some(trailing, |d, tr| {
            d.child(
                div()
                    .font_weight(FontWeight::NORMAL)
                    .text_size(px(m.small))
                    .child(tr),
            )
        })
        .when_some(expanded, |d, e| {
            d.child(icon(
                if e {
                    IconName::ChevronDown
                } else {
                    IconName::ChevronRight
                },
                12.,
                r.sidebar_text_subtle,
            ))
        })
}

/// Whether the sidebar lists Hermes's Scheduled Agents: the connection
/// in use is reachable for jobs (as far as its status says; until it is
/// read, as long as one is in use).
fn hermes_jobs_shown(admin: &crate::stores::hermes_admin::HermesAdminStore) -> bool {
    if admin.active().is_none() || !admin.connections.as_ref().is_some_and(|l| l.enabled) {
        return false;
    }
    admin
        .status
        .as_ref()
        .and_then(crate::stores::hermes_admin::Loaded::ready)
        .is_none_or(|s| s.capabilities.jobs || !s.reachable)
}

/// The Hermes section's switcher row: the connection in use, by its
/// initials and name, and with more than one saved, the pop-up's ⌃⌄.
fn hermes_connection_row(
    name: &str,
    count: usize,
    selected: bool,
    list_key: bool,
    t: &ConduitTheme,
    l: &L10n,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let r = t.roles;
    let m = t.metrics;
    let fill = selection_fill(t, list_key);
    let switches = count > 1;
    let initials = hermes_initials(name);
    div()
        .id("hermes-connection-switcher")
        .role(if switches {
            Role::ComboBox
        } else {
            Role::TreeItem
        })
        .aria_label(SharedString::from(name.to_string()))
        .when(switches, |d| {
            d.aria_description(SharedString::from(l.hermes_switch_connection_title()))
        })
        .aria_selected(spoken_selection(selected, list_key))
        .when(selected, |d| d.aria_active_descendant())
        .h(px(m.row_height + 4.))
        .px(px(conduit_components::views::sidebar::ROW_CONTENT_INSET))
        .flex()
        .items_center()
        .gap(px(8.))
        .rounded(t.row_radius())
        .sidebar_selection(selected, list_key, t)
        .when(switches && !selected, |d| d.hover(|s| s.bg(r.hover)))
        .when(switches, |d| {
            d.cursor_pointer().active(|s| {
                s.bg(conduit_components::views::focus::pressed_fill(
                    if selected { fill } else { r.hover },
                    t,
                ))
            })
        })
        .when(switches, |d| {
            d.tip(l.hermes_switch_connection_title(), None)
        })
        .child(
            div()
                .size(px(20.))
                .flex_none()
                .rounded_full()
                .flex()
                .items_center()
                .justify_center()
                .bg(conduit_components::theme::with_alpha(
                    r.text,
                    if t.dark { 0.14 } else { 0.08 },
                ))
                .text_size(px(9.5))
                .font_weight(FontWeight::BOLD)
                .text_color(r.sidebar_text_subtle)
                .child(SharedString::from(initials)),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_size(px(m.control))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(on_selection(r.sidebar_text, t, selected && list_key))
                .child(SharedString::from(name.to_string())),
        )
        .when(switches, |d| {
            d.child(icon(IconName::ChevronsUpDown, 12., r.sidebar_text_subtle))
        })
}

/// Up to two initials for a Hermes connection's name, as the phone's
/// switcher draws them ("HA", Hermes Agent, without a usable name).
pub fn hermes_initials(name: &str) -> String {
    let words: Vec<&str> = name
        .split(|c: char| c.is_whitespace() || c == '.' || c == '_' || c == '-')
        .filter(|w| !w.is_empty())
        .collect();
    let initials: String = match words.as_slice() {
        [] => "HA".into(),
        [one] => one.chars().take(2).collect(),
        [a, b, ..] => a.chars().take(1).chain(b.chars().take(1)).collect(),
    };
    initials.to_uppercase()
}

fn hint_text(hint: Hint, l: &L10n) -> String {
    match hint {
        Hint::Loading => l.loading_short(),
        Hint::NoChats => l.desktop_no_chats_yet(),
        Hint::Syncing => l.desktop_syncing(),
        Hint::NoResults => l.desktop_search_no_results(),
        Hint::SearchIncomplete => l.desktop_search_incomplete(),
        Hint::HermesSearchFailed => l.desktop_hermes_sessions_failed(),
        Hint::Failed => l.desktop_action_failed(),
        Hint::NoArchived => l.archived_chats_empty(),
    }
}

/// A hit's snippet without its markers, unless it only repeats the title.
fn visible_snippet(hit: &ChatSearchHit) -> Option<(String, Vec<std::ops::Range<usize>>)> {
    hit.snippet
        .as_deref()
        .map(parse_snippet)
        .filter(|(text, _)| text.trim() != hit.title.trim())
}

/// How far each level of folders steps in: a subfolder's glyph sits about
/// under its parent's name (as in Finder's outline), its chats clearly in
/// from it.
/// The list's side margins (SPEC: list padding `[0,8,…,8]`).
const LIST_INSET: f32 = 8.;

/// The hover group of a heading that carries the Chats menu's "…".
const CHATS_HEADING_GROUP: &str = "chats-heading";

/// Room under the last row, inside the list (which runs down to the
/// footer's rule).
const LIST_TAIL: f32 = 6.;

/// The rule between a section's groups, with the space around it.
const HAIRLINE_ROW: f32 = 9.;

/// The line a search hit's snippet adds under its title, and how far it
/// tucks up under it.
const SNIPPET_LINE: f32 = 16.;
const SNIPPET_LIFT: f32 = 4.;

/// The gap above a heading: the space between the list's groups (SPEC's
/// 8, with the row pitch's 1), except right under an area's heading or at
/// the top.
fn header_gap(item: &SidebarItem, previous: Option<&SidebarItem>) -> f32 {
    let heading = matches!(
        item,
        SidebarItem::Header(..)
            | SidebarItem::HermesGroup { .. }
            | SidebarItem::AreaHeader { .. }
            | SidebarItem::GroupHeader { .. }
    );
    match (item, previous) {
        (_, None) => 0.,
        (
            SidebarItem::Header(..) | SidebarItem::HermesGroup { .. },
            Some(SidebarItem::AreaHeader { .. } | SidebarItem::GroupHeader { .. }),
        ) => 0.,
        _ if heading => GROUP_GAP + 1.,
        _ => 0.,
    }
}

/// While the list is scrolled by `scrolled`, the first row in sight the
/// keyboard could stand on, and how far the list is scrolled past where
/// that row is drawn: a heading is drawn below the gap its row carries
/// ([`header_gap`]), and that gap changes with what is above it.
fn anchor_at(
    rows: &[SidebarItem],
    heights: impl Iterator<Item = f32>,
    scrolled: f32,
) -> Option<(KeyRow, f32)> {
    if scrolled <= 0. {
        return None;
    }
    let mut top = 0.;
    for (ix, (row, height)) in rows.iter().zip(heights).enumerate() {
        if top + height > scrolled
            && let Some(key) = KeyRow::of(row)
        {
            let previous = ix.checked_sub(1).and_then(|p| rows.get(p));
            return Some((key, scrolled - top - header_gap(row, previous)));
        }
        top += height;
    }
    None
}

/// How far the list is scrolled when `anchor` ([`anchor_at`]) is drawn
/// where it was, in `rows` as they are now; None when its row is gone.
fn offset_holding(
    rows: &[SidebarItem],
    heights: impl Iterator<Item = f32>,
    anchor: &(KeyRow, f32),
) -> Option<f32> {
    let (row, within) = anchor;
    let ix = index_of(rows, row)?;
    let top: f32 = heights.take(ix).sum();
    let previous = ix.checked_sub(1).and_then(|p| rows.get(p));
    Some(top + header_gap(&rows[ix], previous) + within)
}

/// A row's height. Headings carry the gap above them.
fn row_height(item: &SidebarItem, previous: Option<&SidebarItem>, t: &ConduitTheme) -> f32 {
    let row = t.metrics.row_height + 1.;
    match item {
        SidebarItem::Header(..)
        | SidebarItem::AreaHeader { .. }
        | SidebarItem::GroupHeader { .. }
        | SidebarItem::HermesGroup { .. } => {
            t.metrics.section_height + 1. + header_gap(item, previous)
        }
        SidebarItem::Folder { .. } | SidebarItem::NewFolder { .. } => {
            t.metrics.folder_row_height + 1.
        }
        SidebarItem::Hairline => HAIRLINE_ROW,
        SidebarItem::SearchHit(hit) if visible_snippet(hit).is_some() => row + SNIPPET_LINE,
        SidebarItem::Hint(_) => 52.,
        _ => row,
    }
}

/// A Hermes session's name in its row, as the phone's tile: its title,
/// else (Hermes left it untitled: a cron or messaging session) the start
/// of what it says, else "Untitled Conversation".
/// Whether the Hermes connection in use is a Desktop Gateway.
pub fn hermes_gateway(stores: &Stores, cx: &App) -> bool {
    stores
        .hermes_admin
        .read(cx)
        .active()
        .is_some_and(|c| c.mode == "desktop")
}

pub fn hermes_title(session: &HermesSessionDto, l: &L10n) -> String {
    hermes_session_name(session).unwrap_or_else(|| l.hermes_session_untitled())
}

/// [`hermes_title`] without its last resort: None for a session with
/// neither a title nor anything said.
pub fn hermes_session_name(session: &HermesSessionDto) -> Option<String> {
    hermes_session_own_title(session).or_else(|| {
        session
            .preview
            .as_deref()
            .map(str::trim)
            .filter(|p| !p.is_empty())
            .map(|p| p.lines().next().unwrap_or(p).to_string())
    })
}

/// The title Hermes or the user gave `session`: None while it has none.
/// Never its preview, which is something said in the chat.
pub fn hermes_session_own_title(session: &HermesSessionDto) -> Option<String> {
    let title = session.title.trim();
    (!title.is_empty() && title != "Untitled session").then(|| title.to_string())
}

/// An area item's id among the rows (hover, AccessKit, the E2E).
pub fn area_item_id(item: &AreaItem) -> String {
    match item {
        AreaItem::AllNotes => "all-notes".into(),
        AreaItem::Note(id) => format!("note-{id}"),
        AreaItem::Channel(id) => format!("channel-{id}"),
        AreaItem::HermesSession(id) => format!("hermes-{id}"),
        AreaItem::HermesHidden => "hermes-hidden".into(),
        AreaItem::HermesBot(name) => format!("bot-{name}"),
        AreaItem::HermesRoom(id) => format!("room-{id}"),
        AreaItem::HermesJobs => "hermes-jobs".into(),
        AreaItem::HermesCapabilities => "hermes-capabilities".into(),
        AreaItem::Workspace(section) => format!("workspace-{}", section.id()),
        AreaItem::WorkspaceSections => "workspace".into(),
        AreaItem::Terminal(id) => format!("terminal-{id}"),
        AreaItem::TerminalServers => "terminal".into(),
        AreaItem::Calendar => "calendar".into(),
        AreaItem::Automations => "automations".into(),
    }
}

/// What an area says instead of rows.
fn area_hint_text(area: Area, hint: AreaHint, l: &L10n) -> String {
    match (area, hint) {
        (_, AreaHint::Loading) => l.loading_short(),
        (Area::Notes, AreaHint::Empty) => l.no_notes_yet(),
        (Area::Channels, AreaHint::Empty) => l.channel_empty_state(),
        (Area::Hermes, AreaHint::Empty) => l.hermes_no_conversations_message(),
        (_, AreaHint::Empty) => l.terminal_no_servers_configured(),
        (Area::Notes, AreaHint::Failed) => l.failed_to_load_notes(),
        (Area::Channels, AreaHint::Failed) => l.channel_load_error(),
        (Area::Hermes, AreaHint::Failed) => l.desktop_hermes_sessions_failed(),
        (_, AreaHint::Failed) => l.desktop_action_failed(),
        (_, AreaHint::ArchivedFailed) => l.hermes_archived_load_error(),
    }
}

/// The query the search hits shown answer, for their highlights: with a
/// history shown, its own part's hits (always the query typed: a part is
/// asked anew with each); otherwise the merged results' query.
fn hit_query(store: &ChatListStore, shown: Option<History>) -> String {
    match shown {
        Some(_) => store.query().trim().to_string(),
        None => store.searched().to_string(),
    }
}

/// The rows for the store as it is, the folder tree's and the chats':
/// search hits while a query is typed (no folders), else the sections; a
/// hint when there is nothing to list. With a history `shown`, a search
/// lists that history's hits alone.
fn build_rows(
    store: &ChatListStore,
    has_account: bool,
    shown: Option<History>,
    chats_shown: ChatsShown,
    now: &DateTime<Local>,
) -> (Vec<SidebarItem>, Vec<SidebarItem>) {
    if store.is_searching() {
        let mut rows = vec![SidebarItem::Header(Section::Results, None)];
        // Hits for another query (one still on its way, or one that failed)
        // are not this query's.
        let current = store
            .results
            .as_ref()
            .filter(|_| store.searched() == store.query().trim());
        // With Hermes beside the account, each side lists its own part and
        // says what is true of it alone.
        if let Some(history) = shown {
            let hermes = history == History::Hermes;
            match store.side_search(hermes) {
                SideSearch::Found { hits, complete } => {
                    let none = hits.is_empty();
                    rows.extend(hits.into_iter().map(SidebarItem::SearchHit));
                    if none && complete {
                        rows.push(SidebarItem::Hint(Hint::NoResults));
                    }
                    if !complete {
                        rows.push(SidebarItem::Hint(Hint::SearchIncomplete));
                    }
                }
                SideSearch::Failed => rows.push(SidebarItem::Hint(if hermes {
                    Hint::HermesSearchFailed
                } else {
                    Hint::Failed
                })),
                // Its part on its way: what this side showed for the query
                // stays (a search asked again), else Loading.
                SideSearch::Waiting => {
                    let kept: Vec<SidebarItem> = current
                        .iter()
                        .flat_map(|r| r.hits.iter())
                        .filter(|hit| crate::stores::areas::is_hermes_chat(&hit.chat_id) == hermes)
                        .cloned()
                        .map(SidebarItem::SearchHit)
                        .collect();
                    if kept.is_empty() {
                        rows.push(SidebarItem::Hint(Hint::Loading));
                    }
                    rows.extend(kept);
                }
            }
            return (vec![], rows);
        }
        match current {
            Some(results) => {
                rows.extend(results.hits.iter().cloned().map(SidebarItem::SearchHit));
                // "No results" waits for the Hermes sessions too.
                if results.hits.is_empty()
                    && results.complete
                    && !store.searching
                    && !store.hermes_search_failed
                {
                    rows.push(SidebarItem::Hint(Hint::NoResults));
                }
                if !results.complete {
                    rows.push(SidebarItem::Hint(Hint::SearchIncomplete));
                }
                if store.hermes_search_failed {
                    rows.push(SidebarItem::Hint(Hint::HermesSearchFailed));
                }
            }
            None if !store.searching && store.search_error.is_some() => {
                rows.push(SidebarItem::Hint(Hint::Failed))
            }
            None => rows.push(SidebarItem::Hint(Hint::Loading)),
        }
        return (vec![], rows);
    }
    let Some(list) = store.merged() else {
        let hint = if store.load_error.is_some() {
            Hint::Failed
        } else {
            Hint::Loading
        };
        return (vec![], vec![SidebarItem::Hint(hint)]);
    };
    let sections = build_sidebar(&list, now);
    let folders = folder_rows(&sections, &store.expanded());
    let chats = flatten(&sections, &list, chats_shown);
    if chats.is_empty() && folders.is_empty() {
        // "No conversations yet" is only true once a sync has finished, or
        // when there is no server to sync with (direct or Hermes only).
        let synced = store.sync.as_ref().is_none_or(|s| s.ever_completed);
        let hint = if synced || !has_account {
            Hint::NoChats
        } else {
            Hint::Syncing
        };
        return (vec![], vec![SidebarItem::Hint(hint)]);
    }
    (folders, chats)
}

impl Render for SidebarView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let started = std::time::Instant::now();
        self.rebuild_if_needed(cx);
        let focused = self.list_has_focus(window);
        if focused && (!self.list_focused || self.place_cursor) {
            self.ensure_cursor(cx);
        }
        self.place_cursor = false;
        self.list_focused = focused;
        self.selected_row = self.selection(cx);
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let account = footer_account(&self.stores, cx);
        self.follow_hermes_reads(cx);
        let sync = if crate::views::account_menu::setup(&self.stores, cx)
            == crate::views::account_menu::MenuSetup::Hermes
        {
            hermes_caption(&account.name, self.hermes_reach(cx), &l)
        } else {
            sync_state(self.stores.chat_list.read(cx), &l)
        };
        let banner = self.selection_bar(&t, cx);
        let list = v_virtual_list(
            cx.entity(),
            "sidebar-rows",
            self.sizes.clone(),
            |this, range, window, cx| this.render_rows(range, window, cx),
        )
        .track_scroll(&self.scroll)
        .size_full();
        // A drag that ended anywhere leaves no outline or timer behind.
        if !cx.has_active_drag() && (self.drop_target.is_some() || self.spring.is_some()) {
            self.drop_target = None;
            self.spring = None;
        }
        let body = div()
            .id("sidebar-list")
            .debug_selector(|| "sidebar-list".into())
            // An outline, as Finder's and Mail's sidebars: rows with their
            // level, selected and expanded states.
            .role(Role::Tree)
            .aria_label(SharedString::from(l.desktop_chats_label()))
            .key_context(SIDEBAR_LIST_CONTEXT)
            .track_focus(&self.list_focus)
            // ⌘I (Get Info) on a folder with settings: they open. Anywhere
            // else no handler here, so Chat › Chat Settings… is the open
            // chat's, greyed while it offers none.
            .when(self.settings_folder(window, cx).is_some(), |d| {
                d.on_action(
                    cx.listener(|this, _: &crate::actions::ChatSettings, window, cx| {
                        match this.settings_folder(window, cx) {
                            Some(id) => crate::views::folder_settings::open(
                                this.stores.clone(),
                                &id,
                                window,
                                cx,
                            ),
                            None => cx.propagate(),
                        }
                    }),
                )
            })
            // A click opens a row without taking focus from the composer;
            // Tab is the way in, as in a source list.
            .on_mouse_down(MouseButton::Left, |_, window, _| window.prevent_default())
            .on_key_down(
                cx.listener(|this, ev: &KeyDownEvent, window, cx| this.on_list_key(ev, window, cx)),
            )
            // ⌘⌫ (Chat › Delete…) on the row the keyboard is on: a chat, or
            // the account's own folder (Delete Folder…, which asks first).
            .on_action(cx.listener(|this, _: &DeleteChat, window, cx| {
                if this.run_on_selection(&ChatCommand::Delete, window, cx) {
                    return;
                }
                match this.cursor.clone() {
                    Some(KeyRow::Chat(id)) => this.run(&id, ChatCommand::Delete, window, cx),
                    Some(KeyRow::Folder(id)) => this.confirm_delete_folder(&id, window, cx),
                    _ => {}
                }
            }))
            // A right click between rows: the list's own menu (New Folder).
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(|this, ev: &MouseDownEvent, window, cx| {
                    this.list_menu(ev.position, window, cx)
                }),
            )
            .flex_1()
            .min_h_0()
            .relative()
            .child(list)
            .child(self.edges(window, &t, cx));
        let search = bare_input(&self.search, l.desktop_search_chats(), t.metrics.control)
            .accessibility_id("sidebar-search-field");
        // While it holds a query: its ⓧ, in the hint's place.
        let clear_search: Option<ClickHandler> =
            (!self.search.read(cx).value().is_empty()).then(|| {
                let this = cx.entity().downgrade();
                Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                    this.update(cx, |s, cx| s.clear_search(window, cx)).ok();
                }) as ClickHandler
            });
        let switcher = self.history_switcher(cx);
        let search_focused =
            gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window);
        let this = cx.entity().downgrade();
        let frame = SidebarFrame::new(body, sync, account)
            .width(crate::views::main_window::SidebarWidth::of(cx))
            .account_role(footer_role(&self.stores, cx).map(SharedString::from))
            .badge(account_badge(&self.stores, cx))
            .head_focus(self.head_focus.clone())
            .switcher(switcher)
            .search(search, self.search_shown(cx), search_focused)
            .on_clear_search(clear_search)
            .banner(banner)
            .on_search(Rc::new(move |_, window, cx| {
                this.update(cx, |s, cx| s.toggle_search(window, cx)).ok();
            }))
            .on_compose(Rc::new(|_, window, cx| {
                window.dispatch_action(Box::new(NewChat), cx)
            }))
            .on_account({
                let stores = self.stores.clone();
                Rc::new(move |e: &ClickEvent, window, cx| {
                    crate::views::account_menu::show(&stores, e.position(), window, cx)
                })
            });
        self.work.set(self.work.get() + started.elapsed());
        div()
            .id("sidebar-root")
            // Next and Previous Area from the search field, the top rows or
            // the list leave the sidebar.
            .on_action(cx.listener(
                |this, _: &crate::actions::MoveFocusToNextArea, window, cx| {
                    this.leave_sidebar(true, window, cx)
                },
            ))
            .on_action(cx.listener(
                |this, _: &crate::actions::MoveFocusToPreviousArea, window, cx| {
                    this.leave_sidebar(false, window, cx)
                },
            ))
            .h_full()
            .flex_none()
            // Esc in a name field leaves it without saving; in the search
            // field it clears the query, then leaves the field. The app's
            // Esc (Stop Generating) and the field would take the key first;
            // the capture phase reaches the sidebar before either.
            .capture_action(cx.listener(
                |this, _: &gpui_kit::component::input::Escape, window, cx| {
                    this.escape_field(window, cx)
                },
            ))
            .capture_action(
                cx.listener(|this, _: &crate::actions::StopGenerating, window, cx| {
                    // As the Esc key only. Chat › Stop Generating, or
                    // another key bound to it, goes on to stop the reply.
                    if this.esc_key.get() {
                        this.escape_field(window, cx)
                    }
                }),
            )
            // Esc leaves a rename without saving, then selection mode.
            .capture_key_down(cx.listener(|this, ev: &KeyDownEvent, window, cx| {
                if ev.keystroke.key == "escape" {
                    if this.is_renaming(None) {
                        this.cancel_rename(window, cx);
                        cx.stop_propagation();
                    } else if this.selecting.is_some() {
                        this.end_selection(cx);
                        cx.stop_propagation();
                    }
                }
            }))
            .child(frame)
    }
}

#[cfg(test)]
mod selection_tests {
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// With Hermes alone the bottom bar names the connection and says
    /// whether it answers: connected, can't connect, or not known yet.
    #[test]
    fn hermes_alone_names_its_connection_and_whether_it_answers() {
        let l = L10n::new("en");
        for (reach, detail) in [
            (Some(true), "Harbour Hermes · connected"),
            (Some(false), "Harbour Hermes · can't connect"),
            (None, "Harbour Hermes"),
        ] {
            assert_eq!(
                hermes_caption("Harbour Hermes", reach, &l),
                SyncState::Connection {
                    detail: detail.into(),
                    reachable: reach
                },
            );
        }
    }

    struct Footer {
        key: bool,
    }

    impl Render for Footer {
        fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let t = cx.conduit().clone();
            div().size_full().child(footer_button(
                "footer-under-test",
                "Archived".into(),
                Some(false),
                Some("3".into()),
                true,
                self.key,
                &t,
            ))
        }
    }

    /// A footer row ("Load more", "Archived") the arrows stand on rings
    /// while the list has the keyboard, as every other row: the wash alone
    /// no longer tells a key list from one without focus.
    #[gpui_kit::test]
    fn a_selected_footer_row_rings_in_a_key_list(cx: &mut TestAppContext) {
        cx.update(|cx| {
            cx.set_global(ConduitTheme::new(
                "conduit",
                false,
                conduit_components::theme::DesignPrefs::default(),
                gpui_kit::blue(),
            ))
        });
        for key in [true, false] {
            let (_, vcx) = cx.add_window_view(move |_, _| Footer { key });
            vcx.run_until_parked();
            assert_eq!(
                vcx.debug_bounds("key-selection").is_some(),
                key,
                "key {key}"
            );
        }
    }

    fn bench(cx: &mut TestAppContext) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
        bench_on(FakeDaemon::new(), cx)
    }

    fn bench_on(
        daemon: FakeDaemon,
        cx: &mut TestAppContext,
    ) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            gpui_kit::init(cx);
            conduit_components::theme::install(
                conduit_components::theme::ConduitTheme::new(
                    "conduit",
                    false,
                    conduit_components::theme::DesignPrefs::default(),
                    gpui_kit::black(),
                ),
                cx,
            );
            cx.set_global(conduit_components::Strings::default());
            cx.set_global(crate::l10n::L10n::new("en"));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SidebarView::new(s, window, cx));
        (stores, view, vcx)
    }

    /// Two chats and an empty folder of the account's own, as the daemon
    /// lists them (a rename answers with the same list).
    fn two_chats_and_a_folder() -> FakeDaemon {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let list: conduit_protocol::ChatList = serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now},
                {"id": "chat-b", "title": "Bread starter", "updatedAtMs": now - 1},
            ],
            "folders": [{"id": "recipes", "name": "Recipes"}],
        }))
        .unwrap();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list.clone());
        daemon.returns::<methods::ChatsRename>(list);
        daemon
    }

    /// Go › Chats with every chat in a folder and a model pinned: the list
    /// has no Chats heading (nothing is listed under it), so the keyboard
    /// goes to the folder tree, the chats' own: the Folders heading, open,
    /// never the Models section above it.
    #[gpui_kit::test]
    fn go_to_chats_with_every_chat_filed_lands_on_the_folders(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [
                    {"id": "filed", "title": "Sourdough", "updatedAtMs": now,
                     "folderId": "recipes"},
                ],
                "folders": [{"id": "recipes", "name": "Recipes"}],
            }))
            .unwrap(),
        );
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(serde_json::json!({"models": [
                {"id": "kestrel", "name": "Kestrel", "pinned": true},
            ]}))
            .unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| {
            c.refresh(cx);
            c.refresh_pinned_models(cx);
        });
        vcx.run_until_parked();
        for folders_closed in [false, true] {
            stores.sections.update(vcx, |s, cx| {
                s.set_collapsed(ListGroup::Folders.key(), folders_closed, cx)
            });
            vcx.run_until_parked();
            view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
            vcx.run_until_parked();
            view.read_with(vcx, |s, _| {
                assert_eq!(
                    s.cursor(),
                    Some(&KeyRow::Group(ListGroup::Folders)),
                    "Folders closed: {folders_closed}; rows {:?}",
                    s.rows
                )
            });
            stores.sections.read_with(vcx, |s, _| {
                assert!(
                    !s.is_collapsed(ListGroup::Folders.key()),
                    "Folders left closed"
                )
            });
        }
    }

    /// A chat opened from elsewhere (the palette, a link) inside a closed
    /// folder of a closed Folders section shows: the section holding it
    /// and its folder open, and nothing else (the Chats section stays as it
    /// was).
    #[gpui_kit::test]
    fn opening_a_filed_chat_opens_the_folders_section_and_its_folder(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let list: conduit_protocol::ChatList = serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now},
                {"id": "filed", "title": "Sourdough", "updatedAtMs": now - 1,
                 "folderId": "recipes"},
            ],
            "folders": [{"id": "recipes", "name": "Recipes"}],
        }))
        .unwrap();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list);
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.sections.update(vcx, |s, cx| {
            s.set_collapsed("chats.folders", true, cx);
            s.set_collapsed("chats", true, cx);
        });
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| n.open("filed", cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        view.read_with(vcx, |s, _| {
            assert!(
                s.rows.iter().any(|r| r.chat_id() == Some("filed")),
                "{:?}",
                s.rows
            );
        });
        stores.sections.read_with(vcx, |s, _| {
            assert!(!s.is_collapsed("chats.folders"));
            assert!(s.is_collapsed("chats"), "the Chats section was opened too");
        });
    }

    /// Return in a chat's name field saves the name typed, with the list's
    /// keyboard row on a folder (where a click on it leaves the row): not
    /// the list's Return, which edits that folder's name instead.
    #[gpui_kit::test]
    fn return_in_a_name_field_saves_it_whatever_row_the_keyboard_is_on(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = two_chats_and_a_folder();
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.cursor = Some(KeyRow::Folder("recipes".into()));
            s.start_rename("chat-a", window, cx);
        });
        vcx.simulate_input("tide charts");
        vcx.simulate_keystrokes("enter");
        assert_eq!(
            daemon.calls::<methods::ChatsRename>(),
            vec![serde_json::json!({"id": "chat-a", "title": "tide charts"})]
        );
        view.read_with(vcx, |s, _| {
            assert_eq!(s.name_target(), None, "a name field is still open")
        });
    }

    /// The arrows, Home and End in a name field are the field's: they move
    /// its caret, never the list's keyboard row, the open chat or the
    /// chosen chats.
    #[gpui_kit::test]
    fn arrows_in_a_name_field_move_its_caret_not_the_list(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.cursor = Some(KeyRow::Chat("chat-a".into()));
            s.start_rename("chat-a", window, cx);
        });
        vcx.simulate_input("neap");
        // ↑ and ↓ have no line to go to in the field; → at its end and ←
        // at its start nowhere either. Each is checked on its own: ↓ then
        // ↑ would come back to the same row.
        for key in ["down", "up", "right", "shift-down", "home", "left"] {
            vcx.simulate_keystrokes(key);
            view.read_with(vcx, |s, _| {
                assert_eq!(s.cursor(), Some(&KeyRow::Chat("chat-a".into())), "{key}");
                assert!(s.selecting.is_none(), "{key} chose chats");
            });
            stores.navigation.read_with(vcx, |n, _| {
                assert_eq!(
                    n.selected_chat(),
                    Some("chat-a"),
                    "{key} opened another chat"
                )
            });
        }
        vcx.simulate_input("spring ");
        view.read_with(vcx, |s, cx| {
            assert_eq!(
                s.rename_input().map(|i| i.read(cx).value().to_string()),
                Some("spring neap".to_string())
            );
        });
    }

    /// Esc in a name field leaves it without saving. The window's own Esc,
    /// Stop Generating, which the chat pane takes anywhere, does not get it
    /// first (and stop a reply).
    #[gpui_kit::test]
    fn esc_in_a_name_field_leaves_it_and_stops_no_reply(cx: &mut TestAppContext) {
        use crate::actions::StopGenerating;
        use conduit_protocol::methods;
        let daemon = two_chats_and_a_folder();
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        // Esc as the default keymap binds it, taken on the app as the chat
        // pane takes it.
        let stopped = Rc::new(std::cell::Cell::new(false));
        vcx.update(|_, cx| {
            cx.bind_keys([gpui_kit::KeyBinding::new("escape", StopGenerating, None)]);
            let stopped = stopped.clone();
            cx.on_action(move |_: &StopGenerating, _| stopped.set(true));
        });
        view.update_in(vcx, |s, window, cx| s.start_rename("chat-a", window, cx));
        vcx.simulate_input("neap");
        vcx.simulate_keystrokes("escape");
        view.read_with(vcx, |s, _| {
            assert_eq!(s.name_target(), None, "the name field is still open")
        });
        assert!(!stopped.get(), "Esc in the name field stopped a reply");
        assert!(daemon.calls::<methods::ChatsRename>().is_empty());
    }

    /// Esc in the search field clears the query, and in the empty field
    /// leaves it for the message field. The window's own Esc, Stop
    /// Generating, does not get the key first (and stop a reply).
    #[gpui_kit::test]
    fn esc_in_the_search_field_clears_it_and_stops_no_reply(cx: &mut TestAppContext) {
        use crate::actions::StopGenerating;
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        // Esc as the default keymap binds it, taken on the app as the chat
        // pane takes it.
        let stopped = Rc::new(std::cell::Cell::new(false));
        let left = Rc::new(std::cell::Cell::new(false));
        vcx.update(|_, cx| {
            cx.bind_keys([gpui_kit::KeyBinding::new("escape", StopGenerating, None)]);
            let stopped = stopped.clone();
            cx.on_action(move |_: &StopGenerating, _| stopped.set(true));
            let left = left.clone();
            cx.on_action(move |_: &FocusComposer, _| left.set(true));
        });
        view.update_in(vcx, |s, window, cx| {
            s.search_for("tide", window, cx);
            s.focus_search(window, cx);
        });
        vcx.run_until_parked();
        vcx.simulate_keystrokes("escape");
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.search.read(cx).value().as_ref(), "", "the query stayed");
        });
        assert!(!stores.chat_list.read_with(vcx, |c, _| c.is_searching()));
        assert!(!stopped.get(), "Esc in the search field stopped a reply");
        assert!(!left.get(), "the first Esc left the field");
        vcx.simulate_keystrokes("escape");
        assert!(left.get(), "Esc in the empty field stayed in it");
        assert!(
            !stopped.get(),
            "Esc in the empty search field stopped a reply"
        );
    }

    /// The search field opens in place (the search button, or Find) and
    /// remembers where the keyboard was: Esc with a query clears it and
    /// stays; Esc in the empty field closes it and gives the keyboard back
    /// there (here the list), and the button closes an open field too.
    #[gpui_kit::test]
    fn the_search_field_opens_in_place_and_esc_gives_the_keyboard_back(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let state = |vcx: &mut VisualTestContext| {
            view.update_in(vcx, |s, window, cx| {
                let field = gpui_kit::Focusable::focus_handle(s.search.read(cx), cx);
                (
                    s.search_shown(cx),
                    field.is_focused(window),
                    s.list_focus.is_focused(window),
                )
            })
        };
        assert!(!state(vcx).0, "the field shows before it is opened");
        view.update_in(vcx, |s, window, cx| window.focus(&s.list_focus, cx));
        view.update_in(vcx, |s, window, cx| s.toggle_search(window, cx));
        vcx.run_until_parked();
        assert_eq!(state(vcx), (true, true, false), "the button opens it");
        view.update_in(vcx, |s, window, cx| s.search_for("tide", window, cx));
        view.update_in(vcx, |s, window, cx| s.escape_search(window, cx));
        vcx.run_until_parked();
        assert_eq!(state(vcx), (true, true, false), "Esc with a query left");
        view.update_in(vcx, |s, window, cx| s.escape_search(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            state(vcx),
            (false, false, true),
            "Esc in the empty field: closed, the keyboard back in the list"
        );
        // The button closes an open field, its query cleared.
        view.update_in(vcx, |s, window, cx| {
            s.toggle_search(window, cx);
            s.search_for("bread", window, cx);
            s.toggle_search(window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(state(vcx), (false, false, true));
        assert!(!stores.chat_list.read_with(vcx, |c, _| c.is_searching()));
    }

    /// Whether the list's sections sit under headings (the inset Load More
    /// and the hints take) is the composed sections' own: the destination
    /// rows and Channels' channels above them, open or closed, change
    /// nothing.
    #[gpui_kit::test]
    fn channels_open_or_closed_leaves_the_sections_inset_alone(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                channels: true,
                ..Default::default()
            },
            vcx,
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.areas.update(vcx, |a, cx| {
            a.channels = Some(vec![
                serde_json::from_value(serde_json::json!({"id": "harbour", "name": "harbour"}))
                    .unwrap(),
            ]);
            cx.notify()
        });
        vcx.run_until_parked();
        let shown = |open: bool, vcx: &mut VisualTestContext| {
            stores
                .sections
                .update(vcx, |s, cx| s.set_collapsed(Area::Channels.id(), !open, cx));
            vcx.run_until_parked();
            view.update(vcx, |s, cx| {
                s.rebuild_if_needed(cx);
                assert_eq!(
                    s.rows
                        .iter()
                        .any(|r| r.area_item().is_some_and(|i| i.area() == Area::Channels)),
                    open
                );
                s.areas_shown
            })
        };
        // The composed list starts with the Folders heading.
        assert!(shown(false, vcx), "Channels closed");
        assert!(shown(true, vcx), "Channels open");
    }

    /// Find opened from a chat's name field: the name field goes (its name
    /// saved), so Esc in the empty search field gives the keyboard to the
    /// message field, not to the field that is gone.
    #[gpui_kit::test]
    fn esc_after_find_from_a_rename_goes_to_the_composer(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let left = Rc::new(std::cell::Cell::new(false));
        vcx.update(|_, cx| {
            let left = left.clone();
            cx.on_action(move |_: &FocusComposer, _| left.set(true));
        });
        view.update_in(vcx, |s, window, cx| {
            s.run("chat-a", ChatCommand::Rename, window, cx)
        });
        vcx.run_until_parked();
        assert!(view.read_with(vcx, |s, _| s.is_renaming(Some("chat-a"))));
        view.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| s.escape_search(window, cx));
        vcx.run_until_parked();
        assert!(
            left.get(),
            "Esc gave the keyboard to the name field that is gone"
        );
    }

    /// Esc in a name field opened from the search field (File › New Folder
    /// with the keyboard in it) leaves the name field and gives the
    /// keyboard back to the search field: that one Esc is not the search
    /// field's as well, sending the keyboard on to the message field.
    #[gpui_kit::test]
    fn esc_in_a_name_field_is_not_the_search_fields_too(cx: &mut TestAppContext) {
        use crate::actions::StopGenerating;
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let left = Rc::new(std::cell::Cell::new(false));
        vcx.update(|_, cx| {
            cx.bind_keys([gpui_kit::KeyBinding::new("escape", StopGenerating, None)]);
            cx.on_action(|_: &StopGenerating, _| {});
            let left = left.clone();
            cx.on_action(move |_: &FocusComposer, _| left.set(true));
        });
        view.update_in(vcx, |s, window, cx| {
            s.focus_search(window, cx);
            s.start_new_folder(None, window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert!(matches!(
                s.name_target(),
                Some(NameTarget::NewFolder { .. })
            ))
        });
        vcx.simulate_keystrokes("escape");
        view.read_with(vcx, |s, _| assert_eq!(s.name_target(), None));
        assert!(
            !left.get(),
            "the name field's Esc left the search field too"
        );
        view.update_in(vcx, |s, window, cx| {
            assert!(
                gpui_kit::Focusable::focus_handle(s.search.read(cx), cx).is_focused(window),
                "the keyboard did not go back to the search field"
            );
        });
    }

    /// Chat › Stop Generating chosen from the menu while the search field
    /// or a name field has the keyboard stops the reply and leaves the
    /// field as it is: only the Esc key is a field's Esc.
    #[gpui_kit::test]
    fn stop_generating_from_the_menu_stops_the_reply_from_a_field(cx: &mut TestAppContext) {
        use crate::actions::StopGenerating;
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let stopped = Rc::new(std::cell::Cell::new(false));
        vcx.update(|window, cx| {
            window.activate_window();
            cx.bind_keys([gpui_kit::KeyBinding::new("escape", StopGenerating, None)]);
            let stopped = stopped.clone();
            cx.on_action(move |_: &StopGenerating, _| stopped.set(true));
        });
        view.update_in(vcx, |s, window, cx| {
            s.search_for("tide", window, cx);
            s.focus_search(window, cx);
        });
        vcx.run_until_parked();
        vcx.dispatch_action(StopGenerating);
        assert!(
            stopped.get(),
            "the menu's Stop Generating was the search field's Esc"
        );
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.search.read(cx).value().as_ref(), "tide");
        });
        // An Esc press before it does not make the next menu pick an Esc.
        vcx.simulate_keystrokes("escape");
        stopped.set(false);
        view.update_in(vcx, |s, window, cx| s.start_rename("chat-a", window, cx));
        vcx.run_until_parked();
        vcx.dispatch_action(StopGenerating);
        assert!(
            stopped.get(),
            "the menu's Stop Generating was the name field's Esc"
        );
        view.read_with(vcx, |s, _| {
            assert_eq!(s.name_target(), Some(&NameTarget::Chat("chat-a".into())));
        });
    }

    /// The pinned models are the list's first section, Models, under its
    /// heading and inside the list's scroller; a search's results replace
    /// them with the rest of the list.
    #[gpui_kit::test]
    fn pinned_models_are_the_lists_first_section_but_not_in_search_results(
        cx: &mut TestAppContext,
    ) {
        use conduit_protocol::methods;
        let daemon = two_chats_and_a_folder();
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(serde_json::json!({"models": [
                {"id": "kestrel", "name": "Kestrel", "pinned": true},
                {"id": "wren", "name": "Wren"},
            ]}))
            .unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| {
            c.refresh(cx);
            c.refresh_pinned_models(cx);
        });
        vcx.run_until_parked();
        let models = |vcx: &mut VisualTestContext| -> Vec<String> {
            view.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            view.read_with(vcx, |s, _| {
                s.rows
                    .iter()
                    .map(|r| format!("{r:?}"))
                    .take_while(|r| r.contains("Models") || r.starts_with("Model("))
                    .map(|r| {
                        r.split(['{', '(', ' '])
                            .next()
                            .unwrap_or_default()
                            .to_string()
                    })
                    .collect()
            })
        };
        assert_eq!(models(vcx), ["GroupHeader", "Model"]);
        let list = vcx.debug_bounds("sidebar-list").expect("the list");
        let row = vcx.debug_bounds("model-kestrel").expect("the pinned model");
        assert!(list.contains(&row.origin), "{row:?} outside {list:?}");
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("bread", cx));
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        // Anywhere in the results, not only at their top.
        view.read_with(vcx, |s, _| {
            assert!(
                !s.rows.iter().any(|r| matches!(
                    r,
                    SidebarItem::Model(_)
                        | SidebarItem::GroupHeader {
                            group: ListGroup::Models,
                            ..
                        }
                )),
                "{:?}",
                s.rows
            )
        });
    }

    /// However many models are pinned, each is a row of the list, which
    /// scrolls with them; closing Models gives the chats the room.
    #[gpui_kit::test]
    fn many_pinned_models_scroll_with_the_list_and_close_with_their_heading(
        cx: &mut TestAppContext,
    ) {
        use conduit_protocol::methods;
        let daemon = two_chats_and_a_folder();
        let models: Vec<_> = (0..30)
            .map(|n| serde_json::json!({"id": format!("m{n}"), "name": format!("Model {n}"), "pinned": true}))
            .collect();
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(serde_json::json!({"models": models})).unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        vcx.simulate_resize(gpui_kit::size(px(280.), px(600.)));
        stores.chat_list.update(vcx, |c, cx| {
            c.refresh(cx);
            c.refresh_pinned_models(cx);
        });
        vcx.run_until_parked();
        let count = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, _| {
                s.rows
                    .iter()
                    .filter(|r| format!("{r:?}").starts_with("Model("))
                    .count()
            })
        };
        assert_eq!(count(vcx), 30, "every pinned model is a row");
        let row = vcx.update(|_, cx| cx.conduit().metrics.row_height);
        let first = vcx.debug_bounds("model-m0").expect("the first pin");
        assert_eq!(first.size.height, px(row));
        view.update(vcx, |s, cx| {
            s.stores
                .sections
                .update(cx, |st, cx| st.toggle_collapsed("models", cx))
        });
        vcx.run_until_parked();
        assert_eq!(count(vcx), 0, "closed, Models keeps its heading only");
    }

    /// On an account with nothing yet, the folder being named is the list:
    /// "No conversations yet" does not stand under it, as it will not once
    /// the folder is made.
    #[gpui_kit::test]
    fn naming_the_first_folder_takes_the_empty_lists_place(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({"chats": []})).unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let empty = SidebarItem::Hint(Hint::NoChats);
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| assert!(s.rows.contains(&empty), "{:?}", s.rows));
        view.update_in(vcx, |s, window, cx| {
            s.edit_name(
                NameTarget::NewFolder { parent: None },
                "Plans".into(),
                window,
                cx,
            );
            cx.notify();
        });
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert!(
                s.rows
                    .iter()
                    .any(|r| matches!(r, SidebarItem::NewFolder { .. })),
                "{:?}",
                s.rows
            );
            // The Chats heading stays, for its menu, with nothing under it.
            assert!(!s.rows.contains(&empty), "{:?}", s.rows);
        });
    }

    /// The pinned models read after the chats, while the list is
    /// scrolled: Models comes in above what shows, and what shows stays
    /// where it is.
    #[gpui_kit::test]
    fn models_read_after_the_chats_leave_a_scrolled_list_where_it_is(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let chats: Vec<_> = (0..40)
            .map(|n| serde_json::json!({"id": format!("c{n}"), "title": format!("Chat {n}"), "updatedAtMs": now - n}))
            .collect();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({"chats": chats})).unwrap(),
        );
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(serde_json::json!({"models": [
                {"id": "kestrel", "name": "Kestrel", "pinned": true},
                {"id": "wren", "name": "Wren", "pinned": true},
            ]}))
            .unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        vcx.simulate_resize(gpui_kit::size(px(280.), px(500.)));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| {
            s.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-300.)));
            cx.notify();
        });
        vcx.run_until_parked();
        let at = |vcx: &mut VisualTestContext| {
            view.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            vcx.debug_bounds("row-time-c15")
                .expect("chat 15 in sight")
                .origin
                .y
        };
        let before = at(vcx);
        stores
            .chat_list
            .update(vcx, |c, cx| c.refresh_pinned_models(cx));
        vcx.run_until_parked();
        let after = at(vcx);
        assert!(
            (f32::from(after) - f32::from(before)).abs() < 0.5,
            "chat 15 moved from {before:?} to {after:?}"
        );
        view.read_with(vcx, |s, _| {
            assert!(
                s.rows
                    .iter()
                    .any(|r| format!("{r:?}").starts_with("Model("))
            )
        });
    }

    /// Tags… is offered where the core says the chat keeps tags (an Open
    /// WebUI chat), after Generate Title and before Share Chat…, and never
    /// on a chat without them.
    #[gpui_kit::test]
    fn tags_are_offered_only_on_a_chat_that_keeps_them(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let list: conduit_protocol::ChatList = serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "owui", "title": "Tide tables", "updatedAtMs": now,
                 "menu": {"share": true, "generateTitle": true, "tags": true}},
                {"id": "direct", "title": "Bread starter", "updatedAtMs": now - 1},
            ],
        }))
        .unwrap();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list);
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let labels = |id: &str, vcx: &mut VisualTestContext| -> Vec<String> {
            view.read_with(vcx, |s, cx| {
                let chat = s.stores.chat_list.read(cx).find(id).cloned().unwrap();
                s.menu_items(&chat, cx)
                    .into_iter()
                    .map(|(l, _)| l)
                    .collect()
            })
        };
        let owui = labels("owui", vcx);
        let at = |t: &str| owui.iter().position(|l| l == t);
        assert!(at("Tags…").is_some(), "{owui:?}");
        assert!(at("Generate Title") < at("Tags…"), "{owui:?}");
        assert!(at("Tags…") < at("Share Chat…"), "{owui:?}");
        let direct = labels("direct", vcx);
        assert!(!direct.iter().any(|l| l == "Tags…"), "{direct:?}");
    }

    /// With chats chosen, the Chat menu greys what the selection would
    /// swallow (Rename… and the other commands for one chat: a selection
    /// never falls through to the open chat), and keeps what acts on all
    /// of the chosen chats.
    #[gpui_kit::test]
    fn the_chat_menu_greys_one_chat_commands_while_chats_are_chosen(cx: &mut TestAppContext) {
        use crate::menus::{ChatMenuState, MenuState, build_menus, export_disabled};
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        // The open chat as the menu bar reads it, everything offered.
        let state = |choosing: bool| MenuState {
            choosing,
            chat: Some(ChatMenuState {
                pinned: false,
                archived: false,
                folder_id: None,
                unread: false,
                offered: conduit_protocol::ChatMenuAbilities {
                    share: true,
                    duplicate: true,
                    r#move: true,
                    mark_unread: true,
                    generate_title: true,
                    export: true,
                    tags: true,
                },
                branches: false,
            }),
            ..MenuState::default()
        };
        let greyed = |state: &MenuState| -> Vec<String> {
            let menus = build_menus(&L10n::new("en"), state);
            let chat = menus.iter().find(|m| m.name.as_ref() == "Chat").unwrap();
            chat.items
                .iter()
                .filter_map(|i| match i {
                    gpui_kit::MenuItem::Action { name, disabled, .. } if *disabled => {
                        Some(name.to_string())
                    }
                    _ => None,
                })
                .collect()
        };
        let one_chat = [
            "Pin",
            "Mark as Unread",
            "Rename…",
            "Duplicate Chat",
            "Generate Title",
            "Share Chat…",
        ];

        // ⌘-click on B, A open: both chosen.
        view.update(vcx, |s, cx| s.pick_chat("chat-b", Pick::Toggle, cx));
        let chosen = state(view.read_with(vcx, |s, _| s.has_selection()));
        let off = greyed(&chosen);
        for name in one_chat {
            assert!(off.iter().any(|o| o == name), "{name} is on: {off:?}");
        }
        assert!(export_disabled(&chosen), "Export Chat is on");
        for name in ["Archive", "Delete…"] {
            assert!(!off.iter().any(|o| o == name), "{name} is off");
        }

        // A plain click: A alone, its commands back.
        view.update(vcx, |s, cx| s.pick_chat("chat-a", Pick::Only, cx));
        let one = state(view.read_with(vcx, |s, _| s.has_selection()));
        let off = greyed(&one);
        for name in one_chat {
            assert!(!off.iter().any(|o| o == name), "{name} is off: {off:?}");
        }
        assert!(!export_disabled(&one));
    }

    #[gpui_kit::test]
    fn a_checkbox_selection_never_falls_through_to_the_open_chat(cx: &mut TestAppContext) {
        // Listed chats: a choice is of a chat with a row.
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        // Chat A open; "Select Chats…" on B.
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.run("chat-b", ChatCommand::Select, window, cx)
        });
        view.read_with(vcx, |s, _| {
            assert_eq!(
                s.on_selection(&ChatCommand::Delete),
                Some(OnSelection::Bulk(BulkChatAction::Delete, None))
            );
            assert_eq!(
                s.selecting
                    .as_ref()
                    .map(|c| c.iter().cloned().collect::<Vec<_>>()),
                Some(vec!["chat-b".to_string()])
            );
            // Commands for one chat do nothing while chats are chosen.
            assert_eq!(
                s.on_selection(&ChatCommand::Pin),
                Some(OnSelection::Nothing)
            );
            assert_eq!(
                s.on_selection(&ChatCommand::Rename),
                Some(OnSelection::Nothing)
            );
        });
        // Every box unticked: still nothing for the open chat.
        view.update(vcx, |s, cx| s.toggle_selected("chat-b", cx));
        view.read_with(vcx, |s, _| {
            assert_eq!(
                s.on_selection(&ChatCommand::Delete),
                Some(OnSelection::Bulk(BulkChatAction::Delete, None))
            );
        });
        view.update(vcx, |s, cx| s.end_selection(cx));
        view.read_with(vcx, |s, _| {
            assert_eq!(s.on_selection(&ChatCommand::Delete), None)
        });
    }

    /// Go › a section and back (⌘2, then ⌘1) leaves the chat on screen
    /// selected: the keyboard comes back to its row. Channels puts it on
    /// its destination row; Chats with a note shown, on its first chat.
    #[gpui_kit::test]
    fn going_back_to_chats_selects_the_chat_on_screen(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                channels: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.go_to_area(Area::Channels, window, cx)
        });
        vcx.run_until_parked();
        // Channels is a destination row now.
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.cursor(), Some(&KeyRow::Top(TopRow::Channels)));
            assert_eq!(s.selection(cx), Some(KeyRow::Top(TopRow::Channels)));
        });
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(
                s.selection(cx),
                Some(KeyRow::Chat("chat-a".into())),
                "the chat on screen lost its selection"
            );
            assert_eq!(s.cursor(), Some(&KeyRow::Chat("chat-a".into())));
        });
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        // No Chats heading (the chats sit under their own): its first chat.
        view.read_with(vcx, |s, _| {
            assert!(
                matches!(s.cursor(), Some(KeyRow::Chat(_))),
                "{:?}",
                s.cursor()
            );
        });
    }

    /// The chat on screen never shows the Unread dot, whichever row the
    /// keyboard stands on: it is being read.
    #[gpui_kit::test]
    fn the_chat_on_screen_never_shows_unread(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [
                    {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now, "unread": true},
                    {"id": "chat-b", "title": "Bread starter", "updatedAtMs": now - 1, "unread": true},
                ],
                "folders": [],
            }))
            .unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Notes, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            let unread = |id: &str| {
                let chat = s.stores.chat_list.read(cx).find(id).cloned().unwrap();
                s.shows_unread(&chat, cx)
            };
            assert!(!unread("chat-a"), "the chat on screen shows Unread");
            assert!(unread("chat-b"), "another chat lost its Unread");
        });
    }

    /// A Hermes session's dot is the gateway's read state: not on the
    /// session on screen (it is read there), unless it was marked unread
    /// here; never on a gateway that keeps none.
    #[gpui_kit::test]
    fn a_hermes_sessions_dot_follows_the_gateway_but_not_on_screen(cx: &mut TestAppContext) {
        let session = |id: &str, unread: Option<bool>| -> HermesSessionDto {
            serde_json::from_value(serde_json::json!({
                "id": id,
                "chatId": format!("local:hermes_{id}"),
                "title": "Ferry times",
                "unread": unread,
            }))
            .unwrap()
        };
        let (stores, view, vcx) = bench_on(FakeDaemon::new(), cx);
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s1".into()), cx)
        });
        vcx.run_until_parked();
        // The keyboard on another row: the open session is still read.
        view.update(vcx, |s, _| {
            s.list_focused = true;
            s.cursor = Some(KeyRow::Item(AreaItem::HermesSession("s2".into())));
        });
        view.read_with(vcx, |s, cx| {
            let dot = |session: &HermesSessionDto| s.hermes_shows_unread(session, cx);
            assert!(
                !dot(&session("s1", Some(true))),
                "the session on screen shows Unread"
            );
            assert!(
                dot(&session("s2", Some(true))),
                "another session lost its Unread"
            );
            assert!(!dot(&session("s2", Some(false))));
            assert!(
                !dot(&session("s2", None)),
                "a gateway without read state shows a dot"
            );
        });
        stores
            .areas
            .update(vcx, |a, _| a.hermes_marked_unread_here("s1", true));
        view.read_with(vcx, |s, cx| {
            assert!(
                s.hermes_shows_unread(&session("s1", Some(true)), cx),
                "a session marked unread here lost its dot while on screen"
            );
        });
    }

    /// Ordering: the open session is marked unread here; then it is opened
    /// again. Return on its row, where navigation sees no change, marks it
    /// read on the gateway; opened anyhow else (its chat id, as the palette
    /// and Return on a search hit do), the mark goes.
    #[gpui_kit::test]
    fn opening_a_session_marked_unread_here_reads_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<conduit_protocol::methods::HermesSessionsUpdate>(
            conduit_protocol::HermesSessions::default(),
        );
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s1".into()), cx)
        });
        vcx.run_until_parked();
        stores
            .areas
            .update(vcx, |a, _| a.hermes_marked_unread_here("s1", true));

        // Return on its row.
        view.update_in(vcx, |s, window, cx| {
            // Its row in the list, the keyboard on it.
            let item = AreaItem::HermesSession("s1".into());
            s.rows = Rc::new(vec![SidebarItem::AreaRow(
                crate::views::sidebar_model::AreaRow {
                    item: item.clone(),
                    title: "Ferry times".into(),
                    updated_at_ms: None,
                    unread: 0,
                    pinned: false,
                    session: None,
                    icon: None,
                    dimmed: false,
                    bot: None,
                    room: None,
                },
            )]);
            s.cursor = Some(KeyRow::Item(item));
            s.confirm(window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<conduit_protocol::methods::HermesSessionsUpdate>(),
            vec![serde_json::json!({"id": "s1", "unread": false})]
        );
        stores
            .areas
            .read_with(vcx, |a, _| assert!(!a.hermes_unread_while_open("s1")));

        // Away, marked again, then back by its chat id.
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        stores
            .areas
            .update(vcx, |a, _| a.hermes_marked_unread_here("s1", true));
        stores
            .navigation
            .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
        vcx.run_until_parked();
        stores
            .areas
            .read_with(vcx, |a, _| assert!(!a.hermes_unread_while_open("s1")));
    }

    /// A Hermes session a search found opens as its session, and is never
    /// taken into chats chosen together (no bulk change can touch it).
    #[gpui_kit::test]
    fn a_hermes_search_hit_opens_its_session_and_is_never_chosen(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(FakeDaemon::new(), cx);
        stores.chat_list.update(vcx, |c, _| {
            c.set_query_for_test("ferry", "ferry");
            c.results = Some(conduit_protocol::ChatSearchResults {
                hits: serde_json::from_value(serde_json::json!([
                    {"chatId": "c1", "title": "Ferry notes", "updatedAtMs": 2},
                    {"chatId": "c2", "title": "Ferry fares", "updatedAtMs": 1},
                    {"chatId": "local:hermes_s2", "title": "Ferry times", "updatedAtMs": 0},
                ]))
                .unwrap(),
                complete: true,
            });
        });
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        view.update(vcx, |s, cx| {
            s.pick_chat("c1", Pick::Only, cx);
            s.pick_chat("local:hermes_s2", Pick::Range, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            let chosen = s.selecting.clone().unwrap_or_default();
            assert!(
                !chosen.contains("local:hermes_s2"),
                "a Hermes session was chosen with chats: {chosen:?}"
            );
        });
        view.update(vcx, |s, cx| s.pick_chat("local:hermes_s2", Pick::Only, cx));
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selected_item().cloned()),
            Some(AreaItem::HermesSession("s2".into()))
        );

        // Chats chosen with the session still open, then a click on it: the
        // Chat menu's commands are that session's again, never the chosen
        // chats'.
        view.update_in(vcx, |s, window, cx| {
            s.run("c1", ChatCommand::Select, window, cx)
        });
        view.update(vcx, |s, cx| s.toggle_selected("c2", cx));
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selected_item().cloned()),
            Some(AreaItem::HermesSession("s2".into()))
        );
        assert!(view.read_with(vcx, |s, _| s.on_selection(&ChatCommand::Delete).is_some()));
        view.update_in(vcx, |s, window, cx| {
            s.click("local:hermes_s2", &ClickEvent::default(), window, cx)
        });
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert_eq!(s.on_selection(&ChatCommand::Delete), None);
            assert_eq!(s.on_selection(&ChatCommand::Archive), None);
        });
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selected_item().cloned()),
            Some(AreaItem::HermesSession("s2".into()))
        );
    }

    /// ⌘⌫ with the list's keyboard on a Hermes search hit deletes the
    /// session through Hermes, never as one of the account's chats.
    #[gpui_kit::test]
    fn the_delete_shortcut_on_a_hermes_search_hit_deletes_the_session(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.on::<methods::HermesDeleteSession>(|_| Ok(serde_json::json!({"sessions": []})));
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        stores.chat_list.update(vcx, |c, _| {
            c.set_query_for_test("ferry", "ferry");
            c.results = Some(conduit_protocol::ChatSearchResults {
                hits: serde_json::from_value(serde_json::json!([
                    {"chatId": "c1", "title": "Ferry notes", "updatedAtMs": 2},
                    {"chatId": "local:hermes_s2", "title": "Ferry times", "updatedAtMs": 0},
                ]))
                .unwrap(),
                complete: true,
            });
        });
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        view.update_in(vcx, |s, window, cx| window.focus(&s.list_focus, cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        view.update(vcx, |s, _| {
            s.cursor = Some(KeyRow::Chat("local:hermes_s2".into()))
        });
        vcx.dispatch_action(DeleteChat);
        vcx.run_until_parked();

        assert_eq!(
            daemon.calls::<methods::HermesDeleteSession>(),
            vec![serde_json::json!({"id": "s2"})]
        );
        assert!(daemon.calls::<methods::ChatsDelete>().is_empty());
    }

    /// An account with Hermes beside it: 40 chats (enough to scroll) and two
    /// Hermes sessions, the sidebar in a short window.
    fn two_histories(
        cx: &mut TestAppContext,
    ) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
        two_histories_on(FakeDaemon::new(), cx)
    }

    /// A Hermes connection in use, "shed" (its list's filters are its
    /// own).
    fn hermes_connection(stores: &Stores, vcx: &mut VisualTestContext) {
        stores.hermes_admin.update(vcx, |a, cx| {
            a.connections = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "activeId": "shed",
                    "connections": [{"id": "shed", "name": "Shed"}],
                }))
                .unwrap(),
            );
            cx.notify();
        });
        vcx.run_until_parked();
    }

    fn two_histories_on(
        daemon: FakeDaemon,
        cx: &mut TestAppContext,
    ) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let chats: Vec<_> = (0..40)
            .map(|n| serde_json::json!({"id": format!("c{n}"), "title": format!("Chat {n}"), "updatedAtMs": now - n}))
            .collect();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({"chats": chats})).unwrap(),
        );
        let (stores, view, vcx) = bench_on(daemon, cx);
        vcx.simulate_resize(gpui_kit::size(px(280.), px(500.)));
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({"sessions": [
                    {"id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times"},
                    {"id": "s2", "chatId": "local:hermes_s2", "title": "Tide pools"},
                ]}))
                .unwrap(),
                cx,
            )
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        (stores, view, vcx)
    }

    fn drawn(view: &Entity<SidebarView>, vcx: &mut VisualTestContext) -> Vec<String> {
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            s.rows.iter().map(|r| format!("{r:?}")).collect()
        })
    }

    /// The Chats heading's menu: which chats show (Active, ticked, at
    /// first), then Select Chats…. Each choice changes the rows and has the
    /// daemon read the archived chats in or leave them out, once, and is
    /// kept for the account.
    #[gpui_kit::test]
    fn the_chats_menu_filters_the_list(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        use serde_json::json;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        choose_together(&stores, true, vcx);
        let now = Local::now().timestamp_millis();
        let listed = |archived: bool, unread: bool| -> conduit_protocol::ChatList {
            let mut chats = vec![json!({"id": "c0", "title": "Chat 0", "updatedAtMs": now,
                                        "unread": unread})];
            if archived {
                chats.push(
                    json!({"id": "old", "title": "Old notes", "updatedAtMs": now - 9,
                                  "archived": true}),
                );
            }
            serde_json::from_value(json!({"chats": chats, "archivedCount": 1,
                                          "archivedVisible": archived}))
            .unwrap()
        };
        daemon.returns::<methods::ChatsList>(listed(false, true));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let ids = |vcx: &mut VisualTestContext| -> Vec<String> {
            drawn(&view, vcx);
            view.read_with(vcx, |s, _| {
                s.rows
                    .iter()
                    .filter_map(|r| r.chat_id().map(String::from))
                    .collect()
            })
        };
        let items =
            |vcx: &mut VisualTestContext| view.read_with(vcx, |s, cx| s.chats_menu_items(cx));
        let shown_ticked = |shown: ChatsShown| -> Vec<ChatsMenuItem> {
            ChatsShown::ALL
                .into_iter()
                .map(|c| ChatsMenuItem::Shown(c, c == shown))
                .collect()
        };
        use ChatsMenuItem::{SelectChats, Separator};
        assert_eq!(
            items(vcx),
            [
                shown_ticked(ChatsShown::Active),
                vec![Separator, SelectChats]
            ]
            .concat()
        );
        assert_eq!(ids(vcx), ["c0"]);

        daemon.returns::<methods::ChatsSetArchivedVisible>(listed(true, true));
        view.update(vcx, |s, cx| s.set_chats_shown(ChatsShown::Archived, cx));
        vcx.run_until_parked();
        assert_eq!(ids(vcx), ["old"]);
        assert_eq!(items(vcx)[..3], shown_ticked(ChatsShown::Archived)[..]);
        view.update(vcx, |s, cx| s.set_chats_shown(ChatsShown::All, cx));
        assert_eq!(ids(vcx), ["c0", "old"]);
        assert_eq!(
            daemon.calls::<methods::ChatsSetArchivedVisible>(),
            vec![json!({"visible": true})],
            "read in once, for Archived and All alike"
        );
        stores
            .sections
            .read_with(vcx, |s, _| assert_eq!(s.chats_shown(), ChatsShown::All));
        daemon.returns::<methods::ChatsSetArchivedVisible>(listed(false, true));
        view.update(vcx, |s, cx| s.set_chats_shown(ChatsShown::Active, cx));
        assert_eq!(ids(vcx), ["c0"]);
        assert_eq!(
            daemon.calls::<methods::ChatsSetArchivedVisible>().last(),
            Some(&json!({"visible": false}))
        );
    }

    /// With Hermes beside the account the list shows one history: the
    /// account's (no Hermes heading after the chats), and opening a Hermes
    /// session from elsewhere shows Hermes's, bare, its row in it.
    #[gpui_kit::test]
    fn with_hermes_beside_the_account_the_list_shows_one_history(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        let rows = drawn(&view, vcx);
        assert!(
            !rows
                .iter()
                .any(|r| r.contains("area: Hermes") || r.contains("HermesSession")),
            "Hermes is stacked under the chats: {rows:?}"
        );
        assert!(rows.iter().any(|r| r.contains("\"c0\"")), "{rows:?}");
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s2".into()), cx)
        });
        vcx.run_until_parked();
        let rows = drawn(&view, vcx);
        assert!(
            rows.iter().any(|r| r.contains("HermesSession(\"s2\")")),
            "{rows:?}"
        );
        assert!(
            !rows
                .iter()
                .any(|r| r.contains("AreaHeader") || r.contains("\"c0\"")),
            "the chats or a heading are in Hermes's list: {rows:?}"
        );
        // A chat opened from elsewhere brings the account's back.
        stores.navigation.update(vcx, |n, cx| n.open("c3", cx));
        vcx.run_until_parked();
        let rows = drawn(&view, vcx);
        assert!(rows.iter().any(|r| r.contains("\"c3\"")), "{rows:?}");
        assert!(
            !rows.iter().any(|r| r.contains("HermesSession")),
            "{rows:?}"
        );
        // The chat on screen opened again (the palette, a link) after a
        // switch by hand: its history's list again, its row selected.
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c3", cx));
        vcx.run_until_parked();
        let rows = drawn(&view, vcx);
        assert!(rows.iter().any(|r| r.contains("\"c3\"")), "{rows:?}");
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert_eq!(s.cursor(), Some(&KeyRow::Chat("c3".into())));
        });
    }

    /// With Hermes beside the account, each side lists its own part of a
    /// search and says what is true of that part alone, whatever the
    /// other's did: failed, found, empty, or still being indexed.
    #[gpui_kit::test]
    fn each_history_says_what_its_own_search_found(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, _view, vcx) = two_histories_on(daemon.clone(), cx);
        fn failed<T>() -> Result<T, conduit_daemon::RpcError> {
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        }
        let account = |ids: &[&str], complete: bool| -> conduit_protocol::ChatSearchResults {
            serde_json::from_value(serde_json::json!({
                "hits": ids.iter().map(|id| serde_json::json!({"chatId": id, "title": id, "updatedAtMs": 0})).collect::<Vec<_>>(),
                "complete": complete,
            }))
            .unwrap()
        };
        let hermes = |ids: &[&str]| -> conduit_protocol::HermesSessionSearchResults {
            serde_json::from_value(serde_json::json!({
                "offered": true,
                "hits": ids.iter().map(|id| serde_json::json!({"sessionId": id, "chatId": format!("local:hermes_{id}"), "title": id})).collect::<Vec<_>>(),
            }))
            .unwrap()
        };
        let shown = |h: History, vcx: &mut VisualTestContext| -> Vec<String> {
            stores.chat_list.read_with(vcx, |c, _| {
                build_rows(c, true, Some(h), ChatsShown::Active, &Local::now()).1[1..]
                    .iter()
                    .map(|r| match r {
                        SidebarItem::SearchHit(hit) => hit.chat_id.clone(),
                        other => format!("{other:?}"),
                    })
                    .collect()
            })
        };
        type Row = (
            &'static str,
            Result<conduit_protocol::ChatSearchResults, conduit_daemon::RpcError>,
            Result<conduit_protocol::HermesSessionSearchResults, conduit_daemon::RpcError>,
            Vec<&'static str>,
            Vec<&'static str>,
        );
        let table: Vec<Row> = vec![
            (
                "the account's search failed, Hermes found one",
                failed(),
                Ok(hermes(&["s1"])),
                vec!["Hint(Failed)"],
                vec!["local:hermes_s1"],
            ),
            (
                "the account found one, Hermes's failed",
                Ok(account(&["c1"], true)),
                failed(),
                vec!["c1"],
                vec!["Hint(HermesSearchFailed)"],
            ),
            (
                "both failed",
                failed(),
                failed(),
                vec!["Hint(Failed)"],
                vec!["Hint(HermesSearchFailed)"],
            ),
            (
                "both empty",
                Ok(account(&[], true)),
                Ok(hermes(&[])),
                vec!["Hint(NoResults)"],
                vec!["Hint(NoResults)"],
            ),
            (
                "the account's index still building, Hermes empty",
                Ok(account(&[], false)),
                Ok(hermes(&[])),
                vec!["Hint(SearchIncomplete)"],
                vec!["Hint(NoResults)"],
            ),
        ];
        for (n, (case, chats, sessions, want_chats, want_hermes)) in table.into_iter().enumerate() {
            daemon.once::<methods::ChatsSearch>(chats);
            daemon.once::<methods::HermesSessionsSearch>(sessions);
            stores
                .chat_list
                .update(vcx, |c, cx| c.set_query(format!("tide {n}"), cx));
            vcx.executor()
                .advance_clock(crate::stores::chat_list::SEARCH_DEBOUNCE);
            vcx.run_until_parked();
            assert_eq!(
                shown(History::Chats, vcx),
                want_chats,
                "{case}: the account's side"
            );
            assert_eq!(
                shown(History::Hermes, vcx),
                want_hermes,
                "{case}: Hermes's side"
            );
        }
        // Hermes answers a new query before the account: its hits show at
        // once, highlighted for that query, not the last one answered.
        daemon.once::<methods::HermesSessionsSearch>(Ok(hermes(&["s2"])));
        let account_late = daemon.hold::<methods::ChatsSearch>();
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("ferry", cx));
        vcx.executor()
            .advance_clock(crate::stores::chat_list::SEARCH_DEBOUNCE);
        vcx.run_until_parked();
        assert_eq!(shown(History::Hermes, vcx), ["local:hermes_s2"]);
        stores.chat_list.read_with(vcx, |c, _| {
            assert_eq!(hit_query(c, Some(History::Hermes)), "ferry");
            // What the highlights read before: the last query answered.
            assert_ne!(c.searched(), "ferry");
        });
        drop(account_late);
    }

    /// The account's side scrolled before any switch was made, then the
    /// palette opens a Hermes session: coming back, the account's side is
    /// where it was left (its place is saved under the side whose rows
    /// were on screen, not the one the navigation already names).
    #[gpui_kit::test]
    fn the_side_on_screen_keeps_its_place_when_the_other_sides_item_opens(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        drawn(&view, vcx);
        view.update(vcx, |s, cx| {
            s.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-300.)));
            cx.notify();
        });
        drawn(&view, vcx);
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s1".into()), cx)
        });
        vcx.run_until_parked();
        drawn(&view, vcx);
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(f32::from(s.scroll.offset().y), -300.)
        });
    }

    /// A switch with the keyboard in the list leaves it on a row of the
    /// side shown (the row focus would start on: the first of Hermes's list
    /// under its top rows, as on the account's side), so VoiceOver hears one;
    /// without the keyboard in the list, no row is chosen (rule B). A side
    /// comes back on its kept row while that row is still listed, and on
    /// another once it is gone.
    #[gpui_kit::test]
    fn a_switch_with_the_keyboard_in_the_list_leaves_it_on_a_row(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor(), None, "no keyboard: no row")
        });
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        vcx.update(|window, _| window.activate_window());
        view.update_in(vcx, |s, window, cx| window.focus(&s.list_focus, cx));
        vcx.run_until_parked();
        drawn(&view, vcx);
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(
                s.cursor(),
                Some(&KeyRow::HermesGroup(HermesGroup::Conversations)),
                "{:?}",
                s.rows
            )
        });
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        view.update(vcx, |s, cx| {
            s.cursor = Some(KeyRow::Chat("c3".into()));
            s.show_history(History::Hermes, cx)
        });
        drawn(&view, vcx);
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor(), Some(&KeyRow::Chat("c3".into())), "still listed")
        });
        // c3 deleted elsewhere while Hermes's side shows.
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        let now = Local::now().timestamp_millis();
        let chats: Vec<_> = (0..40)
            .filter(|n| *n != 3)
            .map(|n| serde_json::json!({"id": format!("c{n}"), "title": format!("Chat {n}"), "updatedAtMs": now - n}))
            .collect();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({"chats": chats})).unwrap(),
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            let cursor = s.cursor().cloned();
            assert_ne!(cursor, Some(KeyRow::Chat("c3".into())), "a row gone");
            assert!(
                cursor.is_some_and(|c| matches!(c, KeyRow::Top(_)) || index_of(&s.rows, &c).is_some()),
                "{:?}",
                s.cursor()
            );
        });
    }

    /// File › New Folder from Hermes's side: the account's list shows
    /// first, with the new folder's row, never a name field nobody sees
    /// holding the keyboard.
    #[gpui_kit::test]
    fn new_folder_from_hermes_side_shows_the_accounts_list(cx: &mut TestAppContext) {
        let (_stores, view, vcx) = two_histories(cx);
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.start_new_folder(None, window, cx));
        let rows = drawn(&view, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert!(matches!(
                s.name_target(),
                Some(NameTarget::NewFolder { .. })
            ));
        });
        assert!(rows.iter().any(|r| r.starts_with("NewFolder")), "{rows:?}");
    }

    /// Chat › Rename on the open account chat from Hermes's side: the
    /// account's list shows first, with the chat's row (far down it), and
    /// the name field in that row.
    #[gpui_kit::test]
    fn rename_from_hermes_side_shows_the_accounts_list(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.navigation.update(vcx, |n, cx| n.open("c30", cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.start_rename("c30", window, cx));
        let rows = drawn(&view, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert_eq!(s.name_target(), Some(&NameTarget::Chat("c30".into())));
        });
        assert!(rows.iter().any(|r| r.contains("\"c30\"")), "{rows:?}");
    }

    /// Rename on the open account chat during a search, from Hermes's
    /// side: search lists what it found, in rows that draw no name field,
    /// so it is left first and the field is in the chat's own row.
    #[gpui_kit::test]
    fn rename_during_a_search_leaves_it_for_the_chats_row(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.navigation.update(vcx, |n, cx| n.open("c4", cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("chat", cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.start_rename("c4", window, cx));
        let rows = drawn(&view, vcx);
        assert!(!stores.chat_list.read_with(vcx, |c, _| c.is_searching()));
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert_eq!(s.name_target(), Some(&NameTarget::Chat("c4".into())));
        });
        assert!(
            rows.iter()
                .any(|r| r.starts_with("Chat") && r.contains("\"c4\"")),
            "{rows:?}"
        );
    }

    /// Select Chats… on the open account chat from Hermes's side: the
    /// account's list shows, with its checkboxes and the chat chosen, never
    /// a choice in a list nobody sees that Delete… would then act on.
    #[gpui_kit::test]
    fn select_chats_from_hermes_side_shows_the_accounts_list(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.navigation.update(vcx, |n, cx| n.open("c4", cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| {
            s.run("c4", ChatCommand::Select, window, cx)
        });
        drawn(&view, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert_eq!(s.selecting, Some(BTreeSet::from(["c4".to_string()])));
        });
    }

    /// Select Chats… on the open chat while its row is not listed (its date
    /// section closed beside Folders): the section opens, so the chosen
    /// chat's checkbox is there to see before Delete… acts on it.
    #[gpui_kit::test]
    fn select_chats_opens_the_section_hiding_the_chosen_chat(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [{"id": "c4", "title": "Chat 4", "updatedAtMs": Local::now().timestamp_millis()}],
                "folders": [{"id": "f", "name": "Harbour"}],
            }))
            .unwrap(),
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("c4", cx));
        vcx.run_until_parked();
        stores.sections.update(vcx, |s, cx| {
            s.set_collapsed(&Section::Date(DateBucket::Today).key(), true, cx)
        });
        let listed = |rows: &[String]| {
            rows.iter()
                .any(|r| r.starts_with("Chat") && r.contains("\"c4\""))
        };
        let rows = drawn(&view, vcx);
        assert!(!listed(&rows), "Today is closed: {rows:?}");
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| {
            s.run("c4", ChatCommand::Select, window, cx)
        });
        let rows = drawn(&view, vcx);
        assert!(listed(&rows), "{rows:?}");
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
            assert!(!s.area_collapsed(Area::Chats, cx));
            assert_eq!(s.selecting, Some(BTreeSet::from(["c4".to_string()])));
        });
    }

    /// Select Chats… and Rename on the open chat while its dated section
    /// is closed: the section opens, so the checkbox or the name field has
    /// a row.
    #[gpui_kit::test]
    fn select_and_rename_open_the_closed_dated_section(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.navigation.update(vcx, |n, cx| n.open("c4", cx));
        vcx.run_until_parked();
        let today = Section::Date(DateBucket::Today).key();
        let close = |vcx: &mut VisualTestContext| {
            stores
                .sections
                .update(vcx, |s, cx| s.set_collapsed(&today, true, cx));
            let rows = drawn(&view, vcx);
            assert!(
                !rows.iter().any(|r| r.contains("\"c4\"")),
                "Today is closed: {rows:?}"
            );
        };
        let listed = |rows: &[String]| {
            rows.iter()
                .any(|r| r.starts_with("Chat") && r.contains("\"c4\""))
        };
        close(vcx);
        view.update_in(vcx, |s, window, cx| {
            s.run("c4", ChatCommand::Select, window, cx)
        });
        let rows = drawn(&view, vcx);
        assert!(listed(&rows), "{rows:?}");
        view.read_with(vcx, |s, _| {
            assert_eq!(s.selecting, Some(BTreeSet::from(["c4".to_string()])));
        });
        view.update(vcx, |s, cx| s.end_selection(cx));
        close(vcx);
        view.update_in(vcx, |s, window, cx| s.start_rename("c4", window, cx));
        let rows = drawn(&view, vcx);
        assert!(listed(&rows), "{rows:?}");
        view.read_with(vcx, |s, _| {
            assert_eq!(s.name_target(), Some(&NameTarget::Chat("c4".into())));
        });
    }

    /// Select Chats… on an open chat that has no row to show (not in the
    /// list): the checkboxes come up with nothing chosen, never a choice
    /// nobody sees for Delete… to act on.
    #[gpui_kit::test]
    fn select_chats_chooses_nothing_for_a_chat_with_no_row(cx: &mut TestAppContext) {
        let (_stores, view, vcx) = two_histories(cx);
        view.update_in(vcx, |s, window, cx| {
            s.run("not-listed", ChatCommand::Select, window, cx)
        });
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(s.selecting, Some(BTreeSet::new()));
            assert!(s.checkboxes);
        });
    }

    /// The account's chats for the filter tests: "c0" and another
    /// person's "shared" (read-only) active; "old" archived, listed only
    /// once the archived chats are read in.
    fn filter_list(archived: bool) -> conduit_protocol::ChatList {
        let now = Local::now().timestamp_millis();
        let mut chats = vec![
            serde_json::json!({"id": "c0", "title": "Chat 0", "updatedAtMs": now}),
            serde_json::json!({"id": "shared", "title": "Their plan", "updatedAtMs": now - 1,
                               "readOnly": true}),
        ];
        if archived {
            chats.push(serde_json::json!({"id": "old", "title": "Old notes",
                                          "updatedAtMs": now - 9, "archived": true}));
        }
        serde_json::from_value(serde_json::json!({"chats": chats, "archivedCount": 1,
                                                  "archivedVisible": archived}))
        .unwrap()
    }

    /// Whether the account's chats can be chosen together (an account's
    /// capability; Direct connections alone have none).
    fn choose_together(stores: &Stores, on: bool, vcx: &mut VisualTestContext) {
        stores.session.update(vcx, |s, cx| {
            let mut caps = s.capabilities();
            caps.bulk_selection = on;
            s.system_capabilities = Some(caps);
            cx.notify();
        });
    }

    /// Select Chats… is offered only where chats can be chosen together:
    /// with Direct connections alone (no bulk selection) the heading's menu
    /// leaves it out, and its separator with nothing after it, and Select
    /// Chats… does nothing; with an account it is there (CodeRabbit
    /// 4859338111). Mark All as Read stays for on-device chats, which keep
    /// their read state here.
    #[gpui_kit::test]
    fn select_chats_is_offered_only_where_chats_can_be_chosen_together(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        use serde_json::json;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        let now = Local::now().timestamp_millis();
        let listed = |unread: bool| -> conduit_protocol::ChatList {
            serde_json::from_value(json!({
                "chats": [{"id": "c0", "title": "Chat 0", "updatedAtMs": now, "unread": unread}],
                "markAllRead": true,
            }))
            .unwrap()
        };
        let items =
            |vcx: &mut VisualTestContext| view.read_with(vcx, |s, cx| s.chats_menu_items(cx));
        let shown: Vec<ChatsMenuItem> = ChatsShown::ALL
            .into_iter()
            .map(|c| ChatsMenuItem::Shown(c, c == ChatsShown::Active))
            .collect();

        choose_together(&stores, false, vcx);
        daemon.returns::<methods::ChatsList>(listed(true));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(
            items(vcx),
            [
                shown.clone(),
                vec![ChatsMenuItem::Separator, ChatsMenuItem::MarkAllRead]
            ]
            .concat()
        );
        view.update_in(vcx, |s, window, cx| s.select_chats(window, cx));
        view.read_with(vcx, |s, _| assert_eq!(s.selecting, None));
        daemon.returns::<methods::ChatsList>(listed(false));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(items(vcx), shown, "nothing after the choices: no separator");

        choose_together(&stores, true, vcx);
        assert_eq!(
            items(vcx),
            [
                shown,
                vec![ChatsMenuItem::Separator, ChatsMenuItem::SelectChats]
            ]
            .concat()
        );
    }

    /// Mark All as Read in the Chats heading's menu, after the filter and
    /// before Select Chats…, while the account can and a chat is unread;
    /// pressed, it asks once and takes the switcher's dot with it.
    #[gpui_kit::test]
    fn mark_all_as_read_is_offered_after_the_filter_and_clears_the_dot(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        use serde_json::json;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        choose_together(&stores, true, vcx);
        let now = Local::now().timestamp_millis();
        let listed = |unread: bool| -> conduit_protocol::ChatList {
            serde_json::from_value(json!({
                "chats": [{"id": "c0", "title": "Chat 0", "updatedAtMs": now, "unread": unread}],
                "markAllRead": true,
            }))
            .unwrap()
        };
        daemon.returns::<methods::ChatsList>(listed(true));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let items =
            |vcx: &mut VisualTestContext| view.read_with(vcx, |s, cx| s.chats_menu_items(cx));
        assert_eq!(
            items(vcx)[3..],
            [
                ChatsMenuItem::Separator,
                ChatsMenuItem::MarkAllRead,
                ChatsMenuItem::SelectChats
            ]
        );

        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        let dot = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| s.history_dot(History::Chats, cx))
        };
        assert_eq!(dot(vcx).as_deref(), Some("Unread"));
        daemon.returns::<methods::ChatsMarkAllRead>(listed(false));
        view.update(vcx, |s, cx| s.mark_all_chats_read(cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsMarkAllRead>().len(), 1);
        assert_eq!(dot(vcx), None);
        assert!(!items(vcx).contains(&ChatsMenuItem::MarkAllRead));
    }

    /// Select Chats… from the heading with another person's chat open: the
    /// checkboxes with nothing chosen, as with none open; and the Chats
    /// section opens for them.
    #[gpui_kit::test]
    fn select_chats_from_the_heading_never_chooses_a_read_only_chat(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        choose_together(&stores, true, vcx);
        daemon.returns::<methods::ChatsList>(filter_list(false));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        // Closed after the open chat was shown, so nothing but Select
        // Chats… opens it.
        stores.navigation.update(vcx, |n, cx| n.open("shared", cx));
        drawn(&view, vcx);
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(Area::Chats.id(), true, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.select_chats(window, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.selecting, Some(BTreeSet::new()));
            assert!(s.checkboxes);
            assert!(
                !s.area_collapsed(Area::Chats, cx),
                "the checkboxes' rows show"
            );
        });
    }

    /// Select Chats… from the heading with the open chat's row in an open
    /// folder and the Chats section closed: the open chat chosen, and
    /// Chats opens, so the other chats' checkboxes show.
    #[gpui_kit::test]
    fn select_chats_from_the_heading_opens_chats_beside_a_filed_open_chat(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        choose_together(&stores, true, vcx);
        let now = Local::now().timestamp_millis();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [{"id": "c0", "title": "Chat 0", "updatedAtMs": now}],
                "folders": [{"id": "f", "name": "Harbour"}],
            }))
            .unwrap(),
        );
        daemon.returns::<methods::ChatsFolder>(
            serde_json::from_value(serde_json::json!({
                "folder": {"id": "f", "name": "Harbour"},
                "chats": [{"id": "filed", "title": "Tide table", "updatedAtMs": now - 5,
                           "folderId": "f"}],
            }))
            .unwrap(),
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        stores
            .chat_list
            .update(vcx, |c, cx| c.toggle_folder("f", cx));
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| n.open("filed", cx));
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(Area::Chats.id(), true, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.select_chats(window, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.selecting, Some(BTreeSet::from(["filed".to_string()])));
            assert!(
                !s.area_collapsed(Area::Chats, cx),
                "the other chats' checkboxes show"
            );
        });
    }

    /// Another choice of the filter ends a selection (no chosen chat it
    /// hides); the same choice again keeps it.
    #[gpui_kit::test]
    fn another_filter_ends_a_selection(cx: &mut TestAppContext) {
        let (_stores, view, vcx) = two_histories(cx);
        let chosen = || Some(BTreeSet::from(["c1".to_string(), "c2".to_string()]));
        view.update(vcx, |s, cx| {
            s.selecting = chosen();
            s.set_chats_shown(ChatsShown::Active, cx);
            assert_eq!(s.selecting, chosen(), "the same choice");
            s.set_chats_shown(ChatsShown::Archived, cx);
            assert_eq!(s.selecting, None);
        });
    }

    /// Rename on a chat the filter hides: All Chats (kept), and the field
    /// opens in its row: an active chat under Archived Chats at once. An
    /// archived one under Active Chats has no row until the archived chats
    /// are read in: All Chats, and no field by itself then (nothing
    /// waits); asked again, the field. One with no row even then: nothing.
    #[gpui_kit::test]
    fn rename_on_a_chat_the_filter_hides_shows_all_chats(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        daemon.returns::<methods::ChatsList>(filter_list(false));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let renaming = |vcx: &mut VisualTestContext| {
            drawn(&view, vcx);
            view.read_with(vcx, |s, _| s.renaming.as_ref().map(|r| r.target.clone()))
        };
        let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |s, cx| s.chats_shown(cx));

        // Archived under Active: All, and its row once it is read in; the
        // field when Rename is asked again, never by itself.
        daemon.returns::<methods::ChatsSetArchivedVisible>(filter_list(true));
        view.update_in(vcx, |s, window, cx| s.start_rename("old", window, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ChatsShown::All);
        assert_eq!(renaming(vcx), None, "nothing waited for the read");
        view.update_in(vcx, |s, window, cx| s.start_rename("old", window, cx));
        assert_eq!(renaming(vcx), Some(NameTarget::Chat("old".into())));
        view.update_in(vcx, |s, window, cx| s.cancel_rename(window, cx));

        // Active under Archived: All at once.
        view.update(vcx, |s, cx| s.set_chats_shown(ChatsShown::Archived, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.start_rename("c0", window, cx));
        assert_eq!(shown(vcx), ChatsShown::All);
        assert_eq!(renaming(vcx), Some(NameTarget::Chat("c0".into())));
        view.update_in(vcx, |s, window, cx| s.cancel_rename(window, cx));

        // Read in, and still no row: nothing.
        view.update_in(vcx, |s, window, cx| s.start_rename("ghost", window, cx));
        assert_eq!(renaming(vcx), None);
    }

    /// The archived chats read in for a filter are asked for again for the
    /// next list of the account, when the one asked for went with the list
    /// it was asked for (another account in use meanwhile, then this one).
    #[gpui_kit::test]
    fn the_archived_read_in_is_asked_again_for_the_next_list(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        let held = daemon.hold::<methods::ChatsSetArchivedVisible>();
        view.update(vcx, |s, cx| s.set_chats_shown(ChatsShown::Archived, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsSetArchivedVisible>().len(), 1);
        // Away and back before the answer: the store's list is a new one.
        stores.chat_list.update(vcx, |c, cx| {
            c.reset(cx);
            c.refresh(cx);
        });
        vcx.run_until_parked();
        held.release();
        drawn(&view, vcx);
        assert_eq!(daemon.calls::<methods::ChatsSetArchivedVisible>().len(), 2);
    }

    /// Hermes's list in a view: two sessions today, one yesterday, one
    /// pinned, one archived; Hermes's side shown.
    fn hermes_body(
        daemon: FakeDaemon,
        cx: &mut TestAppContext,
    ) -> (Stores, Entity<SidebarView>, &mut VisualTestContext) {
        let (stores, view, vcx) = two_histories_on(daemon, cx);
        // Noon on a calendar day `back` days ago, in the list's zone: a day
        // is not always 24 hours.
        let noon = |back: u64| {
            (list_now().date_naive() - chrono::Days::new(back))
                .and_hms_opt(12, 0, 0)
                .and_then(|t| t.and_local_timezone(Local).earliest())
                .map(|t| t.timestamp_millis())
                .unwrap()
        };
        let now = noon(0);
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({
                    "sessions": [
                        {"id": "p1", "chatId": "local:hermes_p1", "title": "Pinned plan",
                         "pinned": true, "updatedAtMs": noon(40)},
                        {"id": "t1", "chatId": "local:hermes_t1", "title": "Ferry times",
                         "updatedAtMs": now},
                        {"id": "t2", "chatId": "local:hermes_t2", "title": "Tide pools",
                         "updatedAtMs": now - 1},
                        {"id": "y1", "chatId": "local:hermes_y1", "title": "Harbour lights",
                         "updatedAtMs": noon(1)},
                    ],
                    "archived": [
                        {"id": "a1", "chatId": "local:hermes_a1", "title": "Old crossing",
                         "archived": true, "updatedAtMs": noon(90)},
                    ],
                }))
                .unwrap(),
                cx,
            )
        });
        hermes_connection(&stores, vcx);
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        (stores, view, vcx)
    }

    /// The sessions Hermes's list draws, by id, in order.
    fn sessions_drawn(view: &Entity<SidebarView>, vcx: &mut VisualTestContext) -> Vec<String> {
        drawn(view, vcx);
        view.read_with(vcx, |s, _| {
            s.rows
                .iter()
                .filter_map(|r| match r.area_item() {
                    Some(AreaItem::HermesSession(id)) => Some(id.clone()),
                    _ => None,
                })
                .collect()
        })
    }

    /// Hermes's Pinned and a date section close from their headings and
    /// stay closed when the rows are built again; opened, their rows come
    /// back.
    #[gpui_kit::test]
    fn hermes_pinned_and_a_date_stay_closed_across_a_rebuild(cx: &mut TestAppContext) {
        let (stores, view, vcx) = hermes_body(FakeDaemon::new(), cx);
        assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2", "y1"]);
        for key in [
            Section::HermesPinned.key(),
            Section::HermesDate(DateBucket::Today).key(),
        ] {
            stores
                .sections
                .update(vcx, |s, cx| s.toggle_collapsed(&key, cx));
        }
        assert_eq!(sessions_drawn(&view, vcx), ["y1"]);
        // Built again: still closed.
        view.update(vcx, |s, _| s.key = None);
        assert_eq!(sessions_drawn(&view, vcx), ["y1"]);
        // The account's own Today is another section.
        stores.sections.read_with(vcx, |s, _| {
            assert!(!s.is_collapsed(&Section::Date(DateBucket::Today).key()))
        });
        stores.sections.update(vcx, |s, cx| {
            s.toggle_collapsed(&Section::HermesPinned.key(), cx)
        });
        assert_eq!(sessions_drawn(&view, vcx), ["p1", "y1"]);
    }

    /// A Hermes session opened before the list holds it (a search hit past
    /// the gateway's page), its date section closed: when it arrives the
    /// section opens and its row shows. Once: closed again, it stays so.
    #[gpui_kit::test]
    fn a_hermes_session_opened_before_it_is_listed_opens_its_section(cx: &mut TestAppContext) {
        let (stores, view, vcx) = hermes_body(FakeDaemon::new(), cx);
        let today = Section::HermesDate(DateBucket::Today).key();
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(&today, true, cx));
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("n1".into()), cx)
        });
        vcx.run_until_parked();
        assert!(!sessions_drawn(&view, vcx).contains(&"n1".to_string()));
        let mut listed = stores
            .areas
            .read_with(vcx, |a, _| a.hermes.clone())
            .unwrap();
        listed.sessions.insert(
            1,
            serde_json::from_value(serde_json::json!({
                "id": "n1", "chatId": "local:hermes_n1", "title": "Night ferry",
                "updatedAtMs": list_now().timestamp_millis(),
            }))
            .unwrap(),
        );
        stores
            .areas
            .update(vcx, |a, cx| a.adopt_hermes(listed.clone(), cx));
        drawn(&view, vcx);
        assert!(sessions_drawn(&view, vcx).contains(&"n1".to_string()));
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(&today, true, cx));
        stores.areas.update(vcx, |a, cx| a.adopt_hermes(listed, cx));
        drawn(&view, vcx);
        assert!(
            !sessions_drawn(&view, vcx).contains(&"n1".to_string()),
            "its section opened again"
        );
    }

    /// An archived Hermes session opened before the connection in use is
    /// known (Show Archived is kept per connection) waits: once the
    /// connection is known, Show Archived is ticked for it and the row is
    /// there.
    #[gpui_kit::test]
    fn an_archived_session_opened_before_its_connection_is_known_shows_once_it_is(
        cx: &mut TestAppContext,
    ) {
        let (stores, view, vcx) = two_histories(cx);
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({
                    "sessions": [
                        {"id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times"},
                    ],
                    "archived": [
                        {"id": "a1", "chatId": "local:hermes_a1", "title": "Old crossing",
                         "archived": true},
                    ],
                }))
                .unwrap(),
                cx,
            )
        });
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("a1".into()), cx)
        });
        vcx.run_until_parked();
        assert!(!sessions_drawn(&view, vcx).contains(&"a1".to_string()));
        // The connections list answers, as it does after a launch.
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "activeId": "shed",
                    "connections": [{"id": "shed", "name": "Shed"}],
                }))
                .unwrap(),
                cx,
            )
        });
        drawn(&view, vcx);
        view.read_with(vcx, |s, cx| assert!(s.hermes_archived(cx)));
        assert!(sessions_drawn(&view, vcx).contains(&"a1".to_string()));
    }

    /// Show Archived is kept per connection: until the one in use is known
    /// the menu offers only Show Scheduled Runs, so no tick is dropped.
    #[gpui_kit::test]
    fn show_archived_waits_for_the_connection_in_use(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.hermes_filters(cx), [(HermesFilter::ScheduledRuns, true)])
        });
        hermes_connection(&stores, vcx);
        view.read_with(vcx, |s, cx| {
            assert_eq!(
                s.hermes_filters(cx),
                [
                    (HermesFilter::Archived, false),
                    (HermesFilter::ScheduledRuns, true)
                ]
            )
        });
    }

    /// The filter menu: Show Archived adds the Archived section and takes
    /// it away again, for this connection; Show Scheduled Runs is the
    /// app's setting, ticked as Settings › Hermes Agent sets it, and set
    /// from the menu as Settings would.
    #[gpui_kit::test]
    fn hermes_filters_add_and_remove_their_rows(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.on::<methods::SettingsSet>(|p| {
            Ok(serde_json::json!({
                "hermesShowScheduledSessions": p["hermesShowScheduledSessions"],
            }))
        });
        let (stores, view, vcx) = hermes_body(daemon.clone(), cx);
        let ticked = |view: &Entity<SidebarView>, vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| s.hermes_filters(cx))
        };
        assert_eq!(
            ticked(&view, vcx),
            [
                (HermesFilter::Archived, false),
                (HermesFilter::ScheduledRuns, true)
            ]
        );
        assert!(!sessions_drawn(&view, vcx).contains(&"a1".to_string()));
        view.update(vcx, |s, cx| {
            s.set_hermes_filter(HermesFilter::Archived, true, cx)
        });
        assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2", "y1", "a1"]);
        stores.sections.read_with(vcx, |s, _| {
            assert!(s.shows_hermes_archived("shed"));
            assert!(!s.shows_hermes_archived("lab"), "another connection's");
        });
        view.update(vcx, |s, cx| {
            s.set_hermes_filter(HermesFilter::Archived, false, cx)
        });
        assert_eq!(sessions_drawn(&view, vcx), ["p1", "t1", "t2", "y1"]);
        // Settings › Hermes Agent turns runs off: the menu says so.
        vcx.update(|_, cx| {
            crate::views::settings::hermes::set_show_scheduled_runs(&stores, false, cx)
        });
        vcx.run_until_parked();
        assert_eq!(ticked(&view, vcx)[1], (HermesFilter::ScheduledRuns, false));
        // The menu turns them on: the setting Settings shows.
        view.update(vcx, |s, cx| {
            s.set_hermes_filter(HermesFilter::ScheduledRuns, true, cx)
        });
        vcx.run_until_parked();
        stores.app_settings.read_with(vcx, |s, _| {
            assert!(s.settings().hermes_show_scheduled_sessions)
        });
        assert_eq!(
            daemon
                .calls::<methods::SettingsSet>()
                .iter()
                .map(|p| p["hermesShowScheduledSessions"].clone())
                .collect::<Vec<_>>(),
            [serde_json::json!(false), serde_json::json!(true)]
        );
    }

    /// Rename on a Hermes session shows its row first: its date section
    /// opened, or Show Archived ticked and Archived opened for an archived
    /// one.
    #[gpui_kit::test]
    fn renaming_a_hermes_session_opens_its_own_section(cx: &mut TestAppContext) {
        let (stores, view, vcx) = hermes_body(FakeDaemon::new(), cx);
        stores.sections.update(vcx, |s, cx| {
            s.toggle_collapsed(&Section::HermesDate(DateBucket::Yesterday).key(), cx);
            s.toggle_collapsed(HermesGroup::Archived.key(), cx);
        });
        view.update(vcx, |s, cx| s.show_history(History::Chats, cx));
        drawn(&view, vcx);
        view.update_in(vcx, |s, window, cx| s.start_rename_hermes("y1", window, cx));
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Hermes));
            assert_eq!(
                s.name_target(),
                Some(&NameTarget::HermesSession("y1".into()))
            );
        });
        assert!(sessions_drawn(&view, vcx).contains(&"y1".to_string()));
        view.update_in(vcx, |s, window, cx| s.cancel_rename(window, cx));
        view.update_in(vcx, |s, window, cx| s.start_rename_hermes("a1", window, cx));
        view.read_with(vcx, |s, cx| {
            assert!(s.hermes_archived(cx));
            assert_eq!(
                s.name_target(),
                Some(&NameTarget::HermesSession("a1".into()))
            );
        });
        assert!(sessions_drawn(&view, vcx).contains(&"a1".to_string()));
    }

    /// The caption's status is read however Hermes alone comes about: its
    /// connections may be read before the session says Hermes is alone
    /// (setup's first connection).
    #[gpui_kit::test]
    fn hermes_alone_after_its_connections_reads_the_status(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (stores, _view, vcx) = bench_on(daemon.clone(), cx);
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
        stores.hermes_admin.update(vcx, |a, cx| {
            a.connections = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "activeId": "shed",
                    "connections": [{"id": "shed", "name": "Shed gateway", "active": true}],
                }))
                .unwrap(),
            );
            cx.notify();
        });
        vcx.run_until_parked();
        stores.session.update(vcx, |s, cx| {
            s.hermes = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
                }))
                .unwrap(),
            );
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                hermes_only: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon
                .calls::<conduit_protocol::methods::HermesStatus>()
                .len(),
            1,
            "the caption's status"
        );
    }

    /// After an outage the caption follows the reads that come back: the
    /// conversations read again bring a fresh status, and "can't connect"
    /// gives way to "connected".
    #[gpui_kit::test]
    fn hermes_alone_recovers_its_caption(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
        stores.session.update(vcx, |s, cx| {
            s.hermes = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
                }))
                .unwrap(),
            );
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                hermes_only: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        // The gateway is down: the status and the conversations fail.
        let down = || conduit_daemon::protocol::error("hermes.unreachable", "gateway down");
        daemon.once::<methods::HermesStatus>(Err(down()));
        daemon.once::<methods::HermesSessions>(Err(down()));
        stores.hermes_admin.update(vcx, |a, cx| {
            a.connections = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "activeId": "shed",
                    "connections": [{"id": "shed", "name": "Shed gateway", "active": true}],
                }))
                .unwrap(),
            );
            cx.notify();
        });
        stores.areas.update(vcx, |a, cx| {
            a.set_wanted(&[Area::Hermes], cx);
            a.refresh(Area::Hermes, cx);
        });
        vcx.run_until_parked();
        let reach = |vcx: &mut VisualTestContext| {
            view.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            view.read_with(vcx, |s, cx| s.hermes_reach(cx))
        };
        assert_eq!(reach(vcx), Some(false), "down");
        // It is back: the conversations read again come in, so it answers,
        // whatever the last status said.
        daemon.returns::<methods::HermesSessions>(
            serde_json::from_value(serde_json::json!({"sessions": []})).unwrap(),
        );
        stores
            .areas
            .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
        vcx.run_until_parked();
        assert_eq!(reach(vcx), Some(true), "the conversations came back");
        // Down again; a retry under way says nothing yet.
        daemon.once::<methods::HermesSessions>(Err(down()));
        stores
            .areas
            .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
        vcx.run_until_parked();
        assert_eq!(reach(vcx), Some(false), "down again");
        let held = daemon.hold::<methods::HermesSessions>();
        stores
            .areas
            .update(vcx, |a, cx| a.refresh(Area::Hermes, cx));
        vcx.run_until_parked();
        assert_eq!(reach(vcx), Some(false), "a retry under way is no recovery");
        // A later status read that reaches it: the latest answer wins.
        daemon.returns::<methods::HermesStatus>(
            serde_json::from_value(serde_json::json!({"configured": true, "reachable": true}))
                .unwrap(),
        );
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.refresh_status(cx));
        vcx.run_until_parked();
        assert_eq!(reach(vcx), Some(true), "the newer status");
        held.release();
        vcx.run_until_parked();
    }

    /// Another connection in use: the last one's answer is not this one's,
    /// so the caption knows nothing until this one's checks finish.
    #[gpui_kit::test]
    fn another_connection_forgets_the_last_ones_reach(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
        stores.session.update(vcx, |s, cx| {
            s.hermes = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
                }))
                .unwrap(),
            );
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                hermes_only: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        let on = |active: &str| -> conduit_protocol::HermesConnections {
            serde_json::from_value(serde_json::json!({
                "enabled": true, "activeId": active, "connection": format!("c:{active}"),
                "connections": [
                    {"id": "shed", "name": "Shed gateway", "active": active == "shed"},
                    {"id": "lab", "name": "Lab agent", "active": active == "lab"},
                ],
            }))
            .unwrap()
        };
        daemon.returns::<methods::HermesStatus>(
            serde_json::from_value(serde_json::json!({"configured": true, "reachable": true}))
                .unwrap(),
        );
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.adopt_connections(on("shed"), cx));
        vcx.run_until_parked();
        let reach = |vcx: &mut VisualTestContext| {
            view.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            view.read_with(vcx, |s, cx| s.hermes_reach(cx))
        };
        assert_eq!(reach(vcx), Some(true), "the first connection answers");
        // Another connection, its checks still under way.
        let held = daemon.hold::<methods::HermesStatus>();
        let held_list = daemon.hold::<methods::HermesSessions>();
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.adopt_connections(on("lab"), cx));
        vcx.run_until_parked();
        assert_eq!(reach(vcx), None, "the last connection's answer stayed");
        held.release();
        held_list.release();
        vcx.run_until_parked();
    }

    /// With Hermes alone the footer's row is the connection switcher: it
    /// names the connection in use over its host and follows a switch; its
    /// menu leads with the saved connections (the one in use ticked) and
    /// Hermes Settings…, then the app's items; the list has no connection
    /// row of its own.
    #[gpui_kit::test]
    fn with_hermes_alone_the_footers_row_is_the_connection_switcher(cx: &mut TestAppContext) {
        use crate::views::account_menu::{self, HermesChoice};
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = bench_on(daemon.clone(), cx);
        // Beside an account the row is the account's, and says so.
        assert_eq!(vcx.update(|_, cx| footer_role(&stores, cx)), None);
        // No account: Hermes alone.
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
        stores.session.update(vcx, |s, cx| {
            s.hermes = Some(
                serde_json::from_value(serde_json::json!({
                    "enabled": true, "baseUrl": "http://shed.example.org:8470", "usable": true,
                }))
                .unwrap(),
            );
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                hermes_only: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({"sessions": [
                    {"id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times"},
                ]}))
                .unwrap(),
                cx,
            )
        });
        let connections = |active: &str| {
            serde_json::from_value::<conduit_protocol::HermesConnections>(serde_json::json!({
                "enabled": true, "activeId": active,
                "connections": [
                    {"id": "shed", "name": "Shed gateway", "baseUrl": "http://shed.example.org:8470",
                     "active": active == "shed"},
                    {"id": "lab", "name": "Lab agent", "baseUrl": "https://lab.example.net",
                     "active": active == "lab"},
                ],
            }))
            .unwrap()
        };
        stores.hermes_admin.update(vcx, |a, cx| {
            a.connections = Some(connections("shed"));
            cx.notify();
        });
        vcx.run_until_parked();
        // The bottom bar's caption says whether it answers: its status is
        // read once, not on every redraw.
        view.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        assert_eq!(
            daemon
                .calls::<conduit_protocol::methods::HermesStatus>()
                .len(),
            1,
            "the caption's status"
        );
        let footer = vcx.update(|_, cx| footer_account(&stores, cx));
        assert_eq!(footer.name.as_ref(), "Shed gateway");
        // Its tooltip and VoiceOver's description say what it is now, not
        // the account's word.
        assert!(
            vcx.update(|_, cx| footer_role(&stores, cx)).is_some(),
            "the row still describes itself as the account's"
        );
        assert!(
            footer.server.contains("shed.example.org"),
            "{}",
            footer.server
        );
        let facts = vcx.update(|_, cx| account_menu::facts(&stores, cx));
        assert_eq!(
            facts.hermes_connections,
            [
                HermesChoice {
                    id: "shed".into(),
                    name: "Shed gateway".into(),
                    active: true
                },
                HermesChoice {
                    id: "lab".into(),
                    name: "Lab agent".into(),
                    active: false
                },
            ]
        );
        let rows = drawn(&view, vcx);
        assert!(
            !rows.iter().any(|r| r.starts_with("HermesConnection")),
            "{rows:?}"
        );
        // Go › Hermes and ↓ into the list land on its first stop now: the
        // Conversations heading (nothing is pinned).
        view.read_with(vcx, |s, _| {
            let first = crate::views::sidebar_keys::go_landing(&s.rows, Area::Hermes)
                .and_then(|ix| KeyRow::of(&s.rows[ix]));
            assert_eq!(first, Some(KeyRow::HermesGroup(HermesGroup::Conversations)));
            assert_eq!(
                crate::views::sidebar_keys::navigate(&s.rows, None, ListKey::Down),
                crate::views::sidebar_keys::ListMove::Cursor(
                    s.rows.iter().position(|r| KeyRow::of(r).is_some()).unwrap()
                )
            );
        });
        // Another connection in use: the row follows.
        stores.hermes_admin.update(vcx, |a, cx| {
            a.connections = Some(connections("lab"));
            cx.notify();
        });
        let footer = vcx.update(|_, cx| footer_account(&stores, cx));
        assert_eq!(footer.name.as_ref(), "Lab agent");
        assert!(
            footer.server.contains("lab.example.net"),
            "{}",
            footer.server
        );
    }

    /// The top rows are shared: opening one's page (every note) from
    /// Hermes's side leaves Hermes's list; a single note is the account's.
    #[gpui_kit::test]
    fn a_shared_top_row_leaves_the_history_shown(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                notes: true,
                ..Default::default()
            });
            cx.notify()
        });
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        view.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Notes, window, cx)
        });
        vcx.run_until_parked();
        stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(n.selected_item(), Some(&AreaItem::AllNotes))
        });
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Hermes))
        });
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats))
        });
    }

    /// Go › a destination lands on its row: an account's destination from
    /// Hermes's side shows the account's side first, and a Hermes row from
    /// the account's side shows Hermes's (each side leads with its own
    /// rows).
    #[gpui_kit::test]
    fn go_to_a_destination_from_hermes_side_lands_on_its_row(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                notes: true,
                calendar: true,
                channels: true,
                ..Default::default()
            });
            cx.notify()
        });
        for (from, row, side) in [
            (History::Hermes, TopRow::Notes, History::Chats),
            (History::Hermes, TopRow::Calendar, History::Chats),
            (History::Hermes, TopRow::Channels, History::Chats),
            (History::Chats, TopRow::HermesCapabilities, History::Hermes),
        ] {
            view.update(vcx, |s, cx| s.show_history(from, cx));
            view.update_in(vcx, |s, window, cx| s.go_to_top(row, window, cx));
            vcx.run_until_parked();
            view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
            view.read_with(vcx, |s, cx| {
                assert_eq!(s.shown_history(cx), Some(side), "{row:?}");
                assert_eq!(s.cursor(), Some(&KeyRow::Top(row)), "{row:?}");
                assert!(
                    index_of(&s.rows, &KeyRow::Top(row)).is_some(),
                    "{row:?} not drawn"
                );
            });
        }
        // Go › Chats from Hermes's side: the account's side.
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats))
        });
    }

    /// A destination that closes the search field while the field has the
    /// keyboard hands the keyboard to the list it acted in, never leaving
    /// it on the hidden field.
    #[gpui_kit::test]
    fn a_destination_closing_the_search_field_moves_the_keyboard_to_the_list(
        cx: &mut TestAppContext,
    ) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                channels: true,
                notes: true,
                ..Default::default()
            },
            vcx,
        );
        vcx.run_until_parked();
        for row in [TopRow::Channels, TopRow::Notes] {
            view.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
            vcx.run_until_parked();
            view.update_in(vcx, |s, window, cx| s.activate_top(row, window, cx));
            vcx.run_until_parked();
            view.update_in(vcx, |s, window, cx| {
                let field = gpui_kit::Focusable::focus_handle(s.search.read(cx), cx);
                assert!(!s.search_shown(cx), "{row:?}: the field stayed");
                assert!(
                    !field.is_focused(window),
                    "{row:?}: the keyboard is on the hidden field"
                );
                assert!(
                    s.list_focus.is_focused(window),
                    "{row:?}: the keyboard is not in the list"
                );
            });
        }
    }

    /// Go › Chats with every chat group closed (no folders, a channel listed
    /// above them): it opens the first group and lands on its first chat,
    /// never on another area's row.
    #[gpui_kit::test]
    fn go_to_chats_with_every_group_closed_opens_the_first(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities::default());
            cx.notify()
        });
        stores.sections.update(vcx, |s, cx| {
            s.set_collapsed(&Section::Date(DateBucket::Today).key(), true, cx)
        });
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert!(
                matches!(s.cursor(), Some(KeyRow::Chat(_))),
                "{:?}",
                s.cursor()
            );
            assert!(
                !stores
                    .sections
                    .read(cx)
                    .is_collapsed(&Section::Date(DateBucket::Today).key())
            );
        });
    }

    /// Each history keeps its place while the other shows: how far it was
    /// scrolled and the keyboard's row. Chats chosen together end on a
    /// switch, as when a search starts. The chat on screen stays.
    #[gpui_kit::test]
    fn each_history_keeps_its_place_and_a_switch_ends_a_selection(cx: &mut TestAppContext) {
        let (stores, view, vcx) = two_histories(cx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        drawn(&view, vcx);
        view.update(vcx, |s, cx| {
            s.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-300.)));
            s.cursor = Some(KeyRow::Chat("c20".into()));
            s.selecting = Some(["c20".to_string(), "c21".to_string()].into());
            cx.notify();
        });
        drawn(&view, vcx);
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        let rows = drawn(&view, vcx);
        assert!(rows.iter().any(|r| r.contains("HermesSession")), "{rows:?}");
        view.read_with(vcx, |s, _| {
            assert!(s.selecting.is_none(), "the selection carried over");
            assert_eq!(
                f32::from(s.scroll.offset().y),
                0.,
                "Hermes starts at its top"
            );
        });
        view.update(vcx, |s, cx| {
            s.cursor = Some(KeyRow::Item(AreaItem::HermesSession("s2".into())));
            s.show_history(History::Chats, cx)
        });
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor(), Some(&KeyRow::Chat("c20".into())));
            assert_eq!(f32::from(s.scroll.offset().y), -300.);
        });
        stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(n.selected_chat(), Some("c1"), "the chat on screen changed")
        });
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        drawn(&view, vcx);
        view.read_with(vcx, |s, _| {
            assert_eq!(
                s.cursor(),
                Some(&KeyRow::Item(AreaItem::HermesSession("s2".into())))
            )
        });
        // Remembered for the account.
        stores
            .sections
            .read_with(vcx, |s, _| assert_eq!(s.last_history(), Some("hermes")));
    }

    /// The history not shown carries a dot while one of its rows would
    /// mark something: working first ("Answering"), else unread. Every kind
    /// of row counts, muted ones as their rows leave them; the one shown
    /// never carries it.
    #[gpui_kit::test]
    fn the_hidden_history_carries_a_dot_while_its_rows_mark_something(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = two_histories_on(daemon.clone(), cx);
        let dot = |h: History, vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| s.history_dot(h, cx))
        };
        // Hermes's side, while the account's shows.
        let sessions = |unread: bool, running: bool| -> conduit_protocol::HermesSessions {
            serde_json::from_value(serde_json::json!({"sessions": [
                {"id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times",
                 "unread": unread, "running": running},
            ]}))
            .unwrap()
        };
        let rooms = |unread: bool, needs_you: bool, working: bool| {
            Some(
                serde_json::from_value::<conduit_protocol::HermesRooms>(serde_json::json!({
                    "available": true,
                    "rooms": [{"id": "r1", "name": "Harbour crew", "members": [],
                               "unread": unread, "needsYou": needs_you, "working": working}],
                }))
                .unwrap(),
            )
        };
        type HermesRow = (
            &'static str,
            (bool, bool),
            (bool, bool, bool),
            Option<&'static str>,
        );
        let hermes_table: [HermesRow; 6] = [
            (
                "nothing marked",
                (false, false),
                (false, false, false),
                None,
            ),
            (
                "a session unread",
                (true, false),
                (false, false, false),
                Some("Unread"),
            ),
            (
                "a session running",
                (true, true),
                (false, false, false),
                Some("Answering"),
            ),
            (
                "a room unread",
                (false, false),
                (true, false, false),
                Some("Unread"),
            ),
            (
                "a room needs you",
                (false, false),
                (false, true, false),
                Some("Unread"),
            ),
            (
                "a room's bot working",
                (false, false),
                (true, false, true),
                Some("Answering"),
            ),
        ];
        for (case, (unread, running), (r_unread, needs, working), want) in hermes_table {
            stores
                .areas
                .update(vcx, |a, cx| a.adopt_hermes(sessions(unread, running), cx));
            stores.hermes_rooms.update(vcx, |r, cx| {
                r.rooms = rooms(r_unread, needs, working);
                cx.notify();
            });
            assert_eq!(dot(History::Hermes, vcx).as_deref(), want, "{case}");
            assert_eq!(dot(History::Chats, vcx), None, "{case}: the side shown");
        }
        // An archived session is a row only while Archived is open.
        let archived: conduit_protocol::HermesSessions =
            serde_json::from_value(serde_json::json!({
                "sessions": [
                    {"id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times"},
                ],
                "archived": [
                    {"id": "s9", "chatId": "local:hermes_s9", "title": "Old ferry notes",
                     "unread": true},
                ],
            }))
            .unwrap();
        stores
            .areas
            .update(vcx, |a, cx| a.adopt_hermes(archived, cx));
        stores.hermes_rooms.update(vcx, |r, cx| {
            r.rooms = rooms(false, false, false);
            cx.notify();
        });
        assert_eq!(dot(History::Hermes, vcx), None, "Show Archived off");
        hermes_connection(&stores, vcx);
        view.update(vcx, |s, cx| {
            s.set_hermes_filter(HermesFilter::Archived, true, cx)
        });
        assert_eq!(
            dot(History::Hermes, vcx).as_deref(),
            Some("Unread"),
            "an archived session unread, Show Archived ticked"
        );
        view.update(vcx, |s, cx| {
            s.set_hermes_filter(HermesFilter::Archived, false, cx)
        });
        // The account's side, while Hermes's shows: chats on the page and
        // in an open folder past it, and channels.
        let now = Local::now().timestamp_millis();
        daemon.returns::<methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [{"id": "c0", "title": "Chat 0", "updatedAtMs": now}],
                "folders": [{"id": "f", "name": "Harbour"}],
            }))
            .unwrap(),
        );
        daemon.returns::<methods::ChatsFolder>(
            serde_json::from_value(serde_json::json!({
                "folder": {"id": "f", "name": "Harbour"},
                "chats": [
                    {"id": "deep", "title": "Deep", "updatedAtMs": now - 9, "folderId": "f",
                     "unread": true},
                ],
            }))
            .unwrap(),
        );
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                channels: true,
                ..Default::default()
            });
            cx.notify()
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.show_history(History::Hermes, cx));
        assert_eq!(dot(History::Chats, vcx), None, "nothing marked");
        stores
            .chat_list
            .update(vcx, |c, cx| c.toggle_folder("f", cx));
        vcx.run_until_parked();
        assert_eq!(
            dot(History::Chats, vcx).as_deref(),
            Some("Unread"),
            "a chat in an open folder, past the page"
        );
        stores
            .chat_list
            .update(vcx, |c, cx| c.toggle_folder("f", cx));
        vcx.run_until_parked();
        assert_eq!(dot(History::Chats, vcx), None, "the folder closed again");
        // An open folder's older copy of a chat the page holds: the page's
        // copy counts (it says no answer runs any more).
        daemon.returns::<methods::ChatsFolder>(
            serde_json::from_value(serde_json::json!({
                "folder": {"id": "f", "name": "Harbour"},
                "chats": [
                    {"id": "c0", "title": "Chat 0", "updatedAtMs": now, "folderId": "f",
                     "answering": true},
                ],
            }))
            .unwrap(),
        );
        stores
            .chat_list
            .update(vcx, |c, cx| c.toggle_folder("f", cx));
        vcx.run_until_parked();
        assert_eq!(dot(History::Chats, vcx), None, "a folder's stale copy");
        stores
            .chat_list
            .update(vcx, |c, cx| c.toggle_folder("f", cx));
        vcx.run_until_parked();
        let set_chat = |unread: bool, answering: bool, vcx: &mut VisualTestContext| {
            stores.chat_list.update(vcx, |c, cx| {
                let mut list = c.list.clone().unwrap();
                list.chats[0].unread = unread;
                list.chats[0].answering = answering;
                c.list = Some(list);
                cx.notify();
            })
        };
        set_chat(true, false, vcx);
        assert_eq!(
            dot(History::Chats, vcx).as_deref(),
            Some("Unread"),
            "a chat unread"
        );
        set_chat(true, true, vcx);
        assert_eq!(
            dot(History::Chats, vcx).as_deref(),
            Some("Answering"),
            "answering first"
        );
        set_chat(false, false, vcx);
        let channel = |unread: i64, muted: bool| -> conduit_protocol::ChannelSummary {
            serde_json::from_value(serde_json::json!({
                "id": "harbour", "name": "harbour", "unread": unread, "muted": muted,
            }))
            .unwrap()
        };
        stores.areas.update(vcx, |a, cx| {
            a.channels = Some(vec![channel(3, true)]);
            cx.notify()
        });
        assert_eq!(dot(History::Chats, vcx), None, "a muted channel's news");
        stores.areas.update(vcx, |a, cx| {
            a.channels = Some(vec![channel(3, false)]);
            cx.notify()
        });
        assert_eq!(
            dot(History::Chats, vcx).as_deref(),
            Some("Unread"),
            "a channel's news"
        );
        assert_eq!(dot(History::Hermes, vcx), None, "the side shown");
    }

    #[gpui_kit::test]
    fn renaming_a_hermes_search_hit_shows_its_name_field(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(FakeDaemon::new(), cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({
                    "sessions": [{"id": "s2", "chatId": "local:hermes_s2", "title": "Ferry times"}],
                }))
                .unwrap(),
                cx,
            )
        });
        stores.chat_list.update(vcx, |c, _| {
            c.set_query_for_test("ferry", "ferry");
            c.results = Some(conduit_protocol::ChatSearchResults {
                hits: serde_json::from_value(serde_json::json!([
                    {"chatId": "local:hermes_s2", "title": "Ferry times", "updatedAtMs": 0},
                ]))
                .unwrap(),
                complete: true,
            });
        });
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));

        view.update_in(vcx, |s, window, cx| {
            s.run("local:hermes_s2", ChatCommand::Rename, window, cx)
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));

        let item = AreaItem::HermesSession("s2".into());
        assert!(!stores.chat_list.read_with(vcx, |c, _| c.is_searching()));
        vcx.update(|window, cx| {
            let s = view.read(cx);
            assert!(
                s.rows.iter().any(|r| r.area_item() == Some(&item)),
                "the session's row is not drawn"
            );
            let rename = s.renaming.as_ref().expect("no name field");
            assert_eq!(rename.target, NameTarget::HermesSession("s2".into()));
            let field = gpui_kit::Focusable::focus_handle(rename.input.read(cx), cx);
            assert!(field.is_focused(window), "the name field has no focus");
        });
    }

    /// Mark as Unread on the chat on screen shows its mark, the dot and
    /// VoiceOver's "Unread", whenever its row is not the list's selection,
    /// until it is read again. A selected row draws no mark, as before.
    #[gpui_kit::test]
    fn a_chat_on_screen_marked_unread_shows_its_mark(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let listed = |unread: bool| -> conduit_protocol::ChatList {
            serde_json::from_value(serde_json::json!({
                "chats": [
                    {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now, "unread": unread},
                    {"id": "chat-b", "title": "Bread starter", "updatedAtMs": now - 1},
                ],
                "folders": [],
            }))
            .unwrap()
        };
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(listed(false));
        daemon.returns::<methods::ChatsMarkUnread>(listed(true));
        let (stores, view, vcx) = bench_on(daemon, cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                channels: true,
                ..Default::default()
            });
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let label = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| {
                let chat = s.stores.chat_list.read(cx).find("chat-a").cloned().unwrap();
                let (row, state) = s.chat_row_model(&chat, 0, &Local::now(), cx);
                conduit_components::views::sidebar::chat_row_label(&row, state)
            })
        };

        view.update_in(vcx, |s, window, cx| {
            s.run("chat-a", ChatCommand::MarkUnread, window, cx)
        });
        vcx.run_until_parked();
        view.update_in(vcx, |s, window, cx| {
            s.go_to_area(Area::Channels, window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(
            label(vcx),
            "Tide tables, Unread",
            "the chat on screen marked unread showed no mark"
        );

        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        assert_eq!(label(vcx), "Tide tables", "the selected row drew a mark");
    }

    /// A copy made under one account, answered after another signs in, is
    /// not opened in the new account's window.
    #[gpui_kit::test]
    fn a_late_duplicate_does_not_open_in_another_account(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsClone>(conduit_protocol::ChatForked {
            chat_id: "copy-1".into(),
        });
        let held = daemon.hold::<methods::ChatsClone>();
        let (stores, view, vcx) = bench_on(daemon, cx);
        view.update(vcx, |s, cx| s.duplicate("chat-a", cx));
        vcx.run_until_parked();
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        stores.navigation.read_with(vcx, |n, _| {
            assert_ne!(
                n.selected_chat(),
                Some("copy-1"),
                "the last account's copy opened in the new account"
            );
        });
    }

    #[gpui_kit::test]
    fn go_to_a_section_ends_a_search_and_opening_a_chat_opens_chats(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench(cx);
        view.update_in(vcx, |s, window, cx| {
            s.search
                .update(cx, |i, cx| i.set_value("bread", window, cx));
        });
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("bread", cx));
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Notes, window, cx));
        stores.chat_list.read_with(vcx, |c, _| {
            assert!(!c.is_searching(), "Go stayed on the search's chats");
        });
        view.read_with(vcx, |s, cx| assert!(s.search.read(cx).value().is_empty()));
        // A destination ends it too, by Go (its number) or by its row; New
        // Chat leaves it, as the New Chat command always has.
        let search = |vcx: &mut VisualTestContext| {
            view.update_in(vcx, |s, window, cx| {
                s.search
                    .update(cx, |i, cx| i.set_value("bread", window, cx));
            });
            stores
                .chat_list
                .update(vcx, |c, cx| c.set_query("bread", cx));
        };
        let searching = |vcx: &mut VisualTestContext| {
            stores.chat_list.read_with(vcx, |c, _| c.is_searching())
                || view.read_with(vcx, |s, cx| !s.search.read(cx).value().is_empty())
        };
        search(vcx);
        view.update_in(vcx, |s, window, cx| s.go_to_top(TopRow::Notes, window, cx));
        assert!(!searching(vcx), "Go › Notes stayed on the search's chats");
        search(vcx);
        view.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Notes, window, cx)
        });
        assert!(
            !searching(vcx),
            "the Notes row stayed on the search's chats"
        );
        search(vcx);
        // The compose button sends New Chat as it is: no search ends.
        vcx.update(|window, cx| window.dispatch_action(Box::new(NewChat), cx));
        vcx.run_until_parked();
        assert!(searching(vcx), "New Chat ended the search");
        view.update_in(vcx, |s, window, cx| s.clear_search(window, cx));
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(Area::Chats.id(), true, cx));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        stores.sections.read_with(vcx, |s, _| {
            assert!(
                !s.is_collapsed(Area::Chats.id()),
                "the opened chat's row is hidden"
            );
        });
    }

    #[gpui_kit::test]
    fn opening_a_note_ends_a_chat_selection_and_an_older_reveal(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench(cx);
        view.update(vcx, |s, cx| s.toggle_selected("chat-a", cx));
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Note("n7".into()), cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert!(s.selecting.is_none(), "chats stay chosen")
        });
        // Another item while the note still waits for its list.
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Channel("c9".into()), cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert_eq!(s.pending_reveal_item, Some(AreaItem::Channel("c9".into())));
        });
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| assert_eq!(s.pending_reveal_item, None));
    }

    #[gpui_kit::test]
    fn an_item_opened_past_its_areas_first_rows_shows_them_all(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench(cx);
        stores
            .sections
            .update(vcx, |s, cx| s.set_show_all(Area::Channels.id(), false, cx));
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Channel("c7".into()), cx));
        vcx.run_until_parked();
        stores.sections.read_with(vcx, |s, _| {
            assert!(
                s.shows_all(Area::Channels.id()),
                "the opened channel's row is not drawn"
            );
        });
        view.read_with(vcx, |s, _| {
            assert_eq!(s.pending_reveal_item, Some(AreaItem::Channel("c7".into())));
        });
        // A note no section lists (not pinned) is the Notes row's: nothing
        // to reveal, and the Notes section stays as it was.
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Note("n7".into()), cx));
        vcx.run_until_parked();
        stores
            .sections
            .read_with(vcx, |s, _| assert!(!s.shows_all(Area::Notes.id())));
        view.read_with(vcx, |s, _| assert_eq!(s.pending_reveal_item, None));
    }

    /// The account's capabilities, with the main frame up.
    fn main_with(
        stores: &Stores,
        caps: conduit_protocol::Capabilities,
        vcx: &mut VisualTestContext,
    ) {
        stores.session.update(vcx, |s, cx| {
            s.preview_route(Some(session::Route::Main), cx);
            s.system_capabilities = Some(caps);
            cx.notify();
        });
        vcx.run_until_parked();
    }

    #[gpui_kit::test]
    fn the_workspace_row_opens_the_section_this_account_last_opened(cx: &mut TestAppContext) {
        use WorkspaceSection::{Models, Tools};
        let (stores, view, vcx) = bench(cx);
        let caps = |tools: bool| conduit_protocol::Capabilities {
            workspace: true,
            workspace_models: true,
            workspace_tools: tools,
            ..Default::default()
        };
        main_with(&stores, caps(true), vcx);
        let opens = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| s.top_item(TopRow::Workspace, cx))
        };
        assert_eq!(opens(vcx), Some(AreaItem::Workspace(Models)), "none yet");
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Workspace(Tools), cx));
        vcx.run_until_parked();
        assert_eq!(opens(vcx), Some(AreaItem::Workspace(Tools)));
        // A section the account may no longer manage: the first it may.
        main_with(&stores, caps(false), vcx);
        assert_eq!(opens(vcx), Some(AreaItem::Workspace(Models)));
        main_with(&stores, caps(true), vcx);
        assert_eq!(opens(vcx), Some(AreaItem::Workspace(Tools)));
        // Another account keeps its own.
        stores
            .sections
            .update(vcx, |s, cx| s.set_scope("account:b".into(), cx));
        assert_eq!(opens(vcx), Some(AreaItem::Workspace(Models)));
    }

    #[gpui_kit::test]
    fn the_top_rows_are_the_lists_first_stops_and_show_the_open_pane(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                notes: true,
                calendar: true,
                ..Default::default()
            },
            vcx,
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.top(cx), [TopRow::Notes, TopRow::Calendar]);
        });
        // The pane open selects its row.
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.selection(cx), Some(KeyRow::Top(TopRow::Notes)));
        });
        let shown = |vcx: &mut VisualTestContext| {
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone())
        };
        // ↓ from the last top row: the list's first row (the Folders
        // heading); ↑ back up opens the row's pane.
        view.update(vcx, |s, cx| {
            s.cursor = Some(KeyRow::Top(TopRow::Calendar));
            s.key(ListKey::Down, cx);
            assert_eq!(s.cursor, Some(KeyRow::Group(ListGroup::Folders)));
            s.key(ListKey::Up, cx);
        });
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Selection::Area(AreaItem::Calendar));
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor, Some(KeyRow::Top(TopRow::Calendar)));
        });
        // Home: the first destination, whose pane opens (there is no New
        // Chat row to wait on Return any more).
        view.update(vcx, |s, cx| s.key(ListKey::Home, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Selection::Area(AreaItem::AllNotes));
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor, Some(KeyRow::Top(TopRow::Notes)));
        });
    }

    /// Coming into the list with the cursor on a destination row (now the
    /// list's own first rows) brings the list to it: a list scrolled away
    /// would otherwise leave the row the keyboard is on undrawn (and so
    /// unheard).
    #[gpui_kit::test]
    fn coming_into_a_scrolled_list_shows_the_cursors_row(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let chats: Vec<_> = (0..80)
            .map(|i| serde_json::json!({"id": format!("c{i}"), "title": format!("Chat {i}"), "updatedAtMs": now - i}))
            .collect();
        let list: conduit_protocol::ChatList =
            serde_json::from_value(serde_json::json!({"chats": chats, "folders": []})).unwrap();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list);
        let (stores, view, vcx) = bench_on(daemon, cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                notes: true,
                ..Default::default()
            },
            vcx,
        );
        vcx.update(|window, _| window.activate_window());
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        vcx.simulate_resize(gpui_kit::size(px(300.), px(500.)));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        // The keyboard up on the Notes row, the list scrolled to its end.
        view.update_in(vcx, |s, window, cx| s.go_to_top(TopRow::Notes, window, cx));
        vcx.run_until_parked();
        view.update(vcx, |s, _| {
            s.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-100_000.)))
        });
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        // Tab into the list (from the search field, say).
        view.update_in(vcx, |s, window, cx| window.focus(&s.list_focus, cx));
        for _ in 0..3 {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        }
        view.read_with(vcx, |s, _| {
            let cursor = s.cursor.clone().expect("a cursor");
            assert_eq!(cursor, KeyRow::Top(TopRow::Notes));
            assert!(
                s.row_near_top(&cursor),
                "the cursor's row {cursor:?} is out of sight"
            );
        });
    }

    /// GPUI reports a row as the screen reader's focus (its active
    /// descendant) only while the focused element holds it: the keyboard
    /// crossing onto the top rows takes focus there, and back into the
    /// list takes it back, by ↑, Home, Go and ↓ alike.
    #[gpui_kit::test]
    fn the_keyboard_stays_in_the_list_on_the_destination_rows(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                notes: true,
                calendar: true,
                ..Default::default()
            },
            vcx,
        );
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
        view.update_in(vcx, |s, window, cx| window.focus(&s.list_focus, cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        view.update(vcx, |s, _| {
            s.cursor = Some(KeyRow::Group(ListGroup::Folders))
        });
        // Whether the list has focus (the destination rows are its rows
        // now, not a group of their own), and the cursor.
        let owner = |vcx: &mut VisualTestContext| {
            view.update_in(vcx, |s, window, _| {
                (s.list_focus.is_focused(window), s.cursor.clone())
            })
        };
        vcx.simulate_keystrokes("up");
        vcx.run_until_parked();
        assert_eq!(
            owner(vcx),
            (true, Some(KeyRow::Top(TopRow::Calendar))),
            "↑ onto a destination row took focus out of the list"
        );
        vcx.simulate_keystrokes("down");
        vcx.run_until_parked();
        assert_eq!(owner(vcx), (true, Some(KeyRow::Group(ListGroup::Folders))));
        vcx.simulate_keystrokes("home");
        vcx.run_until_parked();
        assert_eq!(owner(vcx), (true, Some(KeyRow::Top(TopRow::Notes))));
        view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        assert!(owner(vcx).0, "Go to the list's section left focus above it");
        view.update_in(vcx, |s, window, cx| {
            s.go_to_top(TopRow::Calendar, window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(owner(vcx), (true, Some(KeyRow::Top(TopRow::Calendar))));
    }

    /// The Terminal row always opens its page, and the page (not a toast,
    /// which only a chat shows) says what is true: the servers are being
    /// read, could not be read, or none opens outside a chat; a server
    /// that can open is opened.
    #[gpui_kit::test]
    fn a_terminal_row_always_opens_its_page(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                terminal: true,
                ..Default::default()
            },
            vcx,
        );
        let server = |id: &str, requires_saved_chat: bool| conduit_protocol::TerminalServerDto {
            id: id.into(),
            name: id.into(),
            kind: "system".into(),
            requires_saved_chat,
            device: false,
        };
        let click = |vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            view.update_in(vcx, |s, window, cx| {
                s.activate_top(TopRow::Terminal, window, cx)
            });
            vcx.run_until_parked();
            (
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selected_item().cloned()),
                view.read_with(vcx, |s, cx| terminal_state(&s.stores, cx)),
            )
        };
        let set = |terminals: Option<Vec<conduit_protocol::TerminalServerDto>>,
                   failed: bool,
                   vcx: &mut VisualTestContext| {
            stores.areas.update(vcx, |a, _| {
                a.terminals = terminals;
                if failed {
                    a.failed.insert(Area::Terminal);
                } else {
                    a.failed.remove(&Area::Terminal);
                }
            });
        };
        let page = Some(AreaItem::TerminalServers);
        set(None, false, vcx);
        assert_eq!(click(vcx), (page.clone(), TerminalRow::Reading));
        set(None, true, vcx);
        assert_eq!(click(vcx), (page.clone(), TerminalRow::Failed));
        // A failed refresh over a kept list with nothing to open: the
        // failure (Try Again), not "none".
        set(Some(vec![server("per-chat", true)]), true, vcx);
        assert_eq!(click(vcx), (page.clone(), TerminalRow::Failed));
        set(Some(vec![server("per-chat", true)]), false, vcx);
        assert_eq!(click(vcx), (page.clone(), TerminalRow::NoneToOpen));
        set(Some(vec![server("box", false)]), false, vcx);
        assert_eq!(
            click(vcx),
            (
                Some(AreaItem::Terminal("box".into())),
                TerminalRow::Opens("box".into())
            )
        );
        stores
            .toasts
            .read_with(vcx, |t, _| assert!(t.toasts.is_empty(), "{:?}", t.toasts));
    }

    /// The sections are the account's from the start: a Workspace or
    /// Terminal row used before any change arrives is remembered for it.
    #[gpui_kit::test]
    fn what_a_row_opens_at_once_is_remembered_for_the_account(cx: &mut TestAppContext) {
        let (stores, _view, vcx) = bench(cx);
        assert_eq!(
            stores.sections.read_with(vcx, |s, _| s.scope().to_string()),
            "account:a"
        );
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::Workspace(WorkspaceSection::Tools), cx)
        });
        vcx.run_until_parked();
        stores.sections.read_with(vcx, |s, _| {
            assert_eq!(s.last_workspace(), Some("tools"));
        });
    }

    /// A note opened (by a link) before the notes are listed: revealed
    /// once the list says it is pinned, its row the cursor's; left to the
    /// Notes row when it is not; and never revealed in another account.
    #[gpui_kit::test]
    fn a_note_opened_before_the_list_is_revealed_once_it_is_known_pinned(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                notes: true,
                ..Default::default()
            },
            vcx,
        );
        let note = |id: &str, pinned: bool| -> conduit_protocol::NoteSummary {
            serde_json::from_value(serde_json::json!({
                "id": id, "title": id, "updatedAtMs": 1, "pinned": pinned,
            }))
            .unwrap()
        };
        let listed = |vcx: &mut VisualTestContext| {
            stores.areas.update(vcx, |a, cx| {
                let mut notes: Vec<_> = (1..=6).map(|i| note(&format!("p{i}"), true)).collect();
                notes.push(note("loose", false));
                a.notes = Some(notes);
                cx.notify();
            });
            vcx.run_until_parked();
        };
        let unlist = |vcx: &mut VisualTestContext| {
            stores.areas.update(vcx, |a, cx| {
                a.notes = None;
                cx.notify();
            });
        };
        let open = |id: &str, vcx: &mut VisualTestContext| {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::Note(id.into()), cx));
            vcx.run_until_parked();
        };
        let shows_all = |vcx: &mut VisualTestContext| {
            stores
                .sections
                .read_with(vcx, |s, _| s.shows_all(Area::Notes.id()))
        };
        // Pinned, past the first five: revealed when the list comes.
        unlist(vcx);
        open("p6", vcx);
        assert!(!shows_all(vcx));
        listed(vcx);
        assert!(shows_all(vcx), "the pinned note was never revealed");
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor, Some(KeyRow::Item(AreaItem::Note("p6".into()))));
            assert_eq!(s.pending_note_reveal, None);
        });
        // The keyboard moved while the list was on its way (onto a row
        // that opens nothing, a heading): the newer stop stays; the note
        // is still brought into view.
        stores
            .sections
            .update(vcx, |s, cx| s.set_show_all(Area::Notes.id(), false, cx));
        unlist(vcx);
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        open("p6", vcx);
        view.update(vcx, |s, _| {
            s.cursor = Some(KeyRow::Group(ListGroup::Folders))
        });
        listed(vcx);
        assert!(shows_all(vcx));
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor, Some(KeyRow::Group(ListGroup::Folders)));
        });
        // Not pinned: the Notes row is its place.
        stores
            .sections
            .update(vcx, |s, cx| s.set_show_all(Area::Notes.id(), false, cx));
        unlist(vcx);
        open("loose", vcx);
        listed(vcx);
        assert!(!shows_all(vcx));
        view.read_with(vcx, |s, _| {
            assert_eq!(s.cursor, Some(KeyRow::Top(TopRow::Notes)));
            assert_eq!(s.pending_note_reveal, None);
        });
        // Asked in one account, listed in another: nothing revealed.
        unlist(vcx);
        open("p6", vcx);
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(list(vec![account("b", "Blake", true, true)]), cx)
        });
        vcx.run_until_parked();
        listed(vcx);
        assert!(!shows_all(vcx), "another account's list revealed the note");
    }

    /// A pinned note opened while its row is hidden (its section closed,
    /// or past the first five) keeps the keyboard on its own row, which
    /// the reveal brings: the Notes row is only for a note no section
    /// lists.
    #[gpui_kit::test]
    fn a_pinned_note_opened_out_of_sight_keeps_its_own_row(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench_on(two_chats_and_a_folder(), cx);
        main_with(
            &stores,
            conduit_protocol::Capabilities {
                notes: true,
                ..Default::default()
            },
            vcx,
        );
        let note = |id: &str, pinned: bool| -> conduit_protocol::NoteSummary {
            serde_json::from_value(serde_json::json!({
                "id": id, "title": id, "updatedAtMs": 1, "pinned": pinned,
            }))
            .unwrap()
        };
        stores.areas.update(vcx, |a, _| {
            let mut notes: Vec<_> = (1..=6).map(|i| note(&format!("p{i}"), true)).collect();
            notes.push(note("loose", false));
            a.notes = Some(notes);
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        let open = |item: AreaItem, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
            vcx.run_until_parked();
            view.update(vcx, |s, cx| s.rebuild_if_needed(cx));
            view.read_with(vcx, |s, _| s.cursor.clone())
        };
        let item = |id: &str| AreaItem::Note(id.into());
        // The sixth pinned note: past the first five.
        assert_eq!(open(item("p6"), vcx), Some(KeyRow::Item(item("p6"))));
        view.read_with(vcx, |s, _| {
            assert!(index_of(&s.rows, &KeyRow::Item(item("p6"))).is_some());
        });
        // A pinned note in a closed section.
        stores
            .sections
            .update(vcx, |s, cx| s.set_collapsed(Area::Notes.id(), true, cx));
        assert_eq!(open(item("p2"), vcx), Some(KeyRow::Item(item("p2"))));
        stores
            .sections
            .read_with(vcx, |s, _| assert!(!s.is_collapsed(Area::Notes.id())));
        // A note no section lists: the Notes row.
        assert_eq!(open(item("loose"), vcx), Some(KeyRow::Top(TopRow::Notes)));
    }

    #[test]
    fn search_shows_only_this_querys_hits_and_says_when_it_failed() {
        let now = Local::now();
        let mut store = ChatListStore::new(FakeDaemon::new().rpc());
        store.set_query_for_test("bread", "bre");
        store.results = Some(conduit_protocol::ChatSearchResults {
            hits: vec![
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "title": "Bread", "updatedAtMs": 0
                }))
                .unwrap(),
            ],
            complete: true,
        });
        let hint = |store: &ChatListStore| {
            build_rows(store, true, None, ChatsShown::Active, &now).1[1..].to_vec()
        };
        // The Hermes sessions could not be searched: not "nothing matched".
        store.set_query_for_test("bread", "bread");
        let found = store.results.clone();
        store.results = Some(conduit_protocol::ChatSearchResults {
            hits: vec![],
            complete: true,
        });
        store.hermes_search_failed = true;
        assert_eq!(
            hint(&store),
            vec![SidebarItem::Hint(Hint::HermesSearchFailed)]
        );
        store.results = found;
        store.set_query_for_test("bread", "bre");
        // Typed on: the old hits are not this query's.
        store.searching = true;
        assert_eq!(hint(&store), vec![SidebarItem::Hint(Hint::Loading)]);
        // And that search failed.
        store.searching = false;
        store.search_error = Some(conduit_daemon::protocol::error("rpc.timeout", "slow"));
        assert_eq!(hint(&store), vec![SidebarItem::Hint(Hint::Failed)]);
        // The first list failed: not "Loading" for ever.
        store.set_query_for_test("", "");
        store.load_error = Some(conduit_daemon::protocol::error("rpc.timeout", "slow"));
        assert_eq!(
            build_rows(&store, true, None, ChatsShown::Active, &now),
            (vec![], vec![SidebarItem::Hint(Hint::Failed)])
        );
    }

    #[gpui_kit::test]
    fn another_account_starts_with_nothing_chosen(cx: &mut TestAppContext) {
        let (stores, view, vcx) = bench(cx);
        view.update(vcx, |s, cx| s.toggle_selected("chat-a", cx));
        // A new folder's name being typed, which a later Enter would make.
        view.update_in(vcx, |s, window, cx| {
            let target = NameTarget::NewFolder { parent: None };
            s.edit_name(target, "Plans".into(), window, cx);
            assert!(s.renaming.is_some());
        });
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
        view.read_with(vcx, |s, _| {
            assert!(s.selecting.is_none());
            assert!(
                s.renaming.is_none(),
                "the last account's name edit stayed open"
            );
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A heading the list is scrolled into stays where it is drawn when
    /// sections come in above it, though it gains the gap a heading has
    /// under another section; a chat row has no gap and holds the same way.
    #[test]
    fn a_held_heading_is_measured_where_it_is_drawn() {
        const ROW: f32 = 29.;
        const HEADING: f32 = 29.;
        let chat = |id: &str| SidebarItem::Chat {
            chat: serde_json::from_value(
                serde_json::json!({"id": id, "title": id, "updatedAtMs": 0}),
            )
            .unwrap(),
            depth: 0,
        };
        let folders = SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: true,
        };
        let heights = |rows: &[SidebarItem]| -> Vec<f32> {
            rows.iter()
                .enumerate()
                .map(|(ix, row)| match row {
                    SidebarItem::GroupHeader { .. } => {
                        let previous = ix.checked_sub(1).and_then(|p| rows.get(p));
                        HEADING + header_gap(row, previous)
                    }
                    _ => ROW,
                })
                .collect()
        };
        let before = vec![folders.clone(), chat("a"), chat("b")];
        let after = vec![
            SidebarItem::GroupHeader {
                group: ListGroup::Models,
                expanded: true,
            },
            SidebarItem::Model(
                serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"}))
                    .unwrap(),
            ),
            folders,
            chat("a"),
            chat("b"),
        ];
        let above = HEADING + ROW;
        let hold = |scrolled: f32| {
            let anchor = anchor_at(&before, heights(&before).into_iter(), scrolled)?;
            offset_holding(&after, heights(&after).into_iter(), &anchor)
        };
        // Five points into the Folders heading: past the new sections and
        // the heading's new gap.
        assert_eq!(hold(5.), Some(above + (GROUP_GAP + 1.) + 5.));
        // Into the first chat: the heading above it gained the gap too.
        let into_chat = HEADING + 4.;
        assert_eq!(hold(into_chat), Some(above + (GROUP_GAP + 1.) + into_chat));
        // At the very top nothing is held: new sections show.
        assert_eq!(hold(0.), None);
        // A row no longer listed holds nothing.
        let anchor = anchor_at(&before, heights(&before).into_iter(), 5.).unwrap();
        assert_eq!(
            offset_holding(&after[..2], [0.; 2].into_iter(), &anchor),
            None
        );
    }

    /// The account button's face for each setup: an account's initials,
    /// a lone Hermes connection's letter on a plate, the app's mark where
    /// there is no account.
    #[test]
    fn the_monogram_shows_whose_menu_it_opens() {
        use crate::views::account_menu::MenuSetup;
        let named = |name: &str| Account {
            id: "a".into(),
            name: name.to_string().into(),
            email: SharedString::default(),
            server: "chat.example.org".into(),
            backend: Backend::OpenWebUi,
            active: true,
            needs_sign_in: false,
        };
        let initials = |s: &str| AccountBadge::Initials(s.to_string().into());
        assert_eq!(
            badge_for(MenuSetup::OpenWebUi, &named("Avery Tide")),
            initials("AT")
        );
        assert_eq!(badge_for(MenuSetup::LibreChat, &named("j")), initials("J"));
        assert_eq!(
            badge_for(MenuSetup::Hermes, &named("harbour box")),
            AccountBadge::Plate("H".into())
        );
        // A connection named by its address: its first letter, never a
        // digit; none at all, Hermes's glyph.
        assert_eq!(
            badge_for(MenuSetup::Hermes, &named("10.0.0.7 lab")),
            AccountBadge::Plate("L".into())
        );
        assert_eq!(
            badge_for(MenuSetup::Hermes, &named("127.0.0.1")),
            AccountBadge::Glyph
        );
        for setup in [MenuSetup::Direct, MenuSetup::Other] {
            assert_eq!(
                badge_for(setup, &named("Lab")),
                AccountBadge::App,
                "{setup:?}"
            );
        }
        // Nothing to draw initials from: the mark.
        assert_eq!(
            badge_for(MenuSetup::OpenWebUi, &named("")),
            AccountBadge::App
        );
    }

    #[test]
    fn share_links_use_the_server_address() {
        assert_eq!(
            share_url("https://chat.example.org/", "abc"),
            "https://chat.example.org/s/abc"
        );
        assert_eq!(
            share_url("http://127.0.0.1:8162", "x1"),
            "http://127.0.0.1:8162/s/x1"
        );
    }

    #[test]
    fn a_new_folder_is_named_like_finders() {
        let taken = ["New Folder", "new folder 2", "Recipes"];
        assert_eq!(
            unused_folder_name("New Folder", ["Recipes"].into_iter()),
            "New Folder"
        );
        assert_eq!(
            unused_folder_name("New Folder", taken.into_iter()),
            "New Folder 3"
        );
    }
}

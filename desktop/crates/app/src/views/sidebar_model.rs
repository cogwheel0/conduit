//! What the sidebar draws, decided from `chats.list` without drawing
//! anything, plus the flat row list the virtualized sidebar renders and the
//! relative times its rows show.
//!
//! Every chat lands in exactly one section, and none is dropped:
//!
//! * Pinned wins over everything, archived included, as the core decides
//!   (`sidebarChatSections`, held to its `sidebar_sections.json`): a chat
//!   that is both pinned and archived sits under Pinned, as on the phone.
//!   Otherwise an archived chat goes to Archived.
//! * Pinned wins over a folder, as it does in Open WebUI.
//! * A chat whose folder is unknown (deleted elsewhere, or not synced yet)
//!   goes to the dated list rather than vanishing.
//! * With folders off (`ChatList.foldersEnabled`) there is no folder tree,
//!   and a filed chat goes to the dated list.
//! * A folder whose parent is unknown is shown at the top level, and a
//!   parent cycle (which a half-applied sync can briefly produce) is broken
//!   rather than followed forever.
//!
//! Dates are *calendar days* in the local time zone, not elapsed hours: a
//! chat from 23:50 last night is "Yesterday" at 00:10.

use std::collections::{BTreeSet, HashMap, HashSet};

use chrono::{DateTime, Datelike, Local, NaiveDate, TimeZone, Weekday};
use conduit_protocol::{
    ChannelKind, ChannelSummary, ChatList, ChatSearchHit, ChatSummary, FolderSummary, HermesBotDto,
    HermesRoomDto, HermesRooms, HermesSessionDto, HermesSessions, ModelSummary, NoteSummary,
    TerminalServerDto,
};

use conduit_components::views::primitives::TreePlace;

use crate::stores::navigation::{Area, AreaItem, Selection, WorkspaceSection};
pub use crate::stores::sections::ChatsShown;

/// The date section a chat sits under, as the phone groups its chats (and
/// Notes its notes): Today, Yesterday, Previous 7 Days, Previous 30 Days,
/// then each earlier calendar month. Sections sort newest first by
/// [`DateBucket::order`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum DateBucket {
    Today,
    Yesterday,
    /// Two to seven calendar days ago.
    Previous7Days,
    /// Eight to thirty calendar days ago.
    Previous30Days,
    /// A calendar month (1–12), for anything older than thirty days.
    Month {
        year: i32,
        month: u32,
    },
}

impl DateBucket {
    /// A key that sorts sections newest first.
    pub fn order(&self) -> (u8, i64) {
        match *self {
            Self::Today => (0, 0),
            Self::Yesterday => (1, 0),
            Self::Previous7Days => (2, 0),
            Self::Previous30Days => (3, 0),
            Self::Month { year, month } => (4, -(year as i64 * 12 + month as i64)),
        }
    }
}

/// A folder with what is in it.
#[derive(Clone, Debug, PartialEq)]
pub struct FolderNode {
    pub folder: FolderSummary,
    pub children: Vec<FolderNode>,
    pub chats: Vec<ChatSummary>,
}

impl FolderNode {
    /// Chats here and in every folder below, for the count beside the name.
    pub fn total_chats(&self) -> usize {
        self.chats.len()
            + self
                .children
                .iter()
                .map(FolderNode::total_chats)
                .sum::<usize>()
    }
}

/// The sidebar, sorted into the sections it draws.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SidebarSections {
    pub pinned: Vec<ChatSummary>,
    /// Top-level folders; nested ones hang off [`FolderNode::children`].
    pub folders: Vec<FolderNode>,
    /// Non-empty date sections only, newest first.
    pub recent: Vec<(DateBucket, Vec<ChatSummary>)>,
    pub archived: Vec<ChatSummary>,
}

/// The local calendar day of `ms` in `now`'s time zone.
fn day_of<Tz: TimeZone>(ms: i64, now: &DateTime<Tz>) -> NaiveDate {
    now.timezone()
        .timestamp_millis_opt(ms)
        .earliest()
        .map(|t| t.date_naive())
        .unwrap_or_else(|| now.date_naive())
}

/// Now, in the zone the list dates its rows in: every date section (the
/// chats', Hermes's) and whatever finds one is measured from it, so they
/// never disagree across a change of the clocks.
pub fn list_now() -> DateTime<Local> {
    Local::now()
}

/// Which date section a timestamp belongs to, measured in calendar days in
/// `now`'s time zone. A time a little ahead of `now` (clock skew) is today.
pub fn bucket_for<Tz: TimeZone>(updated_at_ms: i64, now: &DateTime<Tz>) -> DateBucket {
    let day = day_of(updated_at_ms, now);
    match (now.date_naive() - day).num_days() {
        ..=0 => DateBucket::Today,
        1 => DateBucket::Yesterday,
        2..=7 => DateBucket::Previous7Days,
        8..=30 => DateBucket::Previous30Days,
        _ => DateBucket::Month {
            year: day.year(),
            month: day.month(),
        },
    }
}

/// Whether following `parent`'s ancestors from `node` comes back around.
fn creates_cycle(node: &str, parent: &str, by_id: &HashMap<&str, &FolderSummary>) -> bool {
    let mut seen: HashSet<&str> = HashSet::from([node]);
    let mut cursor = Some(parent);
    while let Some(id) = cursor {
        if !seen.insert(id) {
            return true;
        }
        cursor = by_id
            .get(id)
            .and_then(|f| f.parent_id.as_deref())
            .filter(|p| by_id.contains_key(p));
    }
    false
}

/// Sorts `list` into sections.
pub fn build_sidebar<Tz: TimeZone>(list: &ChatList, now: &DateTime<Tz>) -> SidebarSections {
    let listed: &[FolderSummary] = if list.folders_enabled {
        &list.folders
    } else {
        &[]
    };
    let by_id: HashMap<&str, &FolderSummary> = listed.iter().map(|f| (f.id.as_str(), f)).collect();
    // Each folder's parent, when it has one that exists and no cycle.
    let mut children_of: HashMap<&str, Vec<&str>> = HashMap::new();
    let mut roots: Vec<&str> = vec![];
    for folder in listed {
        match folder
            .parent_id
            .as_deref()
            .filter(|p| by_id.contains_key(p))
        {
            Some(parent) if !creates_cycle(&folder.id, parent, &by_id) => {
                children_of.entry(parent).or_default().push(&folder.id)
            }
            _ => roots.push(&folder.id),
        }
    }

    let mut pinned = vec![];
    let mut archived = vec![];
    let mut filed: HashMap<&str, Vec<ChatSummary>> = HashMap::new();
    let mut dated: HashMap<DateBucket, Vec<ChatSummary>> = HashMap::new();
    for chat in &list.chats {
        if chat.pinned {
            pinned.push(chat.clone());
        } else if chat.archived {
            archived.push(chat.clone());
        } else if let Some(id) = chat
            .folder_id
            .as_deref()
            .filter(|id| by_id.contains_key(id))
        {
            filed.entry(id).or_default().push(chat.clone());
        } else {
            dated
                .entry(bucket_for(chat.updated_at_ms, now))
                .or_default()
                .push(chat.clone());
        }
    }

    fn node(
        id: &str,
        by_id: &HashMap<&str, &FolderSummary>,
        children_of: &HashMap<&str, Vec<&str>>,
        filed: &mut HashMap<&str, Vec<ChatSummary>>,
    ) -> FolderNode {
        let mut children: Vec<FolderNode> = children_of
            .get(id)
            .map(|ids| {
                ids.iter()
                    .map(|c| node(c, by_id, children_of, filed))
                    .collect()
            })
            .unwrap_or_default();
        sort_by_name(&mut children);
        FolderNode {
            folder: (*by_id[id]).clone(),
            children,
            chats: filed.remove(id).unwrap_or_default(),
        }
    }
    let mut folders: Vec<FolderNode> = roots
        .iter()
        .map(|id| node(id, &by_id, &children_of, &mut filed))
        .collect();
    sort_by_name(&mut folders);

    SidebarSections {
        pinned,
        folders,
        recent: {
            let mut recent: Vec<(DateBucket, Vec<ChatSummary>)> = dated.into_iter().collect();
            recent.sort_by_key(|(b, _)| b.order());
            recent
        },
        archived,
    }
}

fn sort_by_name(level: &mut [FolderNode]) {
    level.sort_by_key(|n| n.folder.name.to_lowercase());
}

/// The folders, outermost first, that hold `chat_id`, or `None` when it is
/// in none of them.
pub fn folder_path_to(chat_id: &str, roots: &[FolderNode]) -> Option<Vec<String>> {
    for node in roots {
        if node.chats.iter().any(|c| c.id == chat_id) {
            return Some(vec![node.folder.id.clone()]);
        }
        if let Some(inner) = folder_path_to(chat_id, &node.children) {
            let mut path = vec![node.folder.id.clone()];
            path.extend(inner);
            return Some(path);
        }
    }
    None
}

/// `list` with the chats `chats.folder` returned for open folders that the
/// loaded page stops short of. Only plain filed chats are added: a pinned or
/// archived one beyond the page would otherwise appear in a section the
/// list has not reached yet.
pub fn with_folder_contents(
    list: &ChatList,
    contents: &HashMap<String, Vec<ChatSummary>>,
) -> ChatList {
    if contents.is_empty() {
        return list.clone();
    }
    let mut out = list.clone();
    let mut known: HashSet<String> = list.chats.iter().map(|c| c.id.clone()).collect();
    let mut folders: Vec<&String> = contents.keys().collect();
    folders.sort();
    for folder in folders {
        for chat in &contents[folder] {
            if !chat.archived
                && !chat.pinned
                && chat.folder_id.as_deref() == Some(folder.as_str())
                && known.insert(chat.id.clone())
            {
                out.chats.push(chat.clone());
            }
        }
    }
    out
}

/// A section heading.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Section {
    Pinned,
    /// A date section of the unfiled chats.
    Date(DateBucket),
    /// Search hits, replacing the list while a query is typed.
    Results,
    /// The archived chats, after the active ones (Show All Chats).
    Archived,
    /// Hermes's pinned sessions, atop its list.
    HermesPinned,
    /// A date section of Hermes's conversations, as the chats' are dated.
    HermesDate(DateBucket),
}

/// A date section's part of its key.
fn date_key(bucket: DateBucket) -> String {
    match bucket {
        DateBucket::Today => "today".into(),
        DateBucket::Yesterday => "yesterday".into(),
        DateBucket::Previous7Days => "previous7".into(),
        DateBucket::Previous30Days => "previous30".into(),
        DateBucket::Month { year, month } => format!("{year}-{month:02}"),
    }
}

impl Section {
    /// The name its open or closed state is kept under, per account. Each
    /// side keeps its own: closing Hermes's Today leaves the chats' open.
    pub fn key(&self) -> String {
        match self {
            Self::Pinned => "chats.pinned".into(),
            Self::Date(bucket) => format!("chats.date.{}", date_key(*bucket)),
            Self::Results => "chats.results".into(),
            Self::Archived => "chats.archived".into(),
            Self::HermesPinned => "hermes.pinned".into(),
            Self::HermesDate(bucket) => format!("hermes.date.{}", date_key(*bucket)),
        }
    }

    /// Whether the section can be closed from its header: every section of
    /// the list, as in Finder's and Mail's sidebars (not search results).
    pub fn collapsible(&self) -> bool {
        !matches!(self, Self::Results)
    }

    /// Whether its header shows the disclosure chevron only while hovered
    /// or closed: the date sections, which the phone draws without one.
    pub fn quiet_chevron(&self) -> bool {
        matches!(self, Self::Date(_) | Self::HermesDate(_))
    }
}

/// A section of the list that is not an area of its own: the models pinned
/// in the picker, and the folders, each a sibling of the chats as Open
/// WebUI's sidebar has them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ListGroup {
    Models,
    Folders,
}

impl ListGroup {
    /// The name its open or closed state is kept under. Folders keeps the
    /// key it had as a section of Chats, so a closed one stays closed.
    pub fn key(self) -> &'static str {
        match self {
            Self::Models => "models",
            Self::Folders => "chats.folders",
        }
    }

    /// Its element and AccessKit id.
    pub fn id(self) -> &'static str {
        match self {
            Self::Models => "models",
            Self::Folders => "folders",
        }
    }
}

/// Why the list shows a line of text instead of rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Hint {
    /// Nothing loaded yet.
    Loading,
    /// The list is empty and the first sync has finished (or there is no
    /// server to sync with).
    NoChats,
    /// The list is empty while the first sync is still filling it.
    Syncing,
    /// The search found nothing, and the index is complete.
    NoResults,
    /// The search index may still be missing chats.
    SearchIncomplete,
    /// The Hermes sessions could not be searched.
    HermesSearchFailed,
    /// Show Archived Chats, with none archived.
    NoArchived,
    /// The list or the search could not be had.
    Failed,
}

/// A destination row at the top of the sidebar's list: the destinations the
/// account may use, as Open WebUI's and Hermes Desktop's sidebars lead with
/// them (there is no New Chat row: compose is the round button at the
/// bottom and the header's). They scroll with the list.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TopRow {
    /// Every note: the notes list pane.
    Notes,
    /// One row for the workspace: the section last opened.
    Workspace,
    Calendar,
    ScheduledTasks,
    /// A terminal server's pane: the one last opened.
    Terminal,
    /// The account's channels, listed under it while it is open (it opens
    /// and closes as a folder does; there is no page of every channel).
    Channels,
    /// Hermes's Scheduled Agents and Hidden Chats, with Hermes alone (beside
    /// an account they lead Hermes's side of the list instead).
    HermesJobs,
    HermesHidden,
}

impl TopRow {
    /// The destinations, in the order the rows show them.
    pub const DESTINATIONS: [Self; 6] = [
        Self::Notes,
        Self::Workspace,
        Self::Calendar,
        Self::ScheduledTasks,
        Self::Terminal,
        Self::Channels,
    ];

    /// The area whose capability shows the row.
    pub fn area(self) -> Option<Area> {
        match self {
            Self::Notes => Some(Area::Notes),
            Self::Workspace => Some(Area::Workspace),
            Self::Calendar => Some(Area::Calendar),
            Self::ScheduledTasks => Some(Area::Automations),
            Self::Terminal => Some(Area::Terminal),
            Self::Channels => Some(Area::Channels),
            Self::HermesJobs | Self::HermesHidden => None,
        }
    }

    pub fn of_area(area: Area) -> Option<Self> {
        Self::DESTINATIONS
            .into_iter()
            .find(|row| row.area() == Some(area))
    }

    /// The row whose pane shows `item`, when a top row's does (a note the
    /// Notes section does not list is the Notes row's). A channel has its
    /// own row, under Channels.
    pub fn of_item(item: &AreaItem) -> Option<Self> {
        match item {
            AreaItem::AllNotes | AreaItem::Note(_) => Some(Self::Notes),
            AreaItem::Workspace(_) | AreaItem::WorkspaceSections => Some(Self::Workspace),
            AreaItem::Calendar => Some(Self::Calendar),
            AreaItem::Automations => Some(Self::ScheduledTasks),
            AreaItem::Terminal(_) | AreaItem::TerminalServers => Some(Self::Terminal),
            AreaItem::HermesJobs => Some(Self::HermesJobs),
            AreaItem::HermesHidden => Some(Self::HermesHidden),
            _ => None,
        }
    }

    /// Its element and AccessKit id.
    pub fn id(self) -> &'static str {
        match self {
            Self::Notes => "notes",
            Self::Workspace => "workspace",
            Self::Calendar => "calendar",
            Self::ScheduledTasks => "scheduled-tasks",
            Self::Terminal => "terminal",
            Self::Channels => "channels",
            Self::HermesJobs => "scheduled-agents",
            Self::HermesHidden => "hidden-chats",
        }
    }
}

/// The destination rows for the areas the account may use: with Hermes
/// alone, its Scheduled Agents (when the connection runs them) and Hidden
/// Chats, as Hermes Desktop's fixed rows; then each destination whose area
/// shows, Channels last.
pub fn top_rows(areas: &[Area], hermes_jobs: bool) -> Vec<TopRow> {
    let hermes_only = areas.contains(&Area::Hermes) && !areas.contains(&Area::Chats);
    let hermes = [
        (hermes_only && hermes_jobs).then_some(TopRow::HermesJobs),
        hermes_only.then_some(TopRow::HermesHidden),
    ];
    hermes
        .into_iter()
        .flatten()
        .chain(
            TopRow::DESTINATIONS
                .into_iter()
                .filter(|row| row.area().is_some_and(|a| areas.contains(&a))),
        )
        .collect()
}

/// A history the list can show: the account's chats (Open WebUI, LibreChat
/// or Direct) or Hermes's sessions. With both set up the list shows one at
/// a time, as the phone's sidebar does, and a switcher picks it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum History {
    Chats,
    Hermes,
}

impl History {
    /// Its stored name (the sections file's `history`).
    pub fn id(self) -> &'static str {
        match self {
            Self::Chats => "chats",
            Self::Hermes => "hermes",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        [Self::Chats, Self::Hermes]
            .into_iter()
            .find(|h| h.id() == id)
    }

    /// The other history.
    pub fn other(self) -> Self {
        match self {
            Self::Chats => Self::Hermes,
            Self::Hermes => Self::Chats,
        }
    }

    /// The history `selection` belongs to: what only one side's list holds
    /// a row for. A Hermes session (or its chat), bot, room, Scheduled
    /// Agents and Hidden Chats are Hermes's; a chat, a note's own page and a
    /// channel the account's. A new chat and the panes the shared top rows
    /// open (every note, the workspace, the calendar, scheduled tasks, a
    /// terminal) belong to neither: opening them leaves the list as it is.
    pub fn of_selection(selection: &Selection) -> Option<Self> {
        match selection {
            Selection::Chat(id) if crate::stores::areas::is_hermes_chat(id) => Some(Self::Hermes),
            Selection::Chat(_) => Some(Self::Chats),
            Selection::New { .. } => None,
            Selection::Area(item) => match item {
                AreaItem::Note(_) | AreaItem::Channel(_) => Some(Self::Chats),
                AreaItem::HermesSession(_)
                | AreaItem::HermesBot(_)
                | AreaItem::HermesRoom(_)
                | AreaItem::HermesJobs
                | AreaItem::HermesHidden => Some(Self::Hermes),
                AreaItem::AllNotes
                | AreaItem::Workspace(_)
                | AreaItem::WorkspaceSections
                | AreaItem::Terminal(_)
                | AreaItem::TerminalServers
                | AreaItem::Calendar
                | AreaItem::Automations => None,
            },
        }
    }
}

/// The unread count a channel's row shows: none while it notifies for
/// mentions only (Open WebUI's mute), whose row is dimmed instead.
pub fn channel_unread(channel: &ChannelSummary) -> i64 {
    if channel.muted { 0 } else { channel.unread }
}

/// What a Group Chat's row marks: unread (news, or a question for you), and
/// working (a bot answering).
pub fn room_marks(room: &HermesRoomDto) -> (bool, bool) {
    (room.unread || room.needs_you, room.working)
}

/// The histories `areas` holds, from the core's tab rule as the capabilities
/// carry it (`visibleSidebarTabIds`: Chats unless Hermes is the only
/// backend, Hermes while it is set up).
pub fn histories(areas: &[Area]) -> Vec<History> {
    let mut out = vec![];
    if areas.contains(&Area::Chats) {
        out.push(History::Chats);
    }
    if areas.contains(&Area::Hermes) {
        out.push(History::Hermes);
    }
    out
}

/// The history the list shows: none to choose with one or none; else the
/// one chosen last in this window (a switch, or the history of what was
/// opened), else the history of what is on screen, else the one this
/// account showed last, else the account's chats.
pub fn shown_history(
    histories: &[History],
    chosen: Option<History>,
    on_screen: Option<History>,
    remembered: Option<History>,
) -> Option<History> {
    if histories.len() < 2 {
        return None;
    }
    [chosen, on_screen, remembered]
        .into_iter()
        .flatten()
        .find(|h| histories.contains(h))
        .or(Some(History::Chats))
}

/// The areas the list holds while `shown` is the history it shows: the
/// account's side leaves Hermes out, Hermes's side is Hermes alone (shown
/// bare, as in a Hermes-only setup). With no switcher, `areas` as they are.
pub fn history_areas(areas: &[Area], shown: Option<History>) -> Vec<Area> {
    match shown {
        None => areas.to_vec(),
        Some(History::Chats) => areas
            .iter()
            .copied()
            .filter(|a| *a != Area::Hermes)
            .collect(),
        Some(History::Hermes) => vec![Area::Hermes],
    }
}

/// The areas the scrolling list holds as sections: those no destination
/// row stands for, and Notes while a note is pinned (its section lists
/// pinned notes only, as Open WebUI's does; every note is the Notes row's).
/// Channels' rows list under its destination row.
pub fn list_areas(areas: &[Area], notes: Option<&[NoteSummary]>) -> Vec<Area> {
    let pinned = notes.is_some_and(|n| n.iter().any(|n| n.pinned));
    areas
        .iter()
        .copied()
        .filter(|area| match area {
            Area::Notes => pinned,
            // Under the Channels row, not a section of their own.
            Area::Workspace
            | Area::Calendar
            | Area::Automations
            | Area::Terminal
            | Area::Channels => false,
            Area::Chats | Area::Hermes => true,
        })
        .collect()
}

/// The section the Workspace row opens: the one last opened while the
/// account may still manage it, else the first it may.
pub fn workspace_target(
    remembered: Option<WorkspaceSection>,
    allowed: &[WorkspaceSection],
) -> Option<WorkspaceSection> {
    remembered
        .filter(|s| allowed.contains(s))
        .or_else(|| allowed.first().copied())
}

/// The terminal server the Terminal row opens: the one last opened while
/// it is listed, else the first. A server that needs a saved chat is the
/// composer's only: the page opens a terminal outside any chat.
pub fn terminal_target(
    terminals: Option<&[TerminalServerDto]>,
    remembered: Option<&str>,
) -> Option<String> {
    let page: Vec<&TerminalServerDto> = terminals
        .into_iter()
        .flatten()
        .filter(|t| !t.requires_saved_chat)
        .collect();
    remembered
        .and_then(|id| page.iter().find(|t| t.id == id))
        .or_else(|| page.first())
        .map(|t| t.id.clone())
}

/// What the Terminal row can do now, as the old Terminal section showed
/// it: open a server, or say the list is being read, could not be read,
/// or holds no server the page can open.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TerminalRow {
    Opens(String),
    Reading,
    /// The list could not be read (and none is held): Try Again.
    Failed,
    /// Listed, but every server needs a saved chat (the composer's only),
    /// or there are none: the old section's empty line.
    NoneToOpen,
}

/// [`TerminalRow`] for the servers listed (`None`: not read yet),
/// whether the last read failed, and the server opened last.
pub fn terminal_row(
    terminals: Option<&[TerminalServerDto]>,
    failed: bool,
    remembered: Option<&str>,
) -> TerminalRow {
    // A server the list holds opens, whatever the last read did; with none
    // to open, a failed read says so (and Try Again asks again), even over
    // a list kept from before.
    match terminal_target(terminals, remembered) {
        Some(id) => TerminalRow::Opens(id),
        None if failed => TerminalRow::Failed,
        None if terminals.is_some() => TerminalRow::NoneToOpen,
        None => TerminalRow::Reading,
    }
}

/// How many items a long area lists before its Show All row, as Finder's
/// and Mail's sidebars keep a long section short.
pub const AREA_FIRST: usize = 5;

/// A row of an area other than Chats.
#[derive(Clone, Debug, PartialEq)]
pub struct AreaRow {
    pub item: AreaItem,
    /// Its name as the list has it; empty for an untitled one (the view
    /// names the rows that have no name of their own: the workspace
    /// sections, Calendar, Scheduled Tasks).
    pub title: String,
    pub updated_at_ms: Option<i64>,
    /// Unread messages (a channel).
    pub unread: i64,
    pub pinned: bool,
    /// A Hermes session's row: the session (its commands, its running
    /// reply), drawn as a chat's row is.
    pub session: Option<HermesSessionDto>,
    /// Its own glyph, where its kind says more than its area's (a direct
    /// message, a group, a private channel).
    pub icon: Option<conduit_components::assets::IconName>,
    /// Drawn quieter: a channel set to notify for mentions only (as Open
    /// WebUI's sidebar dims it), which shows no unread count either.
    pub dimmed: bool,
    /// A bot's row: the bot (its face; a click opens its Bot Chat).
    pub bot: Option<Box<HermesBotDto>>,
    /// A Group Chat's row: the room (its faces, its news, its work).
    pub room: Option<Box<HermesRoomDto>>,
}

impl AreaRow {
    fn of(item: AreaItem) -> Self {
        Self {
            item,
            title: String::new(),
            updated_at_ms: None,
            unread: 0,
            pinned: false,
            session: None,
            icon: None,
            dimmed: false,
            bot: None,
            room: None,
        }
    }
}

/// Why an area shows a line of text instead of rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AreaHint {
    Loading,
    Empty,
    /// Its list could not be read: Try Again.
    Failed,
    /// Hermes's archived sessions could not be read (its conversations
    /// still show): Try Again.
    ArchivedFailed,
}

/// What the areas other than Chats list (`None`: not listed yet).
#[derive(Clone, Copy, Debug, Default)]
pub struct AreaLists<'a> {
    pub notes: Option<&'a [NoteSummary]>,
    pub channels: Option<&'a [ChannelSummary]>,
    pub hermes: Option<&'a HermesSessions>,
    /// The Hermes connection in use, by name, and how many are saved: the
    /// section's switcher row.
    pub hermes_connection: Option<(&'a str, usize)>,
    /// The connection runs scheduled agents: their row.
    pub hermes_jobs: bool,
    /// The areas whose list could not be read.
    pub failed: &'a [Area],
    /// Hermes's Bot Mode bots (none: no Bots group).
    pub bots: &'a [HermesBotDto],
    /// Hermes's Group Chats (`None`, or not available: no Rooms group).
    pub rooms: Option<&'a HermesRooms>,
    /// The closed sections, by key (none: every section open).
    pub collapsed: Option<&'a BTreeSet<String>>,
    /// Show Archived is ticked in Hermes's filter menu.
    pub hermes_archived: bool,
    /// Hermes is beside an account: the connection row, Scheduled Agents
    /// and Hidden Chats lead its list (with Hermes alone the footer's row
    /// is the switcher and the two are top rows).
    pub hermes_links: bool,
}

impl AreaLists<'_> {
    fn closed(&self, key: &str) -> bool {
        self.collapsed.is_some_and(|c| c.contains(key))
    }
}

/// A section of Hermes's list with its own heading, as Hermes Desktop's
/// Sessions and the phone's Hermes tab head them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum HermesGroup {
    Bots,
    Rooms,
    /// The sessions under their dates; its heading carries the list's
    /// filter menu.
    Conversations,
    /// The archived sessions, while Show Archived is ticked.
    Archived,
}

impl HermesGroup {
    /// The name its open or closed state is kept under.
    pub fn key(self) -> &'static str {
        match self {
            Self::Bots => "hermes.bots",
            Self::Rooms => "hermes.rooms",
            Self::Conversations => "hermes.conversations",
            Self::Archived => "hermes.archived",
        }
    }

    /// Whether its heading shows how many rows it holds: not the
    /// conversations', which are only the gateway's first page.
    pub fn counted(self) -> bool {
        self != Self::Conversations
    }
}

/// One row of the virtualized sidebar.
#[derive(Clone, Debug, PartialEq)]
pub enum SidebarItem {
    /// A destination row, at the list's top. `expanded` for one that
    /// opens and closes (Channels, its channels listed under it).
    Top {
        row: TopRow,
        expanded: Option<bool>,
    },
    /// An area's heading, while the sidebar shows more than one area.
    AreaHeader {
        area: Area,
        expanded: bool,
    },
    /// The Models or Folders heading, a sibling of the areas' headings.
    GroupHeader {
        group: ListGroup,
        expanded: bool,
    },
    /// A model pinned in the picker: it starts a new chat with it.
    Model(ModelSummary),
    /// The rule between a section's groups (Channels' channels, group
    /// conversations and direct messages), as Open WebUI draws it.
    Hairline,
    /// An item of an area other than Chats.
    AreaRow(AreaRow),
    /// After an area's first [`AREA_FIRST`] items: Show All, or Show Less
    /// once they all show (`all`).
    ShowAll {
        area: Area,
        all: bool,
    },
    AreaHint {
        area: Area,
        hint: AreaHint,
    },
    /// How many scheduled agents' runs Hermes's lists leave out while Show
    /// Scheduled Runs is off, with Show: in place of "no conversations"
    /// when they are all there would be (the phone's row).
    HermesScheduledHidden {
        count: usize,
    },
    /// A heading of Hermes's list: Conversations (New Chat and the filter
    /// menu), Archived, Bots, Rooms (with New Room when a room can be
    /// made).
    HermesGroup {
        group: HermesGroup,
        count: usize,
        expanded: bool,
        can_create: bool,
    },
    /// The Hermes connection in use, atop its section (the phone's
    /// switcher tile): with more than one saved, it switches.
    HermesConnection {
        name: String,
        count: usize,
    },
    /// A section's heading, and whether it is open as the sections store
    /// has it (`None` for one that never closes: search results; and
    /// Hermes's, which its own rows track).
    Header(Section, Option<bool>),
    Folder {
        folder: FolderSummary,
        depth: usize,
        expanded: bool,
        count: usize,
    },
    Chat {
        chat: ChatSummary,
        depth: usize,
    },
    LoadMore,
    /// The next page of archived chats, while they show.
    LoadMoreArchived,
    SearchHit(ChatSearchHit),
    Hint(Hint),
    /// A folder being made: its name field, in `parent` (`None`: the top
    /// level) until Return makes it.
    NewFolder {
        parent: Option<String>,
        depth: usize,
    },
}

/// The folder rows (`rows`, [`folder_rows`]) with the new-folder row in
/// its place: first in its parent's folder (which `rows` shows open), or
/// first of all at the top level. `None` when the parent is not listed
/// open.
pub fn with_new_folder(
    mut rows: Vec<SidebarItem>,
    parent: Option<&str>,
) -> Option<Vec<SidebarItem>> {
    let (at, draft) = match parent {
        Some(id) => {
            let (ix, depth) = rows.iter().enumerate().find_map(|(ix, r)| match r {
                SidebarItem::Folder {
                    folder,
                    depth,
                    expanded: true,
                    ..
                } if folder.id == id => Some((ix, *depth)),
                _ => None,
            })?;
            (
                ix + 1,
                SidebarItem::NewFolder {
                    parent: Some(id.to_string()),
                    depth: depth + 1,
                },
            )
        }
        None => (
            0,
            SidebarItem::NewFolder {
                parent: None,
                depth: 0,
            },
        ),
    };
    rows.insert(at, draft);
    Some(rows)
}

/// The Chats rows beside a folder being named ([`with_new_folder`]): an
/// empty list's "No conversations yet" goes, as the new folder is a row.
/// Chats, and a list still loading, syncing or failed, stay.
pub fn beside_new_folder(chats: Vec<SidebarItem>) -> Vec<SidebarItem> {
    if matches!(chats[..], [SidebarItem::Hint(Hint::NoChats)]) {
        vec![]
    } else {
        chats
    }
}

impl SidebarItem {
    /// The chat a row stands for, if it is one.
    pub fn chat_id(&self) -> Option<&str> {
        match self {
            Self::Chat { chat, .. } => Some(&chat.id),
            Self::SearchHit(hit) => Some(&hit.chat_id),
            _ => None,
        }
    }

    /// The area item a row stands for, if it is one.
    pub fn area_item(&self) -> Option<&AreaItem> {
        match self {
            Self::AreaRow(row) => Some(&row.item),
            _ => None,
        }
    }
}

/// An area's list as rows: its first [`AREA_FIRST`] items and a Show All
/// row when there are more (all of them, and Show Less, with `all`); a
/// hint while it loads or holds nothing. Hermes's is its own list
/// ([`hermes_rows`]), dated from `now` in its zone. Chats are not here:
/// their rows are [`flatten`]'s.
pub fn area_rows<Tz: TimeZone>(
    area: Area,
    lists: &AreaLists,
    all: bool,
    now: &DateTime<Tz>,
) -> Vec<SidebarItem> {
    let missing = |area: Area| {
        if lists.failed.contains(&area) {
            AreaHint::Failed
        } else {
            AreaHint::Loading
        }
    };
    fn listed<T>(
        area: Area,
        items: Option<&[T]>,
        all: bool,
        missing: AreaHint,
        row: impl Fn(&T) -> AreaRow,
    ) -> Vec<SidebarItem> {
        let Some(items) = items else {
            return vec![SidebarItem::AreaHint {
                area,
                hint: missing,
            }];
        };
        if items.is_empty() {
            return vec![SidebarItem::AreaHint {
                area,
                hint: AreaHint::Empty,
            }];
        }
        let shown = if all {
            items.len()
        } else {
            items.len().min(AREA_FIRST)
        };
        let mut out: Vec<SidebarItem> = items[..shown]
            .iter()
            .map(|i| SidebarItem::AreaRow(row(i)))
            .collect();
        if items.len() > AREA_FIRST {
            out.push(SidebarItem::ShowAll { area, all });
        }
        out
    }
    let session = |s: &HermesSessionDto| AreaRow {
        title: s.title.clone(),
        updated_at_ms: s.updated_at_ms,
        pinned: s.pinned,
        session: Some(s.clone()),
        ..AreaRow::of(AreaItem::HermesSession(s.id.clone()))
    };
    match area {
        Area::Chats => vec![],
        // The pinned notes, as Open WebUI's Notes section: every note is
        // the Notes row's (the list pane).
        Area::Notes => {
            let pinned: Option<Vec<&NoteSummary>> =
                lists.notes.map(|n| n.iter().filter(|n| n.pinned).collect());
            listed(area, pinned.as_deref(), all, missing(area), |n| AreaRow {
                title: n.title.clone(),
                updated_at_ms: Some(n.updated_at_ms),
                pinned: true,
                ..AreaRow::of(AreaItem::Note(n.id.clone()))
            })
        }
        // Every channel, as Open WebUI lists them: channels, then group
        // conversations, then direct messages, a hairline between.
        Area::Channels => {
            let hint = match lists.channels {
                None => Some(missing(area)),
                Some([]) => Some(AreaHint::Empty),
                Some(_) => None,
            };
            if let Some(hint) = hint {
                return vec![SidebarItem::AreaHint { area, hint }];
            }
            let channels = lists.channels.unwrap_or_default();
            let group = |c: &ChannelSummary| match c.kind {
                ChannelKind::Group => 1,
                ChannelKind::Dm => 2,
                _ => 0,
            };
            let mut out = vec![];
            for g in 0..3 {
                let rows: Vec<SidebarItem> = channels
                    .iter()
                    .filter(|c| group(c) == g)
                    .map(|c| {
                        SidebarItem::AreaRow(AreaRow {
                            // A direct message is titled by the people in it.
                            title: if c.title.trim().is_empty() {
                                c.name.clone()
                            } else {
                                c.title.clone()
                            },
                            unread: channel_unread(c),
                            icon: Some(crate::views::channels::channel_icon(c)),
                            dimmed: c.muted,
                            ..AreaRow::of(AreaItem::Channel(c.id.clone()))
                        })
                    })
                    .collect();
                if rows.is_empty() {
                    continue;
                }
                if !out.is_empty() {
                    out.push(SidebarItem::Hairline);
                }
                out.extend(rows);
            }
            out
        }
        Area::Hermes => hermes_rows(lists, missing(area), session, now),
        // Top rows, not sections of the list ([`list_areas`]).
        Area::Workspace | Area::Calendar | Area::Automations | Area::Terminal => vec![],
    }
}

/// Hermes's list, shaped as Hermes Desktop's sidebar: beside an account,
/// the connection in use (its switcher), Scheduled Agents and Hidden Chats
/// (with Hermes alone the footer's row is the switcher and the two are top
/// rows);
/// Pinned; Conversations (the filter menu on its heading),
/// every session under the dates the chats use; Archived, while Show
/// Archived is ticked; then Bots and Rooms. Each heading closes, its rows
/// left out. A session pinned shows once, under Pinned. `missing` is the
/// conversations' hint while their list is not held.
fn hermes_rows<Tz: TimeZone>(
    lists: &AreaLists,
    missing: AreaHint,
    session: impl Fn(&HermesSessionDto) -> AreaRow,
    now: &DateTime<Tz>,
) -> Vec<SidebarItem> {
    let area = Area::Hermes;
    // With Hermes alone the footer's row is the connection switcher.
    let mut out: Vec<SidebarItem> = lists
        .hermes_connection
        .filter(|_| lists.hermes_links)
        .map(|(name, count)| SidebarItem::HermesConnection {
            name: name.to_string(),
            count,
        })
        .into_iter()
        .collect();
    if lists.hermes_links {
        if lists.hermes_jobs {
            out.push(SidebarItem::AreaRow(AreaRow::of(AreaItem::HermesJobs)));
        }
        // The only way to the sessions hidden from every list, as Photos
        // keeps its Hidden album in the sidebar.
        out.push(SidebarItem::AreaRow(AreaRow::of(AreaItem::HermesHidden)));
    }
    let pinned: Vec<&HermesSessionDto> = lists
        .hermes
        .map(|h| h.sessions.iter().filter(|s| s.pinned).collect())
        .unwrap_or_default();
    if !pinned.is_empty() {
        out.push(SidebarItem::Header(Section::HermesPinned, None));
        if !lists.closed(&Section::HermesPinned.key()) {
            out.extend(pinned.iter().map(|s| SidebarItem::AreaRow(session(s))));
        }
    }
    let open = !lists.closed(HermesGroup::Conversations.key());
    out.push(SidebarItem::HermesGroup {
        group: HermesGroup::Conversations,
        count: 0,
        expanded: open,
        can_create: true,
    });
    if open {
        match lists.hermes {
            None => out.push(SidebarItem::AreaHint {
                area,
                hint: missing,
            }),
            Some(hermes) => {
                let recent: Vec<&HermesSessionDto> =
                    hermes.sessions.iter().filter(|s| !s.pinned).collect();
                let hidden_runs = hermes.hidden_scheduled_runs.max(0) as usize;
                if !recent.is_empty() {
                    for (bucket, sessions) in hermes_dated(&recent, now) {
                        let section = Section::HermesDate(bucket);
                        let shown = !lists.closed(&section.key());
                        out.push(SidebarItem::Header(section, None));
                        if shown {
                            out.extend(sessions.iter().map(|s| SidebarItem::AreaRow(session(s))));
                        }
                    }
                } else if hidden_runs > 0 {
                    // Only runs left out: the row says so, rather than "no
                    // conversations".
                    out.push(SidebarItem::HermesScheduledHidden { count: hidden_runs });
                } else if pinned.is_empty() {
                    out.push(SidebarItem::AreaHint {
                        area,
                        hint: AreaHint::Empty,
                    });
                }
            }
        }
    }
    if let Some(hermes) = lists.hermes.filter(|_| lists.hermes_archived) {
        let archived = &hermes.archived;
        // Ticked with nothing archived: no section. A read that failed says
        // so, with Try Again, as a failed area does, under the archived
        // sessions the daemon still knows.
        if hermes.archived_failed || !archived.is_empty() {
            let open = !lists.closed(HermesGroup::Archived.key());
            out.push(SidebarItem::HermesGroup {
                group: HermesGroup::Archived,
                count: archived.len(),
                expanded: open,
                can_create: false,
            });
            if open {
                out.extend(archived.iter().map(|s| SidebarItem::AreaRow(session(s))));
                if hermes.archived_failed {
                    out.push(SidebarItem::AreaHint {
                        area,
                        hint: AreaHint::ArchivedFailed,
                    });
                }
            }
        }
    }
    out.extend(hermes_groups(lists));
    out
}

/// `sessions` (newest first) under the dates the chats use
/// ([`bucket_for`]), newest section first. A session with no time takes the
/// section of the one before it (the first, Today): the gateway's order
/// stands, and no date is made up for it.
pub fn hermes_dated<'a, Tz: TimeZone>(
    sessions: &[&'a HermesSessionDto],
    now: &DateTime<Tz>,
) -> Vec<(DateBucket, Vec<&'a HermesSessionDto>)> {
    let mut out: Vec<(DateBucket, Vec<&HermesSessionDto>)> = vec![];
    let mut last = DateBucket::Today;
    for &s in sessions {
        let bucket = s.updated_at_ms.map_or(last, |ms| bucket_for(ms, now));
        last = bucket;
        match out.iter_mut().find(|(b, _)| *b == bucket) {
            Some((_, list)) => list.push(s),
            None => out.push((bucket, vec![s])),
        }
    }
    out.sort_by_key(|(b, _)| b.order());
    out
}

/// Hermes's Bots and Rooms groups: each under its heading (with its
/// count), its rows while it is open. Bots only on a gateway with Bot Mode;
/// Rooms where Hermes hosts Group Chats and there are rooms or one can be
/// made (its heading then carries New Room).
fn hermes_groups(lists: &AreaLists) -> Vec<SidebarItem> {
    let mut out = vec![];
    let bots_open = !lists.closed(HermesGroup::Bots.key());
    let rooms_open = !lists.closed(HermesGroup::Rooms.key());
    if !lists.bots.is_empty() {
        out.push(SidebarItem::HermesGroup {
            group: HermesGroup::Bots,
            count: lists.bots.len(),
            expanded: bots_open,
            can_create: false,
        });
        if bots_open {
            out.extend(lists.bots.iter().map(|bot| {
                SidebarItem::AreaRow(AreaRow {
                    title: bot.title.clone(),
                    updated_at_ms: bot.last_active_ms,
                    bot: Some(Box::new(bot.clone())),
                    ..AreaRow::of(AreaItem::HermesBot(bot.name.clone()))
                })
            }));
        }
    }
    if let Some(rooms) = lists.rooms.filter(|r| r.available) {
        out.push(SidebarItem::HermesGroup {
            group: HermesGroup::Rooms,
            count: rooms.rooms.len(),
            expanded: rooms_open,
            can_create: rooms.can_create,
        });
        if rooms_open {
            out.extend(rooms.rooms.iter().map(|room| {
                SidebarItem::AreaRow(AreaRow {
                    title: room.name.clone(),
                    updated_at_ms: room.updated_at_ms,
                    room: Some(Box::new(room.clone())),
                    ..AreaRow::of(AreaItem::HermesRoom(room.id.clone()))
                })
            }));
        }
    }
    out
}

/// What the Chats area's side of the list holds, apart: the pinned models,
/// the folder tree, and the chats (Pinned, the dates, Load More,
/// Archived; or a search's hits, or a hint).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ChatParts {
    pub models: Vec<SidebarItem>,
    pub folders: Vec<SidebarItem>,
    pub chats: Vec<SidebarItem>,
}

/// A section of the list, an area or a [`ListGroup`], or the pinned chats
/// (under their own Pinned heading).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Part {
    Group(ListGroup),
    Area(Area),
    Pinned,
}

/// The sidebar's rows: Models, Notes, the pinned chats, Folders, the chats
/// by date, then Hermes; with more than one section, each under its
/// heading, a closed one's rows left out (as Finder's sidebar closes a
/// section); with one, its rows alone (Hermes alone its sessions). The
/// chats' own headings (Pinned, the dates, Archived) carry the Chats menu,
/// so the Chats heading shows only while they have none (an empty list,
/// archived chats shown alone): the menu is always reachable. A section
/// with nothing to list (no pinned model, no folder) is left out.
/// `collapsed` answers by key.
pub fn compose(
    areas: &[Area],
    parts: ChatParts,
    mut rows_of: impl FnMut(Area) -> Vec<SidebarItem>,
    collapsed: impl Fn(&str) -> bool,
) -> Vec<SidebarItem> {
    let ChatParts {
        models,
        folders,
        chats,
    } = parts;
    let has = |a: Area| areas.contains(&a);
    let with_chats = has(Area::Chats);
    // The pinned chats lead the chats' rows: they go above the folders.
    let pinned_len = match chats.first() {
        Some(SidebarItem::Header(Section::Pinned, _)) => {
            1 + chats[1..]
                .iter()
                .take_while(|r| matches!(r, SidebarItem::Chat { .. }))
                .count()
        }
        _ => 0,
    };
    let mut chats = chats;
    let rest = chats.split_off(pinned_len);
    let pinned = chats;
    let headed = |rows: &[SidebarItem]| {
        rows.iter().any(|r| {
            matches!(
                r,
                SidebarItem::Header(Section::Pinned | Section::Date(_) | Section::Archived, _)
            )
        })
    };
    let chats_heading = with_chats && !headed(&pinned) && !headed(&rest);
    let mut order = vec![];
    if with_chats && !models.is_empty() {
        order.push(Part::Group(ListGroup::Models));
    }
    if has(Area::Notes) {
        order.push(Part::Area(Area::Notes));
    }
    if with_chats && !pinned.is_empty() {
        order.push(Part::Pinned);
    }
    if with_chats && !folders.is_empty() {
        order.push(Part::Group(ListGroup::Folders));
    }
    if with_chats && (chats_heading || !rest.is_empty()) {
        order.push(Part::Area(Area::Chats));
    }
    if has(Area::Hermes) {
        order.push(Part::Area(Area::Hermes));
    }
    let (mut models, mut folders, mut pinned, mut rest) =
        (Some(models), Some(folders), Some(pinned), Some(rest));
    let mut rows = |part: Part| match part {
        Part::Group(ListGroup::Models) => models.take().unwrap_or_default(),
        Part::Group(ListGroup::Folders) => folders.take().unwrap_or_default(),
        Part::Pinned => pinned.take().unwrap_or_default(),
        Part::Area(Area::Chats) => rest.take().unwrap_or_default(),
        Part::Area(area) => rows_of(area),
    };
    // A lone section shows bare, but the Chats heading stays while it is
    // the menu's only place.
    if let [only] = order.as_slice()
        && !(*only == Part::Area(Area::Chats) && chats_heading)
    {
        return rows(*only);
    }
    let mut out = vec![];
    for &part in &order {
        let heading = match part {
            Part::Group(group) => Some(SidebarItem::GroupHeader {
                group,
                expanded: !collapsed(group.key()),
            }),
            // Its own heading (Pinned) is in its rows.
            Part::Pinned => None,
            Part::Area(Area::Chats) if !chats_heading => None,
            Part::Area(area) => Some(SidebarItem::AreaHeader {
                area,
                expanded: !collapsed(area.id()),
            }),
        };
        let expanded = match &heading {
            Some(SidebarItem::GroupHeader { expanded, .. })
            | Some(SidebarItem::AreaHeader { expanded, .. }) => *expanded,
            _ => true,
        };
        out.extend(heading);
        if expanded {
            out.extend(rows(part));
        }
    }
    out
}

/// Where each row sits in the folder tree, for its guide lines (R1's
/// `tree_guides`): `None` for a row outside it or at its top level. One
/// pass from the end: a row is its parent's last child when no sibling
/// follows before the tree climbs above it, and an ancestor's guide carries
/// on past a row while that ancestor has a sibling still to come.
pub fn tree_places(rows: &[SidebarItem]) -> Vec<Option<TreePlace>> {
    let depth_of = |item: &SidebarItem| match item {
        SidebarItem::Folder { depth, .. }
        | SidebarItem::Chat { depth, .. }
        | SidebarItem::NewFolder { depth, .. } => Some(*depth),
        _ => None,
    };
    let mut out = vec![None; rows.len()];
    // `seen[k]`: a row at depth k comes later, before any shallower one.
    let mut seen: Vec<bool> = vec![];
    for (ix, item) in rows.iter().enumerate().rev() {
        let Some(d) = depth_of(item) else {
            seen.clear();
            continue;
        };
        if seen.len() <= d {
            seen.resize(d + 1, false);
        }
        if d > 0 {
            out[ix] = Some(TreePlace {
                carries: (1..d).map(|k| seen[k]).collect(),
                last: !seen[d],
            });
        }
        seen[d] = true;
        seen.truncate(d + 1);
    }
    out
}

/// The pinned models' rows, in the picker's order.
pub fn model_rows(models: &[ModelSummary]) -> Vec<SidebarItem> {
    models.iter().cloned().map(SidebarItem::Model).collect()
}

/// The folder tree's rows, folders opened as `expanded` says. Within an
/// open folder its subfolders come first, then its chats.
pub fn folder_rows(sections: &SidebarSections, expanded: &BTreeSet<String>) -> Vec<SidebarItem> {
    fn walk(
        nodes: &[FolderNode],
        depth: usize,
        expanded: &BTreeSet<String>,
        out: &mut Vec<SidebarItem>,
    ) {
        for node in nodes {
            let open = expanded.contains(&node.folder.id);
            out.push(SidebarItem::Folder {
                folder: node.folder.clone(),
                depth,
                expanded: open,
                count: node.total_chats(),
            });
            if open {
                walk(&node.children, depth + 1, expanded, out);
                out.extend(node.chats.iter().map(|c| SidebarItem::Chat {
                    chat: c.clone(),
                    depth: depth + 1,
                }));
            }
        }
    }
    let mut out = vec![];
    walk(&sections.folders, 0, expanded, &mut out);
    out
}

/// The Chats section's rows for `sections`, as its menu's choice `shown`
/// says: the active chats (Pinned, the dates, Load More), the archived
/// ones (Load More while more remain), or both, the archived under a
/// heading of their own (the folders are [`folder_rows`]'). Open WebUI
/// lists All by date in one list; here each part pages on its own, so an
/// archived chat would land in the wrong place until both were read.
pub fn flatten(sections: &SidebarSections, list: &ChatList, shown: ChatsShown) -> Vec<SidebarItem> {
    let mut out = vec![];
    if shown != ChatsShown::Archived {
        active_rows(sections, list, &mut out);
    }
    if !shown.archived() {
        return out;
    }
    let chats = sections.archived.iter().map(|c| SidebarItem::Chat {
        chat: c.clone(),
        depth: 0,
    });
    let more = list.archived_visible && more_archived(list);
    match shown {
        // None read yet, or none at all.
        _ if !list.archived_visible && shown == ChatsShown::Archived => {
            out.push(SidebarItem::Hint(Hint::Loading))
        }
        _ if sections.archived.is_empty() && !more => {
            if shown == ChatsShown::Archived {
                out.push(SidebarItem::Hint(Hint::NoArchived));
            }
        }
        ChatsShown::All => {
            out.push(SidebarItem::Header(Section::Archived, None));
            out.extend(chats);
        }
        _ => out.extend(chats),
    }
    if more {
        out.push(SidebarItem::LoadMoreArchived);
    }
    out
}

/// The active chats' rows: Pinned, the dates, Load More.
fn active_rows(sections: &SidebarSections, list: &ChatList, out: &mut Vec<SidebarItem>) {
    if !sections.pinned.is_empty() {
        out.push(SidebarItem::Header(Section::Pinned, None));
        out.extend(sections.pinned.iter().map(|c| SidebarItem::Chat {
            chat: c.clone(),
            depth: 0,
        }));
    }
    for (bucket, chats) in &sections.recent {
        out.push(SidebarItem::Header(Section::Date(*bucket), None));
        out.extend(chats.iter().map(|chat| SidebarItem::Chat {
            chat: chat.clone(),
            depth: 0,
        }));
    }
    if list.has_more {
        out.push(SidebarItem::LoadMore);
    }
}

/// Whether archived chats remain beyond those `list` holds: its count
/// leaves out pinned ones, which are listed whatever the page.
pub fn more_archived(list: &ChatList) -> bool {
    let listed = list
        .chats
        .iter()
        .filter(|c| c.archived && !c.pinned)
        .count();
    list.archived_count > listed as i64
}

/// `rows` without the rows of the sections `collapsed` says are closed: a
/// closed section keeps its header, as the phone's Pinned and Folders do.
/// Each section's heading carries whether it is open, from `collapsed`
/// (the sections store), so nothing reads it from the rows after it.
pub fn collapse(rows: Vec<SidebarItem>, collapsed: impl Fn(&Section) -> bool) -> Vec<SidebarItem> {
    let mut hidden = false;
    rows.into_iter()
        .map(|item| match item {
            SidebarItem::Header(section, _) if section.collapsible() => {
                SidebarItem::Header(section, Some(!collapsed(&section)))
            }
            item => item,
        })
        .filter(|item| match item {
            SidebarItem::Header(_, open) => {
                hidden = *open == Some(false);
                true
            }
            // The dated list's paging belongs to no section; the archived
            // chats' is under their heading.
            SidebarItem::LoadMore => {
                hidden = false;
                true
            }
            _ => !hidden,
        })
        .collect()
}

/// The section (Pinned, or a dated one) whose heading chat `chat_id`'s row
/// comes under in `rows`, the chats as built, before closed sections are
/// left out. `None` for a chat with no row there, or one under no heading
/// (an archived one).
pub fn section_of(rows: &[SidebarItem], chat_id: &str) -> Option<Section> {
    let mut section = None;
    for item in rows {
        match item {
            SidebarItem::Header(s, _) => section = Some(*s),
            SidebarItem::LoadMore => section = None,
            SidebarItem::Chat { chat, .. } if chat.id == chat_id => return section,
            _ => {}
        }
    }
    None
}

/// How a row dates its chat after the title, as the phone (and Mail) dates
/// a message: the time for today, "Yesterday", the weekday within the last
/// week, else the date.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stamp {
    /// Today, or a little ahead of now (clock skew).
    Time,
    Yesterday,
    /// Two to six days ago; from seven the name would repeat today's.
    Weekday(Weekday),
    Date,
}

/// The stamp a row shows for `ms`, counted in calendar days in `now`'s time
/// zone.
pub fn stamp_for<Tz: TimeZone>(ms: i64, now: &DateTime<Tz>) -> Stamp {
    let day = day_of(ms, now);
    match (now.date_naive() - day).num_days() {
        ..=0 => Stamp::Time,
        1 => Stamp::Yesterday,
        2..=6 => Stamp::Weekday(day.weekday()),
        _ => Stamp::Date,
    }
}

/// `snippet` with the search index's match markers (U+2068 … U+2069)
/// removed, and the byte ranges they enclosed.
pub fn parse_snippet(snippet: &str) -> (String, Vec<std::ops::Range<usize>>) {
    let mut text = String::with_capacity(snippet.len());
    let mut ranges = vec![];
    let mut start = None;
    for ch in snippet.chars() {
        match ch {
            '\u{2068}' => start = Some(text.len()),
            '\u{2069}' => {
                if let Some(s) = start.take()
                    && s < text.len()
                {
                    ranges.push(s..text.len());
                }
            }
            c => text.push(c),
        }
    }
    (text, ranges)
}

#[cfg(test)]
mod tests {
    use chrono::{Duration, Utc};

    use super::*;

    fn at(y: i32, m: u32, d: u32, h: u32, min: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(y, m, d, h, min, 0).unwrap()
    }

    fn now() -> DateTime<Utc> {
        at(2026, 9, 22, 14, 0)
    }

    fn chat(id: &str) -> ChatSummary {
        ChatSummary {
            unread: false,
            on_device: false,
            answering: false,
            awaiting_approval: false,
            read_only: false,
            id: id.into(),
            title: id.into(),
            updated_at_ms: now().timestamp_millis(),
            pinned: false,
            archived: false,
            folder_id: None,
            model: None,
            tags: vec![],
            shared: false,
            menu: Default::default(),
        }
    }

    fn dated(id: &str, when: DateTime<Utc>) -> ChatSummary {
        ChatSummary {
            updated_at_ms: when.timestamp_millis(),
            ..chat(id)
        }
    }

    fn filed(id: &str, folder: &str) -> ChatSummary {
        ChatSummary {
            folder_id: Some(folder.into()),
            ..chat(id)
        }
    }

    fn folder(id: &str, name: &str, parent: Option<&str>) -> FolderSummary {
        FolderSummary {
            id: id.into(),
            name: name.into(),
            parent_id: parent.map(Into::into),
            expanded: false,
            shared: false,
            owner_name: None,
            can_write: true,
            icon: None,
        }
    }

    fn list(chats: Vec<ChatSummary>, folders: Vec<FolderSummary>) -> ChatList {
        ChatList {
            chats,
            has_more: false,
            archived_count: 0,
            archived_visible: false,
            mark_all_read: false,
            folders,
            folders_enabled: true,
        }
    }

    // bucketFor

    #[test]
    fn buckets_count_calendar_days_not_elapsed_hours() {
        // Twenty minutes ago, but before midnight: yesterday to anyone
        // reading the heading.
        let just_after_midnight = at(2026, 9, 22, 0, 10);
        assert_eq!(
            bucket_for(
                at(2026, 9, 21, 23, 50).timestamp_millis(),
                &just_after_midnight
            ),
            DateBucket::Yesterday
        );
    }

    #[test]
    fn buckets_place_each_range() {
        let n = now();
        assert_eq!(bucket_for(n.timestamp_millis(), &n), DateBucket::Today);
        assert_eq!(
            bucket_for(at(2026, 9, 18, 0, 0).timestamp_millis(), &n),
            DateBucket::Previous7Days
        );
        // Seven calendar days back is still the previous week, as on the
        // phone; the eighth is not.
        assert_eq!(
            bucket_for(at(2026, 9, 15, 0, 0).timestamp_millis(), &n),
            DateBucket::Previous7Days
        );
        assert_eq!(
            bucket_for(at(2026, 9, 14, 0, 0).timestamp_millis(), &n),
            DateBucket::Previous30Days
        );
        assert_eq!(
            bucket_for(at(2026, 9, 1, 0, 0).timestamp_millis(), &n),
            DateBucket::Previous30Days
        );
        assert_eq!(
            bucket_for(at(2025, 1, 1, 0, 0).timestamp_millis(), &n),
            DateBucket::Month {
                year: 2025,
                month: 1
            }
        );
    }

    #[test]
    fn a_clock_ahead_of_the_server_is_still_today() {
        let n = now();
        let ahead = (n + Duration::minutes(3)).timestamp_millis();
        assert_eq!(bucket_for(ahead, &n), DateBucket::Today);
    }

    // buildSidebar

    #[test]
    fn every_chat_lands_in_exactly_one_section() {
        let mut pinned = chat("pinned");
        pinned.pinned = true;
        let mut archived = chat("archived");
        archived.archived = true;
        let model = build_sidebar(
            &list(
                vec![pinned, archived, filed("in-folder", "f1"), chat("today")],
                vec![folder("f1", "Work", None)],
            ),
            &now(),
        );
        let mut placed: Vec<String> = model
            .pinned
            .iter()
            .chain(&model.archived)
            .chain(model.folders.iter().flat_map(|f| &f.chats))
            .chain(model.recent.iter().flat_map(|(_, c)| c))
            .map(|c| c.id.clone())
            .collect();
        placed.sort();
        assert_eq!(placed, ["archived", "in-folder", "pinned", "today"]);
    }

    #[test]
    fn with_folders_off_a_filed_chat_is_dated() {
        let mut l = list(vec![filed("a", "f1")], vec![folder("f1", "Work", None)]);
        l.folders_enabled = false;
        let model = build_sidebar(&l, &now());
        assert!(model.folders.is_empty());
        assert_eq!(model.recent[0].1[0].id, "a");
    }

    #[test]
    fn pinned_wins_over_archived() {
        let mut a = chat("a");
        a.pinned = true;
        a.archived = true;
        let model = build_sidebar(&list(vec![a], vec![]), &now());
        assert!(model.archived.is_empty());
        assert_eq!(model.pinned.len(), 1);
        assert_eq!(model.pinned[0].id, "a");
    }

    #[test]
    fn pinned_wins_over_a_folder() {
        let mut a = filed("a", "f1");
        a.pinned = true;
        let model = build_sidebar(&list(vec![a], vec![folder("f1", "W", None)]), &now());
        assert_eq!(model.pinned[0].id, "a");
        assert!(model.folders[0].chats.is_empty());
    }

    #[test]
    fn a_chat_in_an_unknown_folder_is_not_lost() {
        let model = build_sidebar(&list(vec![filed("a", "gone")], vec![]), &now());
        assert_eq!(model.recent.len(), 1);
        assert_eq!(model.recent[0].1[0].id, "a");
    }

    #[test]
    fn folders_nest_and_sort_by_name_at_every_level() {
        let model = build_sidebar(
            &list(
                vec![],
                vec![
                    folder("z", "zeta", None),
                    folder("a", "Alpha", None),
                    folder("a2", "beta", Some("a")),
                    folder("a1", "Aardvark", Some("a")),
                ],
            ),
            &now(),
        );
        let names = |nodes: &[FolderNode]| -> Vec<String> {
            nodes.iter().map(|n| n.folder.name.clone()).collect()
        };
        assert_eq!(names(&model.folders), ["Alpha", "zeta"]);
        assert_eq!(names(&model.folders[0].children), ["Aardvark", "beta"]);
    }

    #[test]
    fn an_orphaned_or_cyclic_folder_surfaces_at_the_top() {
        // Both are states a half-applied sync can briefly produce, and
        // following a cycle would hang the window.
        let model = build_sidebar(
            &list(
                vec![],
                vec![
                    folder("orphan", "Orphan", Some("missing")),
                    folder("x", "X", Some("y")),
                    folder("y", "Y", Some("x")),
                ],
            ),
            &now(),
        );
        assert!(model.folders.iter().any(|f| f.folder.id == "orphan"));
        fn count(level: &[FolderNode]) -> usize {
            level.iter().map(|n| 1 + count(&n.children)).sum()
        }
        // Every folder is reachable from the roots.
        assert_eq!(count(&model.folders), 3);
    }

    #[test]
    fn empty_buckets_are_not_drawn() {
        let model = build_sidebar(&list(vec![chat("a")], vec![]), &now());
        let buckets: Vec<DateBucket> = model.recent.iter().map(|(b, _)| *b).collect();
        assert_eq!(buckets, [DateBucket::Today]);
    }

    #[test]
    fn a_folder_counts_what_is_inside_its_subfolders() {
        let model = build_sidebar(
            &list(
                vec![filed("a", "parent"), filed("b", "child")],
                vec![
                    folder("parent", "P", None),
                    folder("child", "C", Some("parent")),
                ],
            ),
            &now(),
        );
        assert_eq!(model.folders.len(), 1);
        assert_eq!(model.folders[0].total_chats(), 2);
    }

    // Date sections

    #[test]
    fn dates_group_as_the_phone_groups_them() {
        let model = build_sidebar(
            &list(
                vec![
                    chat("now"),
                    dated("yesterday", at(2026, 9, 21, 9, 0)),
                    dated("last week", at(2026, 9, 17, 0, 0)),
                    dated("last month", at(2026, 9, 1, 0, 0)),
                    dated("august", at(2025, 8, 3, 0, 0)),
                    dated("september", at(2025, 9, 1, 0, 0)),
                ],
                vec![],
            ),
            &now(),
        );
        let order: Vec<DateBucket> = model.recent.iter().map(|(g, _)| *g).collect();
        assert_eq!(
            order,
            [
                DateBucket::Today,
                DateBucket::Yesterday,
                DateBucket::Previous7Days,
                DateBucket::Previous30Days,
                DateBucket::Month {
                    year: 2025,
                    month: 9
                },
                DateBucket::Month {
                    year: 2025,
                    month: 8
                },
            ]
        );
    }

    #[test]
    fn an_empty_group_is_left_out() {
        let model = build_sidebar(
            &list(vec![dated("old", at(2025, 1, 1, 0, 0))], vec![]),
            &now(),
        );
        let groups: Vec<DateBucket> = model.recent.iter().map(|(g, _)| *g).collect();
        assert_eq!(
            groups,
            [DateBucket::Month {
                year: 2025,
                month: 1
            }]
        );
    }

    #[test]
    fn a_collapsed_section_keeps_only_its_header() {
        let mut pinned = chat("p");
        pinned.pinned = true;
        let l = list(vec![pinned, chat("now")], vec![]);
        let sections = build_sidebar(&l, &now());
        let rows = flatten(&sections, &l, ChatsShown::Active);
        let closed = collapse(rows, |s| *s == Section::Pinned);
        let shown: Vec<String> = closed
            .iter()
            .map(|r| match r {
                SidebarItem::Header(s, _) => format!("{s:?}"),
                SidebarItem::Chat { chat, .. } => chat.id.clone(),
                _ => String::new(),
            })
            .collect();
        assert_eq!(shown, ["Pinned", "Date(Today)", "now"]);
    }

    #[test]
    fn every_section_closes_and_dates_reveal_their_chevron_on_hover() {
        let mut pinned = chat("p");
        pinned.pinned = true;
        let l = list(vec![pinned, chat("now")], vec![]);
        let sections = build_sidebar(&l, &now());
        let rows = flatten(&sections, &l, ChatsShown::Active);
        let today = Section::Date(DateBucket::Today);
        let closed = collapse(rows, |s| *s == today);
        let chats: Vec<&str> = closed
            .iter()
            .filter_map(|r| match r {
                SidebarItem::Chat { chat, .. } => Some(chat.id.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(chats, ["p"], "Today's chats are hidden under its header");
        for s in [Section::Pinned, today] {
            assert!(s.collapsible(), "{s:?}");
        }
        assert!(!Section::Results.collapsible());
        assert!(today.quiet_chevron() && !Section::Pinned.quiet_chevron());
    }

    // folderPathTo

    #[test]
    fn folder_path_names_the_folders_around_a_chat_outermost_first() {
        let model = build_sidebar(
            &list(
                vec![filed("deep", "inner"), chat("loose")],
                vec![
                    folder("outer", "Outer", None),
                    folder("inner", "Inner", Some("outer")),
                ],
            ),
            &now(),
        );
        assert_eq!(
            folder_path_to("deep", &model.folders),
            Some(vec!["outer".to_string(), "inner".to_string()])
        );
        assert_eq!(folder_path_to("loose", &model.folders), None);
    }

    // Beyond the Dart suite: the flat rows, folder contents, times and
    // snippets.

    #[test]
    fn flat_rows_follow_the_sections_and_open_folders() {
        let mut pinned = chat("p");
        pinned.pinned = true;
        let mut archived = chat("old");
        archived.archived = true;
        let mut l = list(
            vec![
                pinned,
                filed("deep", "inner"),
                filed("top", "outer"),
                chat("today"),
                archived,
            ],
            vec![
                folder("outer", "Outer", None),
                folder("inner", "Inner", Some("outer")),
            ],
        );
        l.has_more = true;
        l.archived_count = 1;
        let sections = build_sidebar(&l, &now());

        let closed = flatten(&sections, &l, ChatsShown::Active);
        assert_eq!(
            closed
                .iter()
                .map(|i| match i {
                    SidebarItem::Header(s, _) => format!("[{s:?}]"),
                    SidebarItem::Folder { folder, count, .. } => {
                        format!("{} ({count})", folder.name)
                    }
                    SidebarItem::Chat { chat, depth } => format!("{}@{depth}", chat.id),
                    SidebarItem::LoadMore => "more".into(),
                    other => format!("{other:?}"),
                })
                .collect::<Vec<_>>(),
            ["[Pinned]", "p@0", "[Date(Today)]", "today@0", "more"]
        );

        // The folders are a section of their own: closed, the top level.
        let folder_ids = |open: &BTreeSet<String>| -> Vec<String> {
            folder_rows(&sections, open)
                .iter()
                .filter_map(|i| match i {
                    SidebarItem::Folder {
                        folder,
                        depth,
                        count,
                        ..
                    } => Some(format!("{}#{depth} ({count})", folder.id)),
                    SidebarItem::Chat { chat, depth } => Some(format!("{}@{depth}", chat.id)),
                    _ => None,
                })
                .collect()
        };
        assert_eq!(folder_ids(&BTreeSet::new()), ["outer#0 (2)"]);
        let open: BTreeSet<String> = ["outer".to_string(), "inner".to_string()].into();
        // Subfolders before the folder's own chats.
        assert_eq!(
            folder_ids(&open),
            ["outer#0 (2)", "inner#1 (1)", "deep@2", "top@1"]
        );
        let rows = flatten(&sections, &l, ChatsShown::Active);
        let ids: Vec<String> = rows
            .iter()
            .filter_map(|i| match i {
                SidebarItem::Folder { folder, depth, .. } => Some(format!("{}#{depth}", folder.id)),
                SidebarItem::Chat { chat, depth } => Some(format!("{}@{depth}", chat.id)),
                _ => None,
            })
            .collect();
        assert_eq!(ids, ["p@0", "today@0"]);

        l.archived_visible = true;
        let sections = build_sidebar(&l, &now());
        let rows = flatten(&sections, &l, ChatsShown::All);
        assert_eq!(rows.last().and_then(SidebarItem::chat_id), Some("old"));
    }

    /// What the Chats section lists for each choice of its menu: the active
    /// chats (pinned, dated, then Load More); the archived ones alone, paged
    /// (a hint while none is read yet, or there is none); or both, the
    /// archived under a heading of their own after the active ones.
    #[test]
    fn each_filter_lists_its_chats() {
        let shown = |l: &ChatList, filter: ChatsShown| -> Vec<String> {
            flatten(&build_sidebar(l, &now()), l, filter)
                .iter()
                .map(|i| match i {
                    SidebarItem::Header(s, _) => format!("[{s:?}]"),
                    SidebarItem::Chat { chat, .. } => chat.id.clone(),
                    SidebarItem::LoadMore => "more".into(),
                    SidebarItem::LoadMoreArchived => "more archived".into(),
                    SidebarItem::Hint(h) => format!("({h:?})"),
                    other => format!("{other:?}"),
                })
                .collect()
        };
        let mut pinned = chat("p");
        pinned.pinned = true;
        let mut old = chat("old");
        old.archived = true;
        let mut l = list(vec![pinned, chat("today"), old], vec![]);
        l.has_more = true;
        l.archived_count = 2;

        let active = ["[Pinned]", "p", "[Date(Today)]", "today", "more"];
        assert_eq!(shown(&l, ChatsShown::Active), active);
        // Archived chats are not read until a filter shows them.
        let mut unread = l.clone();
        unread.chats.retain(|c| !c.archived);
        assert_eq!(shown(&unread, ChatsShown::Archived), ["(Loading)"]);
        assert_eq!(shown(&unread, ChatsShown::All), active);

        l.archived_visible = true;
        assert_eq!(shown(&l, ChatsShown::Active), active);
        assert_eq!(shown(&l, ChatsShown::Archived), ["old", "more archived"]);
        assert_eq!(
            shown(&l, ChatsShown::All),
            [&active[..], &["[Archived]", "old", "more archived"]].concat()
        );
        l.archived_count = 1;
        assert_eq!(shown(&l, ChatsShown::Archived), ["old"]);

        let mut none = list(vec![chat("today")], vec![]);
        none.archived_visible = true;
        assert_eq!(shown(&none, ChatsShown::Archived), ["(NoArchived)"]);
        assert_eq!(shown(&none, ChatsShown::All), ["[Date(Today)]", "today"]);
    }

    /// A closed Archived heading (All) hides its chats and their Load More;
    /// the active chats' Load More stays.
    #[test]
    fn a_closed_archived_heading_hides_its_paging_too() {
        let mut old = chat("old");
        old.archived = true;
        let mut l = list(vec![chat("today"), old], vec![]);
        l.has_more = true;
        l.archived_visible = true;
        l.archived_count = 5;
        let rows = flatten(&build_sidebar(&l, &now()), &l, ChatsShown::All);
        let closed = collapse(rows, |s| *s == Section::Archived);
        assert!(closed.contains(&SidebarItem::LoadMore));
        assert!(closed.contains(&SidebarItem::Header(Section::Archived, Some(false))));
        assert!(!closed.iter().any(|r| r.chat_id() == Some("old")));
        assert!(!closed.contains(&SidebarItem::LoadMoreArchived));
        assert_eq!(Section::Archived.key(), "chats.archived");
    }

    /// More archived chats remain while the count is above the listed
    /// archived chats that are not pinned (a pinned one is never counted),
    /// and only once they are read.
    #[test]
    fn archived_chats_beyond_the_page_are_offered_under_the_open_section() {
        let mut old = chat("old");
        old.archived = true;
        let mut kept = chat("kept");
        kept.archived = true;
        kept.pinned = true;
        let mut l = list(vec![chat("today"), old, kept], vec![]);
        l.archived_visible = true;
        let last = |l: &ChatList| {
            let rows = flatten(&build_sidebar(l, &now()), l, ChatsShown::Archived);
            rows.last().cloned()
        };

        l.archived_count = 2;
        assert!(matches!(last(&l), Some(SidebarItem::LoadMoreArchived)));
        // Every archived chat listed: nothing more, whatever is pinned.
        l.archived_count = 1;
        assert!(!matches!(last(&l), Some(SidebarItem::LoadMoreArchived)));
        // Not read yet: none offered.
        l.archived_count = 2;
        l.archived_visible = false;
        assert!(!matches!(last(&l), Some(SidebarItem::LoadMoreArchived)));
    }

    #[test]
    fn folder_contents_fill_in_past_the_loaded_page() {
        let l = list(vec![filed("a", "f")], vec![folder("f", "F", None)]);
        let mut pinned = filed("p", "f");
        pinned.pinned = true;
        let contents = HashMap::from([(
            "f".to_string(),
            vec![
                filed("a", "f"),
                filed("b", "f"),
                pinned,
                filed("elsewhere", "g"),
            ],
        )]);
        let merged = with_folder_contents(&l, &contents);
        let ids: Vec<&str> = merged.chats.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(ids, ["a", "b"]);
    }

    #[test]
    fn a_shared_folder_holds_its_owners_chats_read_only() {
        // Another user's chats never come in `chats.list`; the shared
        // folder's `chats.folder` answer brings them, read-only, as a
        // phone's drawer lists them (issue #710).
        let mut shared = folder("s", "Trip planning", None);
        shared.shared = true;
        shared.owner_name = Some("Riley Example".into());
        shared.can_write = false;
        let l = list(vec![dated("mine", now())], vec![shared]);
        let foreign = |id: &str| ChatSummary {
            read_only: true,
            ..filed(id, "s")
        };
        let contents = HashMap::from([("s".to_string(), vec![foreign("r1"), foreign("r2")])]);
        let merged = with_folder_contents(&l, &contents);
        let sections = build_sidebar(&merged, &now());
        let open = BTreeSet::from(["s".to_string()]);
        let rows = folder_rows(&sections, &open);
        let in_folder: Vec<(&str, usize, bool)> = rows
            .iter()
            .filter_map(|r| match r {
                SidebarItem::Chat { chat, depth } if chat.folder_id.as_deref() == Some("s") => {
                    Some((chat.id.as_str(), *depth, chat.read_only))
                }
                _ => None,
            })
            .collect();
        assert_eq!(in_folder, [("r1", 1, true), ("r2", 1, true)]);
        assert!(rows.iter().any(|r| matches!(
            r,
            SidebarItem::Folder { folder, count: 2, .. } if folder.shared && !folder.can_write
        )));
        // Only the account's own chat is in the dated sections.
        let recent: Vec<&str> = sections
            .recent
            .iter()
            .flat_map(|(_, chats)| chats.iter().map(|c| c.id.as_str()))
            .collect();
        assert_eq!(recent, ["mine"]);
    }

    #[test]
    fn stamps_date_rows_as_mail_does() {
        let n = now();
        let ago = |d: Duration| (n - d).timestamp_millis();
        assert_eq!(stamp_for(ago(Duration::minutes(5)), &n), Stamp::Time);
        assert_eq!(stamp_for(ago(Duration::hours(3)), &n), Stamp::Time);
        assert_eq!(
            stamp_for((n + Duration::minutes(2)).timestamp_millis(), &n),
            Stamp::Time
        );
        assert_eq!(
            stamp_for(at(2026, 9, 21, 9, 0).timestamp_millis(), &n),
            Stamp::Yesterday
        );
        // 22 Sep 2026 is a Tuesday; the 18th was a Friday.
        assert_eq!(
            stamp_for(at(2026, 9, 18, 9, 0).timestamp_millis(), &n),
            Stamp::Weekday(Weekday::Fri)
        );
        // A week back would repeat today's name: the date instead.
        assert_eq!(
            stamp_for(at(2026, 9, 15, 9, 0).timestamp_millis(), &n),
            Stamp::Date
        );
        assert_eq!(
            stamp_for(at(2025, 12, 31, 9, 0).timestamp_millis(), &n),
            Stamp::Date
        );
    }

    #[test]
    fn snippets_lose_their_markers_and_keep_the_ranges() {
        let (text, ranges) = parse_snippet("…feed the \u{2068}starter\u{2069} at 8 am…");
        assert_eq!(text, "…feed the starter at 8 am…");
        assert_eq!(&text[ranges[0].clone()], "starter");
        assert_eq!(parse_snippet("plain"), ("plain".to_string(), vec![]));
    }

    #[test]
    fn a_new_folder_row_goes_where_the_folder_will_be() {
        let mut garden = folder("garden", "Garden", None);
        garden.expanded = true;
        let l = list(vec![chat("a")], vec![garden]);
        let now = chrono::Local::now();
        let open: BTreeSet<String> = ["garden".to_string()].into();
        let rows = folder_rows(&build_sidebar(&l, &now), &open);
        // At the top level: first of the folders.
        let top = with_new_folder(rows.clone(), None).unwrap();
        assert_eq!(
            top[0],
            SidebarItem::NewFolder {
                parent: None,
                depth: 0
            }
        );
        // In an open folder: first inside it, a level in.
        let inside = with_new_folder(rows.clone(), Some("garden")).unwrap();
        let at = inside
            .iter()
            .position(|r| matches!(r, SidebarItem::Folder { folder, .. } if folder.id == "garden"))
            .unwrap();
        assert_eq!(
            inside[at + 1],
            SidebarItem::NewFolder {
                parent: Some("garden".into()),
                depth: 1
            }
        );
        // A closed or unknown parent: nowhere to show it.
        assert!(with_new_folder(rows, Some("elsewhere")).is_none());
        // No folders yet: the row alone, which brings the Folders section.
        let first = with_new_folder(vec![], None).unwrap();
        assert!(matches!(first[..], [SidebarItem::NewFolder { .. }]));
        // Beside it, only an empty list's hint goes.
        assert!(beside_new_folder(vec![SidebarItem::Hint(Hint::NoChats)]).is_empty());
        for kept in [Hint::Loading, Hint::Syncing, Hint::Failed] {
            let rows = vec![SidebarItem::Hint(kept)];
            assert_eq!(beside_new_folder(rows.clone()), rows);
        }
    }

    // Areas

    fn note(id: &str) -> conduit_protocol::NoteSummary {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": id, "updatedAtMs": 1,
        }))
        .unwrap()
    }

    fn labels(rows: &[SidebarItem]) -> Vec<String> {
        rows.iter()
            .map(|r| match r {
                SidebarItem::AreaHeader { area, expanded } => {
                    format!("[{}{}]", area.id(), if *expanded { "" } else { " closed" })
                }
                SidebarItem::GroupHeader { group, expanded } => {
                    format!("[{}{}]", group.id(), if *expanded { "" } else { " closed" })
                }
                SidebarItem::Model(m) => format!("model {}", m.id),
                SidebarItem::Folder { folder, .. } => format!("folder {}", folder.id),
                SidebarItem::AreaRow(row) => format!("{:?}", row.item),
                SidebarItem::ShowAll { all, .. } => format!("show all {all}"),
                SidebarItem::AreaHint { hint, .. } => format!("{hint:?}"),
                SidebarItem::Header(s, _) => format!("<{s:?}>"),
                SidebarItem::Chat { chat, .. } => chat.id.clone(),
                SidebarItem::HermesGroup { group, .. } => format!("[{group:?}]"),
                other => format!("{other:?}"),
            })
            .collect()
    }

    #[test]
    fn a_long_area_lists_its_first_items_then_show_all() {
        let notes: Vec<_> = (0..7)
            .map(|i| conduit_protocol::NoteSummary {
                pinned: true,
                ..note(&format!("n{i}"))
            })
            .collect();
        let lists = AreaLists {
            notes: Some(&notes),
            ..Default::default()
        };
        let first = area_rows(Area::Notes, &lists, false, &chrono::Utc::now());
        // The first few, Show All.
        assert_eq!(first.len(), AREA_FIRST + 1);
        assert_eq!(
            first.last(),
            Some(&SidebarItem::ShowAll {
                area: Area::Notes,
                all: false
            })
        );
        let all = area_rows(Area::Notes, &lists, true, &chrono::Utc::now());
        assert_eq!(all.len(), 7 + 1, "every note, then Show Less");
        // Nothing listed yet, or nothing at all: a hint.
        assert_eq!(
            labels(&area_rows(
                Area::Channels,
                &AreaLists::default(),
                false,
                &chrono::Utc::now()
            )),
            ["Loading"]
        );
        let none = AreaLists {
            channels: Some(&[]),
            ..Default::default()
        };
        assert_eq!(
            labels(&area_rows(
                Area::Channels,
                &none,
                false,
                &chrono::Utc::now()
            )),
            ["Empty"]
        );
        // Channels list every one, no Show All, as Open WebUI's: channels,
        // then group conversations, then direct messages, whatever order
        // the server gave, a hairline between groups that hold any.
        let channel = |id: &str, kind: &str| -> ChannelSummary {
            serde_json::from_value(serde_json::json!({
                "id": id, "name": id, "kind": kind,
            }))
            .unwrap()
        };
        let mixed = [
            channel("dm1", "dm"),
            channel("c1", "standard"),
            channel("g1", "group"),
            channel("c2", "standard"),
            channel("dm2", "dm"),
            channel("c3", "standard"),
            channel("g2", "group"),
        ];
        let lists = AreaLists {
            channels: Some(&mixed),
            ..Default::default()
        };
        let rows = labels(&area_rows(
            Area::Channels,
            &lists,
            false,
            &chrono::Utc::now(),
        ));
        assert_eq!(
            rows,
            [
                r#"Channel("c1")"#,
                r#"Channel("c2")"#,
                r#"Channel("c3")"#,
                "Hairline",
                r#"Channel("g1")"#,
                r#"Channel("g2")"#,
                "Hairline",
                r#"Channel("dm1")"#,
                r#"Channel("dm2")"#,
            ]
        );
        // A group with none leaves no hairline of its own.
        let no_groups = [channel("dm1", "dm"), channel("c1", "standard")];
        let lists = AreaLists {
            channels: Some(&no_groups),
            ..Default::default()
        };
        assert_eq!(
            labels(&area_rows(
                Area::Channels,
                &lists,
                false,
                &chrono::Utc::now()
            )),
            [r#"Channel("c1")"#, "Hairline", r#"Channel("dm1")"#]
        );
    }

    #[test]
    fn the_notes_section_lists_pinned_notes_only() {
        let pinned = |id: &str| conduit_protocol::NoteSummary {
            pinned: true,
            ..note(id)
        };
        let notes = [pinned("p1"), note("n1"), pinned("p2"), note("n2")];
        let lists = AreaLists {
            notes: Some(&notes),
            ..Default::default()
        };
        // All notes are the Notes row's: the section holds the pinned ones.
        assert_eq!(
            labels(&area_rows(Area::Notes, &lists, false, &chrono::Utc::now())),
            [r#"Note("p1")"#, r#"Note("p2")"#]
        );
    }

    #[test]
    fn an_area_whose_list_failed_offers_try_again() {
        let failed = AreaLists {
            failed: &[Area::Channels],
            ..Default::default()
        };
        assert_eq!(
            labels(&area_rows(
                Area::Channels,
                &failed,
                false,
                &chrono::Utc::now()
            )),
            ["Failed"]
        );
        // A list still held shows, whatever the last read did.
        let held = AreaLists {
            channels: Some(&[]),
            failed: &[Area::Channels],
            ..Default::default()
        };
        assert_eq!(
            labels(&area_rows(
                Area::Channels,
                &held,
                false,
                &chrono::Utc::now()
            )),
            ["Empty"]
        );
    }

    #[test]
    fn the_terminal_page_leaves_out_a_terminal_that_needs_a_saved_chat() {
        let terminal = |id: &str, requires_saved_chat: bool| TerminalServerDto {
            id: id.into(),
            name: id.into(),
            kind: "system".into(),
            requires_saved_chat,
            device: false,
        };
        let both = [
            terminal("per-chat", true),
            terminal("box", false),
            terminal("lab", false),
        ];
        let only_chats = [terminal("per-chat", true)];
        // The first the page can open, or the one opened last.
        assert_eq!(terminal_target(Some(&both), None).as_deref(), Some("box"));
        assert_eq!(
            terminal_target(Some(&both), Some("lab")).as_deref(),
            Some("lab")
        );
        assert_eq!(
            terminal_target(Some(&both), Some("per-chat")).as_deref(),
            Some("box")
        );
        assert_eq!(
            terminal_target(Some(&both), Some("gone")).as_deref(),
            Some("box")
        );
        assert_eq!(terminal_target(Some(&only_chats), None), None);
        assert_eq!(terminal_target(None, Some("box")), None);
        // What the row says when there is nothing to open, as the old
        // section did: reading, Try Again, or its empty line.
        assert_eq!(
            terminal_row(Some(&both), false, Some("lab")),
            TerminalRow::Opens("lab".into())
        );
        assert_eq!(terminal_row(None, false, None), TerminalRow::Reading);
        assert_eq!(terminal_row(None, true, Some("box")), TerminalRow::Failed);
        assert_eq!(
            terminal_row(Some(&only_chats), false, None),
            TerminalRow::NoneToOpen
        );
        // A failed refresh over a kept list with nothing to open: the
        // failure, not "none".
        assert_eq!(
            terminal_row(Some(&only_chats), true, None),
            TerminalRow::Failed
        );
        assert_eq!(
            terminal_row(Some(&both), true, None),
            TerminalRow::Opens("box".into())
        );
    }

    fn hermes_session(id: &str, ms: Option<i64>, pinned: bool, archived: bool) -> HermesSessionDto {
        HermesSessionDto {
            id: id.into(),
            chat_id: format!("local:hermes_{id}"),
            title: id.into(),
            preview: None,
            list_title: None,
            updated_at_ms: ms,
            pinned,
            archived,
            hidden: false,
            source: None,
            running: false,
            unread: None,
        }
    }

    /// Hermes's list as short labels: `switcher`, a row's item, `<Section>`,
    /// `[Group]`, a hint.
    fn hermes_labels(rows: &[SidebarItem]) -> Vec<String> {
        rows.iter()
            .map(|r| match r {
                SidebarItem::HermesConnection { .. } => "switcher".into(),
                SidebarItem::HermesGroup {
                    group, expanded, ..
                } => format!("[{group:?}{}]", if *expanded { "" } else { " closed" }),
                SidebarItem::Header(Section::HermesPinned, _) => "<Pinned>".into(),
                SidebarItem::Header(Section::HermesDate(b), _) => format!("<{b:?}>"),
                SidebarItem::AreaRow(row) => match &row.item {
                    AreaItem::HermesSession(id) => id.clone(),
                    item => format!("{item:?}"),
                },
                SidebarItem::AreaHint { hint, .. } => format!("{hint:?}"),
                SidebarItem::HermesScheduledHidden { count } => format!("{count} runs hidden"),
                other => format!("{other:?}"),
            })
            .collect()
    }

    /// Hermes's list, shaped as Hermes Desktop's: beside an account, the
    /// switcher, Scheduled Agents and Hidden Chats (with Hermes alone the
    /// footer's row is the switcher and the two are top rows); Pinned; Conversations, every session under the
    /// chats' dates (no cap, no Show All); Archived while Show Archived is
    /// ticked; then Bots and Rooms.
    #[test]
    fn hermes_lists_pinned_then_dated_conversations_then_archived_bots_and_rooms() {
        use chrono::Duration;
        let now = chrono::FixedOffset::east_opt(0)
            .unwrap()
            .with_ymd_and_hms(2026, 6, 15, 12, 0, 0)
            .unwrap();
        let ago = |days: i64| Some((now - Duration::days(days)).timestamp_millis());
        // Pinned first, then the rest, newest first, as the daemon sends
        // them; more than the old five-row cap.
        let sessions = vec![
            hermes_session("pin", ago(40), true, false),
            hermes_session("t1", ago(0), false, false),
            hermes_session("t2", None, false, false),
            hermes_session("y1", ago(1), false, false),
            hermes_session("w1", ago(3), false, false),
            hermes_session("w2", ago(4), false, false),
            hermes_session("w3", ago(5), false, false),
        ];
        let full = HermesSessions {
            sessions: sessions.clone(),
            archived: vec![hermes_session("old", ago(90), false, true)],
            archived_failed: false,
            hidden_scheduled_runs: 0,
        };
        let unpinned = HermesSessions {
            sessions: sessions[1..].to_vec(),
            ..full.clone()
        };
        let bots: Vec<HermesBotDto> =
            serde_json::from_value(serde_json::json!([{"name": "fern", "title": "Fern"}])).unwrap();
        let rooms: HermesRooms = serde_json::from_value(serde_json::json!({
            "available": true, "canCreate": true,
            "rooms": [{"id": "r1", "name": "Greenhouse crew"}],
        }))
        .unwrap();
        let base = AreaLists {
            hermes: Some(&full),
            hermes_connection: Some(("Shed", 2)),
            hermes_jobs: true,
            ..Default::default()
        };
        let dated = [
            "[Conversations]",
            "<Today>",
            "t1",
            "t2",
            "<Yesterday>",
            "y1",
            "<Previous7Days>",
            "w1",
            "w2",
            "w3",
        ];
        let with = |head: &[&str], tail: &[&str]| -> Vec<String> {
            head.iter()
                .chain(dated.iter())
                .chain(tail.iter())
                .map(|s| s.to_string())
                .collect()
        };
        let cases: Vec<(&str, AreaLists, Vec<String>)> = vec![
            (
                "Hermes alone: the switcher is the footer's row, the links top rows",
                base,
                with(&["<Pinned>", "pin"], &[]),
            ),
            (
                "beside an account: the links lead the list",
                AreaLists {
                    hermes_links: true,
                    ..base
                },
                with(
                    &["switcher", "HermesJobs", "HermesHidden", "<Pinned>", "pin"],
                    &[],
                ),
            ),
            (
                "no scheduled agents: Hidden Chats alone",
                AreaLists {
                    hermes_links: true,
                    hermes_jobs: false,
                    ..base
                },
                with(&["switcher", "HermesHidden", "<Pinned>", "pin"], &[]),
            ),
            (
                "nothing pinned: no Pinned",
                AreaLists {
                    hermes: Some(&unpinned),
                    ..base
                },
                with(&[], &[]),
            ),
            (
                "Show Archived: its own section after the conversations",
                AreaLists {
                    hermes_archived: true,
                    ..base
                },
                with(&["<Pinned>", "pin"], &["[Archived]", "old"]),
            ),
            (
                "bots and rooms after the conversations",
                AreaLists {
                    bots: &bots,
                    rooms: Some(&rooms),
                    ..base
                },
                with(
                    &["<Pinned>", "pin"],
                    &[
                        "[Bots]",
                        "HermesBot(\"fern\")",
                        "[Rooms]",
                        "HermesRoom(\"r1\")",
                    ],
                ),
            ),
        ];
        for (case, lists, want) in cases {
            assert_eq!(
                hermes_labels(&area_rows(Area::Hermes, &lists, false, &now)),
                want,
                "{case}"
            );
        }
        // Each heading closes, its rows left out; a closed one keeps its
        // heading. Closing Hermes's Today leaves the chats' Today alone.
        let closed: BTreeSet<String> = [
            Section::HermesPinned.key(),
            Section::HermesDate(DateBucket::Today).key(),
            HermesGroup::Archived.key().to_string(),
        ]
        .into();
        assert_ne!(
            Section::HermesDate(DateBucket::Today).key(),
            Section::Date(DateBucket::Today).key()
        );
        assert_eq!(
            hermes_labels(&area_rows(
                Area::Hermes,
                &AreaLists {
                    collapsed: Some(&closed),
                    hermes_archived: true,
                    ..base
                },
                false,
                &now
            )),
            [
                "<Pinned>",
                "[Conversations]",
                "<Today>",
                "<Yesterday>",
                "y1",
                "<Previous7Days>",
                "w1",
                "w2",
                "w3",
                "[Archived closed]",
            ]
        );
        let conversations: BTreeSet<String> = [HermesGroup::Conversations.key().to_string()].into();
        assert_eq!(
            hermes_labels(&area_rows(
                Area::Hermes,
                &AreaLists {
                    collapsed: Some(&conversations),
                    ..base
                },
                false,
                &now
            )),
            ["<Pinned>", "pin", "[Conversations closed]"]
        );
    }

    fn archive_failed_base() -> HermesSessions {
        HermesSessions {
            sessions: vec![hermes_session("s1", Some(0), false, false)],
            archived_failed: true,
            ..Default::default()
        }
    }

    /// A zone whose clocks go forward an hour at 01:00 UTC on 8 March 2026
    /// (UTC before, an hour ahead after), for the dates across a change.
    #[derive(Clone, Copy, Debug)]
    struct Spring;

    impl Spring {
        fn offset_at(utc: i64) -> chrono::FixedOffset {
            let change = chrono::Utc
                .with_ymd_and_hms(2026, 3, 8, 1, 0, 0)
                .unwrap()
                .timestamp();
            chrono::FixedOffset::east_opt(if utc >= change { 3600 } else { 0 }).unwrap()
        }
    }

    impl TimeZone for Spring {
        type Offset = chrono::FixedOffset;

        fn from_offset(_: &chrono::FixedOffset) -> Self {
            Spring
        }

        fn offset_from_local_date(
            &self,
            local: &NaiveDate,
        ) -> chrono::LocalResult<chrono::FixedOffset> {
            self.offset_from_local_datetime(&local.and_hms_opt(12, 0, 0).unwrap())
        }

        fn offset_from_local_datetime(
            &self,
            local: &chrono::NaiveDateTime,
        ) -> chrono::LocalResult<chrono::FixedOffset> {
            // Read as UTC: before the change local time is UTC, after it the
            // hour ahead still lands past the change.
            chrono::LocalResult::Single(Self::offset_at(local.and_utc().timestamp()))
        }

        fn offset_from_utc_date(&self, utc: &NaiveDate) -> chrono::FixedOffset {
            Self::offset_at(utc.and_hms_opt(0, 0, 0).unwrap().and_utc().timestamp())
        }

        fn offset_from_utc_datetime(&self, utc: &chrono::NaiveDateTime) -> chrono::FixedOffset {
            Self::offset_at(utc.and_utc().timestamp())
        }
    }

    /// Hermes's dates are read in the list's zone, change of the clocks
    /// and all: at noon on the day the clocks went forward, a session from
    /// 23:30 the night before is Yesterday's. Today's offset alone would
    /// put it at 00:30 today.
    #[test]
    fn hermes_dates_follow_the_zone_across_a_change_of_the_clocks() {
        let now = Spring.with_ymd_and_hms(2026, 3, 8, 12, 0, 0).unwrap();
        let late = Spring
            .with_ymd_and_hms(2026, 3, 7, 23, 30, 0)
            .unwrap()
            .timestamp_millis();
        let hermes = HermesSessions {
            sessions: vec![hermes_session("late", Some(late), false, false)],
            ..Default::default()
        };
        let lists = AreaLists {
            hermes: Some(&hermes),
            ..Default::default()
        };
        assert_eq!(
            hermes_labels(&area_rows(Area::Hermes, &lists, false, &now)),
            ["[Conversations]", "<Yesterday>", "late"]
        );
        assert_eq!(
            hermes_labels(&area_rows(Area::Hermes, &lists, false, &now.fixed_offset())),
            ["[Conversations]", "<Today>", "late"],
            "a fixed offset misplaces it"
        );
    }

    /// What Hermes's conversations say when they hold no row: loading or
    /// failed, empty, only runs left out (Show); and an archived list that
    /// could not be read, or holds nothing, while Show Archived is ticked.
    #[test]
    fn hermes_says_why_a_section_holds_no_rows() {
        let session = |id: &str, pinned: bool| hermes_session(id, Some(0), pinned, false);
        let rows = |hermes: Option<&HermesSessions>, failed: &[Area], archived: bool| {
            hermes_labels(&area_rows(
                Area::Hermes,
                &AreaLists {
                    hermes,
                    failed,
                    hermes_archived: archived,
                    ..Default::default()
                },
                false,
                &chrono::Utc::now(),
            ))
        };
        assert_eq!(rows(None, &[], false), ["[Conversations]", "Loading"]);
        assert_eq!(
            rows(None, &[Area::Hermes], false),
            ["[Conversations]", "Failed"]
        );
        let empty = HermesSessions::default();
        assert_eq!(rows(Some(&empty), &[], false), ["[Conversations]", "Empty"]);
        let only_runs = HermesSessions {
            hidden_scheduled_runs: 2,
            ..Default::default()
        };
        assert_eq!(
            rows(Some(&only_runs), &[], false),
            ["[Conversations]", "2 runs hidden"]
        );
        // Runs left out beside conversations: the filter menu says so, not
        // a row.
        let some_runs = HermesSessions {
            sessions: vec![session("s1", false)],
            hidden_scheduled_runs: 2,
            ..Default::default()
        };
        assert!(
            !rows(Some(&some_runs), &[], false)
                .iter()
                .any(|r| r.contains("runs hidden"))
        );
        // Everything pinned: no "no conversations" under the heading.
        let all_pinned = HermesSessions {
            sessions: vec![session("p1", true)],
            ..Default::default()
        };
        assert_eq!(
            rows(Some(&all_pinned), &[], false),
            ["<Pinned>", "p1", "[Conversations]"]
        );
        // Show Archived: a read that failed says so, under the archived
        // sessions still known; nothing archived, no section.
        let failed_with_rows = HermesSessions {
            archived: vec![hermes_session("a1", Some(0), false, true)],
            ..archive_failed_base()
        };
        let shown = rows(Some(&failed_with_rows), &[], true);
        assert_eq!(
            shown[shown.len() - 3..],
            ["[Archived]", "a1", "ArchivedFailed"]
        );
        let archive_failed = archive_failed_base();
        let shown = rows(Some(&archive_failed), &[], true);
        assert_eq!(shown[shown.len() - 2..], ["[Archived]", "ArchivedFailed"]);
        assert_eq!(
            rows(Some(&archive_failed), &[], false)
                .last()
                .map(String::as_str),
            Some("s1"),
            "not ticked: no Archived, whatever its read did"
        );
        assert!(
            !rows(Some(&some_runs), &[], true)
                .iter()
                .any(|r| r == "[Archived]")
        );
    }

    /// The list's sections for each setup: Models, Notes, the pinned chats,
    /// Folders, the chats by date, then Hermes. A section with nothing to
    /// list has no heading, and a lone section shows its rows bare.
    #[test]
    fn each_setup_lists_its_sections_in_open_webuis_order() {
        use crate::stores::areas::visible_areas;
        use conduit_protocol::Capabilities;
        let models = model_rows(&[serde_json::from_value(serde_json::json!({
            "id": "kestrel", "name": "Kestrel", "pinned": true,
        }))
        .unwrap()]);
        let folders = vec![SidebarItem::Folder {
            folder: folder("garden", "Garden", None),
            depth: 0,
            expanded: false,
            count: 0,
        }];
        let chats = vec![SidebarItem::Header(Section::Pinned, None), chat_item("c1")];
        let parts = |m: bool, f: bool, c: bool| ChatParts {
            models: if m { models.clone() } else { vec![] },
            folders: if f { folders.clone() } else { vec![] },
            chats: if c { chats.clone() } else { vec![] },
        };
        let pinned = [conduit_protocol::NoteSummary {
            pinned: true,
            ..note("p1")
        }];
        let unpinned = [note("n1")];
        let channels: [ChannelSummary; 1] =
            [serde_json::from_value(serde_json::json!({"id": "c1", "name": "c1"})).unwrap()];
        let lists = AreaLists {
            channels: Some(&channels),
            ..Default::default()
        };
        let admin = Capabilities {
            notes: true,
            channels: true,
            terminal: true,
            workspace: true,
            calendar: true,
            ..Default::default()
        };
        // Notes on, but nothing pinned; no channels.
        let plain = Capabilities {
            notes: true,
            calendar: true,
            ..Default::default()
        };
        let both = Capabilities {
            hermes: true,
            ..admin.clone()
        };
        let hermes_only = Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        };
        // LibreChat in charge and Direct only report no Open WebUI areas.
        let chats_only = Capabilities::default();
        type Row<'a> = (
            &'a str,
            &'a Capabilities,
            &'a [conduit_protocol::NoteSummary],
            ChatParts,
            Vec<&'a str>,
        );
        // Pinned chats above the folders, as the phone; the chats' own
        // headings carry their menu, so no Chats heading above them.
        // Channels list under the Channels row, never here.
        let everything = vec![
            "[models]",
            "model kestrel",
            "[notes]",
            r#"Note("p1")"#,
            "<Pinned>",
            "c1",
            "[folders]",
            "folder garden",
        ];
        let table: Vec<Row> = vec![
            (
                "admin with everything",
                &admin,
                &pinned,
                parts(true, true, true),
                everything.clone(),
            ),
            (
                "nothing pinned, no channels, no folders",
                &plain,
                &unpinned,
                parts(false, false, true),
                vec!["<Pinned>", "c1"],
            ),
            (
                "LibreChat with a pinned model",
                &chats_only,
                &[],
                parts(true, false, true),
                vec!["[models]", "model kestrel", "<Pinned>", "c1"],
            ),
            (
                "Direct only",
                &chats_only,
                &[],
                parts(false, false, true),
                vec!["<Pinned>", "c1"],
            ),
            (
                "both, with Hermes",
                &both,
                &pinned,
                parts(true, true, true),
                [
                    everything.as_slice(),
                    &["[hermes]", "[Conversations]", "Loading"],
                ]
                .concat(),
            ),
            (
                "Hermes only",
                &hermes_only,
                &[],
                parts(true, true, true),
                vec!["[Conversations]", "Loading"],
            ),
            (
                "folders and no other chat",
                &plain,
                &unpinned,
                parts(false, true, false),
                vec!["[folders]", "folder garden", "[chats]"],
            ),
        ];
        for (setup, caps, notes, parts, want) in table {
            let areas = list_areas(&visible_areas(caps), Some(notes));
            let lists = AreaLists {
                notes: Some(notes),
                ..lists
            };
            let rows = compose(
                &areas,
                parts,
                |a| area_rows(a, &lists, false, &chrono::Utc::now()),
                |_| false,
            );
            assert_eq!(labels(&rows), want, "{setup}");
        }
        // A closed section keeps its heading, by its key: Folders' is the
        // one it had inside Chats.
        let areas = list_areas(&visible_areas(&admin), Some(&pinned));
        let lists = AreaLists {
            notes: Some(&pinned),
            ..lists
        };
        let rows = compose(
            &areas,
            parts(true, true, true),
            |a| area_rows(a, &lists, false, &chrono::Utc::now()),
            |key| key == "chats.folders" || key == "models",
        );
        assert_eq!(
            labels(&rows),
            [
                "[models closed]",
                "[notes]",
                r#"Note("p1")"#,
                "<Pinned>",
                "c1",
                "[folders closed]",
            ]
        );
        // The dates stay below the folders; a Chats section closed before
        // (its heading gone while the chats have headings of their own)
        // hides nothing.
        let dated = ChatParts {
            chats: vec![
                SidebarItem::Header(Section::Pinned, None),
                chat_item("c1"),
                SidebarItem::Header(Section::Date(DateBucket::Today), None),
                chat_item("c2"),
                SidebarItem::LoadMore,
            ],
            ..parts(false, true, false)
        };
        let rows = compose(
            &[Area::Chats],
            dated,
            |a| area_rows(a, &lists, false, &chrono::Utc::now()),
            |key| key == "chats",
        );
        assert_eq!(
            labels(&rows),
            [
                "<Pinned>",
                "c1",
                "[folders]",
                "folder garden",
                "<Date(Today)>",
                "c2",
                "LoadMore"
            ]
        );
        // With no heading of their own (archived chats shown alone, a
        // hint), the chats keep theirs, which carries the menu.
        let bare = ChatParts {
            chats: vec![chat_item("a1")],
            ..parts(false, false, false)
        };
        let rows = compose(&[Area::Chats], bare.clone(), |_| vec![], |_| false);
        assert_eq!(labels(&rows), ["[chats]", "a1"]);
        let rows = compose(&[Area::Chats], bare, |_| vec![], |key| key == "chats");
        assert_eq!(labels(&rows), ["[chats closed]"]);
        assert_eq!(ListGroup::Folders.key(), "chats.folders");
        assert_eq!(ListGroup::Models.key(), "models");
        // Every area keeps its own key, and the Chats sections theirs.
        assert_eq!(Section::Pinned.key(), "chats.pinned");
        assert_eq!(
            Section::Date(DateBucket::Month {
                year: 2025,
                month: 3
            })
            .key(),
            "chats.date.2025-03"
        );
    }

    /// The folder tree's guide lines: a nested row's guide stops at its
    /// parent's last child, and an ancestor's runs on past a row while a
    /// sibling of that ancestor is still to come.
    #[test]
    fn nested_rows_know_where_their_guides_run() {
        let f = |id: &str, depth| SidebarItem::Folder {
            folder: folder(id, id, None),
            depth,
            expanded: true,
            count: 0,
        };
        let c = |id: &str, depth| SidebarItem::Chat {
            chat: chat(id),
            depth,
        };
        let rows = vec![
            f("garden", 0),
            f("seeds", 1),
            c("starting", 2),
            c("germination", 2),
            c("raised", 1),
            f("home", 0),
            SidebarItem::Header(Section::Date(DateBucket::Today), None),
            c("today", 0),
        ];
        let place = |carries: &[bool], last| {
            Some(TreePlace {
                carries: carries.to_vec(),
                last,
            })
        };
        assert_eq!(
            tree_places(&rows),
            [
                None,
                place(&[], false),
                place(&[true], false),
                place(&[true], true),
                place(&[], true),
                None,
                None,
                None,
            ]
        );
        // The last folder's own subfolder: nothing carries past it.
        let rows = vec![f("a", 0), f("b", 1), c("x", 2)];
        assert_eq!(
            tree_places(&rows),
            [None, place(&[], true), place(&[false], true)]
        );
    }

    /// With an account (or LibreChat, or Direct) and Hermes both set up,
    /// the list shows one history at a time: the account's side holds
    /// every section but Hermes, Hermes's side its rows alone, bare. One
    /// history: no switcher, the list as it was.
    #[test]
    fn each_setup_has_its_histories_and_each_side_its_rows() {
        use crate::stores::areas::visible_areas;
        use conduit_protocol::Capabilities;
        let admin = Capabilities {
            notes: true,
            channels: true,
            ..Default::default()
        };
        let with = |c: &Capabilities| Capabilities {
            hermes: true,
            ..c.clone()
        };
        let hermes_only = Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        };
        let chats_only = Capabilities::default();
        use History::*;
        let table: [(&str, Capabilities, Vec<History>); 5] = [
            ("Open WebUI", admin.clone(), vec![Chats]),
            ("Open WebUI and Hermes", with(&admin), vec![Chats, Hermes]),
            ("LibreChat or Direct", chats_only.clone(), vec![Chats]),
            (
                "LibreChat or Direct, and Hermes",
                with(&chats_only),
                vec![Chats, Hermes],
            ),
            ("Hermes only", hermes_only, vec![Hermes]),
        ];
        for (setup, caps, want) in table {
            assert_eq!(histories(&visible_areas(&caps)), want, "{setup}");
        }
        // What each side lists, for an account with Hermes beside it.
        let channels: [ChannelSummary; 1] =
            [serde_json::from_value(serde_json::json!({"id": "c1", "name": "c1"})).unwrap()];
        let lists = AreaLists {
            channels: Some(&channels),
            ..Default::default()
        };
        let areas = list_areas(&visible_areas(&with(&admin)), None);
        let side = |shown: Option<History>| {
            labels(&compose(
                &history_areas(&areas, shown),
                ChatParts {
                    models: vec![],
                    folders: vec![],
                    chats: vec![SidebarItem::Header(Section::Pinned, None), chat_item("c1")],
                },
                |a| area_rows(a, &lists, false, &chrono::Utc::now()),
                |_| false,
            ))
        };
        assert_eq!(side(Some(Chats)), ["<Pinned>", "c1"]);
        // Hermes's rows bare: the switcher names the side.
        assert_eq!(side(Some(Hermes)), ["[Conversations]", "Loading"]);
        // No switcher (one history): every area, as before.
        assert_eq!(
            side(None),
            ["<Pinned>", "c1", "[hermes]", "[Conversations]", "Loading"]
        );
    }

    /// Which history shows: the one chosen last here (a switch, or what
    /// was opened), else that of what is on screen, else the account's
    /// last, else its chats; nothing with one history.
    #[test]
    fn the_history_shown_is_chosen_then_on_screen_then_remembered() {
        use History::*;
        let both = [Chats, Hermes];
        type Row = (
            &'static str,
            Option<History>,
            Option<History>,
            Option<History>,
            Option<History>,
        );
        let table: [Row; 7] = [
            (
                "nothing known: the account's chats",
                None,
                None,
                None,
                Some(Chats),
            ),
            ("an older file (no key)", None, None, None, Some(Chats)),
            ("remembered", None, None, Some(Hermes), Some(Hermes)),
            (
                "the chat on screen beats the file",
                None,
                Some(Chats),
                Some(Hermes),
                Some(Chats),
            ),
            (
                "a Hermes session on screen",
                None,
                Some(Hermes),
                None,
                Some(Hermes),
            ),
            (
                "a switch beats what is on screen",
                Some(Hermes),
                Some(Chats),
                None,
                Some(Hermes),
            ),
            (
                "a switch beats the file",
                Some(Chats),
                None,
                Some(Hermes),
                Some(Chats),
            ),
        ];
        for (case, chosen, on_screen, remembered, want) in table {
            assert_eq!(
                shown_history(&both, chosen, on_screen, remembered),
                want,
                "{case}"
            );
        }
        // One history (or none): no switcher, whatever was kept.
        assert_eq!(
            shown_history(&[Chats], Some(Hermes), None, Some(Hermes)),
            None
        );
        assert_eq!(shown_history(&[Hermes], None, None, None), None);
        // What belongs to which side: what only that side's list holds a
        // row for. The shared top rows' panes switch nothing.
        let area = Selection::Area;
        let table: Vec<(Selection, Option<History>)> = vec![
            (Selection::Chat("c1".into()), Some(Chats)),
            (Selection::Chat("local:hermes_s1".into()), Some(Hermes)),
            (Selection::New { temporary: false }, None),
            (area(AreaItem::Note("n".into())), Some(Chats)),
            (area(AreaItem::Channel("c".into())), Some(Chats)),
            (area(AreaItem::HermesSession("s1".into())), Some(Hermes)),
            (area(AreaItem::HermesBot("b".into())), Some(Hermes)),
            (area(AreaItem::HermesRoom("r".into())), Some(Hermes)),
            (area(AreaItem::HermesJobs), Some(Hermes)),
            (area(AreaItem::HermesHidden), Some(Hermes)),
            (area(AreaItem::AllNotes), None),
            (area(AreaItem::Workspace(WorkspaceSection::Tools)), None),
            (area(AreaItem::WorkspaceSections), None),
            (area(AreaItem::Calendar), None),
            (area(AreaItem::Automations), None),
            (area(AreaItem::Terminal("box".into())), None),
            (area(AreaItem::TerminalServers), None),
        ];
        for (selection, want) in table {
            assert_eq!(History::of_selection(&selection), want, "{selection:?}");
        }
        assert_eq!(History::from_id(Hermes.id()), Some(Hermes));
        assert_eq!(History::from_id("elsewhere"), None);
    }

    /// Each setup's destination rows (no New Chat row: compose is a
    /// button), list sections and Go sections (⌘1…), from
    /// the capabilities the daemon reports for it. Go keeps 0.2.0's order
    /// (the areas' own), so each number names what it named before.
    #[test]
    fn each_setup_has_its_top_rows_list_and_go_sections() {
        use crate::stores::areas::visible_areas;
        use TopRow::*;
        use conduit_protocol::Capabilities;
        let admin = Capabilities {
            notes: true,
            channels: true,
            terminal: true,
            workspace: true,
            workspace_models: true,
            calendar: true,
            scheduled_tasks: true,
            ..Default::default()
        };
        // An Open WebUI user without Notes, Workspace or the terminal.
        let user = Capabilities {
            channels: true,
            calendar: true,
            ..Default::default()
        };
        let both = Capabilities {
            hermes: true,
            ..admin.clone()
        };
        let hermes_only = Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        };
        // LibreChat in charge and Direct only report no Open WebUI areas.
        let chats_only = Capabilities::default();
        let pinned = [conduit_protocol::NoteSummary {
            pinned: true,
            ..note("p1")
        }];
        let unpinned = [note("n1")];
        type Row<'a> = (&'a str, &'a Capabilities, Vec<TopRow>, Vec<Area>, Vec<Area>);
        let table: Vec<Row> = vec![
            (
                "admin",
                &admin,
                vec![
                    Notes,
                    Workspace,
                    Calendar,
                    ScheduledTasks,
                    Terminal,
                    Channels,
                ],
                vec![Area::Chats],
                vec![
                    Area::Chats,
                    Area::Notes,
                    Area::Terminal,
                    Area::Channels,
                    Area::Workspace,
                    Area::Calendar,
                    Area::Automations,
                ],
            ),
            (
                "user",
                &user,
                vec![Calendar, Channels],
                vec![Area::Chats],
                vec![Area::Chats, Area::Channels, Area::Calendar],
            ),
            (
                "both",
                &both,
                vec![
                    Notes,
                    Workspace,
                    Calendar,
                    ScheduledTasks,
                    Terminal,
                    Channels,
                ],
                vec![Area::Chats, Area::Hermes],
                vec![
                    Area::Chats,
                    Area::Hermes,
                    Area::Notes,
                    Area::Terminal,
                    Area::Channels,
                    Area::Workspace,
                    Area::Calendar,
                    Area::Automations,
                ],
            ),
            (
                "hermes only",
                &hermes_only,
                vec![HermesJobs, HermesHidden],
                vec![Area::Hermes],
                vec![Area::Hermes],
            ),
            (
                "librechat or direct",
                &chats_only,
                vec![],
                vec![Area::Chats],
                vec![Area::Chats],
            ),
        ];
        for (setup, caps, top, list, go) in table {
            let areas = visible_areas(caps);
            assert_eq!(top_rows(&areas, true), top, "{setup}: top rows");
            assert_eq!(list_areas(&areas, Some(&unpinned)), list, "{setup}: list");
            assert_eq!(areas, go, "{setup}: Go");
            assert!(go.len() <= crate::actions::GO_SECTIONS, "{setup}: ⌘9");
        }
        // Hermes alone on a connection with no scheduled agents: Hidden
        // Chats only.
        assert_eq!(
            top_rows(&visible_areas(&hermes_only), false),
            [HermesHidden]
        );
        // The Notes section shows while a note is pinned, after Chats.
        // Channels is never a section of its own: its channels list under
        // the Channels row.
        let areas = visible_areas(&admin);
        assert_eq!(
            list_areas(&areas, Some(&pinned)),
            [Area::Chats, Area::Notes]
        );
        assert_eq!(list_areas(&areas, None), [Area::Chats]);
        // Each destination stands for its area, and its pane's items.
        for row in TopRow::DESTINATIONS {
            assert_eq!(TopRow::of_area(row.area().unwrap()), Some(row));
        }
        assert_eq!(TopRow::of_item(&AreaItem::AllNotes), Some(Notes));
        assert_eq!(
            TopRow::of_item(&AreaItem::Workspace(WorkspaceSection::Tools)),
            Some(Workspace)
        );
        assert_eq!(
            TopRow::of_item(&AreaItem::Terminal("box".into())),
            Some(Terminal)
        );
        assert_eq!(TopRow::of_item(&AreaItem::Channel("c".into())), None);
    }

    #[test]
    fn the_workspace_row_opens_the_last_section_the_account_may_still_manage() {
        use WorkspaceSection::*;
        assert_eq!(workspace_target(Some(Tools), &[Models, Tools]), Some(Tools));
        // No longer allowed, or none yet: the first allowed.
        assert_eq!(
            workspace_target(Some(Skills), &[Prompts, Tools]),
            Some(Prompts)
        );
        assert_eq!(workspace_target(None, &[Knowledge]), Some(Knowledge));
        assert_eq!(workspace_target(Some(Tools), &[]), None);
        assert_eq!(WorkspaceSection::from_id(Tools.id()), Some(Tools));
        assert_eq!(WorkspaceSection::from_id("calendar"), None);
    }

    fn chat_item(id: &str) -> SidebarItem {
        SidebarItem::Chat {
            chat: chat(id),
            depth: 0,
        }
    }

    // The core's shared cases (`sidebar_sections.json`, the core's
    // `sidebarChatSections`): the sections every chat lands in, and the
    // folder tree. The dated buckets are the desktop's own: every case's
    // chats carry one time, so Recent is one bucket here, in the list's
    // order.

    /// Cases on which the desktop differs from the core, awaiting the
    /// maintainer (see DIFFERENCES.md in the shared-case-files report).
    const SIDEBAR_DIFFERENCES: &[(&str, &str)] = &[
        (
            "folders that are each other's parent stop, and are left out with their chats",
            "the desktop breaks a parent loop and shows the looping folders at the top \
             level with their chats; the core leaves them and their chats out. Awaiting \
             the maintainer, see DIFFERENCES.md",
        ),
        (
            "a folder listed twice does not nest inside itself",
            "the desktop shows a folder id listed twice as two top-level folders (its \
             chats under the first); the core shows it once. Awaiting the maintainer, \
             see DIFFERENCES.md",
        ),
    ];

    #[test]
    fn the_core_shared_sidebar_cases() {
        use crate::shared_cases::{bool_at, cases, same, verdict};
        use serde_json::{Value, json};

        fn described(node: &FolderNode) -> Value {
            json!({
                "id": node.folder.id,
                "chats": node.chats.iter().map(|c| c.id.clone()).collect::<Vec<_>>(),
                "children": node.children.iter().map(described).collect::<Vec<_>>(),
            })
        }
        let results = cases("sidebar_sections.json")
            .iter()
            .map(|case| {
                let f = case.take(&["foldersEnabled", "chats", "folders", "expected"]);
                // The file gives only what the rule reads; the protocol
                // wants a title and a time.
                let chats: Vec<ChatSummary> = f["chats"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|c| {
                        let mut c = c.clone();
                        let o = c.as_object_mut().unwrap();
                        o.entry("title").or_insert(json!(""));
                        o.entry("updatedAtMs").or_insert(json!(0));
                        serde_json::from_value(c).unwrap()
                    })
                    .collect();
                let folders: Vec<FolderSummary> =
                    serde_json::from_value(f["folders"].clone()).unwrap();
                let mut list = list(chats, folders);
                list.folders_enabled = bool_at(f, "foldersEnabled", true);
                let s = build_sidebar(&list, &now());
                let ids =
                    |chats: &[ChatSummary]| chats.iter().map(|c| c.id.clone()).collect::<Vec<_>>();
                let got = json!({
                    "pinned": ids(&s.pinned),
                    "folders": s.folders.iter().map(described).collect::<Vec<_>>(),
                    "recent": s.recent.iter().flat_map(|(_, c)| ids(c)).collect::<Vec<_>>(),
                    "archived": ids(&s.archived),
                });
                (case.name.clone(), same(got, f["expected"].clone()))
            })
            .collect();
        verdict("sidebar_sections.json", results, SIDEBAR_DIFFERENCES);
    }

    /// Cases on which the desktop dates a Hermes room differently from the
    /// core, awaiting the maintainer (see DIFFERENCES.md in the
    /// shared-case-files report).
    const ROOM_ACTIVITY_DIFFERENCES: &[(&str, &str)] = &[
        (
            "yesterday",
            "the desktop says Yesterday, as it does on every row; the core's room \
             row says the weekday. Awaiting the maintainer, see DIFFERENCES.md",
        ),
        (
            "six whole days before",
            "the desktop counts calendar days, so midnight six days back is still a \
             weekday; the core wants the date from six whole days before today \
             began. Awaiting the maintainer, see DIFFERENCES.md",
        ),
    ];

    /// The core's shared cases (`hermes_room_activity.json`): how a Hermes
    /// room's row dates its last activity, which the desktop's room row
    /// takes from [`stamp_for`] (`dates::stamp`).
    #[test]
    fn the_core_shared_room_activity_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};

        let wall = |s: &str| {
            Utc.from_utc_datetime(
                &chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S").unwrap(),
            )
        };
        let results = cases("hermes_room_activity.json")
            .iter()
            .map(|case| {
                let f = case.take(&["now", "at", "kind"]);
                let now = wall(str_at(f, "now").unwrap());
                let at = wall(str_at(f, "at").unwrap()).timestamp_millis();
                let kind = match stamp_for(at, &now) {
                    Stamp::Time => "time",
                    Stamp::Yesterday => "yesterday",
                    Stamp::Weekday(_) => "weekday",
                    Stamp::Date => "date",
                };
                (case.name.clone(), same(kind, str_at(f, "kind").unwrap()))
            })
            .collect();
        verdict(
            "hermes_room_activity.json",
            results,
            ROOM_ACTIVITY_DIFFERENCES,
        );
    }
}

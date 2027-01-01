//! The sidebar as a source list: where the arrow keys move, and what is selected.
//!
//! With the list focused (Tab reaches it, as AppKit's lists), ↑/↓ move the
//! selection itself through the chats, folders and every area's items, and
//! across the areas' headings (a chat or item it lands on opens; a folder
//! or heading is selected without opening), and up from the list's first
//! row onto the top rows above the search field, one continuous source
//! list (a destination it lands on opens; New Chat waits for Return),
//! ← closes a folder or an area,
//! or goes up to the folder or heading holding the row, → opens a folder or
//! an area or steps into it, Home/End go to the ends. The Chats area's own
//! headers and hints are passed over. The list has one selection: the
//! arrows' row while it has focus, else what the main window shows. Pure
//! functions over the flat rows, so they test without a window.
//!
//! A pinned chat in an open folder has two rows, under Pinned and in its
//! folder ([`KeyRow::PinnedInFolder`]). What stands on a row (the cursor,
//! its spoken focus, a range's end, the rename field) names the row; what
//! acts on the chat (opening, a menu, a drag, the chosen chats) names the
//! chat. Where one row has to stand for the chat (⌃Tab's order, the open
//! chat, a reveal, renaming) it is its first listed row: under Pinned while
//! Pinned is open, else in its folder ([`chat_home`]).

use std::collections::BTreeSet;

use conduit_protocol::ChatSummary;

use super::sidebar_model::{HermesGroup, ListGroup, Section, SidebarItem, TopRow, is_being_made};
use crate::stores::navigation::{Area, AreaItem, Selection};

/// A row the keyboard can stand on.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum KeyRow {
    Chat(String),
    /// A pinned chat's row in its folder (its own row is under Pinned).
    PinnedInFolder(String),
    Folder(String),
    /// "Load more" at the end of a page.
    LoadMore,
    /// "Load more" at the end of the archived chats.
    LoadMoreArchived,
    /// An area's heading.
    Area(Area),
    /// The Models or Folders heading.
    Group(ListGroup),
    /// A heading of Hermes's list (Conversations, Archived, Bots, Rooms).
    HermesGroup(HermesGroup),
    /// A project's heading in Hermes's list, by id (`None`: No Project).
    HermesProject(Option<String>),
    /// A pinned model (Return starts a chat with it), by id.
    Model(String),
    /// An item of an area other than Chats.
    Item(AreaItem),
    /// An area's Show All (or Show Less) row.
    ShowAll(Area),
    /// Hermes's connection switcher.
    HermesConnection,
    /// "N scheduled runs hidden": Return shows them, as its Show does.
    HermesScheduledHidden,
    /// A destination row at the list's top.
    Top(TopRow),
    /// One of the chats' own headings (Pinned, a date, Archived): they
    /// stand where the Chats heading did.
    Section(Section),
}

/// Whether `section` heads a group of the account's chats (a keyboard stop).
pub fn chats_section(section: &Section) -> bool {
    matches!(
        section,
        Section::Pinned | Section::Date(_) | Section::Archived
    )
}

impl KeyRow {
    pub fn of(item: &SidebarItem) -> Option<Self> {
        match item {
            SidebarItem::Chat { chat, depth } => Some(Self::chat_row(chat, *depth)),
            SidebarItem::SearchHit(hit) => Some(Self::Chat(hit.chat_id.clone())),
            SidebarItem::Folder { folder, .. } if is_being_made(folder) => None,
            SidebarItem::Folder { folder, .. } => Some(Self::Folder(folder.id.clone())),
            SidebarItem::LoadMore => Some(Self::LoadMore),
            SidebarItem::LoadMoreArchived => Some(Self::LoadMoreArchived),
            SidebarItem::AreaHeader { area, .. } => Some(Self::Area(*area)),
            SidebarItem::GroupHeader { group, .. } => Some(Self::Group(*group)),
            SidebarItem::HermesGroup { group, .. } => Some(Self::HermesGroup(*group)),
            SidebarItem::HermesProject(p) => Some(Self::HermesProject(p.id.clone())),
            SidebarItem::Model(model) => Some(Self::Model(model.id.clone())),
            SidebarItem::AreaRow(row) => Some(Self::Item(row.item.clone())),
            SidebarItem::ShowAll { area, .. } => Some(Self::ShowAll(*area)),
            SidebarItem::HermesConnection { .. } => Some(Self::HermesConnection),
            SidebarItem::HermesScheduledHidden { .. } => Some(Self::HermesScheduledHidden),
            // Drawn in the list, stepped as the top rows ([`navigate_all`]).
            SidebarItem::Header(s, _) if chats_section(s) => Some(Self::Section(*s)),
            SidebarItem::Top { .. }
            | SidebarItem::Header(..)
            | SidebarItem::Hairline
            | SidebarItem::Hint(_)
            | SidebarItem::FolderEmpty { .. }
            | SidebarItem::AreaHint { .. }
            | SidebarItem::NewFolder { .. } => None,
        }
    }

    /// The row standing for what the main window shows, when it is one.
    pub fn of_selection(selection: &Selection) -> Option<Self> {
        match selection {
            Selection::Chat(id) => Some(Self::Chat(id.clone())),
            Selection::Area(item) => Some(Self::Item(item.clone())),
            Selection::New { .. } => None,
        }
    }

    /// The row of chat `chat` drawn at `depth` (a folder's chats are deeper).
    pub fn chat_row(chat: &ChatSummary, depth: usize) -> Self {
        if depth > 0 && chat.pinned {
            Self::PinnedInFolder(chat.id.clone())
        } else {
            Self::Chat(chat.id.clone())
        }
    }

    pub fn chat_id(&self) -> Option<&str> {
        match self {
            Self::Chat(id) | Self::PinnedInFolder(id) => Some(id),
            _ => None,
        }
    }

    /// What the row's hover and drawn element are keyed by: the chat's id,
    /// apart for its row in a folder.
    pub fn hover_key(&self) -> String {
        match self {
            Self::PinnedInFolder(id) => format!("in-folder/{id}"),
            row => row.chat_id().unwrap_or_default().to_string(),
        }
    }

    /// Whether `item` is this row (without building a row for it).
    pub fn is(&self, item: &SidebarItem) -> bool {
        match (self, item) {
            (Self::Chat(id), SidebarItem::Chat { chat, depth }) => {
                chat.id == *id && !(*depth > 0 && chat.pinned)
            }
            (Self::PinnedInFolder(id), SidebarItem::Chat { chat, depth }) => {
                chat.id == *id && *depth > 0 && chat.pinned
            }
            (Self::Chat(id), SidebarItem::SearchHit(hit)) => hit.chat_id == *id,
            (Self::Folder(id), SidebarItem::Folder { folder, .. }) => folder.id == *id,
            (Self::LoadMore, SidebarItem::LoadMore) => true,
            (Self::LoadMoreArchived, SidebarItem::LoadMoreArchived) => true,
            (Self::Area(a), SidebarItem::AreaHeader { area, .. }) => a == area,
            (Self::Group(g), SidebarItem::GroupHeader { group, .. }) => g == group,
            (Self::HermesGroup(g), SidebarItem::HermesGroup { group, .. }) => g == group,
            (Self::HermesProject(id), SidebarItem::HermesProject(p)) => *id == p.id,
            (Self::Model(id), SidebarItem::Model(model)) => model.id == *id,
            (Self::Item(i), SidebarItem::AreaRow(row)) => *i == row.item,
            (Self::ShowAll(a), SidebarItem::ShowAll { area, .. }) => a == area,
            (Self::HermesConnection, SidebarItem::HermesConnection { .. }) => true,
            (Self::HermesScheduledHidden, SidebarItem::HermesScheduledHidden { .. }) => true,
            (Self::Top(t), SidebarItem::Top { row, .. }) => t == row,
            (Self::Section(a), SidebarItem::Header(b, _)) => a == b,
            _ => false,
        }
    }
}

/// The row standing for `selection`: its own when the item has a row in
/// the list, now or once revealed (`has_row`: a pinned note in a closed
/// section or past the first five), else the top row whose pane shows it
/// (every note, a note no section lists, a workspace section, the
/// calendar, scheduled tasks, a terminal), when `top` holds that row.
pub fn row_of_selection(
    selection: &Selection,
    top: &[TopRow],
    has_row: &dyn Fn(&AreaItem) -> bool,
) -> Option<KeyRow> {
    let row = KeyRow::of_selection(selection)?;
    let KeyRow::Item(item) = &row else {
        return Some(row);
    };
    if has_row(item) {
        return Some(row);
    }
    match TopRow::of_item(item).filter(|t| top.contains(t)) {
        Some(t) => Some(KeyRow::Top(t)),
        None => Some(row),
    }
}

/// A key the list answers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ListKey {
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
}

impl ListKey {
    /// GPUI's key name, unmodified.
    pub fn from_key(key: &str) -> Option<Self> {
        Some(match key {
            "up" => Self::Up,
            "down" => Self::Down,
            "left" => Self::Left,
            "right" => Self::Right,
            "home" => Self::Home,
            "end" => Self::End,
            _ => return None,
        })
    }
}

/// What a key does.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ListMove {
    /// The cursor goes to row `index` (a chat there opens).
    Cursor(usize),
    /// The folder opens or closes, the cursor staying on it.
    Toggle(String),
    /// The area opens or closes, the cursor staying on its heading.
    ToggleArea(Area),
    /// The Models or Folders section opens or closes, the cursor staying
    /// on its heading.
    ToggleGroup(ListGroup),
    /// A heading of Hermes's list opens or closes, the cursor staying on it.
    ToggleHermesGroup(HermesGroup),
    /// A project in Hermes's list opens or closes, the cursor staying on it.
    ToggleHermesProject(Option<String>),
    /// One of the chats' own headings opens or closes.
    ToggleSection(Section),
    /// The cursor goes to a top row.
    Top(TopRow),
    /// Nothing to do (the edge of the list).
    Stay,
}

fn depth(item: &SidebarItem) -> usize {
    match item {
        SidebarItem::Chat { depth, .. } | SidebarItem::Folder { depth, .. } => *depth,
        _ => 0,
    }
}

/// The row `cursor` stands on, if it is still listed.
pub fn index_of(rows: &[SidebarItem], cursor: &KeyRow) -> Option<usize> {
    rows.iter().position(|r| cursor.is(r))
}

/// The row standing for chat `id` (see the module's notes): its first
/// listed row, or a search hit for it.
pub fn chat_home(rows: &[SidebarItem], id: &str) -> Option<KeyRow> {
    rows.iter()
        .find(|r| r.chat_id() == Some(id))
        .and_then(KeyRow::of)
}

/// The row of chat `id` the selection stands on: the `cursor`'s when it is
/// a listed row of that chat (the copy just clicked or stepped to), else
/// its [`chat_home`].
pub fn chat_row_near(rows: &[SidebarItem], id: &str, cursor: Option<&KeyRow>) -> Option<KeyRow> {
    cursor
        .filter(|c| c.chat_id() == Some(id) && index_of(rows, c).is_some())
        .cloned()
        .or_else(|| chat_home(rows, id))
}

/// The row Go › `area` (⌘1…) puts the keyboard on: the area's heading;
/// for Chats with no Chats heading listed, its first chat outside the
/// folders, else (every chat is in a folder) the Folders heading, the
/// chats' own section (the caller opens it); with no
/// headings at all (a lone section, shown bare), the first row. `None`
/// when the area has no place in the list.
pub fn go_landing(rows: &[SidebarItem], area: Area) -> Option<usize> {
    if let Some(ix) = index_of(rows, &KeyRow::Area(area)) {
        // Chats with nothing under its heading (every chat filed): its
        // folders, where the chats are.
        let empty = area == Area::Chats && rows.get(ix + 1).is_none_or(heads_a_section);
        match index_of(rows, &KeyRow::Group(ListGroup::Folders)) {
            Some(folders) if empty => return Some(folders),
            _ => return Some(ix),
        }
    }
    // The chats under their own headings (no Chats heading): the first
    // chat outside the folders.
    if area == Area::Chats
        && let Some(ix) = rows
            .iter()
            .position(|r| matches!(r, SidebarItem::Chat { depth: 0, .. }))
    {
        return Some(ix);
    }
    if area == Area::Chats
        && let Some(ix) = index_of(rows, &KeyRow::Group(ListGroup::Folders))
    {
        return Some(ix);
    }
    // Every chat group closed: no row of Chats (the caller opens one),
    // never another area's first row.
    if area == Area::Chats {
        return None;
    }
    if rows.iter().any(heads_a_section) {
        return None;
    }
    rows.iter().position(|r| KeyRow::of(r).is_some())
}

/// The row the cursor starts on when the list takes focus: what the main
/// window shows when it is listed, else the first row.
pub fn initial_cursor(rows: &[SidebarItem], open: Option<&KeyRow>) -> Option<KeyRow> {
    open.filter(|o| index_of(rows, o).is_some())
        .cloned()
        .or_else(|| {
            rows.iter().filter_map(KeyRow::of).find(|k| {
                matches!(
                    k,
                    KeyRow::Chat(_)
                        | KeyRow::PinnedInFolder(_)
                        | KeyRow::Folder(_)
                        | KeyRow::Area(_)
                        | KeyRow::Group(_)
                        | KeyRow::HermesGroup(_)
                        | KeyRow::Item(_)
                        | KeyRow::Model(_)
                )
            })
        })
        // Only a closed date heading left (Today closed, a new chat): it.
        .or_else(|| {
            rows.iter()
                .filter_map(KeyRow::of)
                .find(|k| matches!(k, KeyRow::Section(_)))
        })
}

/// The list's one selection: while the list has focus, the cursor's row
/// when it is still listed (a folder, heading or footer row too); otherwise
/// what the main window shows.
pub fn selection_row(
    rows: &[SidebarItem],
    list_focused: bool,
    cursor: Option<&KeyRow>,
    open: Option<&KeyRow>,
) -> Option<KeyRow> {
    if list_focused && let Some(c) = cursor.filter(|c| index_of(rows, c).is_some()) {
        return Some(c.clone());
    }
    open.cloned()
}

/// Whether `item` heads a section of the list (an area, Models, Folders),
/// not one inside an area's own rows.
fn heads_a_section(item: &SidebarItem) -> bool {
    matches!(
        item,
        SidebarItem::AreaHeader { .. } | SidebarItem::GroupHeader { .. }
    )
}

/// Whether `item` is a heading the keyboard stops on and opens or closes:
/// a section's, or one of Hermes's list (Conversations, Archived, Bots,
/// Rooms, a project), or one of the chats' own (Pinned, a date, Archived). Hermes's
/// Pinned and dates are not stops.
fn is_heading(item: &SidebarItem) -> bool {
    heads_a_section(item)
        || matches!(
            item,
            SidebarItem::HermesGroup { .. } | SidebarItem::HermesProject(_)
        )
        || matches!(item, SidebarItem::Header(s, _) if chats_section(s))
}

/// What opening or closing the section headed by `item` does, if it is a heading.
fn toggle_of(item: &SidebarItem) -> Option<ListMove> {
    match item {
        SidebarItem::AreaHeader { area, .. } => Some(ListMove::ToggleArea(*area)),
        SidebarItem::GroupHeader { group, .. } => Some(ListMove::ToggleGroup(*group)),
        SidebarItem::HermesGroup { group, .. } => Some(ListMove::ToggleHermesGroup(*group)),
        SidebarItem::HermesProject(p) => Some(ListMove::ToggleHermesProject(p.id.clone())),
        SidebarItem::Header(s, _) if chats_section(s) => Some(ListMove::ToggleSection(*s)),
        _ => None,
    }
}

/// Whether the heading at `at` is open: the sections store's flag, which
/// every heading row carries (never read from the rows after it).
fn heading_open(rows: &[SidebarItem], at: usize) -> bool {
    match &rows[at] {
        SidebarItem::Header(_, open) => *open == Some(true),
        SidebarItem::HermesProject(p) => p.expanded,
        item => matches!(
            item,
            SidebarItem::AreaHeader { expanded: true, .. }
                | SidebarItem::GroupHeader { expanded: true, .. }
                | SidebarItem::HermesGroup { expanded: true, .. }
        ),
    }
}

/// The heading of the section row `at` is in, when sections have headings.
fn heading_of(rows: &[SidebarItem], at: usize) -> Option<usize> {
    rows[..at].iter().rposition(is_heading)
}

/// Where `key` takes the cursor from row `at` (none yet: from outside the
/// list, so ↓ lands on the first row and ↑ on the last).
pub fn navigate(rows: &[SidebarItem], at: Option<usize>, key: ListKey) -> ListMove {
    let stops: Vec<usize> = rows
        .iter()
        .enumerate()
        .filter(|(_, r)| KeyRow::of(r).is_some())
        .map(|(i, _)| i)
        .collect();
    let (Some(&first), Some(&last)) = (stops.first(), stops.last()) else {
        return ListMove::Stay;
    };
    let Some(at) = at.filter(|i| stops.contains(i)) else {
        return match key {
            ListKey::Up | ListKey::End => ListMove::Cursor(last),
            _ => ListMove::Cursor(first),
        };
    };
    let next = stops.iter().copied().find(|&i| i > at);
    let prev = stops.iter().rev().copied().find(|&i| i < at);
    match key {
        ListKey::Down => next.map_or(ListMove::Stay, ListMove::Cursor),
        ListKey::Up => prev.map_or(ListMove::Stay, ListMove::Cursor),
        ListKey::Home if at != first => ListMove::Cursor(first),
        ListKey::End if at != last => ListMove::Cursor(last),
        ListKey::Home | ListKey::End => ListMove::Stay,
        ListKey::Right => match &rows[at] {
            SidebarItem::Folder {
                folder,
                expanded: false,
                ..
            } => ListMove::Toggle(folder.id.clone()),
            // Into an open folder: its first row, one level deeper.
            SidebarItem::Folder { depth: d, .. } => next
                .filter(|&n| depth(&rows[n]) > *d)
                .map_or(ListMove::Stay, ListMove::Cursor),
            row if is_heading(row) && !heading_open(rows, at) => {
                toggle_of(row).unwrap_or(ListMove::Stay)
            }
            // Into an open section: its first row (a chats' group heading
            // under the Chats heading counts; another section's does not).
            row if is_heading(row) => next
                .filter(|&n| {
                    !heads_a_section(&rows[n])
                        && !matches!(rows[n], SidebarItem::HermesGroup { .. })
                })
                .map_or(ListMove::Stay, ListMove::Cursor),
            _ => ListMove::Stay,
        },
        ListKey::Left => match &rows[at] {
            SidebarItem::Folder {
                folder,
                expanded: true,
                ..
            } => ListMove::Toggle(folder.id.clone()),
            row if is_heading(row) && heading_open(rows, at) => {
                toggle_of(row).unwrap_or(ListMove::Stay)
            }
            row if is_heading(row) => ListMove::Stay,
            row if depth(row) > 0 => {
                let want = depth(row) - 1;
                rows[..at]
                    .iter()
                    .rposition(|r| matches!(r, SidebarItem::Folder { depth, .. } if *depth == want))
                    .map_or(ListMove::Stay, ListMove::Cursor)
            }
            // A row at an area's top level: up to the area's heading.
            _ => heading_of(rows, at).map_or(ListMove::Stay, ListMove::Cursor),
        },
    }
}

/// Where `key` takes the cursor, the top rows `top` standing above `rows`
/// as the list's first rows: ↑ from the list's first row reaches the last
/// of them, ↓ from the last of them the list's first row, Home the first
/// of them. ← and → do nothing on them (they hold nothing).
pub fn navigate_all(
    top: &[TopRow],
    rows: &[SidebarItem],
    cursor: Option<&KeyRow>,
    key: ListKey,
) -> ListMove {
    let first_top = top.first().map(|t| ListMove::Top(*t));
    let last_top = top.last().map(|t| ListMove::Top(*t));
    let on_top = match cursor {
        Some(KeyRow::Top(t)) => top.iter().position(|x| x == t),
        _ => None,
    };
    if let Some(i) = on_top {
        let into_list = |key| match navigate(rows, None, key) {
            ListMove::Cursor(ix) => Some(ListMove::Cursor(ix)),
            _ => None,
        };
        return match key {
            ListKey::Down => top
                .get(i + 1)
                .map(|t| ListMove::Top(*t))
                .or_else(|| into_list(ListKey::Down))
                .unwrap_or(ListMove::Stay),
            ListKey::Up => i
                .checked_sub(1)
                .map_or(ListMove::Stay, |j| ListMove::Top(top[j])),
            ListKey::Home if i > 0 => ListMove::Top(top[0]),
            // Channels opens and closes as a folder does, and → steps into
            // its open list.
            ListKey::Right if top[i] == TopRow::Channels => match channels_open(rows) {
                Some(false) => ListMove::ToggleArea(Area::Channels),
                Some(true) => into_list(ListKey::Down)
                    .filter(|m| {
                        matches!(m, ListMove::Cursor(ix)
                            if matches!(&rows[*ix], SidebarItem::AreaRow(r) if r.item.area() == Area::Channels))
                    })
                    .unwrap_or(ListMove::Stay),
                None => ListMove::Stay,
            },
            ListKey::Left if top[i] == TopRow::Channels && channels_open(rows) == Some(true) => {
                ListMove::ToggleArea(Area::Channels)
            }
            ListKey::End => into_list(ListKey::End)
                .or_else(|| (i + 1 < top.len()).then(|| last_top.clone()).flatten())
                .unwrap_or(ListMove::Stay),
            ListKey::Home | ListKey::Left | ListKey::Right => ListMove::Stay,
        };
    }
    let at = cursor.and_then(|c| index_of(rows, c));
    // ← from a channel listed under the Channels row: up to that row.
    if key == ListKey::Left
        && let Some(KeyRow::Item(item)) = cursor
        && item.area() == Area::Channels
        && top.contains(&TopRow::Channels)
        && channels_open(rows).is_some()
    {
        return ListMove::Top(TopRow::Channels);
    }
    match (at, key) {
        (None, ListKey::Down | ListKey::Home) => {
            first_top.unwrap_or_else(|| navigate(rows, None, key))
        }
        (Some(_), ListKey::Home) => first_top.unwrap_or_else(|| navigate(rows, at, key)),
        (Some(_), ListKey::Up) => match navigate(rows, at, key) {
            ListMove::Stay => last_top.unwrap_or(ListMove::Stay),
            m => m,
        },
        (None, ListKey::Up | ListKey::End) => match navigate(rows, None, key) {
            ListMove::Stay => last_top.unwrap_or(ListMove::Stay),
            m => m,
        },
        _ => navigate(rows, at, key),
    }
}

/// Whether the Channels row drawn in `rows` is open (`None`: not drawn).
fn channels_open(rows: &[SidebarItem]) -> Option<bool> {
    rows.iter().find_map(|r| match r {
        SidebarItem::Top {
            row: TopRow::Channels,
            expanded,
        } => *expanded,
        _ => None,
    })
}

/// How a click (or ⇧-arrow) picks chats, from its modifiers: as Finder's
/// and Mail's lists, ⌘ adds or removes one row, ⇧ takes in the range from
/// the anchor, ⌘⇧ adds that range to what is selected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pick {
    /// A plain click: this chat alone.
    Only,
    /// ⌘-click: in or out of the selection.
    Toggle,
    /// ⇧-click: the range from the anchor, replacing the rest.
    Range,
    /// ⌘⇧-click: the range from the anchor, added to the rest.
    AddRange,
}

impl Pick {
    pub fn of(platform: bool, shift: bool) -> Self {
        match (platform, shift) {
            (false, false) => Self::Only,
            (true, false) => Self::Toggle,
            (false, true) => Self::Range,
            (true, true) => Self::AddRange,
        }
    }
}

/// What a pick leaves selected.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Picked {
    /// One chat: it opens, and there is no multiple selection.
    Open(String),
    /// Two chats or more; a range starts from row `anchor` next time.
    Many {
        chats: BTreeSet<String>,
        anchor: KeyRow,
    },
    /// Nothing (the last chosen chat was ⌘-clicked away): the open chat
    /// stays open.
    Nothing,
}

/// Every chat from row `from` to row `to` in list order, both ends
/// included (`to` alone when `from`'s chat is not listed), less those
/// `pickable` refuses. A `from` no longer listed is its chat's row nearest
/// `to`; a `to` not listed is its chat's [`chat_home`].
pub fn chat_range(
    rows: &[SidebarItem],
    from: &KeyRow,
    to: &KeyRow,
    pickable: &dyn Fn(&str) -> bool,
) -> Vec<String> {
    let home = || chat_home(rows, to.chat_id()?).and_then(|h| index_of(rows, &h));
    let Some(end) = index_of(rows, to).or_else(home) else {
        return vec![];
    };
    let start = index_of(rows, from)
        .or_else(|| {
            (0..rows.len())
                .filter(|&ix| rows[ix].chat_id() == from.chat_id())
                .min_by_key(|&ix| ix.abs_diff(end))
        })
        .unwrap_or(end);
    let (lo, hi) = (start.min(end), start.max(end));
    rows[lo..=hi]
        .iter()
        .filter_map(|r| KeyRow::of(r)?.chat_id().map(String::from))
        .filter(|id| pickable(id))
        .collect()
}

/// The selection after `how` on row `clicked`. `selected` is the multiple
/// selection there is (if any), `open` the open chat (what ⌘ and ⇧ start
/// from when nothing else is selected), `anchor` the row the last range
/// started from. `pickable` leaves out chats no bulk change can touch (another
/// user's).
pub fn pick(
    rows: &[SidebarItem],
    selected: Option<&BTreeSet<String>>,
    open: Option<&str>,
    anchor: Option<&KeyRow>,
    clicked_row: &KeyRow,
    how: Pick,
    pickable: &dyn Fn(&str) -> bool,
) -> Picked {
    let clicked = clicked_row.chat_id().unwrap_or_default();
    let listed = |id: &str| chat_home(rows, id).is_some();
    // What a ⌘ or ⇧ click adds to: the selection, else the open chat.
    let base = || -> BTreeSet<String> {
        match selected {
            Some(s) => s.clone(),
            None => open
                .filter(|o| listed(o) && pickable(o))
                .map(|o| BTreeSet::from([o.to_string()]))
                .unwrap_or_default(),
        }
    };
    let (chats, anchor) = match how {
        Pick::Only => return Picked::Open(clicked.to_string()),
        Pick::Toggle => {
            let mut set = base();
            if !set.remove(clicked) && pickable(clicked) {
                set.insert(clicked.to_string());
            }
            (set, clicked_row.clone())
        }
        Pick::Range | Pick::AddRange => {
            let from = anchor
                .filter(|a| a.chat_id().is_some_and(listed))
                .cloned()
                .or_else(|| open.and_then(|o| chat_home(rows, o)))
                .unwrap_or_else(|| clicked_row.clone());
            let mut set: BTreeSet<String> = if how == Pick::AddRange {
                base()
            } else {
                BTreeSet::new()
            };
            set.extend(chat_range(rows, &from, clicked_row, pickable));
            (set, from)
        }
    };
    match chats.len() {
        0 => Picked::Nothing,
        1 => Picked::Open(chats.into_iter().next().unwrap_or_default()),
        _ => Picked::Many { chats, anchor },
    }
}

/// The next chat after (`forward`) or before the open one, in the list's
/// order (a chat with two rows at its first), wrapping at the ends as ⌃Tab
/// cycles tabs; from no open chat (or one not listed), the first or the
/// last. `None` without chats.
pub fn step_chat(rows: &[SidebarItem], open: Option<&str>, forward: bool) -> Option<String> {
    let mut seen = BTreeSet::new();
    let chats: Vec<&str> = rows
        .iter()
        .filter_map(SidebarItem::chat_id)
        .filter(|id| seen.insert(*id))
        .collect();
    let last = chats.len().checked_sub(1)?;
    let next = match open.and_then(|o| chats.iter().position(|c| *c == o)) {
        Some(i) if forward => (i + 1) % chats.len(),
        Some(0) => last,
        Some(i) => i - 1,
        None if forward => 0,
        None => last,
    };
    Some(chats[next].to_string())
}

#[cfg(test)]
mod tests;

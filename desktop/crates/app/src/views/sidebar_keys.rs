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

use std::collections::BTreeSet;

use super::sidebar_model::{HermesGroup, ListGroup, Section, SidebarItem, TopRow};
use crate::stores::navigation::{Area, AreaItem, Selection};

/// A row the keyboard can stand on.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum KeyRow {
    Chat(String),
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
            SidebarItem::Chat { chat, depth } if *depth > 0 && chat.pinned => None,
            SidebarItem::Chat { chat, .. } => Some(Self::Chat(chat.id.clone())),
            SidebarItem::SearchHit(hit) => Some(Self::Chat(hit.chat_id.clone())),
            SidebarItem::Folder { folder, .. } => Some(Self::Folder(folder.id.clone())),
            SidebarItem::LoadMore => Some(Self::LoadMore),
            SidebarItem::LoadMoreArchived => Some(Self::LoadMoreArchived),
            SidebarItem::AreaHeader { area, .. } => Some(Self::Area(*area)),
            SidebarItem::GroupHeader { group, .. } => Some(Self::Group(*group)),
            SidebarItem::HermesGroup { group, .. } => Some(Self::HermesGroup(*group)),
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

    pub fn chat_id(&self) -> Option<&str> {
        match self {
            Self::Chat(id) => Some(id),
            _ => None,
        }
    }

    /// Whether `item` is this row (without building a row for it).
    pub fn is(&self, item: &SidebarItem) -> bool {
        match (self, item) {
            (Self::Chat(_), SidebarItem::Chat { .. }) => Self::of(item).as_ref() == Some(self),
            (Self::Chat(id), SidebarItem::SearchHit(hit)) => hit.chat_id == *id,
            (Self::Folder(id), SidebarItem::Folder { folder, .. }) => folder.id == *id,
            (Self::LoadMore, SidebarItem::LoadMore) => true,
            (Self::LoadMoreArchived, SidebarItem::LoadMoreArchived) => true,
            (Self::Area(a), SidebarItem::AreaHeader { area, .. }) => a == area,
            (Self::Group(g), SidebarItem::GroupHeader { group, .. }) => g == group,
            (Self::HermesGroup(g), SidebarItem::HermesGroup { group, .. }) => g == group,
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
/// Rooms), or one of the chats' own (Pinned, a date, Archived). Hermes's
/// Pinned and dates are not stops.
fn is_heading(item: &SidebarItem) -> bool {
    heads_a_section(item)
        || matches!(item, SidebarItem::HermesGroup { .. })
        || matches!(item, SidebarItem::Header(s, _) if chats_section(s))
}

/// What opening or closing the section headed by `item` does, if it is a heading.
fn toggle_of(item: &SidebarItem) -> Option<ListMove> {
    match item {
        SidebarItem::AreaHeader { area, .. } => Some(ListMove::ToggleArea(*area)),
        SidebarItem::GroupHeader { group, .. } => Some(ListMove::ToggleGroup(*group)),
        SidebarItem::HermesGroup { group, .. } => Some(ListMove::ToggleHermesGroup(*group)),
        SidebarItem::Header(s, _) if chats_section(s) => Some(ListMove::ToggleSection(*s)),
        _ => None,
    }
}

/// Whether the heading at `at` is open: the sections store's flag, which
/// every heading row carries (never read from the rows after it).
fn heading_open(rows: &[SidebarItem], at: usize) -> bool {
    match &rows[at] {
        SidebarItem::Header(_, open) => *open == Some(true),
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
    /// Two chats or more; a range starts from `anchor` next time.
    Many {
        chats: BTreeSet<String>,
        anchor: String,
    },
    /// Nothing (the last chosen chat was ⌘-clicked away): the open chat
    /// stays open.
    Nothing,
}

/// Every chat row from `from` to `to` in list order, both ends included
/// (`to` alone when `from` is not listed), less those `pickable` refuses.
pub fn chat_range(
    rows: &[SidebarItem],
    from: &str,
    to: &str,
    pickable: &dyn Fn(&str) -> bool,
) -> Vec<String> {
    let at = |id: &str| index_of(rows, &KeyRow::Chat(id.to_string()));
    let Some(end) = at(to) else {
        return vec![];
    };
    let start = at(from).unwrap_or(end);
    let (lo, hi) = (start.min(end), start.max(end));
    rows[lo..=hi]
        .iter()
        .filter_map(|r| KeyRow::of(r)?.chat_id().map(String::from))
        .filter(|id| pickable(id))
        .collect()
}

/// The selection after `how` on chat `clicked`. `selected` is the multiple
/// selection there is (if any), `open` the open chat (what ⌘ and ⇧ start
/// from when nothing else is selected), `anchor` where the last range
/// started. `pickable` leaves out chats no bulk change can touch (another
/// user's).
pub fn pick(
    rows: &[SidebarItem],
    selected: Option<&BTreeSet<String>>,
    open: Option<&str>,
    anchor: Option<&str>,
    clicked: &str,
    how: Pick,
    pickable: &dyn Fn(&str) -> bool,
) -> Picked {
    let listed = |id: &str| index_of(rows, &KeyRow::Chat(id.to_string())).is_some();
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
            (set, clicked.to_string())
        }
        Pick::Range | Pick::AddRange => {
            let from = anchor
                .filter(|a| listed(a))
                .or(open.filter(|o| listed(o)))
                .unwrap_or(clicked)
                .to_string();
            let mut set: BTreeSet<String> = if how == Pick::AddRange {
                base()
            } else {
                BTreeSet::new()
            };
            set.extend(chat_range(rows, &from, clicked, pickable));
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
/// order, wrapping at the ends as ⌃Tab cycles tabs; from no open chat (or
/// one not listed), the first or the last. `None` without chats.
pub fn step_chat(rows: &[SidebarItem], open: Option<&str>, forward: bool) -> Option<String> {
    let chats: Vec<&str> = rows
        .iter()
        .filter_map(|r| match r {
            SidebarItem::Chat { chat, .. } => Some(chat.id.as_str()),
            SidebarItem::SearchHit(hit) => Some(hit.chat_id.as_str()),
            _ => None,
        })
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
mod tests {
    use conduit_protocol::{ChatSummary, FolderSummary};

    use super::super::sidebar_model::{DateBucket, Hint, Section};
    use super::*;

    fn chat(id: &str, depth: usize) -> SidebarItem {
        SidebarItem::Chat {
            chat: serde_json::from_value::<ChatSummary>(serde_json::json!({
                "id": id,
                "title": id,
                "updatedAtMs": 0,
            }))
            .unwrap(),
            depth,
        }
    }

    fn folder(id: &str, depth: usize, expanded: bool) -> SidebarItem {
        SidebarItem::Folder {
            folder: serde_json::from_value::<FolderSummary>(serde_json::json!({
                "id": id,
                "name": id,
            }))
            .unwrap(),
            depth,
            expanded,
            count: 1,
        }
    }

    /// [Folders] garden (open) › seeds (closed), g1 / [Chats] Pinned: p1 /
    /// Today: t1, t2
    fn rows() -> Vec<SidebarItem> {
        vec![
            SidebarItem::GroupHeader {
                group: ListGroup::Folders,
                expanded: true,
            },
            folder("garden", 0, true),
            folder("seeds", 1, false),
            chat("g1", 1),
            SidebarItem::AreaHeader {
                area: Area::Chats,
                expanded: true,
            },
            SidebarItem::Header(Section::Pinned, Some(true)),
            chat("p1", 0),
            SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
            chat("t1", 0),
            chat("t2", 0),
            SidebarItem::Hint(Hint::NoResults),
        ]
    }

    #[test]
    fn arrows_skip_headers_and_stop_at_the_ends() {
        let r = rows();
        // The sections' headings are stops, and so are the chats' own
        // (Pinned, the dates), which stand where the Chats heading did.
        assert_eq!(navigate(&r, Some(3), ListKey::Down), ListMove::Cursor(4));
        assert_eq!(navigate(&r, Some(4), ListKey::Down), ListMove::Cursor(5));
        assert_eq!(navigate(&r, Some(6), ListKey::Down), ListMove::Cursor(7));
        assert_eq!(navigate(&r, Some(8), ListKey::Up), ListMove::Cursor(7));
        assert_eq!(navigate(&r, Some(9), ListKey::Down), ListMove::Stay);
        assert_eq!(navigate(&r, Some(0), ListKey::Up), ListMove::Stay);
        assert_eq!(navigate(&r, Some(3), ListKey::Home), ListMove::Cursor(0));
        assert_eq!(navigate(&r, Some(3), ListKey::End), ListMove::Cursor(9));
    }

    /// The hidden-runs row is a stop for the arrows (Return shows the
    /// runs), so its Show is reached without Full Keyboard Access.
    #[test]
    fn the_arrows_stop_on_the_hidden_scheduled_runs_row() {
        let r = vec![
            SidebarItem::HermesScheduledHidden { count: 2 },
            SidebarItem::HermesConnection {
                name: "Shed".into(),
                count: 1,
            },
        ];
        assert_eq!(navigate(&r, None, ListKey::Down), ListMove::Cursor(0));
        assert_eq!(navigate(&r, Some(1), ListKey::Up), ListMove::Cursor(0));
        assert_eq!(KeyRow::of(&r[0]), Some(KeyRow::HermesScheduledHidden));
    }

    /// Hermes's Conversations, Archived, Bots and Rooms headings are stops,
    /// as Models' and Folders' are: a closed one is reached and → opens
    /// it; → on an open one steps in; ← from a row under one goes up to it
    /// and ← on it closes it.
    #[test]
    fn hermes_headings_are_stops_that_open_and_close() {
        let heading = |group: HermesGroup, expanded: bool| SidebarItem::HermesGroup {
            group,
            count: 1,
            expanded,
            can_create: false,
        };
        let r = vec![
            SidebarItem::HermesConnection {
                name: "Shed".into(),
                count: 1,
            },
            heading(HermesGroup::Conversations, false),
            heading(HermesGroup::Bots, true),
            SidebarItem::HermesScheduledHidden { count: 2 },
        ];
        assert_eq!(navigate(&r, Some(0), ListKey::Down), ListMove::Cursor(1));
        assert_eq!(
            KeyRow::of(&r[1]),
            Some(KeyRow::HermesGroup(HermesGroup::Conversations))
        );
        assert_eq!(
            navigate(&r, Some(1), ListKey::Right),
            ListMove::ToggleHermesGroup(HermesGroup::Conversations)
        );
        assert_eq!(navigate(&r, Some(1), ListKey::Left), ListMove::Stay);
        assert_eq!(navigate(&r, Some(2), ListKey::Right), ListMove::Cursor(3));
        assert_eq!(navigate(&r, Some(3), ListKey::Left), ListMove::Cursor(2));
        assert_eq!(
            navigate(&r, Some(2), ListKey::Left),
            ListMove::ToggleHermesGroup(HermesGroup::Bots)
        );
        // Go › Hermes on its bare list still lands on its first row.
        assert_eq!(go_landing(&r, Area::Hermes), Some(0));
    }

    #[test]
    fn from_outside_the_list_down_starts_at_the_top_and_up_at_the_bottom() {
        let r = rows();
        assert_eq!(navigate(&r, None, ListKey::Down), ListMove::Cursor(0));
        assert_eq!(navigate(&r, None, ListKey::Up), ListMove::Cursor(9));
        assert_eq!(navigate(&[], None, ListKey::Down), ListMove::Stay);
    }

    #[test]
    fn left_and_right_close_open_and_climb_folders() {
        let r = rows();
        // An open folder closes; a closed one opens.
        assert_eq!(
            navigate(&r, Some(1), ListKey::Left),
            ListMove::Toggle("garden".into())
        );
        assert_eq!(
            navigate(&r, Some(2), ListKey::Right),
            ListMove::Toggle("seeds".into())
        );
        // A row inside a folder goes up to it.
        assert_eq!(navigate(&r, Some(3), ListKey::Left), ListMove::Cursor(1));
        assert_eq!(navigate(&r, Some(2), ListKey::Left), ListMove::Cursor(1));
        // → on an open folder steps into it.
        assert_eq!(navigate(&r, Some(1), ListKey::Right), ListMove::Cursor(2));
        // A top-level chat goes up to its group's heading (Pinned); →
        // does nothing.
        assert_eq!(navigate(&r, Some(6), ListKey::Left), ListMove::Cursor(5));
        assert_eq!(navigate(&r, Some(6), ListKey::Right), ListMove::Stay);
        // The Folders heading closes and steps in as an area's does.
        assert_eq!(
            navigate(&r, Some(0), ListKey::Left),
            ListMove::ToggleGroup(ListGroup::Folders)
        );
        assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
        let mut closed = r.clone();
        closed[0] = SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: false,
        };
        assert_eq!(
            navigate(&closed, Some(0), ListKey::Right),
            ListMove::ToggleGroup(ListGroup::Folders)
        );
        assert_eq!(navigate(&closed, Some(0), ListKey::Left), ListMove::Stay);
    }

    #[test]
    fn the_arrows_select_a_folder_without_opening_it() {
        let r = rows();
        // ↓ from the Folders heading lands on the open Garden folder, then
        // the closed Seeds: both selected as they are, neither toggled.
        assert_eq!(navigate(&r, Some(0), ListKey::Down), ListMove::Cursor(1));
        assert_eq!(navigate(&r, Some(1), ListKey::Down), ListMove::Cursor(2));
        let seeds = KeyRow::Folder("seeds".into());
        let t1 = KeyRow::Chat("t1".into());
        assert_eq!(
            selection_row(&r, true, Some(&seeds), Some(&t1)),
            Some(seeds.clone()),
            "the folder is the one selection while the list has focus"
        );
    }

    #[test]
    fn the_open_chat_is_selected_while_the_list_is_not_focused() {
        let r = rows();
        let seeds = KeyRow::Folder("seeds".into());
        let (t1, t2) = (KeyRow::Chat("t1".into()), KeyRow::Chat("t2".into()));
        assert_eq!(
            selection_row(&r, false, Some(&seeds), Some(&t1)),
            Some(t1.clone())
        );
        // A cursor no longer listed (its folder closed) gives way too.
        let gone = KeyRow::Chat("gone".into());
        assert_eq!(
            selection_row(&r, true, Some(&gone), Some(&t2)),
            Some(t2.clone())
        );
        assert_eq!(selection_row(&r, false, None, None), None);
    }

    fn set(ids: &[&str]) -> BTreeSet<String> {
        ids.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn command_click_adds_to_the_open_chat_and_takes_rows_back_out() {
        let r = rows();
        let any = |_: &str| true;
        assert_eq!(Pick::of(true, false), Pick::Toggle);
        assert_eq!(Pick::of(false, true), Pick::Range);
        assert_eq!(Pick::of(true, true), Pick::AddRange);
        assert_eq!(Pick::of(false, false), Pick::Only);
        // ⌘-click beside the open chat: both selected, anchored on the click.
        let two = pick(&r, None, Some("t1"), None, "p1", Pick::Toggle, &any);
        assert_eq!(
            two,
            Picked::Many {
                chats: set(&["p1", "t1"]),
                anchor: "p1".into()
            }
        );
        // A third, then that one out again.
        let three = pick(
            &r,
            Some(&set(&["p1", "t1"])),
            Some("t1"),
            Some("p1"),
            "g1",
            Pick::Toggle,
            &any,
        );
        assert!(matches!(&three, Picked::Many { chats, .. } if chats == &set(&["g1", "p1", "t1"])));
        // Down to one chat: that one opens, with no multiple selection.
        assert_eq!(
            pick(
                &r,
                Some(&set(&["p1", "t1"])),
                Some("t1"),
                Some("p1"),
                "p1",
                Pick::Toggle,
                &any
            ),
            Picked::Open("t1".into())
        );
        // ⌘-click on the open chat alone deselects everything.
        assert_eq!(
            pick(&r, None, Some("t1"), None, "t1", Pick::Toggle, &any),
            Picked::Nothing
        );
        // A plain click is that chat alone.
        assert_eq!(
            pick(
                &r,
                Some(&set(&["p1", "t1"])),
                Some("t1"),
                None,
                "t2",
                Pick::Only,
                &any
            ),
            Picked::Open("t2".into())
        );
    }

    #[test]
    fn shift_click_takes_in_the_chats_between_in_list_order() {
        let r = rows();
        let any = |_: &str| true;
        // From the open chat (no anchor yet) up to the pinned chat: every
        // chat row between, headers passed over.
        assert_eq!(
            pick(&r, None, Some("t1"), None, "p1", Pick::Range, &any),
            Picked::Many {
                chats: set(&["p1", "t1"]),
                anchor: "t1".into()
            }
        );
        // From a folder's chat across the Chats heading, Pinned and Today.
        assert_eq!(
            pick(&r, None, Some("g1"), None, "t2", Pick::Range, &any),
            Picked::Many {
                chats: set(&["g1", "p1", "t1", "t2"]),
                anchor: "g1".into()
            }
        );
        // A range replaces what was picked; ⌘⇧ adds to it.
        let picked = set(&["p1", "t2"]);
        assert_eq!(
            pick(
                &r,
                Some(&picked),
                Some("t2"),
                Some("g1"),
                "t1",
                Pick::Range,
                &any
            ),
            Picked::Many {
                chats: set(&["g1", "p1", "t1"]),
                anchor: "g1".into()
            }
        );
        assert!(matches!(
            pick(&r, Some(&picked), Some("t2"), Some("g1"), "t1", Pick::AddRange, &any),
            Picked::Many { chats, .. } if chats == set(&["g1", "p1", "t1", "t2"])
        ));
        // Another user's chat is never picked, though the range runs over it.
        let not_g1 = |id: &str| id != "g1";
        assert_eq!(
            chat_range(&r, "g1", "t2", &not_g1),
            vec!["p1".to_string(), "t1".into(), "t2".into()]
        );
        assert_eq!(chat_range(&r, "gone", "t2", &any), vec!["t2".to_string()]);
        assert!(chat_range(&r, "p1", "gone", &any).is_empty());
    }

    #[test]
    fn next_and_previous_chat_follow_the_list_and_wrap() {
        let r = rows();
        // g1, p1, t1, t2: folders and headers passed over.
        assert_eq!(step_chat(&r, Some("g1"), true).as_deref(), Some("p1"));
        assert_eq!(step_chat(&r, Some("p1"), true).as_deref(), Some("t1"));
        assert_eq!(step_chat(&r, Some("t2"), true).as_deref(), Some("g1"));
        assert_eq!(step_chat(&r, Some("g1"), false).as_deref(), Some("t2"));
        assert_eq!(step_chat(&r, Some("t1"), false).as_deref(), Some("p1"));
        // A new chat (none open): the first, or the last going back.
        assert_eq!(step_chat(&r, None, true).as_deref(), Some("g1"));
        assert_eq!(step_chat(&r, None, false).as_deref(), Some("t2"));
        assert_eq!(step_chat(&r, Some("gone"), true).as_deref(), Some("g1"));
        assert_eq!(step_chat(&[], None, true), None);
    }

    #[test]
    fn focus_starts_on_the_open_chat() {
        let r = rows();
        assert_eq!(
            initial_cursor(&r, Some(&KeyRow::Chat("t1".into()))),
            Some(KeyRow::Chat("t1".into()))
        );
        assert_eq!(
            initial_cursor(&r, Some(&KeyRow::Chat("gone".into()))),
            Some(KeyRow::Group(ListGroup::Folders))
        );
        assert_eq!(index_of(&r, &KeyRow::Folder("seeds".into())), Some(2));
        assert_eq!(ListKey::from_key("down"), Some(ListKey::Down));
        assert_eq!(ListKey::from_key("j"), None);
    }

    /// A list holding only a closed date heading (Today closed, a new chat,
    /// no folders or pinned models) still starts on a row: the heading.
    #[test]
    fn focus_starts_on_a_lone_heading() {
        let today = Section::Date(DateBucket::Today);
        let r = vec![SidebarItem::Header(today, Some(false))];
        let cursor = initial_cursor(&r, None);
        assert_eq!(cursor, Some(KeyRow::Section(today)));
        // Right opens it from there.
        assert_eq!(
            navigate(&r, Some(0), ListKey::Right),
            ListMove::ToggleSection(today)
        );
    }

    /// Where Go › an area lands, for each shape the list takes.
    #[test]
    fn go_lands_inside_its_own_section() {
        let heading = |area: Area| SidebarItem::AreaHeader {
            area,
            expanded: true,
        };
        let group = |group: ListGroup, expanded: bool| SidebarItem::GroupHeader { group, expanded };
        let model = SidebarItem::Model(
            serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"}))
                .unwrap(),
        );
        let models = [group(ListGroup::Models, true), model];
        let listed = [
            &models[..],
            &[group(ListGroup::Folders, true), folder("garden", 0, false)],
            &[heading(Area::Chats), chat("c1", 0)],
        ]
        .concat();
        let filed_open = [
            &models[..],
            &[heading(Area::Notes)],
            &[group(ListGroup::Folders, true), folder("garden", 0, false)],
        ]
        .concat();
        let filed_closed = [&models[..], &[group(ListGroup::Folders, false)]].concat();
        let bare = vec![chat("c1", 0), chat("c2", 0)];
        // The chats under their own headings (no Chats heading): Pinned
        // above Folders, the dates below.
        let dated = [
            &models[..],
            &[
                heading(Area::Notes),
                SidebarItem::Header(Section::Pinned, Some(true)),
                chat("p1", 0),
            ],
            &[
                group(ListGroup::Folders, true),
                folder("garden", 0, true),
                chat("f1", 1),
            ],
            &[
                SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
                chat("c1", 0),
            ],
        ]
        .concat();
        // Every chat group closed, no folders, a channel listed under its
        // destination row above them: no row of Chats to land on (never
        // the channel).
        let closed = vec![
            SidebarItem::Top {
                row: TopRow::Channels,
                expanded: Some(true),
            },
            SidebarItem::AreaRow(crate::views::sidebar_model::AreaRow {
                item: AreaItem::Channel("c1".into()),
                title: String::new(),
                updated_at_ms: None,
                unread: 0,
                pinned: false,
                session: None,
                icon: None,
                dimmed: false,
                bot: None,
                room: None,
            }),
            SidebarItem::Header(Section::Pinned, Some(false)),
            SidebarItem::Header(Section::Date(DateBucket::Today), Some(false)),
        ];
        assert_eq!(go_landing(&closed, Area::Chats), None);
        let table: [(&str, &[SidebarItem], Area, Option<KeyRow>); 7] = [
            (
                "Chats listed",
                &listed,
                Area::Chats,
                Some(KeyRow::Area(Area::Chats)),
            ),
            (
                "every chat filed, Folders open, Models and Notes above",
                &filed_open,
                Area::Chats,
                Some(KeyRow::Group(ListGroup::Folders)),
            ),
            (
                "every chat filed, Folders closed",
                &filed_closed,
                Area::Chats,
                Some(KeyRow::Group(ListGroup::Folders)),
            ),
            (
                "a lone section, bare",
                &bare,
                Area::Chats,
                Some(KeyRow::Chat("c1".into())),
            ),
            (
                "the chats under their own headings: the first of them",
                &dated,
                Area::Chats,
                Some(KeyRow::Chat("p1".into())),
            ),
            (
                "another area's heading",
                &filed_open,
                Area::Notes,
                Some(KeyRow::Area(Area::Notes)),
            ),
            ("an area not listed", &listed, Area::Hermes, None),
        ];
        for (shape, rows, area, want) in table {
            let got = go_landing(rows, area).and_then(|ix| KeyRow::of(&rows[ix]));
            assert_eq!(got, want, "{shape}");
        }
    }

    /// [Chats] c1 / [Notes] n1, Show All / [Calendar] (closed)
    fn area_rows() -> Vec<SidebarItem> {
        use crate::views::sidebar_model::AreaRow;
        let row = |item: AreaItem| {
            SidebarItem::AreaRow(AreaRow {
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
            })
        };
        vec![
            SidebarItem::AreaHeader {
                area: Area::Chats,
                expanded: true,
            },
            SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
            chat("c1", 0),
            SidebarItem::AreaHeader {
                area: Area::Notes,
                expanded: true,
            },
            row(AreaItem::Note("n1".into())),
            SidebarItem::ShowAll {
                area: Area::Notes,
                all: false,
            },
            SidebarItem::AreaHeader {
                area: Area::Calendar,
                expanded: false,
            },
        ]
    }

    #[test]
    fn arrows_cross_areas_and_their_headings() {
        let r = area_rows();
        // ↓ from the last chat: the next area's heading, then its item.
        assert_eq!(navigate(&r, Some(2), ListKey::Down), ListMove::Cursor(3));
        assert_eq!(navigate(&r, Some(3), ListKey::Down), ListMove::Cursor(4));
        assert_eq!(navigate(&r, Some(5), ListKey::Down), ListMove::Cursor(6));
        // ↑ from the first chat: its date's heading, a stop, then Chats.
        assert_eq!(navigate(&r, Some(2), ListKey::Up), ListMove::Cursor(1));
        assert_eq!(navigate(&r, Some(1), ListKey::Up), ListMove::Cursor(0));
        // ← on an item goes up to its heading; ← there closes it; → on a
        // closed one opens it, and on an open one steps in.
        assert_eq!(navigate(&r, Some(4), ListKey::Left), ListMove::Cursor(3));
        assert_eq!(navigate(&r, Some(2), ListKey::Left), ListMove::Cursor(1));
        assert_eq!(
            navigate(&r, Some(3), ListKey::Left),
            ListMove::ToggleArea(Area::Notes)
        );
        assert_eq!(
            navigate(&r, Some(6), ListKey::Right),
            ListMove::ToggleArea(Area::Calendar)
        );
        assert_eq!(navigate(&r, Some(6), ListKey::Left), ListMove::Stay);
        assert_eq!(navigate(&r, Some(3), ListKey::Right), ListMove::Cursor(4));
        assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
    }

    #[test]
    fn arrows_run_from_the_list_onto_the_top_rows_and_back() {
        use TopRow::*;
        let top = [Workspace, Notes, Calendar];
        let r = area_rows();
        let at = |row: KeyRow| navigate_all(&top, &r, Some(&row), ListKey::Up);
        // ↑ from the list's first row: the last top row, then up them.
        assert_eq!(at(KeyRow::Area(Area::Chats)), ListMove::Top(Calendar));
        assert_eq!(at(KeyRow::Top(Calendar)), ListMove::Top(Notes));
        assert_eq!(at(KeyRow::Top(Workspace)), ListMove::Stay);
        // ↓ down them, then into the list's first row.
        let down = |row: KeyRow| navigate_all(&top, &r, Some(&row), ListKey::Down);
        assert_eq!(down(KeyRow::Top(Workspace)), ListMove::Top(Notes));
        assert_eq!(down(KeyRow::Top(Calendar)), ListMove::Cursor(0));
        // Inside the list the arrows are the list's own.
        assert_eq!(down(KeyRow::Chat("c1".into())), ListMove::Cursor(3));
        assert_eq!(at(KeyRow::Chat("c1".into())), ListMove::Cursor(1));
        // Home is the first top row; End the list's last row.
        let c1 = KeyRow::Chat("c1".into());
        assert_eq!(
            navigate_all(&top, &r, Some(&c1), ListKey::Home),
            ListMove::Top(Workspace)
        );
        assert_eq!(
            navigate_all(&top, &r, Some(&KeyRow::Top(Notes)), ListKey::End),
            ListMove::Cursor(6)
        );
        // ← and → on a top row: nothing to open or close.
        for key in [ListKey::Left, ListKey::Right] {
            assert_eq!(
                navigate_all(&top, &r, Some(&KeyRow::Top(Notes)), key),
                ListMove::Stay
            );
        }
        // From outside: ↓ the first top row, ↑ the list's last row.
        assert_eq!(
            navigate_all(&top, &r, None, ListKey::Down),
            ListMove::Top(Workspace)
        );
        assert_eq!(
            navigate_all(&top, &r, None, ListKey::Up),
            ListMove::Cursor(6)
        );
        // An empty list (Hermes alone, loading): the top rows still walk.
        assert_eq!(
            navigate_all(&top, &[], Some(&KeyRow::Top(Calendar)), ListKey::Down),
            ListMove::Stay
        );
        assert_eq!(
            navigate_all(&top, &[], None, ListKey::Up),
            ListMove::Top(Calendar)
        );
        // A row the account lost is no stop.
        assert_eq!(
            navigate_all(&[Workspace], &r, Some(&KeyRow::Top(Notes)), ListKey::Down),
            ListMove::Top(Workspace)
        );
        // Every section in Open WebUI's order, one run of ↓ from the top
        // rows to the last chat and ↑ all the way back: the hairline
        // between channel groups and Chats' own headers are passed over.
        use crate::views::sidebar_model::AreaRow;
        let item = |item: AreaItem| {
            SidebarItem::AreaRow(AreaRow {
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
            })
        };
        let open = |area: Area| SidebarItem::AreaHeader {
            area,
            expanded: true,
        };
        let full = vec![
            SidebarItem::GroupHeader {
                group: ListGroup::Models,
                expanded: true,
            },
            SidebarItem::Model(
                serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"}))
                    .unwrap(),
            ),
            open(Area::Notes),
            item(AreaItem::Note("n1".into())),
            open(Area::Channels),
            item(AreaItem::Channel("c1".into())),
            SidebarItem::Hairline,
            item(AreaItem::Channel("d1".into())),
            SidebarItem::GroupHeader {
                group: ListGroup::Folders,
                expanded: true,
            },
            folder("garden", 0, false),
            open(Area::Chats),
            SidebarItem::Header(Section::Pinned, Some(true)),
            chat("p1", 0),
        ];
        let walk = [
            KeyRow::Top(Workspace),
            KeyRow::Top(Notes),
            KeyRow::Top(Calendar),
            KeyRow::Group(ListGroup::Models),
            KeyRow::Model("kestrel".into()),
            KeyRow::Area(Area::Notes),
            KeyRow::Item(AreaItem::Note("n1".into())),
            KeyRow::Area(Area::Channels),
            KeyRow::Item(AreaItem::Channel("c1".into())),
            KeyRow::Item(AreaItem::Channel("d1".into())),
            KeyRow::Group(ListGroup::Folders),
            KeyRow::Folder("garden".into()),
            KeyRow::Area(Area::Chats),
            KeyRow::Section(Section::Pinned),
            KeyRow::Chat("p1".into()),
        ];
        let land = |m: ListMove| match m {
            ListMove::Top(t) => Some(KeyRow::Top(t)),
            ListMove::Cursor(ix) => KeyRow::of(&full[ix]),
            _ => None,
        };
        for pair in walk.windows(2) {
            let down = navigate_all(&top, &full, Some(&pair[0]), ListKey::Down);
            assert_eq!(land(down).as_ref(), Some(&pair[1]), "↓ from {:?}", pair[0]);
            let up = navigate_all(&top, &full, Some(&pair[1]), ListKey::Up);
            assert_eq!(land(up).as_ref(), Some(&pair[0]), "↑ from {:?}", pair[1]);
        }
    }

    /// The chats' own headings (Pinned, the dates, Archived) are stops
    /// where the Chats heading was: ← from an unfiled chat goes to its
    /// group's heading (not to Folders), ← there closes it, → opens a
    /// closed one or steps in, and ↑ ↓ pass through them.
    #[test]
    fn the_chats_own_headings_are_stops() {
        let header = |s: Section, open: bool| SidebarItem::Header(s, Some(open));
        let today = Section::Date(DateBucket::Today);
        let yesterday = Section::Date(DateBucket::Yesterday);
        let week = Section::Date(DateBucket::Previous7Days);
        let r = vec![
            SidebarItem::GroupHeader {
                group: ListGroup::Folders,
                expanded: true,
            },
            folder("f", 0, false),
            header(today, true),
            chat("c1", 0),
            chat("c2", 0),
            header(yesterday, false),
            header(week, true),
            chat("c3", 0),
            SidebarItem::Header(Section::Results, None),
        ];
        assert_eq!(KeyRow::of(&r[2]), Some(KeyRow::Section(today)));
        assert_eq!(KeyRow::of(&r[8]), None, "search results are no stop");
        assert_eq!(navigate(&r, Some(4), ListKey::Left), ListMove::Cursor(2));
        assert_eq!(navigate(&r, Some(7), ListKey::Left), ListMove::Cursor(6));
        assert_eq!(
            navigate(&r, Some(2), ListKey::Left),
            ListMove::ToggleSection(today)
        );
        assert_eq!(navigate(&r, Some(2), ListKey::Right), ListMove::Cursor(3));
        assert_eq!(
            navigate(&r, Some(5), ListKey::Right),
            ListMove::ToggleSection(yesterday)
        );
        assert_eq!(navigate(&r, Some(5), ListKey::Left), ListMove::Stay);
        assert_eq!(navigate(&r, Some(1), ListKey::Down), ListMove::Cursor(2));
        assert_eq!(navigate(&r, Some(3), ListKey::Up), ListMove::Cursor(2));
        assert_eq!(navigate(&r, Some(4), ListKey::Down), ListMove::Cursor(5));
    }

    /// A heading's open state is the store's, carried on its row, never
    /// read from what follows it: a closed last group with Load More (or
    /// the archived Load More) after it is closed (→ opens it, ← leaves it
    /// closed), and an open Archived with only its Load More under it is
    /// open.
    #[test]
    fn a_closed_last_group_before_load_more_reads_as_closed() {
        let today = Section::Date(DateBucket::Today);
        let yesterday = Section::Date(DateBucket::Yesterday);
        for more in [SidebarItem::LoadMore, SidebarItem::LoadMoreArchived] {
            let r = vec![
                SidebarItem::Header(today, Some(true)),
                chat("c1", 0),
                SidebarItem::Header(yesterday, Some(false)),
                more.clone(),
            ];
            assert_eq!(
                navigate(&r, Some(2), ListKey::Right),
                ListMove::ToggleSection(yesterday),
                "{more:?}"
            );
            assert_eq!(
                navigate(&r, Some(2), ListKey::Left),
                ListMove::Stay,
                "{more:?}"
            );
            let archived = vec![
                SidebarItem::Header(Section::Archived, Some(false)),
                more.clone(),
            ];
            assert_eq!(
                navigate(&archived, Some(0), ListKey::Right),
                ListMove::ToggleSection(Section::Archived),
                "{more:?}"
            );
        }
        // Archived open with none of its chats listed yet (its read failed
        // or is on its way), only its Load More under it: still open, so ←
        // closes it and → steps onto its Load More.
        let r = vec![
            SidebarItem::Header(Section::Archived, Some(true)),
            SidebarItem::LoadMoreArchived,
        ];
        assert_eq!(
            navigate(&r, Some(0), ListKey::Left),
            ListMove::ToggleSection(Section::Archived)
        );
        assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
        // Open, its chats under it: ← closes, → steps in.
        let r = vec![
            SidebarItem::Header(today, Some(true)),
            chat("c1", 0),
            SidebarItem::LoadMore,
        ];
        assert_eq!(
            navigate(&r, Some(0), ListKey::Left),
            ListMove::ToggleSection(today)
        );
        assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
    }

    /// Channels opens and closes as a folder does: → opens it or steps
    /// into its channels, ← closes it, and ← from a channel goes back up
    /// to it; the destination rows drawn in the list are no stops of the
    /// list's own.
    #[test]
    fn channels_opens_closes_and_holds_its_channels() {
        use crate::views::sidebar_model::AreaRow;
        use TopRow::*;
        let item = |id: &str| {
            SidebarItem::AreaRow(AreaRow {
                item: AreaItem::Channel(id.into()),
                title: String::new(),
                updated_at_ms: None,
                unread: 0,
                pinned: false,
                session: None,
                icon: None,
                dimmed: false,
                bot: None,
                room: None,
            })
        };
        let top = [Notes, Channels];
        let open = vec![
            SidebarItem::Top {
                row: Notes,
                expanded: None,
            },
            SidebarItem::Top {
                row: Channels,
                expanded: Some(true),
            },
            item("c1"),
            item("d1"),
            SidebarItem::Header(Section::Pinned, Some(true)),
            chat("p1", 0),
        ];
        let on = |rows: &[SidebarItem], row: KeyRow, key| navigate_all(&top, rows, Some(&row), key);
        assert_eq!(
            on(&open, KeyRow::Top(Channels), ListKey::Right),
            ListMove::Cursor(2)
        );
        assert_eq!(
            on(&open, KeyRow::Top(Channels), ListKey::Left),
            ListMove::ToggleArea(Area::Channels)
        );
        assert_eq!(
            on(&open, KeyRow::Top(Channels), ListKey::Down),
            ListMove::Cursor(2)
        );
        for c in ["c1", "d1"] {
            assert_eq!(
                on(
                    &open,
                    KeyRow::Item(AreaItem::Channel(c.into())),
                    ListKey::Left
                ),
                ListMove::Top(Channels),
                "← from {c}"
            );
        }
        assert_eq!(
            on(
                &open,
                KeyRow::Item(AreaItem::Channel("c1".into())),
                ListKey::Up
            ),
            ListMove::Top(Channels)
        );
        assert_eq!(index_of(&open, &KeyRow::Top(Channels)), Some(1));
        assert_eq!(KeyRow::of(&open[0]), None);
        let closed = vec![
            SidebarItem::Top {
                row: Notes,
                expanded: None,
            },
            SidebarItem::Top {
                row: Channels,
                expanded: Some(false),
            },
            SidebarItem::Header(Section::Pinned, Some(true)),
            chat("p1", 0),
        ];
        assert_eq!(
            on(&closed, KeyRow::Top(Channels), ListKey::Right),
            ListMove::ToggleArea(Area::Channels)
        );
        assert_eq!(
            on(&closed, KeyRow::Top(Channels), ListKey::Left),
            ListMove::Stay
        );
        // Another destination holds nothing.
        for key in [ListKey::Left, ListKey::Right] {
            assert_eq!(on(&open, KeyRow::Top(Notes), key), ListMove::Stay);
        }
    }

    #[test]
    fn a_pane_a_top_row_opens_selects_that_row() {
        use TopRow::*;
        let r = area_rows();
        let top = [HermesHidden, Notes, Workspace];
        // n1 is listed; p7 is pinned past the rows drawn (it will be).
        let has_row = |item: &AreaItem| {
            index_of(&r, &KeyRow::Item(item.clone())).is_some()
                || *item == AreaItem::Note("p7".into())
        };
        let of = |item: AreaItem| row_of_selection(&Selection::Area(item), &top, &has_row);
        assert_eq!(of(AreaItem::AllNotes), Some(KeyRow::Top(Notes)));
        assert_eq!(
            of(AreaItem::Workspace(
                crate::stores::navigation::WorkspaceSection::Skills
            )),
            Some(KeyRow::Top(Workspace))
        );
        // A note the section lists is its own row; another, the Notes row.
        assert_eq!(
            of(AreaItem::Note("n1".into())),
            Some(KeyRow::Item(AreaItem::Note("n1".into())))
        );
        assert_eq!(of(AreaItem::Note("n9".into())), Some(KeyRow::Top(Notes)));
        assert_eq!(
            of(AreaItem::Note("p7".into())),
            Some(KeyRow::Item(AreaItem::Note("p7".into())))
        );
        // No Calendar row: no stand-in.
        assert_eq!(
            of(AreaItem::Calendar),
            Some(KeyRow::Item(AreaItem::Calendar))
        );
        // A new chat selects no row (New Chat is a command).
        assert_eq!(
            row_of_selection(&Selection::New { temporary: false }, &top, &has_row),
            None
        );
    }

    #[test]
    fn an_open_item_is_the_selection_and_where_focus_starts() {
        let r = area_rows();
        let note = KeyRow::Item(AreaItem::Note("n1".into()));
        let open = KeyRow::of_selection(&Selection::Area(AreaItem::Note("n1".into())));
        assert_eq!(open.as_ref(), Some(&note));
        assert_eq!(
            selection_row(&r, false, None, open.as_ref()),
            Some(note.clone())
        );
        assert_eq!(initial_cursor(&r, open.as_ref()), Some(note));
        assert_eq!(
            KeyRow::of_selection(&Selection::New { temporary: false }),
            None
        );
        // Nothing open: the first heading.
        assert_eq!(initial_cursor(&r, None), Some(KeyRow::Area(Area::Chats)));
    }
}

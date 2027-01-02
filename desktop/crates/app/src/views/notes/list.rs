//! All Notes: every note, searchable, pinned first, then in the phone's
//! time groups (Today, Yesterday, Previous 7 Days, Previous 30 Days,
//! Older), each group closable as the phone's are. A row shows the note's
//! title, its date and the start of its text, a pin, and who shared it.
//!
//! * **Search** asks the daemon (`notes.list` with the query: the core's
//!   own search, titles and text) as the user types.
//! * **Rows** open the note; a right click (or the row's More button) is
//!   the note's menu (Open, Copy, Pin, Share Access…, Delete…). ↑ and ↓
//!   move through the rows, Return opens one, ⌘⌫ deletes it.
//! * **New Note** (⌘N here) makes a note named for today and opens it.
//! * The list is virtualized ([`gpui_kit::list`]), so thousands of notes
//!   scroll at the display's rate.

use std::collections::HashSet;
use std::rc::Rc;
use std::time::Duration;

use chrono::Local;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, live_text};
use conduit_components::assets::{IconName, icon};
use conduit_components::strings::ActiveStrings as _;
use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::{Button, ClickHandler, IconButton, bare_input};
use conduit_components::views::sidebar::search_pill;
use conduit_protocol::{NoteQuery, NoteSection, NoteSummary, methods};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, ClickEvent, Context, Entity, FocusHandle, Focusable as _, FontWeight, KeyBinding,
    ListAlignment, ListState, MouseButton, MouseDownEvent, Role, SharedString, Subscription, Task,
    Window, actions, div, list, px,
};

use super::{NewNote, NoteCommand};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::navigation::AreaItem;
use crate::views::dates;

pub const NOTES_LIST_CONTEXT: &str = "NotesList";

actions!(
    notes_list,
    [
        SelectPrevious,
        SelectNext,
        OpenSelected,
        IntoSelected,
        DeleteSelected
    ]
);

pub fn bindings() -> Vec<KeyBinding> {
    bindings_on(crate::keymap::KeyOs::CURRENT)
}

/// [`bindings`] for `os`: Delete is ⌘⌫ on the Mac, Delete off it.
pub fn bindings_on(os: crate::keymap::KeyOs) -> Vec<KeyBinding> {
    let c = Some(NOTES_LIST_CONTEXT);
    vec![
        KeyBinding::new("up", SelectPrevious, c),
        KeyBinding::new("down", SelectNext, c),
        KeyBinding::new("enter", OpenSelected, c),
        KeyBinding::new("right", IntoSelected, c),
        KeyBinding::new(
            if os.is_mac() {
                "cmd-backspace"
            } else {
                "delete"
            },
            DeleteSelected,
            c,
        ),
    ]
}

/// A row of the list.
#[derive(Clone, Debug, PartialEq)]
pub enum Row {
    /// A group's heading, with how many it holds and whether it is open.
    Heading {
        group: Group,
        count: usize,
        open: bool,
    },
    Note(NoteSummary),
}

impl Row {
    /// The same heading or note, whatever it now says.
    fn same_row(&self, other: &Row) -> bool {
        match (self, other) {
            (Row::Heading { group: a, .. }, Row::Heading { group: b, .. }) => a == b,
            (Row::Note(a), Row::Note(b)) => a.id == b.id,
            _ => false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Group {
    Pinned,
    Section(NoteSection),
}

/// The rows for `notes` (pinned first, as `notes.list` orders them): the
/// pinned ones, then each time group, a heading before each group that has
/// notes; a closed group shows only its heading. While searching, the
/// matches are one plain list.
pub fn rows(notes: &[NoteSummary], closed: &HashSet<Group>, searching: bool) -> Vec<Row> {
    if searching {
        return notes.iter().cloned().map(Row::Note).collect();
    }
    let mut out = vec![];
    let mut push = |group: Group, members: Vec<&NoteSummary>| {
        if members.is_empty() {
            return;
        }
        let open = !closed.contains(&group);
        out.push(Row::Heading {
            group,
            count: members.len(),
            open,
        });
        if open {
            out.extend(members.into_iter().cloned().map(Row::Note));
        }
    };
    push(Group::Pinned, notes.iter().filter(|n| n.pinned).collect());
    for section in [
        NoteSection::Today,
        NoteSection::Yesterday,
        NoteSection::Previous7Days,
        NoteSection::Previous30Days,
        NoteSection::Older,
    ] {
        push(
            Group::Section(section),
            notes
                .iter()
                // One from a newer conduitd's unknown group goes with the
                // oldest.
                .filter(|n| {
                    !n.pinned
                        && (n.section == section
                            || section == NoteSection::Older && n.section == NoteSection::Unknown)
                })
                .collect(),
        );
    }
    out
}

pub fn group_label(group: Group, l: &L10n) -> String {
    match group {
        Group::Pinned => l.pinned(),
        Group::Section(NoteSection::Today) => l.today(),
        Group::Section(NoteSection::Yesterday) => l.yesterday(),
        Group::Section(NoteSection::Previous7Days) => l.previous7_days(),
        Group::Section(NoteSection::Previous30Days) => l.previous30_days(),
        Group::Section(NoteSection::Older | NoteSection::Unknown) => l.older(),
    }
}

/// `preview` without the note's title at its start (a note whose text
/// opens with its title, as Notes leaves it out of the row).
pub fn without_title(preview: &str, title: &str) -> String {
    let title = title.trim();
    if !title.is_empty()
        && let Some(rest) = preview.get(..title.len())
        && rest.eq_ignore_ascii_case(title)
    {
        return preview[title.len()..].trim_start().to_string();
    }
    preview.to_string()
}

/// The start of a note's text without its markdown, on one line.
pub fn plain_preview(markdown: &str) -> String {
    let mut out = String::new();
    for line in markdown.lines() {
        let mut line = line.trim();
        for prefix in [
            "- [ ] ", "- [x] ", "* [ ] ", "* [x] ", "- ", "* ", "+ ", "> ",
        ] {
            if let Some(rest) = line.strip_prefix(prefix) {
                line = rest;
                break;
            }
        }
        line = line.trim_start_matches('#').trim_start();
        if let Some((n, rest)) = line.split_once(". ")
            && !n.is_empty()
            && n.chars().all(|c| c.is_ascii_digit())
        {
            line = rest;
        }
        if line.starts_with("```") || line.is_empty() {
            continue;
        }
        // [text](url) → text; emphasis and code marks go.
        let mut text = String::with_capacity(line.len());
        let mut rest = line;
        while let Some(open) = rest.find('[') {
            text.push_str(&rest[..open]);
            let after = &rest[open + 1..];
            match (after.find(']'), after.find("](")) {
                (Some(close), Some(link)) if close == link => {
                    text.push_str(&after[..close]);
                    let tail = &after[close + 2..];
                    rest = tail.find(')').map_or("", |e| &tail[e + 1..]);
                }
                _ => {
                    text.push('[');
                    rest = after;
                }
            }
        }
        text.push_str(rest);
        let text: String = text
            .chars()
            .filter(|c| !matches!(c, '*' | '_' | '`' | '~'))
            .collect();
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(text.trim());
        if out.len() > 160 {
            break;
        }
    }
    out
}

pub struct NotesList {
    stores: Stores,
    search: Entity<InputState>,
    query: String,
    /// The search's matches (None: not searching, or not answered yet).
    results: Option<Vec<NoteSummary>>,
    /// The query `results` answers (None while a search is out), and how
    /// many searches have answered: "No Notes Found" is said once per
    /// answer, when it comes.
    answered: Option<String>,
    answers: u64,
    /// The search for `query` failed: that nothing was found isn't known.
    search_failed: bool,
    closed: HashSet<Group>,
    rows: Vec<Row>,
    /// The query [`Self::rows`] answer, empty for all notes: the last one's while a
    /// search is out.
    rows_of: String,
    list: ListState,
    /// The row the arrows are on (a note's id).
    cursor: Option<String>,
    /// Drawn as the column beside a note: one-line rows.
    column: bool,
    /// A note opened before its row was listed: revealed once it is.
    reveal: Option<String>,
    /// The open note the list last followed (None once it was closed, so
    /// the same note opened again is followed afresh).
    followed: Option<String>,
    hovered: Option<String>,
    focus: FocusHandle,
    revision: u64,
    _search: Option<Task<()>>,
    _subscriptions: Vec<Subscription>,
}

impl NotesList {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let placeholder = cx.l10n().desktop_search();
        let search = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        let subscriptions = vec![
            cx.observe(&stores.areas, |this, _, cx| {
                this.refresh_search(false, cx);
                this.rebuild(cx);
            }),
            cx.subscribe_in(&search, window, |this, input, e: &InputEvent, _, cx| {
                match e {
                    InputEvent::Change => {
                        let query = input.read(cx).value().to_string();
                        this.set_query(query, cx);
                    }
                    // Return in the field opens the note the arrows are on
                    // (↓ from the field moves to the first match).
                    InputEvent::PressEnter { .. } => {
                        if let Some(id) = this.cursor.clone() {
                            this.open(&id, cx);
                        }
                    }
                    _ => {}
                }
            }),
        ];
        let mut this = Self {
            stores,
            search,
            query: String::new(),
            results: None,
            answered: None,
            answers: 0,
            search_failed: false,
            closed: HashSet::new(),
            rows: vec![],
            rows_of: String::new(),
            list: ListState::new(0, ListAlignment::Top, px(600.)),
            cursor: None,
            column: false,
            reveal: None,
            followed: None,
            hovered: None,
            focus: cx.focus_handle(),
            revision: 0,
            _search: None,
            _subscriptions: subscriptions,
        };
        this.rebuild(cx);
        this
    }

    /// The pane came into view: the list is fresh.
    pub fn shown(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.stores.areas.update(cx, |a, cx| {
            a.refresh(crate::stores::navigation::Area::Notes, cx)
        });
    }

    /// The note the list has selected (the keyboard's row).
    pub fn selected(&self) -> Option<&str> {
        self.cursor.as_deref()
    }

    /// A note opened anywhere (the sidebar, a link, Back) is the list's
    /// selection, its row scrolled into view.
    pub fn follow_open(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.cursor.as_deref() == Some(id)
            && self.followed.as_deref() == Some(id)
            && self.reveal.is_none()
        {
            return;
        }
        self.followed = Some(id.to_string());
        self.cursor = Some(id.to_string());
        self.reveal = Some(id.to_string());
        self.apply_reveal(false);
        cx.notify();
    }

    /// The note was closed: a row still waiting to be revealed is not, and
    /// the same note opened again is revealed again.
    pub fn note_closed(&mut self) {
        self.reveal = None;
        self.followed = None;
    }

    /// Scrolls the row waiting to be revealed into view, once it is listed.
    /// Right after the list was reset its rows are not measured yet, so the
    /// row is put at the top instead.
    fn apply_reveal(&mut self, reset: bool) {
        let Some(id) = self.reveal.as_deref() else {
            return;
        };
        if let Some(ix) = self
            .rows
            .iter()
            .position(|r| matches!(r, Row::Note(n) if n.id == id))
        {
            if reset {
                self.list.scroll_to(gpui_kit::ListOffset {
                    item_ix: ix,
                    offset_in_item: px(0.),
                });
            } else {
                self.list.scroll_to_reveal_item(ix);
            }
            self.reveal = None;
        }
    }

    /// Whether the list is the column beside the note open.
    fn beside_note(&self, window: &Window, cx: &App) -> bool {
        let open = matches!(
            self.stores.navigation.read(cx).selected_item(),
            Some(AreaItem::Note(_))
        );
        super::columns::shown(crate::views::main_window::PaneWidth::of(window, cx), open)
            == super::columns::Shown::Both
    }

    pub fn rows(&self) -> &[Row] {
        &self.rows
    }

    /// The list's scroll state (the perf fixture scrolls it).
    pub fn list_state(&self) -> &ListState {
        &self.list
    }

    pub fn is_searching(&self) -> bool {
        !self.query.trim().is_empty()
    }

    /// Searches for `query` (the E2E types it into the field instead).
    pub fn set_query(&mut self, query: String, cx: &mut Context<Self>) {
        self.query = query;
        if !self.is_searching() {
            self.results = None;
            self._search = None;
            self.rebuild(cx);
            return;
        }
        self.refresh_search(true, cx);
    }

    /// The search field, for the E2E.
    pub fn search_field(&self) -> &Entity<InputState> {
        &self.search
    }

    /// Searches again for the query: `asked` by the user (typing), or
    /// re-read as the notes changed. Only an asked search's answer is
    /// heard, or a re-read that replaces one still out.
    fn refresh_search(&mut self, asked: bool, cx: &mut Context<Self>) {
        if !self.is_searching() {
            return;
        }
        let heard = asked || self.answered.is_none();
        if asked {
            // Until this search's own answer comes, nothing has answered
            // it (even a query typed back to one answered before).
            self.answered = None;
        }
        let rpc = self.stores.connection.read(cx).rpc();
        let query = self.query.clone();
        let task = cx.spawn(async move |this, cx| {
            // A pause while typing, then the search.
            cx.background_executor()
                .timer(Duration::from_millis(150))
                .await;
            let result = rpc
                .call::<methods::NotesList>(&NoteQuery {
                    query: query.clone(),
                })
                .await;
            let _ = this.update(cx, |this, cx| {
                if this.query != query {
                    return;
                }
                match result {
                    Ok(list) => {
                        this.search_failed = false;
                        this.results = Some(list.notes);
                        this.answered = Some(query);
                        if heard {
                            this.answers += 1;
                        }
                    }
                    Err(e) => {
                        log::warn!("notes.list (search): {e}");
                        // Matches held for this query stay.
                        if heard {
                            this.results = None;
                            this.search_failed = true;
                        }
                    }
                }
                this.rebuild(cx);
            });
        });
        self._search = Some(task);
    }

    fn rebuild(&mut self, cx: &mut Context<Self>) {
        let searching = self.is_searching();
        let notes: Vec<NoteSummary> = if searching {
            self.results.clone().unwrap_or_default()
        } else {
            self.stores.areas.read(cx).notes.clone().unwrap_or_default()
        };
        let of = match searching {
            true => self.answered.clone(),
            false => Some(String::new()),
        };
        let another = of.is_some_and(|of| std::mem::replace(&mut self.rows_of, of.clone()) != of);
        let rows = rows(&notes, &self.closed, searching);
        if another || rows != self.rows {
            // At the very top the list stays there, and shows what comes in above, as
            // what another search found does. Further down the first row in sight that
            // is still there stays where it is (a reveal still waiting wins).
            let top = self.list.logical_scroll_top();
            let scrolled = !another && (top.item_ix > 0 || top.offset_in_item > px(0.));
            let kept = self
                .rows
                .iter()
                .enumerate()
                .skip(if scrolled {
                    top.item_ix
                } else {
                    self.rows.len()
                })
                .find_map(|(ix, was)| {
                    let item_ix = rows.iter().position(|r| r.same_row(was))?;
                    let within = ix == top.item_ix;
                    Some(gpui_kit::ListOffset {
                        item_ix,
                        offset_in_item: if within { top.offset_in_item } else { px(0.) },
                    })
                });
            self.rows = rows;
            self.list.reset(self.rows.len());
            if let Some(kept) = kept {
                self.list.scroll_to(kept);
            }
            self.revision += 1;
            self.apply_reveal(true);
        }
        cx.notify();
    }

    fn toggle_group(&mut self, group: Group, cx: &mut Context<Self>) {
        if !self.closed.remove(&group) {
            self.closed.insert(group);
        }
        self.rebuild(cx);
    }

    fn note_ids(&self) -> Vec<String> {
        self.rows
            .iter()
            .filter_map(|r| match r {
                Row::Note(n) => Some(n.id.clone()),
                Row::Heading { .. } => None,
            })
            .collect()
    }

    fn step(&mut self, forward: bool, window: &Window, cx: &mut Context<Self>) {
        let ids = self.note_ids();
        if ids.is_empty() {
            return;
        }
        let at = self
            .cursor
            .as_ref()
            .and_then(|c| ids.iter().position(|i| i == c));
        let next = match (at, forward) {
            (None, true) => 0,
            (None, false) => ids.len() - 1,
            (Some(i), true) => (i + 1).min(ids.len() - 1),
            (Some(i), false) => i.saturating_sub(1),
        };
        self.cursor = Some(ids[next].clone());
        if let Some(ix) = self
            .rows
            .iter()
            .position(|r| matches!(r, Row::Note(n) if n.id == ids[next]))
        {
            self.list.scroll_to_reveal_item(ix);
        }
        // Beside a note, the note follows the row (Notes' and Mail's
        // column), each row passed in place of the last.
        if self.beside_note(window, cx) {
            let item = AreaItem::Note(ids[next].clone());
            self.stores
                .navigation
                .update(cx, |n, cx| n.show_in_place(item, cx));
        }
        cx.notify();
    }

    fn open(&mut self, id: &str, cx: &mut Context<Self>) {
        self.cursor = Some(id.to_string());
        let item = AreaItem::Note(id.to_string());
        self.stores
            .navigation
            .update(cx, |n, cx| n.open_item(item, cx));
    }

    fn open_selected(&mut self, window: &Window, cx: &mut Context<Self>) {
        let Some(id) = self.cursor.clone() else {
            return;
        };
        // Beside its note, Return (→) goes into it.
        let shown = matches!(
            self.stores.navigation.read(cx).selected_item(),
            Some(AreaItem::Note(open)) if *open == id
        );
        if shown && self.beside_note(window, cx) {
            cx.emit(ListEvent::IntoNote);
        } else {
            self.open(&id, cx)
        }
    }

    pub(crate) fn menu(
        &mut self,
        note: &NoteSummary,
        position: gpui_kit::Point<gpui_kit::Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // Beside a note, its row stays selected (the menu is for this one).
        if !self.beside_note(window, cx) {
            self.cursor = Some(note.id.clone());
        }
        let l = cx.l10n().clone();
        super::note_menu(note, &l).show(position, window, cx);
        cx.notify();
    }

    fn render_row(&mut self, ix: usize, cx: &mut Context<Self>) -> gpui_kit::AnyElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let Some(row) = self.rows.get(ix).cloned() else {
            return div().into_any_element();
        };
        match row {
            Row::Heading { group, count, open } => {
                heading_row(group, count, open, &t, &l, cx).into_any_element()
            }
            Row::Note(note) => self.note_row(&note, &t, &l, cx).into_any_element(),
        }
    }

    fn note_row(
        &mut self,
        note: &NoteSummary,
        t: &ConduitTheme,
        l: &L10n,
        cx: &mut Context<Self>,
    ) -> gpui_kit::Stateful<gpui_kit::Div> {
        let r = t.roles;
        let selected = self.cursor.as_deref() == Some(note.id.as_str());
        let hovered = self.hovered.as_deref() == Some(note.id.as_str());
        let title = if note.title.trim().is_empty() {
            l.untitled()
        } else {
            note.title.clone()
        };
        let (date, spoken_date) = dates::stamp(note.updated_at_ms, &Local::now(), l);
        let preview = without_title(&plain_preview(&note.preview), &note.title);
        let mut label = format!("{title}, {spoken_date}");
        if note.pinned {
            label.push_str(&format!(", {}", l.pinned()));
        }
        if let Some(owner) = &note.owner {
            label.push_str(&format!(", {}", l.shared_folder_owner(owner)));
        }
        if read_only(note) {
            label.push_str(&format!(", {}", l.read_only()));
        }
        if !preview.is_empty() {
            label.push_str(&format!(", {preview}"));
        }
        let (id, hover_id, menu_note, open_id) = (
            note.id.clone(),
            note.id.clone(),
            note.clone(),
            note.id.clone(),
        );
        let more_note = note.clone();
        let more: ClickHandler = {
            let this = cx.entity().downgrade();
            Rc::new(move |e: &ClickEvent, window: &mut Window, cx: &mut App| {
                cx.stop_propagation();
                let (note, position) = (more_note.clone(), e.position());
                this.update(cx, |s, cx| s.menu(&note, position, window, cx))
                    .ok();
            })
        };
        // On the selection, secondary text takes the selected row's colour
        // (AA on the wash under any accent).
        let (subtle, faint) = if selected {
            (r.selected_text_subtle, r.selected_text_subtle)
        } else {
            (r.text_subtle, r.text_faint)
        };
        // The column beside a note: one line, the title and its date (SPEC
        // "Chat Row"); "…" in the date's place on hover. The name keeps
        // the date, pinned and the text.
        let one_line = self.column.then(|| {
            div()
                .w_full()
                .h(px(t.metrics.row_height))
                .flex()
                .items_center()
                .gap(px(5.))
                .px(px(8.))
                .rounded(px(10.))
                .when(selected, |d| d.bg(r.selected))
                .when(hovered && !selected, |d| d.bg(r.hover))
                .when(note.pinned, |d| d.child(icon(IconName::Pin, 10., faint)))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .text_size(px(t.metrics.row_title))
                        .text_color(r.text)
                        .child(title.clone()),
                )
                .child(if hovered {
                    IconButton::new(
                        SharedString::from(format!("notes-row-more-{}", note.id)),
                        IconName::Ellipsis,
                        l.desktop_more_actions_for(&format!("\u{201c}{}\u{201d}", note.title)),
                    )
                    .size(24., 15.)
                    .tooltip(l.more())
                    .on_click(more.clone())
                    .into_any_element()
                } else {
                    div()
                        .flex_none()
                        .text_size(px(t.metrics.row_meta))
                        .text_color(faint)
                        .child(date.clone())
                        .into_any_element()
                })
        });
        div()
            .id(SharedString::from(format!("notes-row-{id}")))
            .role(Role::ListBoxOption)
            .aria_label(SharedString::from(label))
            .aria_selected(selected)
            .w_full()
            .px(px(if self.column { 8. } else { 16. }))
            .child(match one_line {
                Some(row) => row.into_any_element(),
                None => div()
                    .w_full()
                    .flex()
                    .items_start()
                    .gap(px(10.))
                    .px(px(12.))
                    .py(px(9.))
                    .rounded(px(10.))
                    .when(selected, |d| d.bg(r.selected))
                    .when(hovered && !selected, |d| d.bg(r.hover))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(2.))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap(px(6.))
                                    .when(note.pinned, |d| {
                                        d.child(icon(IconName::Pin, 12., subtle))
                                    })
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_w_0()
                                            .truncate()
                                            .text_size(px(t.metrics.body))
                                            .font_weight(FontWeight::SEMIBOLD)
                                            .text_color(r.text)
                                            .child(title),
                                    ),
                            )
                            .child(
                                div()
                                    .flex()
                                    .gap(px(8.))
                                    .text_size(px(t.metrics.small + 0.5))
                                    .child(div().flex_none().text_color(r.text).child(date))
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_w_0()
                                            .truncate()
                                            .text_color(subtle)
                                            .child(if preview.is_empty() {
                                                l.desktop_note_no_text()
                                            } else {
                                                preview
                                            }),
                                    ),
                            )
                            .when(note.owner.is_some() || read_only(note), |d| {
                                // Who shared it, and that it only reads, as
                                // the phone's row badges it.
                                let mut line = note
                                    .owner
                                    .as_ref()
                                    .map(|o| l.shared_folder_owner(o))
                                    .unwrap_or_default();
                                if read_only(note) {
                                    if !line.is_empty() {
                                        line.push_str(" \u{00b7} ");
                                    }
                                    line.push_str(&l.read_only());
                                }
                                d.child(
                                    div()
                                        .flex()
                                        .items_center()
                                        .gap(px(4.))
                                        .text_size(px(t.metrics.small))
                                        .text_color(subtle)
                                        .child(icon(IconName::Users, 11., subtle))
                                        .child(line),
                                )
                            })
                            .when(note.conflict_copy, |d| {
                                d.child(
                                    div()
                                        .text_size(px(t.metrics.small))
                                        .text_color(subtle)
                                        .child(l.note_conflict_copy_badge()),
                                )
                            }),
                    )
                    .child(
                        div()
                            .flex_none()
                            .opacity(if hovered || selected { 1. } else { 0. })
                            .child(
                                IconButton::new(
                                    SharedString::from(format!("notes-row-more-{}", note.id)),
                                    IconName::Ellipsis,
                                    l.desktop_more_actions_for(&format!(
                                        "\u{201c}{}\u{201d}",
                                        note.title
                                    )),
                                )
                                .size(24., 14.)
                                .tooltip(l.more())
                                .on_click(more),
                            ),
                    )
                    .into_any_element(),
            })
            .on_hover(cx.listener(move |this, on: &bool, _, cx| {
                let id = hover_id.clone();
                if *on {
                    this.hovered = Some(id);
                } else if this.hovered.as_deref() == Some(id.as_str()) {
                    this.hovered = None;
                }
                cx.notify();
            }))
            .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.open(&open_id, cx)))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |this, e: &MouseDownEvent, window, cx| {
                    cx.stop_propagation();
                    this.menu(&menu_note, e.position, window, cx)
                }),
            )
    }
}

/// Whether the server says that `note` may only be read. Until it has said
/// either, nothing is claimed.
fn read_only(note: &NoteSummary) -> bool {
    !note.can_edit && !note.access_unverified
}

fn heading_row(
    group: Group,
    count: usize,
    open: bool,
    t: &ConduitTheme,
    l: &L10n,
    cx: &mut Context<NotesList>,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let r = t.roles;
    let label = group_label(group, l);
    let key = match group {
        Group::Pinned => "pinned".to_string(),
        Group::Section(s) => format!("{s:?}").to_lowercase(),
    };
    div()
        .id(SharedString::from(format!("notes-group-{key}")))
        .role(Role::Heading)
        .aria_level(2)
        .aria_expanded(open)
        .aria_label(SharedString::from(format!("{label}, {count}")))
        .w_full()
        .px(px(22.))
        .pt(px(10.))
        .cursor_pointer()
        .child(
            conduit_components::views::primitives::heading_face(
                label.into(),
                Some(if open { 1. } else { 0. }),
                Some(count.to_string().into()),
                t,
            )
            .id("face")
            .hover(move |s| s.bg(r.hover))
            .active(move |s| s.bg(r.pressed)),
        )
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.toggle_group(group, cx)))
}

/// What the list asks of the Notes area it is in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ListEvent {
    /// Return (→) beside the note open: the keyboard goes into it.
    IntoNote,
}

impl gpui_kit::EventEmitter<ListEvent> for NotesList {}

impl gpui_kit::Focusable for NotesList {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

/// What All Notes shows before its rows: the notes, that they are being
/// read, or that the read failed (Try Again) while none are held.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shown {
    Notes,
    Loading,
    Failed,
}

pub fn shown_state(loaded: bool, failed: bool) -> Shown {
    match (loaded, failed) {
        (true, _) => Shown::Notes,
        (false, true) => Shown::Failed,
        (false, false) => Shown::Loading,
    }
}

impl Render for NotesList {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let r = t.roles;
        let loaded = self.stores.areas.read(cx).notes.is_some();
        let searching = self.is_searching();
        let empty = self.rows.is_empty();
        let new_note: ClickHandler =
            Rc::new(|_, window, cx| window.dispatch_action(Box::new(NewNote), cx));
        let focused = self.search.read(cx).focus_handle(cx).is_focused(window);
        let clear: Option<ClickHandler> = (!self.query.is_empty()).then(|| {
            let this = cx.entity().downgrade();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                this.update(cx, |s, cx| {
                    s.search.update(cx, |i, cx| i.set_value("", window, cx));
                    s.set_query(String::new(), cx);
                })
                .ok();
            }) as ClickHandler
        });
        // Beside a note, the 280 pt column: one-line rows (remeasured when
        // that changes), and New Note in the header's pair instead.
        let column = self.beside_note(window, cx);
        if column != self.column {
            // Remeasured, the same row kept at the top.
            self.column = column;
            let top = self.list.logical_scroll_top();
            self.list.reset(self.rows.len());
            self.list.scroll_to(top);
        }
        // Beside an empty note area no row is selected (however the list
        // came to be there: Back, or a window widened).
        let open = matches!(
            self.stores.navigation.read(cx).selected_item(),
            Some(AreaItem::Note(_))
        );
        if column && !open {
            self.cursor = None;
        }
        crate::views::forms::follow_placeholder(&self.search, l.desktop_search(), window, cx);
        let new_keys =
            crate::keymap::shown(&crate::keymap::area_stroke(crate::keymap::AreaKey::NewNote));
        let header = div()
            .w_full()
            .flex()
            .items_center()
            .gap(px(if column { 6. } else { 10. }))
            .px(px(if column { 12. } else { 28. }))
            .pt(px(6.))
            .pb(px(10.))
            .child(
                div().flex_1().min_w_0().child(
                    search_pill(
                        Some(
                            bare_input(&self.search, l.desktop_search_notes(), t.metrics.control)
                                .accessibility_id("notes-search-field")
                                .into_any_element(),
                        ),
                        focused,
                        &t,
                        cx.strings(),
                        None,
                    )
                    .when_some(clear, |d, clear| {
                        d.child(
                            IconButton::new(
                                "notes-search-clear",
                                IconName::CircleX,
                                l.desktop_clear_search(),
                            )
                            .size(20., 13.)
                            .on_click(clear),
                        )
                    }),
                ),
            )
            .when(!column, |d| {
                d.child(
                    Button::new("notes-new", l.desktop_new_note())
                        .icon(IconName::SquarePen)
                        .shortcut(new_keys)
                        .on_click(new_note.clone()),
                )
            });
        let shown = shown_state(
            loaded,
            self.stores
                .areas
                .read(cx)
                .failed
                .contains(&crate::stores::navigation::Area::Notes),
        );
        let search_failed = searching && self.search_failed;
        let body = if shown == Shown::Failed || search_failed {
            // The notes could not be read (and none are held), or searched: a
            // line and its Try Again, not "Loading" for ever or none found.
            let text = if search_failed {
                l.desktop_notes_search_failed()
            } else {
                l.failed_to_load_notes()
            };
            let areas = self.stores.areas.downgrade();
            let this = cx.entity().downgrade();
            div()
                .id("notes-failed")
                .flex_1()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(10.))
                .child(
                    div()
                        .id("notes-failed-text")
                        .role(gpui_kit::Role::Status)
                        .aria_label(SharedString::from(text.clone()))
                        .text_color(r.text_subtle)
                        .child(text),
                )
                .child(
                    Button::new("notes-retry", l.desktop_try_again()).on_click(Rc::new(
                        move |_, _, cx| {
                            if search_failed {
                                let _ = this.update(cx, |s, cx| s.refresh_search(true, cx));
                                return;
                            }
                            let _ = areas.update(cx, |a, cx| {
                                a.refresh(crate::stores::navigation::Area::Notes, cx)
                            });
                        },
                    )),
                )
                .into_any_element()
        } else if shown == Shown::Loading {
            div()
                .flex_1()
                .flex()
                .items_center()
                .justify_center()
                .text_color(r.text_subtle)
                .child(l.loading_notes())
                // Said aloud, as the phone's loading state is.
                .child(live_text(
                    "notes-loading",
                    Some(l.loading_notes().into()),
                    Priority::Medium,
                ))
                .into_any_element()
        } else if empty {
            let (title, hint) = if searching {
                (l.no_notes_found(), l.desktop_search_no_notes())
            } else {
                (l.no_notes_yet(), l.create_first_note_hint())
            };
            div()
                .id("notes-empty")
                .flex_1()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(8.))
                .pb(px(60.))
                .child(icon(IconName::NotebookPen, 32., r.text_faint))
                .child({
                    // Heard as one line: the title, then the hint; a search
                    // that empties the list says so as it happens.
                    let spoken = SharedString::from(format!("{title}, {hint}"));
                    div()
                        .id("notes-empty-text")
                        .role(Role::Status)
                        .aria_label(spoken.clone())
                        .flex()
                        .flex_col()
                        .items_center()
                        .gap(px(8.))
                        .child(
                            div()
                                .text_size(px(t.metrics.body + 4.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(r.text)
                                .child(title),
                        )
                        .child(div().text_color(r.text_subtle).child(hint))
                        .when(searching, |d| {
                            // Only this query's own answer speaks: quiet
                            // while it is still out (typing).
                            let heard = (self.answered.as_deref() == Some(self.query.as_str()))
                                .then_some(spoken);
                            d.child(
                                live_text("notes-empty-live", heard, Priority::Medium)
                                    .attempt(self.answers),
                            )
                        })
                })
                .when(!searching, |d| {
                    d.child(
                        div().pt(px(8.)).child(
                            Button::new("notes-empty-new", l.desktop_new_note())
                                .primary()
                                .on_click(new_note.clone()),
                        ),
                    )
                })
                .into_any_element()
        } else {
            list(
                self.list.clone(),
                cx.processor(|this, ix, _, cx| this.render_row(ix, cx)),
            )
            .size_full()
            .pb(px(16.) + crate::views::status::EndRoom::of(cx))
            .into_any_element()
        };
        div()
            .id("notes-list")
            .key_context(NOTES_LIST_CONTEXT)
            .size_full()
            .flex()
            .flex_col()
            .bg(r.content)
            .on_action(
                cx.listener(|this, _: &SelectPrevious, window, cx| this.step(false, window, cx)),
            )
            .on_action(cx.listener(|this, _: &SelectNext, window, cx| this.step(true, window, cx)))
            .on_action(
                cx.listener(|this, _: &OpenSelected, window, cx| this.open_selected(window, cx)),
            )
            // → goes into the note beside the list, and only there.
            .on_action(cx.listener(|this, _: &IntoSelected, window, cx| {
                if this.beside_note(window, cx) {
                    this.open_selected(window, cx)
                }
            }))
            .on_action(cx.listener(|this, _: &DeleteSelected, window, cx| {
                if let Some(id) = this.cursor.clone() {
                    let stores = this.stores.clone();
                    super::run(&stores, &id, NoteCommand::Delete, window, cx);
                }
            }))
            .child(header)
            // The list's notes, its own stop and its own node: the search
            // field above it is not one of its items.
            .child(
                div()
                    .id("notes-rows")
                    // A Tab stop with Full Keyboard Access on, as the
                    // sidebar's list is, while it has notes to stand on.
                    .track_focus(&self.focus.clone().tab_stop(
                        shown == Shown::Notes
                            && !empty
                            && conduit_components::views::focus::full_keyboard_access(cx),
                    ))
                    .role(if shown == Shown::Notes && !empty {
                        Role::ListBox
                    } else {
                        Role::Group
                    })
                    .aria_label(l.desktop_all_notes())
                    .flex_1()
                    .min_h_0()
                    .flex()
                    .flex_col()
                    .child(body),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn note(id: &str, section: NoteSection, pinned: bool) -> NoteSummary {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": id, "updatedAtMs": 1, "pinned": pinned,
            "section": section,
        }))
        .unwrap()
    }

    /// A first read that failed says so (with Try Again) instead of
    /// "Loading notes" for ever; notes held stay shown whatever a later read
    /// did.
    #[test]
    fn all_notes_says_a_failed_read_failed() {
        assert_eq!(shown_state(false, true), Shown::Failed);
        assert_eq!(shown_state(false, false), Shown::Loading);
        assert_eq!(shown_state(true, true), Shown::Notes);
    }

    /// A note in a time group this build does not know (from a newer
    /// conduitd) is listed under Older, not left out.
    #[test]
    fn a_note_in_an_unknown_time_group_is_listed_as_older() {
        let notes = vec![
            note("o", NoteSection::Older, false),
            note("u", NoteSection::Unknown, false),
        ];
        let ids: Vec<String> = rows(&notes, &HashSet::new(), false)
            .iter()
            .filter_map(|r| match r {
                Row::Note(n) => Some(n.id.clone()),
                Row::Heading { .. } => None,
            })
            .collect();
        assert_eq!(ids, ["o", "u"], "the note in an unknown group was left out");
    }

    #[test]
    fn notes_group_pinned_first_then_by_time_and_a_closed_group_keeps_its_heading() {
        let notes = vec![
            note("p", NoteSection::Older, true),
            note("t1", NoteSection::Today, false),
            note("t2", NoteSection::Today, false),
            note("o", NoteSection::Older, false),
        ];
        let shown = rows(&notes, &HashSet::new(), false);
        let labels: Vec<String> = shown
            .iter()
            .map(|r| match r {
                Row::Heading { group, count, .. } => format!("{group:?} {count}"),
                Row::Note(n) => n.id.clone(),
            })
            .collect();
        assert_eq!(
            labels,
            [
                "Pinned 1",
                "p",
                "Section(Today) 2",
                "t1",
                "t2",
                "Section(Older) 1",
                "o"
            ]
        );
        let closed = HashSet::from([Group::Section(NoteSection::Today)]);
        assert_eq!(rows(&notes, &closed, false).len(), 5);
        // A search is one plain list.
        assert_eq!(rows(&notes, &closed, true).len(), 4);
    }

    #[test]
    fn previews_drop_their_markdown() {
        assert_eq!(
            plain_preview(
                "# Plan\n- [ ] **Sow** beans\n1. see [the guide](https://a.example)\n```\ncode"
            ),
            "Plan Sow beans see the guide code"
        );
        assert_eq!(plain_preview(""), "");
        assert_eq!(
            without_title("Garden plan Beans along the fence", "Garden plan"),
            "Beans along the fence"
        );
        assert_eq!(without_title("Beans", "Garden plan"), "Beans");
    }

    /// Notes made elsewhere come in above: seen where the list stands at its very top,
    /// and further down without moving the row that is read, or the next one where that
    /// is gone.
    #[gpui_kit::test]
    fn new_notes_show_at_the_top_and_move_nothing_further_down(cx: &mut gpui_kit::TestAppContext) {
        let (_daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let has = |ids: &[&str], vcx: &mut gpui_kit::VisualTestContext| {
            let today = |id: &&str| id.starts_with('t');
            let notes = ids.iter().map(|id| match today(id) {
                true => note(id, NoteSection::Today, false),
                false => note(id, NoteSection::Older, false),
            });
            let notes = notes.collect();
            stores.areas.update(vcx, |a, cx| {
                a.notes = Some(notes);
                cx.notify();
            });
            vcx.run_until_parked();
        };
        has(&["a", "b", "c", "d"], vcx);
        let list = vcx.update(|window, cx| cx.new(|cx| NotesList::new(stores.clone(), window, cx)));
        let at = |vcx: &mut gpui_kit::VisualTestContext| {
            list.read_with(vcx, |s, _| {
                let top = s.list.logical_scroll_top();
                let id = match &s.rows[top.item_ix] {
                    Row::Note(n) => n.id.clone(),
                    Row::Heading { .. } => "heading".into(),
                };
                (top.item_ix, id, top.offset_in_item)
            })
        };
        // The first of the day, with its heading, and a further one.
        has(&["t1", "a", "b", "c", "d"], vcx);
        assert_eq!(at(vcx), (0, "heading".into(), px(0.)));
        has(&["t2", "t1", "a", "b", "c", "d"], vcx);
        assert_eq!(at(vcx), (0, "heading".into(), px(0.)));

        let to = list.read_with(vcx, |s, _| {
            let b = |r: &Row| matches!(r, Row::Note(n) if n.id == "b");
            s.rows.iter().position(b).unwrap()
        });
        list.read_with(vcx, |s, _| {
            s.list.scroll_to(gpui_kit::ListOffset {
                item_ix: to,
                offset_in_item: px(7.),
            })
        });
        has(&["t3", "t2", "t1", "a", "b", "c", "d"], vcx);
        assert_eq!(at(vcx), (to + 1, "b".into(), px(7.)));
        has(&["t3", "t2", "t1", "a", "c", "d"], vcx);
        assert_eq!(at(vcx), (to + 1, "c".into(), px(0.)));
    }

    /// What another search found shows from its first note, though one that was in sight
    /// is among them. The same search, read again, moves nothing.
    #[gpui_kit::test]
    fn another_search_shows_its_first_note(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let list = vcx.update(|window, cx| cx.new(|cx| NotesList::new(stores, window, cx)));
        let finds = |ids: &[&str]| {
            let notes = ids.iter().map(|id| note(id, NoteSection::Today, false));
            daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
                notes: notes.collect(),
            });
        };
        let answered = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor().advance_clock(Duration::from_millis(200));
            vcx.run_until_parked();
            list.read_with(vcx, |s, _| {
                let top = s.list.logical_scroll_top();
                let note = s.rows[top.item_ix..].iter().find_map(|r| match r {
                    Row::Note(n) => Some(n.id.clone()),
                    Row::Heading { .. } => None,
                });
                (note.unwrap(), top.offset_in_item)
            })
        };
        let scroll_to = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            list.read_with(vcx, |s, _| {
                let it = |r: &Row| matches!(r, Row::Note(n) if n.id == id);
                let item_ix = s.rows.iter().position(it).unwrap();
                s.list.scroll_to(gpui_kit::ListOffset {
                    item_ix,
                    offset_in_item: px(7.),
                })
            });
        };
        finds(&["a", "b", "c", "d"]);
        list.update(vcx, |s, cx| s.set_query("tide".into(), cx));
        assert_eq!(answered(vcx), ("a".into(), px(0.)));
        scroll_to("c", vcx);
        finds(&["new", "a", "b", "c", "d"]);
        list.update(vcx, |s, cx| s.refresh_search(false, cx));
        assert_eq!(answered(vcx), ("c".into(), px(7.)), "the same search");

        for (query, found) in [
            ("tides", ["a", "b", "d"]),
            ("tid", ["b", "d", "e"]),
            // The very same notes.
            ("tidal", ["b", "d", "e"]),
        ] {
            finds(&found);
            list.update(vcx, |s, cx| s.set_query(query.into(), cx));
            assert_eq!(answered(vcx), (found[0].into(), px(0.)), "{query}");
            scroll_to(found[2], vcx);
        }
        list.update(vcx, |s, cx| s.refresh_search(false, cx));
        assert_eq!(answered(vcx), ("e".into(), px(7.)), "the same once more");
    }

    /// A search that fails isn't one that found nothing; Try Again asks once
    /// more, and the notes found show.
    #[gpui_kit::test]
    fn a_failed_search_is_not_an_empty_one(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.once::<methods::NotesList>(Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "no",
        )));
        let list = vcx.update(|window, cx| cx.new(|cx| NotesList::new(stores, window, cx)));
        let searched = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor().advance_clock(Duration::from_millis(200));
            vcx.run_until_parked();
        };
        list.update(vcx, |s, cx| s.set_query("tide".into(), cx));
        searched(vcx);
        assert!(list.read_with(vcx, |s, _| s.search_failed));
        let found = note("n1", NoteSection::Today, false);
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList { notes: vec![found] });
        list.update(vcx, |s, cx| s.refresh_search(true, cx));
        searched(vcx);
        list.read_with(vcx, |s, _| {
            assert!(!s.search_failed);
            assert!(!s.rows.is_empty());
        });
    }
}

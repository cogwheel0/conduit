//! The main window's sidebar (SPEC "Sidebar"): the account monogram and
//! search beside the traffic lights, destination rows, pinned chats, the
//! folder tree with its guide lines, date groups under collapsible
//! headings, and the bottom bar with the backend switcher and compose.
//!
//! [`Sidebar`] draws a whole [`SidebarModel`] (the gallery). The app draws a
//! virtualized body instead, from the same pieces: [`SidebarFrame`] (top
//! row, search, bottom bar around any body), [`chat_row`], [`folder_row`],
//! [`item_row`] and [`heading_row`].

use gpui_kit::prelude::*;
use gpui_kit::{
    Animation, AnimationExt as _, AnyElement, App, Div, ElementId, FontWeight, Hsla, Role,
    SharedString, Stateful, Toggled, Transformation, Window, div, percentage, px,
};

use crate::assets::{IconName, icon};
use crate::chrome::{self, ChromeStyle, MainMenuButton};
use crate::strings::{ActiveStrings as _, Strings, fill};
use crate::theme::{ActiveConduitTheme, ConduitTheme, drop_shadow, shadow_tone, with_alpha};
use crate::views::focus::{
    ControlExt as _, Ring, SelectionExt as _, control_focus_handle, full_keyboard_access, hints,
    pressed_fill, radio_keys, ring_overlay,
};
use crate::views::kit::{ClickHandler, IconButton, SelectHandler, on_click_or_noop};
use crate::views::model::{Account, ChatRow, FolderRow, SidebarModel, SyncState};
use crate::views::primitives::{
    GlassButton, TREE_INDENT, TreePlace, check_box, heading_face, heading_turn, tree_guides,
};
use crate::window::{TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region};

/// How a row draws.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RowState {
    /// The list's selection: the open chat, or the row the arrows moved to
    /// (a folder can be selected without opening).
    pub selected: bool,
    pub hovered: bool,
    /// A context menu is open for it (drawn with a focus outline).
    pub context: bool,
    /// Something dragged over it would drop here.
    pub drop_target: bool,
    /// In selection mode: whether it is chosen (`None` outside it).
    pub checked: Option<bool>,
    /// The list is key (has keyboard focus): its selection is drawn in the
    /// darker fill, as AppKit emphasizes a focused list's selection (no
    /// ring on top of it).
    pub keyboard: bool,
}

/// Whether a row tells screen readers it is selected. On Linux, only while
/// its list has keyboard focus: Orca moves its own focus to a tree's newly
/// selected row wherever the keyboard is (a new chat's first send selected
/// it in the sidebar, and Orca left the composer), so there an unfocused
/// list's selection (the open chat) is drawn but not said.
pub fn spoken_selection(selected: bool, list_focused: bool) -> bool {
    selected && (list_focused || !cfg!(target_os = "linux"))
}

/// A hover action on a chat row.
#[derive(Clone)]
pub struct RowAction {
    pub id: SharedString,
    pub icon: IconName,
    pub label: SharedString,
    /// The tooltip, when shorter than the label ("Pin" for "Pin “Title”").
    pub tooltip: Option<SharedString>,
    pub on_click: Option<ClickHandler>,
}

impl RowAction {
    pub fn new(
        id: impl Into<SharedString>,
        icon: IconName,
        label: impl Into<SharedString>,
    ) -> Self {
        Self {
            id: id.into(),
            icon,
            label: label.into(),
            tooltip: None,
            on_click: None,
        }
    }
    pub fn tooltip(mut self, text: impl Into<SharedString>) -> Self {
        self.tooltip = Some(text.into());
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

/// The gallery's hover action: "more" alone, as the app's rows (the rest
/// is in the context menu, as in Mail and Notes).
fn default_actions(chat: &ChatRow, st: &Strings) -> Vec<RowAction> {
    vec![RowAction::new(
        format!("more-{}", chat.id),
        IconName::Ellipsis,
        fill(
            &st.more_actions_for,
            &[("name", &format!("\u{201c}{}\u{201d}", chat.title))],
        ),
    )]
}

/// Where a row's content starts inside its highlight (SPEC rows' padding
/// `[0,8]`), and where a heading's chevron column starts, near enough.
pub const ROW_CONTENT_INSET: f32 = 8.;

/// The gap between a chat row's parts (SPEC "Chat Row" gap 5).
pub const CHAT_ROW_GAP: f32 = 5.;

/// A chat row's lead column: its unread dot, streaming mark or pin.
pub const ROW_LEAD: f32 = 8.;

/// A folder row's glyph (Standard; Comfortable draws it at 20) and the
/// gap between its parts.
pub const FOLDER_GLYPH: f32 = 16.;
pub const FOLDER_GLYPH_GAP: f32 = 8.;

/// From a row's content inset to where a top-level chat's title starts:
/// the tree space's gap, the lead column and its gap. Hints and Show All
/// start their text there too, one text edge for the list.
pub const ROW_STATUS_GUTTER: f32 = CHAT_ROW_GAP + ROW_LEAD + CHAT_ROW_GAP;

/// The space between groups of the list (destinations, Pinned, Folders,
/// each date): SPEC's 8.
pub const GROUP_GAP: f32 = 8.;

/// A folder's glyph at the theme's density (SPEC 16, Comfortable 20).
pub fn folder_glyph(t: &ConduitTheme) -> f32 {
    if t.metrics.row_height > 32. {
        20.
    } else {
        FOLDER_GLYPH
    }
}

/// `title` split before a trailing count such as " (2)", which the row
/// keeps whole when it truncates the rest ("Why tides lag the m… (2)"), as
/// Finder truncates a long name in the middle and keeps its end. `None`
/// when there is no such count, or nothing before it.
pub fn title_suffix(title: &str) -> Option<(&str, &str)> {
    let open = title.strip_suffix(')')?.rfind(" (")?;
    let digits = &title[open + 2..title.len() - 1];
    if digits.is_empty() || digits.len() > 4 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let base = &title[..open];
    (!base.trim().is_empty()).then(|| (base, &title[open..]))
}

/// A row title on one line that, when it is too long, keeps a trailing
/// count (see [`title_suffix`]) and truncates what comes before it: the
/// title truncates with "…" and the count as its ellipsis, so the cut text
/// and the count are one run (no gap after the "…").
pub fn row_title(title: &SharedString, size: f32, color: Hsla) -> Div {
    let line = div()
        .flex_1()
        .min_w_0()
        .text_size(px(size))
        .text_color(color)
        .truncate();
    match title_suffix(title) {
        Some((_, count)) => line
            .text_overflow(gpui_kit::TextOverflow::Truncate(
                format!("\u{2026}{count}").into(),
            ))
            .child(title.clone()),
        None => line.child(title.clone()),
    }
}

/// A row's hover button ("…"): its size, and how far its edge sits from
/// the row's end.
pub const ROW_ACTION_SIZE: f32 = 22.;
pub const ROW_ACTION_INSET: f32 = 3.;

/// The narrowest the date's slot gets: room for the hover button, so a
/// short date ("Mon") never lets the button cover the title.
pub const ROW_ACTION_SLOT: f32 = ROW_ACTION_SIZE - (ROW_CONTENT_INSET - ROW_ACTION_INSET);

/// The fill a row has under the pointer (what pressing darkens).
fn row_bg_hovered(state: RowState, t: &ConduitTheme) -> Hsla {
    row_bg(
        RowState {
            hovered: true,
            ..state
        },
        t,
    )
}

/// A row's background for its state: the sidebar's selection wash
/// (`sel-material`), never an accent, as the phone's rows.
fn row_bg(state: RowState, t: &ConduitTheme) -> Hsla {
    let r = t.roles;
    // A row ticked in selection mode is filled as a selected row is, so
    // the chosen rows read at a glance (as Mail's multiple selection).
    if state.drop_target || state.selected || state.checked == Some(true) {
        r.selected_material
    } else if state.hovered {
        r.hover
    } else {
        with_alpha(r.text, 0.)
    }
}

/// The row's highlight: its fill (R1's selection on the sidebar's
/// material, with the inner focus ring on the keyboard's row), and the
/// pressed fill.
fn highlight(el: Stateful<Div>, state: RowState, t: &ConduitTheme) -> Stateful<Div> {
    el.rounded(t.row_radius())
        .bg(row_bg(state, t))
        .sidebar_selection(state.selected, state.selected && state.keyboard, t)
        .active(|s| s.bg(pressed_fill(row_bg_hovered(state, t), t)))
}

/// The tree's guide lines behind a nested row, `height` tall.
fn guides(place: Option<&TreePlace>, height: f32, t: &ConduitTheme) -> Option<Div> {
    place.map(|p| tree_guides(p, ROW_CONTENT_INSET, height, t))
}

/// The space a nested row keeps before its content (SPEC "Tree Space":
/// 18 per depth). Kept at the top level too, empty, so the row's gap after
/// it lines a top-level row's content up as the sheet does.
fn tree_space(place: Option<&TreePlace>) -> Div {
    let depth = place.map_or(0, TreePlace::depth);
    div().flex_none().w(px(depth as f32 * TREE_INDENT))
}

/// A turning loader: an answer being written, a Hermes session at work.
/// It stands still under Reduce Motion (`still`).
pub fn row_spinner(id: &str, size: f32, color: Hsla, still: bool) -> AnyElement {
    let glyph = icon(IconName::LoaderCircle, size, color);
    if still {
        glyph.into_any_element()
    } else {
        glyph
            .with_animation(
                ElementId::Name(format!("working-{id}").into()),
                Animation::new(std::time::Duration::from_millis(1000)).repeat(),
                |svg, delta| svg.with_transformation(Transformation::rotate(percentage(delta))),
            )
            .into_any_element()
    }
}

/// What VoiceOver hears for chat row `chat` drawn in `state`: what the
/// row shows (its title, its time or date, "Pinned"), then its note, its
/// Unread mark or what its answer is doing. All in the name, which
/// VoiceOver reads with hints off too.
pub fn chat_row_label(chat: &ChatRow, state: RowState) -> String {
    let mut label = chat.title.to_string();
    if !chat.time_spoken.is_empty() {
        label.push_str(", ");
        label.push_str(&chat.time_spoken);
    }
    if chat.pinned {
        label.push_str(", ");
        label.push_str(chat.pinned_spoken.as_ref().map_or("Pinned", |s| s.as_ref()));
    }
    if let Some(note) = &chat.note {
        label.push_str(", ");
        label.push_str(note);
    }
    if chat.unread && !chat.streaming && !state.selected {
        label.push_str(", ");
        label.push_str(chat.unread_spoken.as_ref().map_or("unread", |s| s.as_ref()));
    }
    if chat.streaming {
        label.push_str(", ");
        label.push_str(
            chat.status
                .as_ref()
                .map_or("writing an answer", |s| s.as_ref()),
        );
    }
    label
}

/// What a chat row's lead column holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowMark {
    /// Selection mode's checkbox (ticked or not).
    Check(bool),
    /// An answer being written, or a Hermes session at work.
    Working,
    /// Unread: a 7 pt dot, the title semibold.
    Unread,
    Pinned,
    None,
}

/// The mark chat `chat` shows in `state`.
pub fn row_mark(chat: &ChatRow, state: RowState) -> RowMark {
    if let Some(on) = state.checked {
        RowMark::Check(on)
    } else if chat.streaming || chat.working {
        RowMark::Working
    } else if chat.unread && !state.selected {
        RowMark::Unread
    } else if chat.pinned {
        RowMark::Pinned
    } else {
        RowMark::None
    }
}

/// A chat row (SPEC "Chat Row"): the tree space, a lead column (the unread
/// dot, the streaming mark or the pin; a nested row without one keeps
/// none, so its title follows its folder's guide), the title on one line
/// (semibold while unread) and the date at its end, which hovering
/// replaces with `actions` ("…"). `title` replaces the title (the inline
/// rename field).
pub fn chat_row(
    chat: &ChatRow,
    state: RowState,
    place: Option<&TreePlace>,
    actions: Vec<RowAction>,
    title: Option<AnyElement>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let m = t.metrics;
    let renaming = title.is_some();
    let show_actions = state.hovered && !actions.is_empty() && state.checked.is_none();
    let mark = row_mark(chat, state);
    // The date's slot, which the hover buttons take over in place: it is
    // never narrower than they are and the row's padding never changes, so
    // hovering moves neither the date nor where the title truncates.
    let trailing: Option<AnyElement> = (!renaming).then(|| {
        let stamp_id = format!("row-time-{}", chat.id);
        let time = div()
            .debug_selector(move || stamp_id)
            .text_size(px(m.row_meta))
            .text_color(r.text_faint)
            .when(show_actions, |d| d.invisible())
            .child(chat.time.clone());
        div()
            .relative()
            .flex_none()
            .h(px(m.row_height))
            .min_w(px(ROW_ACTION_SLOT))
            .flex()
            .items_center()
            .justify_end()
            .child(time)
            .when(show_actions, |d| d.child(row_actions(actions)))
            .into_any_element()
    });
    let label = chat_row_label(chat, state);
    let unread = mark == RowMark::Unread;
    let title: AnyElement = title.unwrap_or_else(|| {
        let line = row_title(&chat.title, m.row_title, r.sidebar_text);
        if unread {
            line.font_weight(FontWeight::SEMIBOLD).into_any_element()
        } else {
            line.into_any_element()
        }
    });
    let lead: Option<AnyElement> = match mark {
        RowMark::Check(on) => Some(check_box(on, t).into_any_element()),
        RowMark::Working => Some(row_spinner(
            &chat.id,
            10.,
            r.sidebar_text_subtle,
            chat.reduce_motion,
        )),
        RowMark::Unread => Some(
            div()
                .id(ElementId::Name(format!("unread-{}", chat.id).into()))
                .size(px(7.))
                .rounded_full()
                .bg(r.primary)
                .into_any_element(),
        ),
        RowMark::Pinned => Some(icon(IconName::Pin, 10., r.text_faint).into_any_element()),
        RowMark::None if place.is_none() => Some(div().into_any_element()),
        RowMark::None => None,
    };
    let el = div()
        .id(ElementId::Name(format!("chat-{}", chat.id).into()))
        // A row of the sidebar's outline (Finder's and Mail's source lists).
        .role(Role::TreeItem)
        .aria_label(SharedString::from(label))
        .aria_selected(spoken_selection(state.selected, state.keyboard))
        .relative()
        .h(px(m.row_height))
        .px(px(ROW_CONTENT_INSET))
        .flex()
        .flex_none()
        .items_center()
        .gap(px(CHAT_ROW_GAP))
        .children(guides(place, m.row_height, t))
        .child(tree_space(place))
        .children(lead.map(|lead| {
            div()
                .flex_none()
                .w(px(ROW_LEAD))
                .h(px(16.))
                .flex()
                .items_center()
                .justify_center()
                .child(lead)
        }))
        .child(div().flex_1().min_w_0().flex().child(title))
        .children(trailing);
    highlight(el, state, t)
        .when(state.context, |d| d.border_2().border_color(r.focus))
        .cursor_pointer()
}

/// A row's hover buttons, laid over its date's slot out into the row's end
/// padding as far as their own inset.
fn row_actions(actions: Vec<RowAction>) -> Div {
    div()
        .absolute()
        .top_0()
        .bottom_0()
        .right(px(-(ROW_CONTENT_INSET - ROW_ACTION_INSET)))
        .flex()
        .items_center()
        .gap(px(2.))
        .children(actions.into_iter().map(|a| {
            let mut b =
                IconButton::new(ElementId::Name(a.id), a.icon, a.label).size(ROW_ACTION_SIZE, 15.);
            if let Some(tip) = a.tooltip {
                b = b.tooltip(tip);
            }
            if let Some(h) = a.on_click {
                b = b.on_click(h);
            }
            b
        }))
}

/// A folder as its row shows it.
#[derive(Clone, Debug, PartialEq)]
pub struct FolderLine {
    pub id: SharedString,
    pub name: SharedString,
    /// Chats inside, subfolders included; `None` while not known (a shared
    /// folder's chats load when it opens).
    pub count: Option<usize>,
    /// The count spoken ("3 conversations").
    pub count_label: SharedString,
    pub expanded: bool,
    /// A short badge after the name, also spoken after it ("Shared").
    pub badge: Option<SharedString>,
    /// The folder's own icon (an emoji, from its settings), drawn in place
    /// of the folder glyph.
    pub emoji: Option<SharedString>,
}

/// A folder row (SPEC "Folder Row"): the tree space, the outline folder
/// glyph in the secondary tone, the name in the primary one (as Finder's
/// sidebar, so a folder never reads as disabled beside its chats), an
/// optional badge, and a disclosure chevron at the trailing edge (› closed,
/// ⌄ open) in the tertiary tone. How many chats it holds is spoken, not
/// drawn. `name_field` replaces the name (the inline rename field, or a
/// new folder's), as Finder edits a name in place.
pub fn folder_row(
    folder: &FolderLine,
    place: Option<&TreePlace>,
    state: RowState,
    name_field: Option<AnyElement>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let FolderLine {
        id,
        name,
        count,
        count_label,
        expanded,
        badge,
        emoji,
    } = folder.clone();
    let r = t.roles;
    let m = t.metrics;
    let glyph = folder_glyph(t);
    let label = match &badge {
        Some(b) => SharedString::from(format!("{name}, {b}")),
        None => name.clone(),
    };
    let el = div()
        .id(ElementId::Name(format!("folder-{id}").into()))
        .role(Role::TreeItem)
        .aria_label(label)
        .when(count.is_some(), |d| d.aria_description(count_label))
        .aria_expanded(expanded)
        .aria_selected(spoken_selection(state.selected, state.keyboard))
        .relative()
        .h(px(m.folder_row_height))
        .px(px(ROW_CONTENT_INSET))
        .flex()
        .flex_none()
        .items_center()
        .gap(px(FOLDER_GLYPH_GAP))
        .children(guides(place, m.folder_row_height, t))
        .child(tree_space(place));
    highlight(el, state, t)
        // Where a dragged chat would go: outlined, as Finder and Mail
        // outline a drop target (drawn over the row, so nothing moves).
        .when(state.drop_target, |d| {
            d.child(
                ring_overlay(Ring::Inset(f32::from(t.row_radius())), t)
                    .debug_selector(|| "drop-target".into()),
            )
        })
        .cursor_pointer()
        .when(!state.selected && !state.drop_target, |d| {
            d.hover(|s| s.bg(r.hover))
        })
        .child(match emoji {
            // The same box as the glyph, so names line up either way.
            Some(e) => div()
                .size(px(glyph))
                .flex()
                .flex_none()
                .items_center()
                .justify_center()
                .text_size(px(glyph - 1.))
                .line_height(px(glyph))
                .child(e)
                .into_any_element(),
            None => icon(IconName::Folder, glyph, r.sidebar_text_subtle)
                .flex_none()
                .into_any_element(),
        })
        .child(match name_field {
            Some(field) => div()
                .flex_1()
                .min_w_0()
                .flex()
                .child(field)
                .into_any_element(),
            None => div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_size(px(m.row_title))
                .text_color(r.sidebar_text)
                .child(name.clone())
                .into_any_element(),
        })
        .when_some(badge, |d, b| {
            d.child(
                div()
                    .flex_none()
                    .px(px(5.))
                    .py(px(1.))
                    .rounded(px(4.))
                    .bg(r.selected_material)
                    .text_size(px(m.caption - 1.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(r.selected_text_subtle)
                    .child(b),
            )
        })
        .child(
            icon(
                if expanded {
                    IconName::ChevronDown
                } else {
                    IconName::ChevronRight
                },
                13.,
                r.text_faint,
            )
            .flex_none(),
        )
}

/// A list heading (SPEC "Section Heading", drawn by R1's
/// [`heading_face`]): Pinned, Folders, a date, an area, Hermes's groups.
/// `open` for one that closes (its leading chevron turned `turn`, 0 … 1;
/// a click and ← → close and open it), `None` for one that never does (no
/// chevron); `count` after the label; `state` for a heading the keyboard
/// stops on, drawn as its selection while it stands there. VoiceOver hears
/// a level-2 heading, open or closed. Trailing actions are the caller's
/// children.
pub fn heading_row(
    id: &str,
    label: &SharedString,
    open: Option<bool>,
    turn: f32,
    count: Option<SharedString>,
    state: Option<RowState>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let selected = state.is_some_and(|s| s.selected);
    let key = state.is_some_and(|s| s.selected && s.keyboard);
    heading_face(label.clone(), open.map(|_| turn), count, t)
        .id(ElementId::Name(format!("section-{id}").into()))
        .role(Role::Heading)
        .aria_level(2)
        .aria_label(label.clone())
        .when_some(state, |d, s| {
            d.aria_selected(spoken_selection(s.selected, s.keyboard))
        })
        .when_some(open, |d, o| {
            d.aria_expanded(o)
                .cursor_pointer()
                .when(!selected, |d| d.hover(|s| s.bg(r.hover)))
                .active(|s| s.bg(r.pressed))
        })
        .sidebar_selection(selected, key, t)
}

/// An item of an area as its row shows it: a destination, a note, a
/// channel, a Hermes session.
#[derive(Clone, Debug, PartialEq)]
pub struct ItemLine {
    pub id: SharedString,
    pub icon: IconName,
    pub title: SharedString,
    /// At the trailing edge: a date, or a channel's unread count.
    pub trailing: Option<SharedString>,
    /// Spoken after the title ("Yesterday", "3 unread").
    pub description: Option<SharedString>,
    /// A pin before the trailing text (a pinned note or session).
    pub pinned: bool,
    /// The trailing text is a count to notice (unread messages): drawn in
    /// the primary tone.
    pub emphasized: bool,
}

/// A destination's or an area item's row (SPEC "Destination Row"): its
/// glyph (16, Comfortable 20) in the primary tone, 10 before the title,
/// and the date or count at the trailing edge, as Mail draws a mailbox's
/// unread count.
pub fn item_row(line: &ItemLine, state: RowState, t: &ConduitTheme) -> Stateful<Div> {
    item_row_at(line, state, None, None, t)
}

/// [`item_row`] nested in a tree at `place` (a channel under the Channels
/// row), and for a row that opens and closes (`expanded`: Channels), the
/// folder's disclosure chevron at its end.
pub fn item_row_at(
    line: &ItemLine,
    state: RowState,
    place: Option<&TreePlace>,
    expanded: Option<bool>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let m = t.metrics;
    let mut label = line.title.to_string();
    if let Some(d) = &line.description {
        label.push_str(", ");
        label.push_str(d);
    }
    let el = div()
        .id(ElementId::Name(format!("item-{}", line.id).into()))
        .role(Role::TreeItem)
        .aria_label(SharedString::from(label))
        .aria_selected(spoken_selection(state.selected, state.keyboard))
        .when_some(expanded, |d, e| d.aria_expanded(e))
        .relative()
        .h(px(m.row_height))
        .px(px(ROW_CONTENT_INSET))
        .flex()
        .flex_none()
        .items_center()
        .gap(px(10.))
        .children(guides(place, m.row_height, t))
        .when(place.is_some(), |d| d.child(tree_space(place)));
    highlight(el, state, t)
        .when(!state.selected, |d| d.hover(|s| s.bg(r.hover)))
        .cursor_pointer()
        .child(icon(line.icon, folder_glyph(t), r.sidebar_text).flex_none())
        .child(row_title(&line.title, m.row_title, r.sidebar_text))
        .when(line.pinned, |d| {
            d.child(icon(IconName::Pin, 10., r.text_faint).flex_none())
        })
        .when_some(line.trailing.clone(), |d, text| {
            d.child(
                div()
                    .flex_none()
                    .min_w(px(ROW_ACTION_SLOT))
                    .flex()
                    .justify_end()
                    .text_size(px(m.row_meta))
                    .when(line.emphasized, |d| d.font_weight(FontWeight::SEMIBOLD))
                    .text_color(if line.emphasized {
                        r.sidebar_text
                    } else {
                        r.text_faint
                    })
                    .child(text),
            )
        })
        .when_some(expanded, |d, e| {
            d.child(
                icon(
                    if e {
                        IconName::ChevronDown
                    } else {
                        IconName::ChevronRight
                    },
                    13.,
                    r.text_faint,
                )
                .flex_none(),
            )
        })
}

/// A bot or a room as its row shows it: its face where a glyph sits.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct FaceLine {
    pub id: SharedString,
    pub title: SharedString,
    /// At the trailing edge: when it was last active.
    pub trailing: Option<SharedString>,
    /// Spoken after the title.
    pub description: Option<SharedString>,
    /// Something was said since it was last shown: a dot, as Mail marks
    /// an unread mailbox, and the title in the stronger weight.
    pub unread: bool,
    /// Its bots are at work (or its chat is opening): a spinner in place
    /// of the date, still under Reduce Motion.
    pub working: bool,
    pub reduce_motion: bool,
    /// Spoken when `unread`.
    pub unread_spoken: Option<SharedString>,
    /// Spoken when `working`.
    pub working_spoken: Option<SharedString>,
}

/// A row with a face (a bot's, a room's stack) where a destination's glyph
/// sits, the title after it, and at the trailing edge the date, a spinner
/// while it works or the unread dot; hovering shows `actions` in the
/// date's place, as a chat row does.
pub fn face_row(
    line: &FaceLine,
    face: AnyElement,
    state: RowState,
    actions: Vec<RowAction>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let m = t.metrics;
    let mut label = line.title.to_string();
    if let Some(d) = &line.description {
        label.push_str(", ");
        label.push_str(d);
    }
    if line.unread && !state.selected {
        label.push_str(", ");
        label.push_str(line.unread_spoken.as_ref().map_or("unread", |s| s.as_ref()));
    }
    if line.working {
        label.push_str(", ");
        label.push_str(
            line.working_spoken
                .as_ref()
                .map_or("working", |s| s.as_ref()),
        );
    }
    let show_actions = state.hovered && !actions.is_empty();
    let mark: Option<AnyElement> = if line.working {
        Some(row_spinner(
            &line.id,
            10.,
            r.sidebar_text_subtle,
            line.reduce_motion,
        ))
    } else if line.unread && !state.selected {
        Some(
            div()
                .id(ElementId::Name(format!("unread-{}", line.id).into()))
                .size(px(7.))
                .rounded_full()
                .bg(r.primary)
                .into_any_element(),
        )
    } else {
        line.trailing.clone().map(|text| {
            div()
                .text_size(px(m.row_meta))
                .text_color(r.text_faint)
                .child(text)
                .into_any_element()
        })
    };
    let trailing = div()
        .relative()
        .flex_none()
        .h(px(m.row_height))
        .min_w(px(ROW_ACTION_SLOT))
        .flex()
        .items_center()
        .justify_end()
        .children(mark.map(|m| div().when(show_actions, |d| d.invisible()).child(m)))
        .when(show_actions, |d| d.child(row_actions(actions)));
    let title = row_title(&line.title, m.row_title, r.sidebar_text);
    let el = div()
        .id(ElementId::Name(format!("item-{}", line.id).into()))
        .role(Role::TreeItem)
        .aria_label(SharedString::from(label))
        .aria_selected(spoken_selection(state.selected, state.keyboard))
        .relative()
        .h(px(m.row_height))
        .px(px(ROW_CONTENT_INSET))
        .flex()
        .flex_none()
        .items_center()
        .gap(px(10.));
    highlight(el, state, t)
        .when(!state.selected, |d| d.hover(|s| s.bg(r.hover)))
        .when(state.context, |d| d.border_2().border_color(r.focus))
        .cursor_pointer()
        .child(
            div()
                .flex_none()
                .w(px(folder_glyph(t)))
                .flex()
                .justify_center()
                .child(face),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .child(if line.unread && !state.selected {
                    title.font_weight(FontWeight::SEMIBOLD)
                } else {
                    title
                }),
        )
        .child(trailing)
}

/// A quiet row of secondary text at the title column: an area's Show All
/// (or Show Less).
pub fn more_row(
    id: &str,
    label: &SharedString,
    state: RowState,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let el = div()
        .id(ElementId::Name(format!("more-{id}").into()))
        .role(Role::TreeItem)
        .aria_label(label.clone())
        .aria_selected(spoken_selection(state.selected, state.keyboard))
        .relative()
        .h(px(t.metrics.row_height))
        .pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
        .pr(px(ROW_CONTENT_INSET))
        .flex()
        .flex_none()
        .items_center();
    highlight(el, state, t)
        .when(!state.selected, |d| d.hover(|s| s.bg(r.hover)))
        .cursor_pointer()
        .text_size(px(t.metrics.row_meta))
        .text_color(r.sidebar_text_subtle)
        .child(label.clone())
}

/// What the account button at the top of the sidebar shows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AccountBadge {
    /// An account's initials on the monogram's grey (SPEC "Monogram").
    Initials(SharedString),
    /// Hermes alone: the connection's letter on a plate in the text tone.
    Plate(SharedString),
    /// No account (Direct alone, Demo Mode, nothing set up): the app's mark.
    App,
    /// Hermes alone, its connection's name holding no letter (an
    /// address): Hermes's glyph on the plate.
    Glyph,
}

/// The sidebar's frame around a body (SPEC "Sidebar"): the top row (the
/// traffic lights' room, or ☰ off the Mac; the account monogram, which
/// opens the account menu; the search button), the search field when open,
/// the selection bar, the list, and the bottom bar (the backend switcher or
/// the sync caption at its leading edge, the round compose button at its
/// trailing edge). Without handlers the controls do nothing (the gallery).
#[derive(IntoElement)]
pub struct SidebarFrame {
    body: AnyElement,
    /// The search field, drawn while `search_open`.
    search: Option<AnyElement>,
    search_open: bool,
    search_focused: bool,
    /// Drawn between search and the body (the selection bar).
    banner: Option<AnyElement>,
    /// The bottom bar's leading control (the backend switcher).
    switcher: Option<AnyElement>,
    sync: SyncState,
    account: Account,
    badge: AccountBadge,
    on_search: Option<ClickHandler>,
    /// The search field holds a query: its ⓧ clears it.
    on_clear_search: Option<ClickHandler>,
    /// Opens the account menu.
    on_account: Option<ClickHandler>,
    on_compose: Option<ClickHandler>,
    /// What the account button is, for its tooltip and description, when
    /// it is not an account (Hermes alone: the connection switcher).
    account_role: Option<SharedString>,
    /// Its width (none: the theme's): the width its edge kept.
    width: Option<f32>,
    /// Tracked by the top row (not a Tab stop): the app moves Previous
    /// Area on from before it.
    head_focus: Option<gpui_kit::FocusHandle>,
}

impl SidebarFrame {
    pub fn new(body: impl IntoElement, sync: SyncState, account: Account) -> Self {
        let badge = AccountBadge::Initials(account.initials().into());
        Self {
            body: body.into_any_element(),
            search: None,
            search_open: false,
            search_focused: false,
            banner: None,
            switcher: None,
            sync,
            account,
            badge,
            on_search: None,
            on_clear_search: None,
            on_account: None,
            on_compose: None,
            account_role: None,
            width: None,
            head_focus: None,
        }
    }
    pub fn head_focus(mut self, handle: gpui_kit::FocusHandle) -> Self {
        self.head_focus = Some(handle);
        self
    }
    /// The search field, shown in place under the top row while `open`.
    pub fn search(mut self, field: impl IntoElement, open: bool, focused: bool) -> Self {
        self.search = Some(field.into_any_element());
        self.search_open = open;
        self.search_focused = focused;
        self
    }
    pub fn banner(mut self, banner: Option<AnyElement>) -> Self {
        self.banner = banner;
        self
    }
    /// The backend switcher, at the bottom bar's leading edge.
    pub fn switcher(mut self, switcher: Option<AnyElement>) -> Self {
        self.switcher = switcher;
        self
    }
    pub fn badge(mut self, badge: AccountBadge) -> Self {
        self.badge = badge;
        self
    }
    /// The search button: opens the field (or closes it).
    pub fn on_search(mut self, h: ClickHandler) -> Self {
        self.on_search = Some(h);
        self
    }
    /// While the field holds a query: its ⓧ.
    pub fn on_clear_search(mut self, h: Option<ClickHandler>) -> Self {
        self.on_clear_search = h;
        self
    }
    pub fn width(mut self, width: f32) -> Self {
        self.width = Some(width);
        self
    }
    pub fn account_role(mut self, role: Option<SharedString>) -> Self {
        self.account_role = role;
        self
    }
    pub fn on_account(mut self, h: ClickHandler) -> Self {
        self.on_account = Some(h);
        self
    }
    pub fn on_compose(mut self, h: ClickHandler) -> Self {
        self.on_compose = Some(h);
        self
    }
}

/// The search field (SPEC "Search Field"): 28 tall, round, on the
/// segmented track's tone; a glyph, the field, and while it holds a query
/// its ⓧ; the 2 pt focus ring while it has the keyboard.
pub fn search_pill(
    field: Option<AnyElement>,
    focused: bool,
    t: &ConduitTheme,
    st: &Strings,
    clear: Option<ClickHandler>,
) -> Div {
    let r = t.roles;
    let m = t.metrics;
    let track = if t.dark {
        with_alpha(gpui_kit::white(), 0.08)
    } else {
        with_alpha(gpui_kit::black(), 0.06)
    };
    let clear = clear.map(|h| {
        div()
            .id("sidebar-search-clear")
            .debug_selector(|| "sidebar-search-clear".into())
            .role(Role::Button)
            .aria_label(st.clear_search.clone())
            .flex_none()
            .size(px(18.))
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .cursor_pointer()
            .hover(|s| s.bg(r.hover))
            .child(icon(IconName::CircleX, 14., r.text_faint))
            .tip(st.clear_search.clone(), None)
            // Not the field's own mouse handling (which would focus it).
            .on_mouse_down(gpui_kit::MouseButton::Left, |_, window, cx| {
                window.prevent_default();
                cx.stop_propagation();
            })
            .on_click(move |e, window, cx| h(e, window, cx))
    });
    div()
        .relative()
        .h(px(28.))
        .pl(px(10.))
        .pr(px(6.))
        .flex()
        .items_center()
        .gap(px(6.))
        .rounded(px(14.))
        .bg(track)
        .child(icon(IconName::Search, 14., r.text_faint))
        .child(match field {
            Some(f) => div().flex_1().min_w_0().child(f).into_any_element(),
            None => div()
                .flex_1()
                .text_size(px(13.))
                .text_color(r.text_faint)
                .child(st.search.clone())
                .into_any_element(),
        })
        .children(clear)
        .when(focused, |d| d.child(ring_overlay(Ring::Outset(14.), t)))
        .text_size(px(m.control))
}

/// The account button's face (SPEC "Monogram", 26).
pub fn account_badge(badge: &AccountBadge, size: f32, t: &ConduitTheme) -> Div {
    match badge {
        AccountBadge::Initials(i) => monogram(i, size, t),
        AccountBadge::Plate(letter) => div()
            .flex_none()
            .size(px(size))
            .rounded_full()
            .bg(if t.dark {
                with_alpha(t.roles.text, 0.12)
            } else {
                with_alpha(gpui_kit::black(), 0.12)
            })
            .flex()
            .items_center()
            .justify_center()
            .text_size(px(size * 0.4))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(t.roles.sidebar_text)
            .child(letter.clone()),
        AccountBadge::App => div()
            .flex_none()
            .size(px(size))
            .flex()
            .items_center()
            .justify_center()
            .child(crate::assets::brand_mark(size * 0.8, t.roles.sidebar_text)),
        AccountBadge::Glyph => div()
            .flex_none()
            .size(px(size))
            .rounded_full()
            .bg(if t.dark {
                with_alpha(t.roles.text, 0.12)
            } else {
                with_alpha(gpui_kit::black(), 0.12)
            })
            .flex()
            .items_center()
            .justify_center()
            .child(icon(IconName::Bot, size * 0.5, t.roles.sidebar_text)),
    }
}

impl RenderOnce for SidebarFrame {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let st = cx.strings().clone();
        let keys = hints(cx);
        let r = t.roles;
        let m = t.metrics;
        let account = self.account.clone();
        let role = self
            .account_role
            .clone()
            .unwrap_or_else(|| st.account.clone());
        let monogram_size = chrome::layout::SIDEBAR_MONOGRAM;
        // Opens the account menu: a pop-up button, as the app's other
        // buttons that open a menu (it doesn't shrink when pressed).
        // R1's rule for a button that opens a menu: the pressed fill, no
        // shrink. Hover and press are washes over the face.
        let (hover, pressed) = (r.hover, r.pressed);
        let account_button = div()
            .id("account-switcher")
            .group("account-switcher")
            .role(Role::ComboBox)
            .aria_label(SharedString::from(account.accessible_name()))
            .aria_description(role.clone())
            .relative()
            .flex_none()
            .size(px(monogram_size))
            .rounded_full()
            .cursor_pointer()
            .tip(role.clone(), None)
            .child(account_badge(&self.badge, monogram_size, &t))
            .child(
                div()
                    .id("account-switcher-wash")
                    .absolute()
                    .inset_0()
                    .rounded_full()
                    .group_hover("account-switcher", move |s| s.bg(hover))
                    .group_active("account-switcher", move |s| s.bg(pressed)),
            )
            .on_click(on_click_or_noop(self.on_account))
            .keyboard_control(Ring::Outset(monogram_size / 2.), window, cx);
        let search_button = GlassButton::new(
            "sidebar-search-button",
            IconName::Search,
            st.search_chats.clone(),
        )
        .shortcut(keys.find.clone())
        .toggled(self.search_open)
        .on_click(
            self.on_search
                .unwrap_or_else(|| std::rc::Rc::new(|_, _, _| {})),
        );
        // As tall as the header's row beside it, so their buttons line up
        // across the divider: 52, and 56 at Comfortable (12 + 36 + 8).
        let top_row = top_row_height(&t);
        let chrome = chrome::active(cx).cloned();
        let corners = chrome
            .as_ref()
            .map(chrome::Chrome::corners)
            .unwrap_or_default();
        let header = match &chrome {
            // After the traffic lights' room: the monogram, then search at
            // the trailing edge; drag anywhere else.
            None => drag_region("sidebar-titlebar")
                .h(px(top_row))
                .flex_none()
                .flex()
                .items_center()
                .pl(px(TRAFFIC_LIGHTS_WIDTH + 8.))
                .pr(px(12.))
                .child(account_button)
                .child(div().flex_1())
                .child(search_button)
                .into_any_element(),
            // ☰ (drawn over the window's corner) in the traffic lights'
            // place, the monogram after it.
            Some(c) if c.style == ChromeStyle::Windows => {
                chrome::header_drag("sidebar-titlebar", Some(c.style), window, cx)
                    .h(px(top_row))
                    .flex_none()
                    .flex()
                    .items_center()
                    .pl(px(c.rooms(true).start + 8.))
                    .pr(px(12.))
                    .child(div().occlude().child(account_button))
                    .child(div().flex_1())
                    .child(div().occlude().child(search_button))
                    .into_any_element()
            }
            // libadwaita's sidebar header bar: ☰, the monogram, the app's
            // name centred (whole, or not at all), search at the end.
            Some(c) => {
                let mut font = window.text_style().font();
                font.weight = FontWeight::BOLD;
                let size = window.text_style().font_size.to_pixels(window.rem_size());
                let run = window.text_style().to_run(c.title.len());
                let run = gpui_kit::TextRun { font, ..run };
                let shaped = window
                    .text_system()
                    .shape_line(c.title.clone(), size, &[run], None);
                let start = c.rooms(true).start;
                let width = self.width.unwrap_or(m.sidebar_width);
                let title_w = f32::from(shaped.width);
                let whole = chrome::layout::gnome_title_fits(width, start, m.glass_button, title_w);
                chrome::header_drag("sidebar-titlebar", Some(c.style), window, cx)
                    .relative()
                    .h(px(top_row))
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .pl(px(c.rooms(true).start.max(chrome::layout::CHROME_EDGE)))
                    .pr(px(12.))
                    .child(MainMenuButton::new(c.menu.clone()))
                    .child(account_button)
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .px(px(6.))
                            .text_center()
                            .font_weight(FontWeight::BOLD)
                            .text_color(r.sidebar_text)
                            .when(whole, |d| d.child(c.title.clone())),
                    )
                    .child(search_button)
                    .into_any_element()
            }
        };
        let header = div()
            .debug_selector(|| "sidebar-top-row".into())
            .flex_none()
            .when_some(self.head_focus.as_ref(), |d, h| d.track_focus(h))
            .child(header);
        let search = self.search.filter(|_| self.search_open).map(|field| {
            div().flex_none().px(px(12.)).pb(px(8.)).child(
                search_pill(
                    Some(field),
                    self.search_focused,
                    &t,
                    &st,
                    self.on_clear_search,
                )
                .id("sidebar-search"),
            )
        });
        let compose_size = m.glass_button;
        let compose = GlassButton::new("sidebar-compose", IconName::SquarePen, st.new_chat.clone())
            .shortcut(keys.new_chat.clone())
            .on_click(
                self.on_compose
                    .unwrap_or_else(|| std::rc::Rc::new(|_, _, _| {})),
            );
        // The sync caption: while syncing, or when the last sync failed;
        // with Hermes alone, the connection's, always.
        let caption = (!matches!(self.sync, SyncState::Synced { .. })).then(|| {
            let label = match &self.sync {
                SyncState::Synced { detail }
                | SyncState::Syncing { detail }
                | SyncState::Offline { detail }
                | SyncState::Connection { detail, .. } => detail.clone(),
            };
            sync_caption(&self.sync, cx)
                .id("sync-progress")
                .role(Role::Status)
                .aria_label(label)
        });
        let has_switcher = self.switcher.is_some();
        let (leading, above) = match (self.switcher, caption) {
            (Some(s), c) => (Some(s), c),
            (None, c) => (c.map(IntoElement::into_any_element), None),
        };
        div()
            .id("sidebar")
            .role(Role::Navigation)
            .aria_label(st.sidebar.clone())
            .w(px(self.width.unwrap_or(m.sidebar_width)))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .bg(r.sidebar)
            .rounded_tl(px(corners.top_left))
            .rounded_bl(px(corners.bottom_left))
            .child(header)
            .children(search)
            .children(self.banner)
            .child(
                div()
                    .flex_1()
                    .min_h_0()
                    .overflow_hidden()
                    .flex()
                    .flex_col()
                    .child(self.body),
            )
            .children(above.map(|c| div().flex_none().px(px(12.)).pt(px(4.)).child(c)))
            // The bottom bar: its controls 14 above the sidebar's bottom;
            // the list fades out above them.
            .child(
                div()
                    .id("sidebar-bottom-bar")
                    .flex_none()
                    .h(px(BOTTOM_BAR_TOP + compose_size + BOTTOM_BAR_BELOW))
                    .px(px(12.))
                    .pb(px(BOTTOM_BAR_BELOW))
                    .flex()
                    .items_end()
                    .justify_between()
                    .gap(px(8.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .h(px(compose_size))
                            .flex()
                            .items_center()
                            .when(!has_switcher, |d| d.overflow_hidden())
                            .children(leading),
                    )
                    .child(compose),
            )
    }
}

/// The sidebar's top row: the header's row height in each density (R2:
/// 52 at Standard, 12 + 36 + 8 = 56 at Comfortable).
pub fn top_row_height(t: &ConduitTheme) -> f32 {
    if t.metrics.glass_button > 32. {
        56.
    } else {
        TOOLBAR_HEIGHT
    }
}

/// The room the bottom bar keeps above its controls, inside the list's
/// bottom fade.
pub const BOTTOM_BAR_TOP: f32 = 2.;
/// The room under the bottom bar's controls (SPEC padding bottom 14).
pub const BOTTOM_BAR_BELOW: f32 = 14.;
/// How far the list fades out above the bottom bar's controls (SPEC: the
/// bar's fade reaches full material 45% down its 60).
pub const BOTTOM_FADE: f32 = 27.;

/// A backend in the [`BackendSwitcher`].
#[derive(Clone)]
pub struct BackendSlot {
    /// Its letters on the plate ("OI", "H", "D").
    pub letters: SharedString,
    /// Its name, as VoiceOver and the tooltip say it.
    pub label: SharedString,
    /// Something is marked on the side not shown: a dot on its plate, and
    /// this said after its name.
    pub dot: Option<SharedString>,
}

/// The backend switcher (SPEC "Backend Switcher"): the backends as letter
/// plates in a glass capsule, the shown one on a raised white slot. A
/// radio group to VoiceOver.
#[derive(IntoElement)]
pub struct BackendSwitcher {
    id: ElementId,
    label: SharedString,
    slots: Vec<BackendSlot>,
    selected: usize,
    on_select: Option<SelectHandler>,
}

impl BackendSwitcher {
    pub fn new(
        id: impl Into<ElementId>,
        label: impl Into<SharedString>,
        slots: Vec<BackendSlot>,
        selected: usize,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            slots,
            selected,
            on_select: None,
        }
    }
    pub fn on_select(mut self, f: SelectHandler) -> Self {
        self.on_select = Some(f);
        self
    }
}

impl RenderOnce for BackendSwitcher {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let g = t.glass();
        let on_fill = if t.dark {
            gpui_kit::rgb(0x636366).into()
        } else {
            gpui_kit::white()
        };
        let base = self.id.clone();
        let count = self.slots.len();
        // One key-view stop for the whole switcher, as the segmented control
        // it replaces: Tab reaches it, the arrows choose, and the chosen
        // plate shows the ring and is what VoiceOver hears.
        let focus = full_keyboard_access(cx)
            .then(|| control_focus_handle(&self.id, window, cx).tab_stop(true));
        let focused = focus.as_ref().is_some_and(|f| f.is_focused(window));
        let slots: Vec<_> = self
            .slots
            .into_iter()
            .enumerate()
            .map(|(ix, slot)| {
                let on = ix == self.selected;
                let letters_size = if slot.letters.chars().count() > 1 {
                    7.
                } else {
                    9.
                };
                let pick = self.on_select.clone();
                let id = ElementId::NamedChild(
                    std::sync::Arc::new(base.clone()),
                    format!("{ix}").into(),
                );
                let spoken: SharedString = match slot.dot.as_ref().filter(|_| !on) {
                    Some(dot) => format!("{}, {dot}", slot.label).into(),
                    None => slot.label.clone(),
                };
                div()
                    .id(id)
                    .role(Role::RadioButton)
                    .aria_label(spoken)
                    .aria_toggled(Toggled::from(on))
                    .aria_position_in_set(ix + 1)
                    .aria_size_of_set(count)
                    .when(on && focused, |d| d.aria_active_descendant())
                    .relative()
                    .size(px(26.))
                    .flex_none()
                    .rounded_full()
                    .flex()
                    .items_center()
                    .justify_center()
                    .when(on, |d| {
                        d.bg(on_fill)
                            .shadow(vec![drop_shadow(0.5, 2., shadow_tone(t.dark))])
                    })
                    .when(!on, |d| d.cursor_pointer().hover(|s| s.bg(r.hover)))
                    .tip(slot.label.clone(), None)
                    .child(
                        div()
                            .size(px(18.))
                            .rounded_full()
                            .bg(if on { r.primary } else { r.text_faint })
                            .flex()
                            .items_center()
                            .justify_center()
                            .text_size(px(letters_size))
                            .font_weight(FontWeight::BOLD)
                            .text_color(r.primary_foreground)
                            .child(slot.letters.clone()),
                    )
                    .when(slot.dot.is_some() && !on, |d| {
                        d.child(
                            div()
                                .absolute()
                                .top(px(1.))
                                .right(px(1.))
                                .size(px(7.))
                                .rounded_full()
                                .bg(r.primary)
                                .border_1()
                                .border_color(g.fill),
                        )
                    })
                    .when(on && focused, |d| {
                        d.child(ring_overlay(Ring::Outset(13.), &t))
                    })
                    // A click chooses without taking focus, as AppKit's.
                    .on_any_mouse_down(|_, window, _| window.prevent_default())
                    .on_click(move |_, window, cx| {
                        if let Some(f) = &pick {
                            f(ix, window, cx);
                        }
                    })
            })
            .collect();
        let (selected, on_select) = (self.selected, self.on_select.clone());
        let capsule = div()
            .id(self.id)
            .role(Role::RadioGroup)
            .aria_label(self.label)
            .when_some(focus, |d, focus| {
                d.track_focus(&focus)
                    .on_any_mouse_down(|_, window, _| window.prevent_default())
                    .on_key_down(radio_keys(selected, count, on_select))
            })
            .h(px(32.))
            .p(px(3.))
            .flex()
            .items_center()
            .gap(px(2.))
            .rounded(px(16.))
            .bg(g.fill)
            .shadow(g.shadow.clone())
            .children(slots);
        crate::views::primitives::hairline(capsule, g.border)
    }
}

/// The account's monogram as the phone draws it: white initials on a mid
/// grey disc (SPEC `monogram` #5A5A5E / #8E8E93), the same in every palette.
pub fn monogram(initials: &str, size: f32, t: &ConduitTheme) -> Div {
    let fill: Hsla = if t.dark {
        gpui_kit::rgb(0x8E8E93).into()
    } else {
        gpui_kit::rgb(0x5A5A5E).into()
    };
    div()
        .flex_none()
        .size(px(size))
        .rounded_full()
        .bg(fill)
        .flex()
        .items_center()
        .justify_center()
        .text_size(px((size * 0.385).round()))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(gpui_kit::white())
        .child(SharedString::from(initials.to_string()))
}

/// The sidebar for a whole [`SidebarModel`] (not virtualized: the gallery's
/// fixed screens).
#[derive(IntoElement)]
pub struct Sidebar {
    model: SidebarModel,
    on_select: Option<ClickHandler>,
}

impl Sidebar {
    pub fn new(model: SidebarModel) -> Self {
        Self {
            model,
            on_select: None,
        }
    }
    pub fn on_select(mut self, handler: ClickHandler) -> Self {
        self.on_select = Some(handler);
        self
    }
}

impl RenderOnce for Sidebar {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let st = cx.strings().clone();
        let model = self.model;
        let state = |id: &SharedString| RowState {
            selected: model.selected.as_ref() == Some(id),
            hovered: model.hovered.as_ref() == Some(id),
            context: model.context_target.as_ref() == Some(id),
            ..Default::default()
        };
        let on_select = self.on_select.clone();
        let row = |chat: &ChatRow, place: Option<&TreePlace>| -> AnyElement {
            chat_row(
                chat,
                state(&chat.id),
                place,
                default_actions(chat, &st),
                None,
                &t,
            )
            .on_click(on_click_or_noop(on_select.clone()))
            .into_any_element()
        };
        let heading = |id: &str, label: &SharedString, window: &mut Window, cx: &mut App| {
            let turn = heading_turn(&ElementId::Name(format!("g-{id}").into()), true, window, cx);
            heading_row(id, label, Some(true), turn, None, None, &t)
        };
        let gap = || div().flex_none().h(px(GROUP_GAP - 1.)).into_any_element();
        let mut rows: Vec<AnyElement> = vec![];
        if !model.pinned.is_empty() {
            rows.push(heading("pinned", &st.pinned, window, cx).into_any_element());
            rows.extend(model.pinned.iter().map(|c| row(c, None)));
        }
        if !model.folders.is_empty() {
            if !rows.is_empty() {
                rows.push(gap());
            }
            rows.push(
                heading("folders", &st.folders, window, cx)
                    .child(
                        IconButton::new("new-folder", IconName::FolderPlus, st.new_folder.clone())
                            .size(22., 15.),
                    )
                    .into_any_element(),
            );
            for folder in &model.folders {
                rows.push(gallery_folder_row(folder, &t).into_any_element());
                if folder.expanded {
                    let n = folder.chats.len();
                    for (ix, chat) in folder.chats.iter().enumerate() {
                        let place = TreePlace {
                            carries: vec![],
                            last: ix + 1 == n,
                        };
                        rows.push(row(chat, Some(&place)));
                    }
                }
            }
        }
        for group in &model.groups {
            if !rows.is_empty() {
                rows.push(gap());
            }
            let id = group.label.to_lowercase().replace(' ', "-");
            rows.push(heading(&id, &group.label, window, cx).into_any_element());
            rows.extend(group.chats.iter().map(|c| row(c, None)));
        }
        let body = div()
            .id("sidebar-scroll")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .px(px(8.))
            .pb(px(8.))
            .flex()
            .flex_col()
            .gap(px(1.))
            .children(rows);
        SidebarFrame::new(body, model.sync.clone(), model.account.clone())
    }
}

fn gallery_folder_row(folder: &FolderRow, t: &ConduitTheme) -> Stateful<Div> {
    folder_row(
        &FolderLine {
            id: folder.id.clone(),
            name: folder.name.clone(),
            count: Some(folder.chats.len()),
            count_label: SharedString::from(format!("{} chats", folder.chats.len())),
            expanded: folder.expanded,
            badge: None,
            emoji: None,
        },
        None,
        RowState::default(),
        None,
        t,
    )
}

/// The one-line sync caption (SPEC "Sync Caption"): a glyph 11 and its
/// text 11 in the tertiary tone; a paused or failed sync in `danger`. With
/// Hermes alone (SPEC "Hermes-only sidebar"), the connection's: glyph and
/// text 12, the text in the secondary tone, circle-check in `success`.
pub fn sync_caption(sync: &SyncState, cx: &App) -> Div {
    let t = cx.conduit();
    let r = t.roles;
    let (ic, color, text): (IconName, Hsla, &SharedString) = match sync {
        SyncState::Synced { detail } => (IconName::CircleCheck, r.text_faint, detail),
        SyncState::Syncing { detail } => (IconName::RefreshCw, r.text_faint, detail),
        SyncState::Offline { detail } => (IconName::CloudOff, r.danger, detail),
        SyncState::Connection { detail, reachable } => match reachable {
            Some(true) => (IconName::CircleCheck, r.success, detail),
            Some(false) => (IconName::CloudOff, r.danger, detail),
            None => (IconName::RefreshCw, r.text_faint, detail),
        },
    };
    let connection = matches!(sync, SyncState::Connection { .. });
    let size = if connection { 12. } else { 11. };
    let waiting = matches!(
        sync,
        SyncState::Syncing { .. }
            | SyncState::Connection {
                reachable: None,
                ..
            }
    );
    let glyph = if waiting {
        crate::views::primitives::spinner("sync-caption-spinner", size, color, cx)
    } else {
        icon(ic, size, color).flex_none().into_any_element()
    };
    let failed = matches!(
        sync,
        SyncState::Offline { .. }
            | SyncState::Connection {
                reachable: Some(false),
                ..
            }
    );
    div()
        .px(px(if connection { 4. } else { 8. }))
        .flex()
        .items_center()
        .gap(px(5.))
        .text_size(px(size))
        .text_color(if failed {
            r.danger
        } else if connection {
            r.sidebar_text_subtle
        } else {
            r.text_faint
        })
        .child(glyph)
        .child(div().min_w_0().truncate().child(text.clone()))
}

#[cfg(test)]
mod tests;

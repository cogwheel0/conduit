//! The transcript: a virtualized GPUI `list` over the open chat's rows.
//!
//! * **Fills from the top**, as the phone's does: a chat shorter than the
//!   window starts under the toolbar, and the rows it gains go below. Once
//!   it is taller than the window, its end sits at the bottom (following).
//! * **Rows** are built lazily: only rows on screen ask the store for their
//!   view model, and each keeps its own view (and TextView states) across
//!   frames, keyed by message id.
//! * **Changes** reach the list as small edits: rows that came or went are
//!   spliced in by key (common prefix and suffix); a refetch remeasures
//!   every row (keeping the scroll position); a streaming tick remeasures
//!   only the live row.
//! * **A sent message** goes to the top and stays there while its answer grows
//!   below it ([`turn_pin`]); Quick Ask has none.
//! * **Stick to bottom** while streaming: the list follows its tail until
//!   the user scrolls up, and again once they scroll back down. (Following
//!   must be paused before a programmatic `scroll_by`, or the list snaps
//!   back.) Following lays out
//!   from the end, and a top-aligned list clamps what does not fill the
//!   window to the top, so the change from a short chat to a tall one is
//!   continuous: no jump the moment it overflows. Once the last word of an
//!   answer is out, the view keeps its place ([`rest`]): its suggestions
//!   and the server's copy move nothing on it.
//! * **Eased follow:** when the answer grows (a streaming tick, a row
//!   added at the end) the list's own following is paused, so what is on
//!   screen stays put that frame, and a critically damped spring
//!   ([`Chase`]) carries the view to the new end over about 200 ms,
//!   keeping its speed when more text lands. It hands back to the list's
//!   following once there, and lets go the moment the user scrolls. Under
//!   Reduce Motion the end is followed at once, as before.
//! * **Older messages** load a page at a time when the top row comes into
//!   view, spliced in above without moving what is on screen.
//! * **Citations:** a click on `[n]` opens a popover with the sources it
//!   names; choosing one opens it in the browser.
//! * **Find in Chat** (⌘F) highlights the find bar's text in every loaded
//!   row and scrolls to the current match ([`find`]).

mod along;
mod find;
mod focus_moves;
mod held_words;
pub use find::find_fills;
mod dock;
mod reading;
pub use dock::Dock;
mod remembered;
mod rest;
mod shorter;
mod turn_pin;
pub use find::{FindMatch, FindPart, find_ranges};
pub use remembered::Place;

use std::collections::{HashMap, HashSet};

use conduit_components::ActiveConduitTheme as _;

use conduit_components::motion::{self, Chase, specs};
use conduit_components::views::overlays::{Overlay, card_marker, note_overlay, popover_marker};
use conduit_protocol::ChatSourceDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    Anchor, AnyElement, App, Bounds, Context, ElementId, Entity, FocusHandle, FollowMode,
    FontWeight, ListAlignment, ListState, PathBuilder, Pixels, Point, Role, SharedString,
    Subscription, WeakFocusHandle, Window, anchored, canvas, deferred, div, list, point, px, size,
};

use super::CitationTarget;
use super::rows::{RowFlags, RowHost, RowView, parts::room_between};
use super::time_line::{TimeLines, under_its_time};
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{AnswerGroup, ChatStore, ChatStoreEvent, Role as ChatRole, Row};
use crate::stores::hermes_admin::HermesAdminStore;
use crate::views::hermes_sign_in;

struct Citation {
    key: String,
    numbers: Vec<usize>,
    position: Point<Pixels>,
    /// Opened by hovering the pill: it closes once the pointer leaves the
    /// pill and the preview. A click keeps it open.
    by_hover: bool,
}

/// What a row's popover shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowPopoverKind {
    /// An answer's usage (Info).
    Usage,
    /// A message's versions.
    Versions,
}

#[derive(Clone, Debug, PartialEq)]
struct RowPopover {
    kind: RowPopoverKind,
    key: String,
    position: Point<Pixels>,
}

/// Opens a row's popover in the transcript on screen, hung from `position`
/// (where its button was clicked).
pub fn show_row_popover(kind: RowPopoverKind, key: String, position: Point<Pixels>, cx: &mut App) {
    let Some(target) = cx.try_global::<CitationTarget>().map(|t| t.0.clone()) else {
        return;
    };
    let _ = target.update(cx, |t, cx| {
        t.row_popover = Some(RowPopover {
            kind,
            key,
            position,
        });
        cx.notify();
    });
}

/// The newest row, as far as following goes.
#[derive(Debug, PartialEq)]
enum NewestAnswer {
    /// Not an answer (a question last, or no rows).
    Other,
    /// An answer being written, or a turn on its way.
    Writing,
    /// A done answer: its row key, and whether its suggestions are in.
    Done { key: String, suggestions: bool },
}

/// The room beside the chat's column where the page is no wider than that.
pub(super) const ROW_MARGIN: f32 = 32.;

pub struct Transcript {
    pub(super) store: Entity<ChatStore>,
    host: RowHost,
    list: ListState,
    keys: Vec<String>,
    rows: HashMap<String, RowView>,
    /// Rows drawn since the cache was last pruned.
    drawn: HashSet<String>,
    seen: (u64, u64),
    time_lines: TimeLines,
    citation: Option<Citation>,
    /// The popover just closed, drawn while it fades out.
    leaving_citation: Option<Citation>,
    /// Where the transcript was drawn last (window coordinates), so the
    /// citation popover stays inside the chat column.
    bounds: std::rc::Rc<std::cell::Cell<Bounds<Pixels>>>,
    at_top: bool,
    /// The view is well above the chat's end, not following it: the
    /// scroll-to-bottom button shows.
    away_from_end: bool,
    /// How much of the view's bottom what floats over it takes (its height
    /// and the margin under it; 0 where nothing floats, as in Quick Ask).
    /// The chat pane writes it as the composer is laid out.
    dock: dock::Dock,
    room: dock::Room,
    /// Easing toward the end (see the module doc), with its last frame.
    chase: Option<(Chase, std::time::Instant)>,
    /// The end moved since the list last laid out: its new place is known
    /// only after the next layout, so the chase cannot have arrived yet.
    chase_fresh: bool,
    /// Frames in a row the chase has sat at the end.
    chase_quiet: u8,
    /// Where the view stays once an answer has ended ([`rest`]).
    rest: Option<rest::Rest>,
    held: held_words::Shared,
    /// Where the chat was left, until the page is there.
    coming: Option<remembered::Coming>,
    along: along::Along,
    /// The question at the top of the page, or on its way there.
    turn_pin: Option<turn_pin::TurnPin>,
    /// The list has a row of room under the last ([`turn_pin`]).
    has_room: bool,
    /// That is for a page that would fall ([`shorter`]).
    kept_room: Option<shorter::KeptRoom>,
    /// How much the last answer said at the last sync.
    said: usize,
    /// A message of the queue is on its way out.
    queue_sends: bool,
    /// Those of its messages that are on their way.
    queue_frozen: HashSet<String>,
    newest_question: Option<String>,
    /// Whether a message of the queue is pinned as it goes. Not in Quick Ask.
    pins_queued: bool,
    /// The view rested there: the next growth is followed from here.
    parked: bool,
    /// How high the buttons under the newest answer were as last looked at.
    buttons: f32,
    /// The newest answer as the last sync saw it: the view rests as it ends.
    newest: NewestAnswer,
    focus: FocusHandle,
    /// What had focus when last drawn: Tab moving onto a row's buttons
    /// scrolls that row into view.
    last_focus: Option<WeakFocusHandle>,
    /// Whether the edges fade by painting the content colour over them
    /// (exactly an alpha fade on the opaque chat column). Off where the
    /// surface is translucent and the window masks GPUI's layer instead
    /// (Quick Ask).
    painted_fades: bool,
    /// The room above the first row ([`TOP_INSET`] by default; under the
    /// main window's floating header, its height and a little more).
    top_inset: f32,
    /// Find in Chat, while its bar is open.
    find: Option<find::Finder>,
    /// A row's Usage or Versions popover, and the one fading out.
    row_popover: Option<RowPopover>,
    leaving_row_popover: Option<RowPopover>,
    /// Settings › Chat › Message Actions: the actions shown under each
    /// answer, in order, or `None` for Automatic.
    action_prefs: Option<Vec<String>>,
    /// As [`RowFlags::hermes_sign_in`].
    hermes_sign_in: bool,
    /// The answer being read aloud (its shown version's id).
    reading: Option<String>,
    /// Its sentence and word, marked in place.
    reader: Option<reading::Reader>,
    /// Show All Branches… in the version list: the chat pane opens them.
    on_branches: Option<super::popovers::ShowBranches>,
    /// A hover on a citation pill: the preview opens after a moment, and
    /// one opened by hover closes a moment after the pointer leaves.
    citation_hover: Option<gpui_kit::Task<()>>,
    /// The pointer is over the preview.
    citation_preview_hovered: bool,
    /// The chat is being read, and whether that takes long enough to say so.
    opening: Option<Opening>,
    _subscriptions: Vec<Subscription>,
}

/// Where keyboard focus is, as Tab walks the chat: on a row's controls,
/// below the transcript (the composer and what is docked over it), or
/// elsewhere (the toolbar, the sidebar).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Spot {
    Row(usize),
    Below,
    Elsewhere,
}

/// The rows a Tab move from `from` to `to` passed over without stopping, of
/// `rows` rows (`back`: Shift-Tab). A move that came round the window's
/// order the other way (from the first row drawn back to the composer, say,
/// when nothing above it was drawn) passed over every row on its way. Moves
/// that do not cross rows (within one, within the composer) pass over none.
pub fn passed_over(back: bool, from: Spot, to: Spot, rows: usize) -> std::ops::Range<usize> {
    use Spot::*;
    let none = 0..0;
    match (back, from, to) {
        (true, Below, Row(t)) => t + 1..rows,
        (true, Below, Elsewhere) => 0..rows,
        (true, Row(r), Row(t)) if t < r => t + 1..r,
        (true, Row(r), Row(t)) if t > r => 0..r,
        (true, Row(r), Below | Elsewhere) => 0..r,
        (false, Row(r), Row(t)) if t > r => r + 1..t,
        (false, Row(r), Row(t)) if t < r => r + 1..rows,
        (false, Row(r), Below | Elsewhere) => r + 1..rows,
        _ => none,
    }
}

/// How quickly the view catches up with a growing answer (the spring's
/// response, in seconds).
const FOLLOW_RESPONSE: f32 = 0.2;

/// Rows kept beyond those on screen before the cache is pruned.
const ROW_CACHE: usize = 400;

/// The fade at the top that earlier messages slide under.
const TOP_FADE: f32 = 20.;
const SCROLL_BUTTON_INSET: f32 = 12.;
/// How far the fade reaches above a floating composer (SPEC: 96 from the
/// window's bottom, over a 44 composer 16 up).
const COMPOSER_FADE: f32 = 36.;
/// How long a pointer rests on a citation before its preview opens, and how
/// long a preview opened that way stays once the pointer has left.
const CITATION_HOVER_MS: u64 = 450;
const CITATION_LEAVE_MS: u64 = 250;

/// Most chats are there at once: the loading mark waits this long, so as not
/// to flash.
const OPENING_WAIT: std::time::Duration = std::time::Duration::from_millis(300);

enum Opening {
    Waiting { _timer: gpui_kit::Task<()> },
    Shown,
}

/// The citation popover's width, and its tail's height.
const POPOVER_WIDTH: f32 = 320.;
pub(crate) const TAIL_HEIGHT: f32 = 8.;

/// The popover's tail: a small triangle in the card's fill with its
/// outline on the two slanted edges, its tip `x` from the card's left, on
/// the top edge (`up`) or the bottom one. It overlaps the card's border by
/// a point so the two read as one shape.
pub(crate) fn popover_tail(
    x: Pixels,
    up: bool,
    fill: gpui_kit::Hsla,
    line: gpui_kit::Hsla,
) -> AnyElement {
    let half = px(TAIL_HEIGHT);
    canvas(
        move |bounds, window, cx| {
            let at = if up {
                bounds.top()
            } else {
                bounds.bottom() - half
            };
            let tail = Bounds::new(point(bounds.left() + x - half, at), size(half * 2., half));
            let tail = Overlay {
                bounds: tail,
                radius: px(0.),
                popover: true,
            };
            note_overlay(tail, window, cx);
        },
        move |bounds, _, window, _| {
            let o = bounds.origin;
            let (base_y, tip_y) = if up {
                (o.y + px(TAIL_HEIGHT + 1.), o.y)
            } else {
                (
                    o.y + bounds.size.height - px(TAIL_HEIGHT + 1.),
                    o.y + bounds.size.height,
                )
            };
            let (l, tip, r) = (
                point(o.x + x - half, base_y),
                point(o.x + x, tip_y),
                point(o.x + x + half, base_y),
            );
            let mut shape = PathBuilder::fill();
            shape.move_to(l);
            shape.line_to(tip);
            shape.line_to(r);
            shape.close();
            if let Ok(path) = shape.build() {
                window.paint_path(path, fill);
            }
            let mut edge = PathBuilder::stroke(px(1.));
            edge.move_to(l);
            edge.line_to(tip);
            edge.line_to(r);
            if let Ok(path) = edge.build() {
                window.paint_path(path, line);
            }
        },
    )
    .absolute()
    .top_0()
    .left_0()
    .size_full()
    .into_any_element()
}
/// Above the first row, so a chat's start clears the top fade (with a row's
/// own room above its message, its first line sits ~22 pt down).
const TOP_INSET: f32 = 12.;
/// Below the last row (an answer keeps no room of its own under its action
/// row), so a chat's end clears the fade over the composer: an answer's
/// last line, or its Suggestions, end ~32 pt above the composer.
const BOTTOM_INSET: f32 = TOP_FADE + 12.;
impl Transcript {
    /// Selects the newest answer's first text block whole, as a drag across
    /// it would (the E2E pass's selection for Ask Conduit).
    pub fn select_newest_answer(&mut self, cx: &mut Context<Self>) -> bool {
        let store = self.store.read(cx);
        let newest = store
            .rows()
            .iter()
            .rev()
            .find(|r| {
                store
                    .item(**r)
                    .is_some_and(|i| i.role == crate::stores::chat::Role::Assistant)
            })
            .map(|r| store.row_key(*r));
        let Some(RowView::Assistant(row)) = newest.and_then(|k| self.rows.get(&k)) else {
            return false;
        };
        let state = row.read(cx).texts.values().next().map(|(_, s)| s.clone());
        match state {
            Some(state) => {
                state.update(cx, |s, cx| s.select_all(cx));
                true
            }
            None => false,
        }
    }

    /// The text selected in an answer, if any (as selected: not trimmed),
    /// for Ask Conduit and Copy.
    pub fn selected_reply_text(&self, cx: &App) -> Option<String> {
        self.rows.values().find_map(|row| match row {
            RowView::Assistant(a) => a.read(cx).selected_text(cx),
            RowView::User(_) => None,
        })
    }

    pub fn new(store: Entity<ChatStore>, host: RowHost, cx: &mut Context<Self>) -> Self {
        // Top-aligned, so a short chat starts under the toolbar; following
        // the tail keeps a tall one's end at the bottom (see the module doc).
        let list = ListState::new(0, ListAlignment::Top, px(800.));
        list.set_follow_mode(FollowMode::Tail);
        let weak = cx.entity().downgrade();
        list.set_scroll_handler(move |event, _, cx| {
            let at_top = event.visible_range.start == 0;
            let _ = weak.update(cx, |t, cx| t.scrolled(at_top, cx));
        });
        let mut subscriptions = vec![
            cx.observe(&store, |this, _, cx| this.sync(cx)),
            // Scroll on Version Change (the account's Interface setting):
            // another version of a message goes to the chat's end, as the
            // web client does.
            cx.subscribe(&store, |this, _, event: &ChatStoreEvent, cx| {
                if matches!(event, ChatStoreEvent::VersionShown)
                    && crate::stores::interface::InterfaceStore::applied(cx).scroll_on_branch_change
                {
                    this.scroll_to_end(cx);
                }
                if matches!(event, ChatStoreEvent::EmbedOpened) && this.follows_end() {
                    this.stop_following();
                }
                if let ChatStoreEvent::PagePart { y } = event {
                    this.bring_up(*y, cx);
                }
            }),
        ];
        // A chat a coding agent answers offers no Regenerate or Edit, and no answer
        // can be pressed before a message can go: the rows follow the composer's word.
        if let Some(composer) = host
            .composer
            .as_ref()
            .and_then(gpui_kit::WeakEntity::upgrade)
        {
            let says = |composer: &crate::stores::composer::ComposerStore| {
                (composer.agent_chat(), composer.can_name_model())
            };
            let mut said = says(composer.read(cx));
            subscriptions.push(cx.observe(&composer, move |_, composer, cx| {
                let now = says(composer.read(cx));
                if now != said {
                    said = now;
                    cx.notify();
                }
            }));
        }
        let mut this = Self {
            store,
            host,
            list,
            keys: vec![],
            rows: HashMap::new(),
            drawn: HashSet::new(),
            seen: (u64::MAX, u64::MAX),
            time_lines: TimeLines::new(cx),
            citation: None,
            leaving_citation: None,
            citation_hover: None,
            citation_preview_hovered: false,
            opening: None,
            bounds: Default::default(),
            at_top: false,
            away_from_end: false,
            dock: Default::default(),
            room: Default::default(),
            chase: None,
            chase_fresh: false,
            chase_quiet: 0,
            rest: None,
            held: Default::default(),
            coming: None,
            turn_pin: None,
            has_room: false,
            kept_room: None,
            said: 0,
            queue_sends: false,
            queue_frozen: Default::default(),
            newest_question: None,
            pins_queued: true,
            parked: false,
            buttons: 0.,
            newest: NewestAnswer::Other,
            along: Default::default(),
            focus: cx.focus_handle(),
            last_focus: None,
            painted_fades: true,
            top_inset: TOP_INSET,
            find: None,
            row_popover: None,
            leaving_row_popover: None,
            action_prefs: None,
            hermes_sign_in: false,
            reading: None,
            reader: None,
            on_branches: None,
            _subscriptions: subscriptions,
        };
        this.sync(cx);
        this
    }

    /// Settings › Chat › Message Actions, as the rows lay out their actions.
    /// Which answer is being read aloud (its Read Aloud says Stop Speaking).
    pub fn set_reading(&mut self, reading: Option<String>, cx: &mut Context<Self>) {
        if self.reading != reading {
            self.reading = reading;
            cx.notify();
        }
    }

    /// Knows from `admin` whether an answer's card can sign in to the Hermes in
    /// use from here.
    pub fn follow_hermes(&mut self, admin: &Entity<HermesAdminStore>, cx: &mut Context<Self>) {
        self.hermes_sign_in = hermes_sign_in::way(admin.read(cx)).is_some();
        let follows = cx.observe(admin, |this, admin, cx| {
            let offered = hermes_sign_in::way(admin.read(cx)).is_some();
            if std::mem::replace(&mut this.hermes_sign_in, offered) != offered {
                cx.notify();
            }
        });
        self._subscriptions.push(follows);
    }

    pub fn set_action_prefs(&mut self, prefs: Option<Vec<String>>, cx: &mut Context<Self>) {
        if self.action_prefs != prefs {
            self.action_prefs = prefs;
            cx.notify();
        }
    }

    /// What Show All Branches… does (the chat pane's Branches sheet).
    pub fn set_on_branches(&mut self, f: super::popovers::ShowBranches) {
        self.on_branches = Some(f);
    }

    /// The flags every row is drawn with now.
    pub(super) fn flags(&self, cx: &App) -> RowFlags {
        let store = self.store.read(cx);
        RowFlags {
            can_branch: store.can_branch(),
            can_run_again: store.can_run_again(),
            can_follow_up: !store.missing && !store.read_only(),
            message_waits: store.message_waits(cx),
            awaits_models: self.host.awaits_models(cx),
            abilities: store.abilities(),
            merging: store.merging(),
            actions: self.action_prefs.clone(),
            reading: self.reading.clone(),
            hermes: store.hermes().is_some(),
            hermes_sign_in: self.hermes_sign_in,
            agent_chat: self.host.agent_chat(cx),
            interface: crate::stores::interface::InterfaceStore::applied(cx),
            notes: self.host.notes(cx),
        }
    }

    /// The account's Interface settings changed: every row is drawn and
    /// measured again (bubbles, the column's width and folded sections
    /// change heights).
    pub fn interface_changed(&mut self, cx: &mut Context<Self>) {
        self.list.remeasure();
        cx.notify();
    }

    /// ↑ in an empty message box, as Open WebUI's: the last message sent
    /// opens for editing in place, brought into view. False when there is
    /// none the chat lets be edited.
    pub fn edit_last_message(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        let store = self.store.read(cx);
        let Some(ix) = store.rows().iter().rposition(|row| {
            store.item(*row).is_some_and(|item| {
                // Not a message the server wrote: it is not the user's.
                item.role == crate::stores::chat::Role::User && item.stored && !item.server_wrote()
            })
        }) else {
            return false;
        };
        let Some((_, RowView::User(row))) = self.find_row_view(ix, cx) else {
            return false;
        };
        row.update(cx, |r, cx| r.start_editing(window, cx));
        if !row.read(cx).editing() {
            return false;
        }
        let there = self.is_on_page(ix);
        // Followed on, the end would take it away.
        if !there || self.follows_end() {
            self.let_go();
            self.list.pause_following_tail();
        }
        if !there {
            self.list.scroll_to(gpui_kit::ListOffset {
                item_ix: ix,
                offset_in_item: px(0.),
            });
        }
        cx.notify();
        true
    }

    /// Whether all of row `ix` was in view last frame, clear of what floats over it.
    fn is_on_page(&self, ix: usize) -> bool {
        let page = self.list.viewport_bounds();
        // The list leaves its top padding out of a row's place.
        let end = page.bottom() - px(self.top_inset + self.bottom_inset());
        (self.list.bounds_for_item(ix))
            .is_some_and(|row| row.top() >= page.top() - px(0.5) && row.bottom() <= end)
    }

    /// Which row popover shows, if one does (the E2E pass checks it).
    pub fn row_popover_open(&self) -> Option<(RowPopoverKind, String)> {
        self.row_popover.as_ref().map(|p| (p.kind, p.key.clone()))
    }

    pub fn close_row_popover(&mut self, cx: &mut Context<Self>) {
        if let Some(p) = self.row_popover.take() {
            self.leaving_row_popover = Some(p);
            cx.notify();
        }
    }

    /// Where the chat pane writes the room the composer floating over the
    /// transcript's bottom takes ([`Self::composer_room`]).
    pub fn composer_room(&self) -> std::rc::Rc<std::cell::Cell<f32>> {
        self.dock.all.clone()
    }

    pub fn dock(&self) -> &dock::Dock {
        &self.dock
    }

    /// Below the last row: the room under a chat's end, so it clears the
    /// fade, plus the composer floating there.
    fn bottom_inset(&self) -> f32 {
        BOTTOM_INSET + self.room.height
    }

    /// Leaves the edge fades to the window (see `painted_fades`).
    pub fn without_painted_fades(mut self) -> Self {
        self.painted_fades = false;
        self
    }

    /// Pins nothing: Quick Ask's area is too low for that.
    pub fn without_queued_pins(mut self) -> Self {
        self.pins_queued = false;
        self
    }

    /// The fade at each edge, in points.
    pub const EDGE_FADE: f32 = TOP_FADE;

    /// Leaves `inset` points above the first row: the room a header
    /// floating over the list takes. The list runs under it; a row that
    /// takes keyboard focus is brought clear of it.
    pub fn set_top_inset(&mut self, inset: f32, cx: &mut Context<Self>) {
        let delta = inset - self.top_inset;
        if delta == 0. {
            return;
        }
        self.top_inset = inset;
        // What is being read stays where it is on screen (the inset grows
        // over it): the scroll moves by the same amount, across row
        // boundaries (only the list's very top stops it). A list following
        // its end keeps the end where it is anyway, and a pinned question goes
        // with the header.
        if self.coming.is_some() {
            // Before its first layout the list knows no row's height: scrolled by
            // any points, it would go past them all.
            self.comes_back(cx);
        } else if !self.follows_end() && !self.holds_turn() {
            self.taken_by_hand();
            self.list.scroll_by(px(delta));
            self.rests_here();
        }
        cx.notify();
    }

    /// The room above the first row (see [`Self::set_top_inset`]).
    pub fn top_inset(&self) -> f32 {
        self.top_inset
    }

    pub fn list_state(&self) -> &ListState {
        &self.list
    }

    /// Follows the end again.
    pub fn scroll_to_end(&mut self, cx: &mut Context<Self>) {
        self.goes_elsewhere();
        self.let_go();
        self.let_go_of_match();
        self.kept_room = None;
        self.drop_turn_pin();
        self.list.set_follow_mode(FollowMode::Tail);
        self.list.scroll_to_end();
        self.along.taken_to_end(&self.keys);
        cx.notify();
    }

    /// Stops following the end (and easing toward it) until the view is
    /// sent back to the end: for a caller that scrolls the list itself.
    pub fn stop_following(&mut self) {
        self.goes_elsewhere();
        self.let_go();
        self.list.set_follow_mode(FollowMode::Normal);
    }

    /// Scrolls by `delta` (negative is up), pausing tail-following first so
    /// the list does not snap back.
    pub fn scroll_by(&mut self, delta: Pixels, cx: &mut Context<Self>) {
        self.goes_elsewhere();
        self.let_go();
        self.taken_by_hand();
        self.let_go_of_match();
        self.list.pause_following_tail();
        self.list.scroll_by(delta);
        self.scrolled_in_kept_room();
        cx.notify();
    }

    /// Brings what is at `y` in the window under the header, or as near as the
    /// chat's ends allow, and stays there.
    fn bring_up(&mut self, y: Pixels, cx: &mut Context<Self>) {
        let Some(end) = self.reachable_end() else {
            return;
        };
        let at = self.scroll_offset();
        let up = f32::from(y - self.list.viewport_bounds().top()) - self.top_inset;
        self.stop_following();
        self.list.scroll_by(px((at + up).clamp(0., end) - at));
        cx.notify();
    }

    fn follow_opening(&mut self, cx: &mut Context<Self>) {
        let store = self.store.read(cx);
        if !(store.loading && store.rows().is_empty()) {
            self.opening = None;
        } else if self.opening.is_none() {
            let _timer = cx.spawn(async move |this, cx| {
                cx.background_executor().timer(OPENING_WAIT).await;
                let _ = this.update(cx, |this, cx| {
                    this.opening = Some(Opening::Shown);
                    cx.notify();
                });
            });
            self.opening = Some(Opening::Waiting { _timer });
        }
    }

    /// Applies the store's change to the list.
    fn sync(&mut self, cx: &mut Context<Self>) {
        self.changing_rows(|this| this.take_rows(cx));
    }

    fn take_rows(&mut self, cx: &mut Context<Self>) {
        self.follow_opening(cx);
        let store = self.store.read(cx);
        let keys: Vec<String> = store.rows().iter().map(|r| store.row_key(*r)).collect();
        let revisions = store.revisions();
        let live_ix = store.rows().iter().position(|r| *r == Row::Live);
        let mut grows = false;
        // The answer being written grew (not rows added at the end).
        let mut written = false;
        // The answer's own row came in or was drawn anew (its first
        // snapshot, its end), not a message just sent: Response Auto-Scroll
        // decides whether the view goes with it.
        let sent = keys.iter().any(|k| k == "pending") && !self.keys.iter().any(|k| k == "pending");
        let answer_moved =
            live_ix.is_some() && !sent && (keys != self.keys || revisions.0 != self.seen.0);
        let newest = newest_answer(store);
        let copied = !self.keys.is_empty() && (keys != self.keys || revisions.0 != self.seen.0);
        let mut followed_end = self.follows_end();
        let said = std::mem::replace(&mut self.said, store.last_says());
        let says_less = self.said < said;
        let was_at_end =
            self.follows_end() || self.parked || matches!(self.rest, Some(rest::Rest::At { .. }));
        // Nobody here asked for it, and no answer is written: a newer copy of the chat.
        let by_itself = !self.keys.is_empty()
            && !store.is_streaming()
            && !sent
            && self.newest != NewestAnswer::Writing
            && (keys != self.keys || revisions.0 != self.seen.0);
        let queued = self.queue_goes(store);
        let passes = (self.along).takes(
            (&self.keys, &keys),
            &self.newest,
            (queued, self.follows_end()),
            store,
        );
        let top = self.time_lines.top(&self.list, &self.keys);
        if (keys != self.keys || store.is_streaming()) && self.rest.is_some() {
            self.parked |= matches!(self.rest, Some(rest::Rest::At { .. }));
            self.end_rest();
        }
        if keys != self.keys {
            let old = &self.keys;
            let prefix = old.iter().zip(&keys).take_while(|(a, b)| a == b).count();
            let max_suffix = old.len().min(keys.len()) - prefix;
            let suffix = old
                .iter()
                .rev()
                .zip(keys.iter().rev())
                .take(max_suffix)
                .take_while(|(a, b)| a == b)
                .count();
            if old.is_empty() {
                self.list.reset(keys.len());
                self.has_room = false;
                self.kept_room = None;
                self.list.set_follow_mode(FollowMode::Tail);
            } else {
                // Rows only added at the end: the answer arriving.
                grows = suffix == 0 && prefix == old.len();
                // One answer row taking another's place (a regenerate's
                // answer under the id the server gave it, the waiting row
                // becoming the answer): the view goes with it, so what it
                // is fading carries on.
                if old.len() - suffix - prefix == 1 && keys.len() - suffix - prefix == 1 {
                    let (from, to) = (&old[prefix], &keys[prefix]);
                    if !self.rows.contains_key(to)
                        && let Some(view @ RowView::Assistant(_)) = self.rows.get(from).cloned()
                    {
                        self.rows.remove(from);
                        self.rows.insert(to.clone(), view);
                    }
                }
                self.list
                    .splice(prefix..old.len() - suffix, keys.len() - prefix - suffix);
            }
            self.keys = keys;
        }
        if revisions.0 != self.seen.0 {
            // What is read stays where it is, whatever grows below it.
            self.list.remeasure_items(0..self.keys.len());
        } else if revisions.1 != self.seen.1
            && let Some(ix) = live_ix
        {
            self.list.remeasure_items(ix..ix + 1);
            grows = true;
            written = true;
        }
        self.time_lines
            .settle(top, &self.list, self.store.read(cx), cx);
        self.seen = revisions;
        let elsewhere = self.turn_pin_follows(was_at_end, cx);
        let was = std::mem::replace(&mut self.newest, newest);
        match (&was, &self.newest) {
            // All of it is out, and the copy that ends it has less: the page rests here.
            (NewestAnswer::Writing, NewestAnswer::Done { .. })
                if says_less && self.chase.is_none() && followed_end =>
            {
                self.keep_place();
                followed_end = false;
            }
            (NewestAnswer::Writing, NewestAnswer::Done { .. }) => self.rest_soon(cx),
            (
                NewestAnswer::Done {
                    key: before,
                    suggestions: false,
                },
                NewestAnswer::Done {
                    key,
                    suggestions: true,
                },
            ) if before == key => self.rest_now(),
            _ => {}
        }
        if self.turn_pin.is_some() {
            // The answer grows below the question.
        } else if passes && was_at_end {
            // Another device asked, or goes on: that is written below the page, which would
            // follow the chat's end again where nothing is below it yet.
            self.let_go();
            self.keep_place();
        } else if elsewhere {
            // Another device asked: it is answered below the page.
            self.let_go();
            self.list.pause_following_tail();
        } else if by_itself {
            self.stay_at_old_end();
        } else if (written || answer_moved) && !self.follows_answers(cx) {
            // Response Auto-Scroll off: the answer is written below the
            // view, which stays where it is (a send still went to the end).
            self.let_go();
            self.list.pause_following_tail();
        } else if grows {
            self.at_real_end();
            self.ease_to_end(cx);
        }
        if copied && !followed_end {
            self.keep_room(cx);
        }
        self.comes_back(cx);
        self.find_rows_changed();
        cx.notify();
    }

    /// Something else moves the view now: easing toward the end, resting and
    /// following on from there all end.
    fn let_go(&mut self) {
        self.chase = None;
        self.end_rest();
        self.let_go_of_turn();
        self.parked = false;
    }

    /// The end is about to move: keep what is on screen still this frame
    /// and ease after it (when following, and motion is welcome).
    fn ease_to_end(&mut self, cx: &mut Context<Self>) {
        let parked = std::mem::take(&mut self.parked);
        // The list's own following goes to the very end, under what docks there.
        if cx.reduce_motion() && self.room.over <= 0.5 {
            if parked {
                self.list.set_follow_mode(FollowMode::Tail);
            }
            return;
        }
        if self.chase.is_none() && !self.list.is_following_tail() && !parked {
            return;
        }
        self.list.pause_following_tail();
        self.chase_fresh = true;
        if self.chase.is_none() {
            let at = self.scroll_offset();
            self.chase = Some((
                Chase::new(at, FOLLOW_RESPONSE),
                cx.background_executor().now(),
            ));
        }
    }

    /// Response Auto-Scroll: the view follows an answer as it is written
    /// (the Open WebUI account's Interface setting).
    fn follows_answers(&self, cx: &App) -> bool {
        crate::stores::interface::InterfaceStore::applied(cx).scroll_on_response_generation
    }

    /// Following the end, by the list or by the eased chase.
    pub fn follows_end(&self) -> bool {
        self.chase.is_some() || self.list.is_following_tail()
    }

    /// How far the list is scrolled, in points from its top.
    fn scroll_offset(&self) -> f32 {
        -f32::from(self.list.scroll_px_offset_for_scrollbar().y)
    }

    /// One frame of easing toward the end. The chase keeps the list's own
    /// following paused for as long as the answer streams (its text is
    /// parsed off the main thread, so a line can land a frame or two after
    /// its tick, and following would jump to it); once the answer is done
    /// and the end has held still for a few frames it hands back.
    fn step_chase(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let fresh = std::mem::take(&mut self.chase_fresh);
        let Some((mut chase, last)) = self.chase.take() else {
            return;
        };
        let now = cx.background_executor().now();
        let dt = now.saturating_duration_since(last).as_secs_f32();
        let at = self.scroll_offset();
        // The list can move on its own (rows remeasured): go on from there.
        if (chase.position - at).abs() > 1. {
            chase.position = at;
        }
        // The end as last laid out: the rows, the list's insets above and
        // below them (the end stays clear of the fade over the composer),
        // the viewport.
        let end = if self.keys.is_empty() {
            Some(0.)
        } else {
            self.followed_end()
        };
        let Some(mut end) = end else {
            // The last row awaits measuring (a streamed line just changed
            // it): this frame waits for it rather than aiming at the top.
            self.chase = Some((chase, now));
            window.request_animation_frame();
            return;
        };
        if self.rest.is_some() {
            end = (end - self.below_answer(cx)).max(0.);
        }
        let still = cx.reduce_motion();
        let next = if still {
            chase.position = end;
            end
        } else {
            chase.step(end, dt)
        };
        if (next - at).abs() > 0.01 {
            self.list.scroll_by(px(next - at));
        }
        self.chase_quiet = if !fresh && chase.settled(end) {
            self.chase_quiet.saturating_add(1)
        } else {
            0
        };
        // An answer's last words can still be on their way after its end.
        let more = self.store.read(cx).is_streaming()
            || matches!(self.rest, Some(rest::Rest::Awaited { laid_out: false }));
        let done = if still {
            !more || self.room.over <= 0.5
        } else {
            !more && self.chase_quiet >= 3
        };
        if done {
            match self.rest {
                Some(rest::Rest::Awaited { laid_out: true }) => self.settle_at_answers_end(cx),
                // Following again, exactly at the end.
                _ => self.follow_from_end(),
            }
            return;
        }
        // The list re-engages following when it finds itself at the end;
        // the chase keeps it.
        self.list.pause_following_tail();
        self.chase = Some((chase, now));
        window.request_animation_frame();
    }

    fn scrolled(&mut self, at_top: bool, cx: &mut Context<Self>) {
        if at_top != self.at_top {
            self.at_top = at_top;
            cx.notify();
        }
        // This runs inside the list's own scroll handling, which holds the
        // list's state: all that reads or moves the view waits for its end.
        let weak = cx.entity().downgrade();
        cx.defer(move |cx| {
            let _ = weak.update(cx, |t, cx| {
                // The user took the wheel.
                t.goes_elsewhere();
                t.taken_by_hand();
                t.let_go();
                t.let_go_of_match();
                t.scrolled_with_turn_pin();
                t.scrolled_in_kept_room();
                let away = t.is_away_from_end();
                if away != t.away_from_end {
                    t.away_from_end = away;
                    cx.notify();
                }
            });
        });
        let store = self.store.read(cx);
        if at_top && store.has_older() && !store.loading_older() {
            self.load_older(cx);
        }
    }

    /// Whether the chat goes on below the view, which doesn't follow it (as last
    /// laid out).
    fn is_away_from_end(&self) -> bool {
        if self.follows_end() {
            return false;
        }
        self.followed_end().is_some_and(|end| {
            let below = end - self.scroll_offset();
            turn_pin::shows_jump(self.away_from_end, self.turn_moves(), below)
        })
    }

    /// The furthest the list scrolls (points from its top, as last laid
    /// out): the rows and both paddings (the header's room above, the
    /// composer's below) less the view. The scrollbar's extent leaves the
    /// paddings out and is clamped at 0, so rows no taller than the view
    /// are measured from the last one's place (`bounds_for_item` measures
    /// from the list's top, the top padding left out).
    fn reachable_end(&self) -> Option<f32> {
        let viewport = self.list.viewport_bounds();
        let at = -self.list.scroll_px_offset_for_scrollbar().y;
        let room = px(self.measured_room());
        let extent = self.list.max_offset_for_scrollbar().y - room;
        let rows = if extent > px(0.) {
            extent + viewport.size.height
        } else {
            let last = self
                .keys
                .len()
                .checked_sub(1)
                .and_then(|ix| self.list.bounds_for_item(ix))?;
            last.bottom() - viewport.top() + at
        };
        let end = rows + px(self.top_inset + self.bottom_inset()) - viewport.size.height;
        Some(f32::from(end.max(px(0.))))
    }

    /// The scroll-to-bottom button (SPEC: a 32 glass button with an arrow,
    /// centred over the composer): it fades in and grows from 0.9 as the
    /// view leaves the end (opacity only under Reduce Motion), and fades
    /// as it gets back.
    fn scroll_button(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let away = self.is_away_from_end();
        self.away_from_end = away;
        let shown = motion::tween(
            "scroll-to-bottom-motion",
            if away { 1. } else { 0. },
            specs::SCROLL_BUTTON,
            motion::Reduced::Keep,
            window,
            cx,
        );
        if shown < 0.01 {
            return None;
        }
        let appear = if cx.reduce_motion() {
            1.
        } else {
            0.9 + 0.1 * shown
        };
        let weak = cx.entity().downgrade();
        Some(
            div()
                .absolute()
                .bottom(px(SCROLL_BUTTON_INSET + self.dock.all.get()))
                .left_0()
                .right_0()
                .flex()
                .justify_center()
                .child(
                    div()
                        .debug_selector(|| "scroll-to-bottom".into())
                        .block_mouse_except_scroll()
                        .opacity(shown)
                        .child(card_marker(px(100.)))
                        .child(
                            conduit_components::views::primitives::GlassButton::new(
                                "scroll-to-bottom",
                                conduit_components::assets::IconName::ArrowDown,
                                cx.l10n().scroll_to_bottom(),
                            )
                            .appear(appear)
                            .on_click(std::rc::Rc::new(
                                move |_, _, cx| {
                                    let _ = weak.update(cx, |t, cx| t.scroll_to_end(cx));
                                },
                            )),
                        ),
                )
                .into_any_element(),
        )
    }

    /// Shows another page of older messages above, keeping the view still.
    pub fn load_older(&mut self, cx: &mut Context<Self>) {
        // `sync` (through the store's notify) splices the new rows in at
        // the top; the list keeps its anchor on the same row.
        self.store.update(cx, |s, cx| {
            s.load_older(cx);
        });
    }

    /// Every rich content view the drawn answers hold (the E2E pass opens
    /// them).
    pub fn embed_views(&self, cx: &App) -> Vec<Entity<super::embed::EmbedView>> {
        self.rows.values().flat_map(|r| r.embeds(cx)).collect()
    }

    /// Whether the citation preview is open.
    pub fn citation_open(&self) -> bool {
        self.citation.is_some()
    }

    /// A citation pill or link was clicked.
    pub fn show_citation(
        &mut self,
        key: String,
        numbers: Vec<usize>,
        position: Point<Pixels>,
        _: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.citation_hover = None;
        self.citation = Some(Citation {
            key,
            numbers,
            position,
            by_hover: false,
        });
        cx.notify();
    }

    /// The pointer came onto (`hovered`) or left a citation pill: the
    /// preview opens after a moment's hover, and one opened that way
    /// closes a moment after the pointer has left it and the pill.
    pub fn hover_citation(
        &mut self,
        key: String,
        numbers: Vec<usize>,
        position: Point<Pixels>,
        hovered: bool,
        cx: &mut Context<Self>,
    ) {
        if hovered {
            if self
                .citation
                .as_ref()
                .is_some_and(|c| c.key == key && c.numbers == numbers)
            {
                self.citation_hover = None;
                return;
            }
            self.citation_hover = Some(cx.spawn(async move |this, cx| {
                cx.background_executor()
                    .timer(std::time::Duration::from_millis(CITATION_HOVER_MS))
                    .await;
                let _ = this.update(cx, |t, cx| {
                    t.citation = Some(Citation {
                        key,
                        numbers,
                        position,
                        by_hover: true,
                    });
                    cx.notify();
                });
            }));
        } else {
            self.citation_hover = None;
            self.close_hovered_citation(cx);
        }
    }

    /// Closes a preview opened by hover, a moment from now, unless the
    /// pointer is on it by then.
    fn close_hovered_citation(&mut self, cx: &mut Context<Self>) {
        if !self.citation.as_ref().is_some_and(|c| c.by_hover) {
            return;
        }
        self.citation_hover = Some(cx.spawn(async move |this, cx| {
            cx.background_executor()
                .timer(std::time::Duration::from_millis(CITATION_LEAVE_MS))
                .await;
            let _ = this.update(cx, |t, cx| {
                if !t.citation_preview_hovered && t.citation.as_ref().is_some_and(|c| c.by_hover) {
                    t.close_citation(cx);
                }
            });
        }));
    }

    /// What a citation pill reads: its first source's site (or title, with
    /// Settings › Chat › Show Citation Titles), with "+N" for more, and
    /// whether it sits on a filled badge (Citation Background).
    pub fn citation_label(
        &self,
        key: &str,
        numbers: &[usize],
        cx: &App,
    ) -> Option<(String, Option<usize>, bool)> {
        let (show_titles, background) = cx
            .try_global::<crate::AppState>()
            .map(|s| {
                let settings = s.stores.app_settings.read(cx).settings();
                (settings.citation_show_titles, settings.citation_background)
            })
            .unwrap_or((false, true));
        // The row's own view, by its key: a pill draws every frame, so no
        // walk over the transcript and no copy of the answer.
        let sources = match self.rows.get(key) {
            Some(row) => row.sources(cx)?,
            // A regenerate's answer keeps the row of the one it replaced.
            None => {
                let store = self.store.read(cx);
                store.item(store.row_for_key(key)?)?.sources
            }
        };
        let (label, more) = super::sources::inline_label(&sources, numbers, show_titles)?;
        Some((label, more, background))
    }

    pub fn close_citation(&mut self, cx: &mut Context<Self>) {
        if let Some(citation) = self.citation.take() {
            self.leaving_citation = Some(citation);
            cx.notify();
        }
    }

    fn render_row(&mut self, ix: usize, cx: &mut App) -> AnyElement {
        if ix == self.keys.len() {
            return turn_pin::room();
        }
        let store = self.store.read(cx);
        let Some(row) = store.rows().get(ix).copied() else {
            return div().into_any_element();
        };
        let Some(item) = store.item(row) else {
            return div().into_any_element();
        };
        // The row's key, not its message's id: a regenerate's answer is the
        // same row (and view) from the regenerate to the stored copy.
        let key = store.row_key(row);
        let ends = !matches!(item.group, AnswerGroup::Part { .. });
        let goes_on = store
            .blocks_above(row)
            .map(|above| room_between(above, &item.blocks, ends, cx.conduit().metrics.body));
        let flags = self.flags(cx);
        let view = match self.rows.get(&key) {
            Some(view) if view.set(item.clone(), flags.clone(), cx) => view.clone(),
            _ => {
                let view = RowView::new(self.host.clone(), item, flags, cx);
                self.rows.insert(key.clone(), view.clone());
                view
            }
        };
        self.drawn.insert(key);
        // Each kind keeps its own room (rows::rhythm): a question close over
        // its answer, a constant gap between turns. Within an answer, its blocks'.
        let (top, bottom) = view.padding();
        let top = goes_on.unwrap_or(top);
        let element = div()
            .w_full()
            .flex()
            .justify_center()
            .px(px(ROW_MARGIN))
            .pt(px(top))
            .pb(px(bottom))
            .child(
                div()
                    .w_full()
                    .max_w(px(super::column_width(cx)))
                    .child(view.element()),
            )
            .into_any_element();
        under_its_time(self.store.read(cx), row, element, cx)
    }

    /// Drops cached rows that have not been drawn lately.
    fn prune(&mut self, cx: &App) {
        if self.rows.len() > ROW_CACHE {
            let drawn = std::mem::take(&mut self.drawn);
            // A message or answer open for editing holds its field there.
            // By its row's key, which a regenerated answer keeps from the
            // answer it replaced.
            let store = self.store.read(cx);
            let editing: Vec<String> = [
                store.editing_answer(),
                store.question_edit().map(|(key, _)| key),
            ]
            .into_iter()
            .flatten()
            .filter_map(|id| store.row_for_key(id))
            .map(|row| store.row_key(row))
            .collect();
            // Find holds the text states of the rows it searched: those rows
            // stay while it is open, or a match would light a state no row
            // draws.
            let found: std::collections::HashSet<_> = self
                .find
                .iter()
                .flat_map(|f| f.searched_rows().cloned())
                .collect();
            self.rows.retain(|k, row| {
                drawn.contains(k) || found.contains(k) || editing.contains(k) || row.has_ticks(cx)
            });
        }
    }

    /// The sources a citation names, from the pill: fades in over 120 ms,
    /// dropping 4 pt from it, and out over 100 ms (taking nothing while it
    /// goes); under Reduce Motion it only crossfades.
    fn citation_popover(&self, window: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let open = self.citation.is_some();
        let shown = motion::appear(
            "citation-motion",
            open,
            specs::POPOVER_IN,
            specs::POPOVER_OUT,
            window,
            cx,
        );
        if !shown.visible {
            return None;
        }
        let citation = self.citation.as_ref().or(self.leaving_citation.as_ref())?;
        let store = self.store.read(cx);
        let row = store.row_for_key(&citation.key)?;
        let sources: Vec<(usize, ChatSourceDto)> = {
            let item = store.item(row)?;
            citation
                .numbers
                .iter()
                .filter_map(|n| item.sources.get(n - 1).map(|s| (*n, s.clone())))
                .collect()
        };
        if sources.is_empty() {
            return None;
        }
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let weak = cx.entity().downgrade();
        let card = div()
            .id("citation-popover")
            .role(Role::Dialog)
            .aria_label(SharedString::from(l10n.desktop_sources()))
            .occlude()
            .w(px(POPOVER_WIDTH))
            .p(px(6.))
            .flex()
            .flex_col()
            .gap(px(2.))
            .rounded(t.overlay_radius())
            .border_1()
            .border_color(r.border_strong)
            .bg(r.overlay)
            .shadow(conduit_components::views::kit::overlay_shadow(&t))
            .child(popover_marker(t.overlay_radius()))
            .on_hover(cx.listener(|this, hovered: &bool, _, cx| {
                this.citation_preview_hovered = *hovered;
                if *hovered {
                    this.citation_hover = None;
                } else {
                    this.close_hovered_citation(cx);
                }
            }))
            .on_mouse_down_out(move |_, _, cx| {
                let _ = weak.update(cx, |t, cx| t.close_citation(cx));
            })
            .children(sources.into_iter().map(|(n, s)| {
                // The phone's preview: the source's name, its site, a
                // short excerpt; here also its address, and Open.
                let (title, site, excerpt) = super::sources::preview(&s);
                let url = s.url.clone();
                let close = cx.entity().downgrade();
                let open = url.clone().map(|u| {
                    let close = close.clone();
                    conduit_components::views::kit::Button::new(
                        ElementId::Name(format!("citation-open-{n}").into()),
                        l10n.citation_preview_open(),
                    )
                    .on_click(std::rc::Rc::new(move |_, _, cx| {
                        super::markdown::open_web_link(&u, cx);
                        let _ = close.update(cx, |t, cx| t.close_citation(cx));
                    }))
                });
                div()
                    .id(ElementId::Name(format!("citation-source-{n}").into()))
                    .role(Role::Group)
                    .aria_label(SharedString::from(
                        l10n.desktop_source_label(n as i64, &title),
                    ))
                    .px(px(8.))
                    .py(px(6.))
                    .flex()
                    .flex_col()
                    .gap(px(3.))
                    .rounded(px(7.))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .child(
                                div()
                                    .flex_none()
                                    .text_size(px(m.caption))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(n.to_string())),
                            )
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .truncate()
                                    .text_size(px(m.control))
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(r.text)
                                    .child(SharedString::from(title)),
                            ),
                    )
                    .when_some(site, |d, site| {
                        d.child(
                            div()
                                .text_size(px(m.caption))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(site)),
                        )
                    })
                    .when_some(excerpt, |d, excerpt| {
                        d.child(
                            div()
                                .text_size(px(m.small))
                                .line_height(gpui_kit::relative(1.4))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(excerpt)),
                        )
                    })
                    .when_some(url.clone(), |d, url| {
                        d.child(
                            div()
                                .id(ElementId::Name(format!("citation-url-{n}").into()))
                                .truncate()
                                .text_size(px(m.caption))
                                .text_color(r.text_faint)
                                .child(SharedString::from(url)),
                        )
                    })
                    .when_some(open, |d, open| {
                        d.child(div().pt(px(2.)).flex().justify_end().child(open))
                    })
            }));
        // Hung from the pill by a tail, below it (above when the column
        // has no room under it), and kept inside the chat column.
        let count = store.item(row).map_or(1, |i| i.sources.len().max(1)).min(4);
        let b = self.bounds.get();
        let column = (b.size.width - px(64.))
            .min(px(super::column_width(cx)))
            .max(px(POPOVER_WIDTH));
        let column_left = b.origin.x + (b.size.width - column) / 2.;
        let at = citation.position;
        let left = (at.x - px(32.))
            .max(column_left)
            .min(column_left + column - px(POPOVER_WIDTH));
        let tail_x = (at.x - left).clamp(px(18.), px(POPOVER_WIDTH - 18.));
        let room_below = b.bottom() - at.y;
        let below = room_below > px(40. + 70. * count as f32) || b.size.height == px(0.);
        let tail = popover_tail(tail_x, below, r.overlay, r.border_strong);
        // Eases in from the pill's side, and fades out after it closes.
        let card = div()
            .relative()
            .top(px(shown.offset(if below { -4. } else { 4. })))
            .opacity(shown.opacity)
            .when(below, |d| d.pt(px(TAIL_HEIGHT)))
            .when(!below, |d| d.pb(px(TAIL_HEIGHT)))
            .child(card)
            .child(tail)
            .when(!open, |d| {
                d.child(div().id("citation-leaving").absolute().inset_0().occlude())
            });
        Some(
            deferred(
                anchored()
                    .anchor(if below {
                        Anchor::TopLeft
                    } else {
                        Anchor::BottomLeft
                    })
                    .position(point(
                        left,
                        if below {
                            at.y + px(10.)
                        } else {
                            at.y - px(10.)
                        },
                    ))
                    .snap_to_window_with_margin(px(8.))
                    .child(card),
            )
            .with_priority(2)
            .into_any_element(),
        )
    }
}

impl Transcript {
    /// A row's Usage or Versions popover, hung from the button that opened
    /// it as the citation popover is (and with its motion).
    fn row_popover_card(&self, window: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let open = self.row_popover.is_some();
        let shown = motion::appear(
            "row-popover-motion",
            open,
            specs::POPOVER_IN,
            specs::POPOVER_OUT,
            window,
            cx,
        );
        if !shown.visible {
            return None;
        }
        let p = self
            .row_popover
            .as_ref()
            .or(self.leaving_row_popover.as_ref())?
            .clone();
        let store = self.store.read(cx);
        let row = store.row_for_key(&p.key)?;
        let item = store.item(row)?;
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let weak = cx.entity().downgrade();
        let (body, label, lines) = match p.kind {
            RowPopoverKind::Usage => {
                let usage = item.usage.clone()?;
                let n = super::popovers::usage_lines(&usage, &l10n).len();
                (
                    super::popovers::usage_card(&p.key, &usage, cx),
                    l10n.usage_info_title(),
                    n + 1,
                )
            }
            RowPopoverKind::Versions => {
                let texts = store.version_texts(&p.key)?;
                let shown = item.version.map_or(texts.len(), |(at, _)| at) - 1;
                let entries = super::popovers::version_entries(&texts, shown, &l10n);
                let n = entries.len() * 2 + 2;
                let pick_store = self.store.downgrade();
                let pick_key = p.key.clone();
                let close = weak.clone();
                let on_pick: super::popovers::PickVersion = std::rc::Rc::new(move |at, _, cx| {
                    let _ = pick_store.update(cx, |s, cx| s.choose_version_at(&pick_key, at, cx));
                    let _ = close.update(cx, |t, cx| t.close_row_popover(cx));
                });
                let branches = self
                    .on_branches
                    .clone()
                    .filter(|_| store.abilities().branch);
                let close = weak.clone();
                let on_branches = branches.map(|f| {
                    std::rc::Rc::new(move |window: &mut Window, cx: &mut App| {
                        let _ = close.update(cx, |t, cx| t.close_row_popover(cx));
                        f(window, cx)
                    }) as super::popovers::ShowBranches
                });
                (
                    super::popovers::versions_card(&p.key, entries, on_pick, on_branches, cx),
                    l10n.chat_branch_sheet_title(),
                    n,
                )
            }
        };
        let close = weak.clone();
        let card = div()
            .id("row-popover")
            .role(Role::Dialog)
            .aria_label(SharedString::from(label))
            .occlude()
            .w(px(ROW_POPOVER_WIDTH))
            .p(px(6.))
            .rounded(t.overlay_radius())
            .border_1()
            .border_color(r.border_strong)
            .bg(r.overlay)
            .shadow(conduit_components::views::kit::overlay_shadow(&t))
            .child(popover_marker(t.overlay_radius()))
            .on_mouse_down_out(move |_, _, cx| {
                let _ = close.update(cx, |t, cx| t.close_row_popover(cx));
            })
            .on_key_down({
                let close = weak.clone();
                move |e: &gpui_kit::KeyDownEvent, _, cx| {
                    if e.keystroke.key == "escape" {
                        let _ = close.update(cx, |t, cx| t.close_row_popover(cx));
                        cx.stop_propagation();
                    }
                }
            })
            .child(body);
        Some(self.hang(
            "row-popover",
            card,
            ROW_POPOVER_WIDTH,
            24. * lines as f32,
            p.position,
            open,
            shown,
            cx,
        ))
    }

    /// Hangs `card` (`width` wide, about `height` tall) from `at` by a tail:
    /// below it, or above when the transcript has no room under it, inside
    /// the chat column. Fades and drops in with `shown`.
    #[allow(clippy::too_many_arguments)]
    fn hang(
        &self,
        id: &str,
        card: gpui_kit::Stateful<gpui_kit::Div>,
        width: f32,
        height: f32,
        at: Point<Pixels>,
        open: bool,
        shown: motion::Appear,
        cx: &App,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let b = self.bounds.get();
        let column = (b.size.width - px(64.))
            .min(px(super::column_width(cx)))
            .max(px(width));
        let column_left = b.origin.x + (b.size.width - column) / 2.;
        let left = (at.x - px(32.))
            .max(column_left)
            .min(column_left + column - px(width));
        let tail_x = (at.x - left).clamp(px(18.), px(width - 18.));
        let room_below = b.bottom() - at.y;
        let below = room_below > px(40. + height) || b.size.height == px(0.);
        let tail = popover_tail(tail_x, below, r.overlay, r.border_strong);
        let card = div()
            .relative()
            .top(px(shown.offset(if below { -4. } else { 4. })))
            .opacity(shown.opacity)
            .when(below, |d| d.pt(px(TAIL_HEIGHT)))
            .when(!below, |d| d.pb(px(TAIL_HEIGHT)))
            .child(card)
            .child(tail)
            .when(!open, |d| {
                d.child(
                    div()
                        .id(ElementId::Name(format!("{id}-leaving").into()))
                        .absolute()
                        .inset_0()
                        .occlude(),
                )
            });
        deferred(
            anchored()
                .anchor(if below {
                    Anchor::TopLeft
                } else {
                    Anchor::BottomLeft
                })
                .position(point(
                    left,
                    if below {
                        at.y + px(10.)
                    } else {
                        at.y - px(10.)
                    },
                ))
                .snap_to_window_with_margin(px(8.))
                .child(card),
        )
        .with_priority(2)
        .into_any_element()
    }
}

/// The Usage and Versions popovers' width.
const ROW_POPOVER_WIDTH: f32 = 300.;

impl Transcript {
    /// Tab moved onto a row's buttons. The control brings itself into view,
    /// 24 pt clear of the edges, as it is drawn (the window's focus reveal,
    /// [`conduit_components::window::FOCUS_REVEAL_INSET`]); following the
    /// end would pull the view straight back, so it stops (and starts again
    /// once the view is back at the end). A row above the top that has not
    /// been laid out is scrolled to first.
    fn reveal_focused(&mut self, window: &Window, cx: &App) {
        let focused = window.focused(cx);
        let now = focused.as_ref().map(FocusHandle::downgrade);
        if now == self.last_focus {
            return;
        }
        self.last_focus = now;
        if focused.is_none() || !self.focus.contains_focused(window, cx) {
            return;
        }
        let Some(key) = self
            .rows
            .iter()
            .find(|(_, row)| row.has_focus(window, cx))
            .map(|(k, _)| k.clone())
        else {
            return;
        };
        let Some(ix) = self.keys.iter().position(|k| *k == key) else {
            return;
        };
        self.goes_elsewhere();
        self.let_go();
        self.list.pause_following_tail();
        if self.list.bounds_for_item(ix).is_none() && ix < self.list.logical_scroll_top().item_ix {
            self.list.scroll_to(gpui_kit::ListOffset {
                item_ix: ix,
                offset_in_item: px(0.),
            });
        }
    }
}

/// The newest row, as far as following goes.
fn newest_answer(store: &ChatStore) -> NewestAnswer {
    let Some(&row) = store.rows().last() else {
        return NewestAnswer::Other;
    };
    if store.is_streaming() && !store.lacks_question() {
        return NewestAnswer::Writing;
    }
    let Row::Stored(_) = row else {
        return NewestAnswer::Writing;
    };
    match store.item(row) {
        Some(item) if item.role == ChatRole::Assistant && !item.streaming => NewestAnswer::Done {
            key: store.row_key(row),
            suggestions: item.question.is_some()
                || item.blocks.iter().any(|b| {
                    b.kind == conduit_protocol::MessageBlockKind::FollowUps
                        && b.follow_ups.as_ref().is_some_and(|f| !f.is_empty())
                }),
        },
        Some(item) if item.role == ChatRole::Assistant => NewestAnswer::Writing,
        _ => NewestAnswer::Other,
    }
}

/// The chat is being read.
fn opening_mark(l10n: &crate::l10n::L10n, color: gpui_kit::Hsla) -> impl IntoElement {
    use gpui_kit::AnimationExt as _;
    let fade = gpui_kit::Animation::new(std::time::Duration::from_millis(300));
    div()
        .id("chat-opening")
        .debug_selector(|| "chat-opening".into())
        .role(Role::Status)
        .aria_label(SharedString::from(l10n.loading_content()))
        .absolute()
        .inset_0()
        .flex()
        .items_center()
        .justify_center()
        .child(super::blocks::spinner("chat-opening-spinner", 20., color))
        .with_animation("chat-opening-fade", fade, |d, passed| d.opacity(passed))
}

impl Render for Transcript {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        cx.set_global(CitationTarget(cx.entity().downgrade()));
        self.prune(cx);
        self.refresh_find(cx);
        self.refresh_reading(cx);
        self.step_dock();
        // Before anything goes to the chat's end: that is above the room.
        self.step_kept_room();
        self.step_chase(window, cx);
        self.step_turn_pin(window, cx);
        self.reveal_focused(window, cx);
        self.step_rest(window, cx);
        self.step_coming(window, cx);
        self.step_held_words(cx);
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let store = self.store.read(cx);
        let opening = matches!(self.opening, Some(Opening::Shown));
        let has_older = store.has_older();
        let loading_older = store.loading_older();
        let content = r.content;
        // Pinned to the top, it clears whatever floats over the list's top
        // inset (the main window's header and Find bar).
        let older_top = if self.top_inset > TOP_INSET {
            self.top_inset + 8.
        } else {
            8.
        };
        let older = ((has_older || loading_older) && self.at_top).then(|| {
            div()
                .debug_selector(|| "load-older".into())
                .absolute()
                .top(px(older_top))
                .left_0()
                .right_0()
                .flex()
                .justify_center()
                .child(
                    div().child(card_marker(t.control_radius())).child(
                        conduit_components::views::kit::Button::new(
                            "load-older",
                            l10n.desktop_load_older_messages(),
                        )
                        .disabled(loading_older)
                        .on_click(std::rc::Rc::new({
                            let weak = cx.entity().downgrade();
                            move |_, _, cx| {
                                let _ = weak.update(cx, |t, cx| t.load_older(cx));
                            }
                        })),
                    ),
                )
        });
        let popover = self.citation_popover(window, cx);
        let row_popover = self.row_popover_card(window, cx);
        let scroll_button = self.scroll_button(window, cx);
        let bounds = self.bounds.clone();
        let rests = self.rest.is_some();
        let (held, rows, inset) = (self.held.clone(), self.list.clone(), self.top_inset);
        div()
            .id("transcript")
            .role(Role::Log)
            .aria_label(SharedString::from(l10n.desktop_messages()))
            .track_focus(&self.focus)
            // A double-click on a word of the answer being read aloud moves
            // the reading to its sentence (the text has selected the word
            // by the time the button comes up).
            .on_mouse_up(
                gpui_kit::MouseButton::Left,
                cx.listener(|this, e: &gpui_kit::MouseUpEvent, _, cx| {
                    if e.click_count != 2 || this.reader.is_none() {
                        return;
                    }
                    let Some(sentence) = this.reading_sentence_at_selection(cx) else {
                        return;
                    };
                    if let Some(speech) = cx
                        .try_global::<crate::AppState>()
                        .map(|s| s.stores.speech.clone())
                    {
                        speech.update(cx, |s, cx| s.seek_sentence(sentence, cx));
                    }
                }),
            )
            .relative()
            .flex_1()
            .min_h_0()
            .w_full()
            .child(super::inline_web::clear_of(
                // Without a header the inset is only the first row's margin.
                if self.top_inset > TOP_INSET {
                    self.top_inset
                } else {
                    0.
                },
                self.dock.all.clone(),
                list(
                    self.list.clone(),
                    cx.processor(|this, ix, _, cx| this.held_row(ix, cx)),
                )
                .size_full()
                .pt(px(self.top_inset))
                .pb(px(self.bottom_inset())),
            ))
            // Earlier messages slide under the toolbar through a fade (a
            // floating header draws its own, taller one).
            .when(self.painted_fades, |d| {
                d.when(self.top_inset <= TOP_INSET, |d| {
                    d.child(
                        div()
                            .absolute()
                            .top_0()
                            .left_0()
                            .right_0()
                            .h(px(TOP_FADE))
                            .bg(gpui_kit::linear_gradient(
                                180.,
                                gpui_kit::linear_color_stop(content, 0.),
                                gpui_kit::linear_color_stop(
                                    conduit_components::theme::with_alpha(content, 0.),
                                    1.,
                                ),
                            )),
                    )
                })
                // ...and later ones under the composer the same way, so the
                // column's two edges match.
                // Under a floating composer the fade covers it and SPEC's
                // 36 above it, solid for its lower 40 % (the composer's
                // glass then reads over the page, not over text).
                .child({
                    let (height, solid) = match self.dock.all.get() - self.dock.notices.get() {
                        room if room > 0. => (room + COMPOSER_FADE, 0.4),
                        _ => (TOP_FADE, 0.),
                    };
                    div()
                        .absolute()
                        .bottom_0()
                        .left_0()
                        .right_0()
                        .h(px(height))
                        .bg(gpui_kit::linear_gradient(
                            0.,
                            gpui_kit::linear_color_stop(content, solid),
                            gpui_kit::linear_color_stop(
                                conduit_components::theme::with_alpha(content, 0.),
                                1.,
                            ),
                        ))
                })
            })
            .child(
                canvas(
                    move |b, window, _| {
                        // The room a resting view has is known only now: the next
                        // frame keeps what was above the message box there.
                        if rests && (bounds.get().size.height - b.size.height).abs() > px(0.5) {
                            window.request_animation_frame();
                        }
                        bounds.set(b);
                        Self::laid_out(&held, &rows, inset);
                    },
                    |_, _, _, _| {},
                )
                .absolute()
                .size_full(),
            )
            .children(opening.then(|| opening_mark(&l10n, r.text_subtle)))
            .children(older)
            .children(scroll_button)
            .children(popover)
            .children(row_popover)
    }
}

#[cfg(test)]
mod tests {
    mod along;
    mod answer_buttons;
    mod ask_again;
    mod asked_place;
    mod auto_scroll;
    mod dock;
    mod end;
    mod follow;
    mod held;
    mod opening;
    mod parts;
    mod pictures;
    mod ran_out;
    mod shorter;
    mod time_lines;
    mod turn_pin;
    use std::rc::Rc;

    use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
    use conduit_protocol::{
        ChatDetail, ChatMessageDto, ChatResult, ChatSummary, Event, MessageBlockDto,
        MessageBlockKind, TurnBlocks, methods,
    };
    use gpui_kit::{Bounds, ListOffset, Pixels, TestAppContext, VisualTestContext, size};

    use super::*;
    use crate::l10n::L10n;
    use crate::stores::chat::{Subscribe, empty_block};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::chat::rows::{self, RowSink};

    const VIEWPORT: f32 = 400.;
    fn blocks_event(id: &str, blocks: Vec<MessageBlockDto>) -> Event {
        Event::TurnBlocks(TurnBlocks {
            chat_id: "c1".into(),
            message_id: id.into(),
            blocks,
            artifacts: vec![],
            tasks: None,
            open_web_ui_links: None,
            change: None,
        })
    }

    /// Answer `id` of chat `c1` begins.
    fn started(id: &str) -> Event {
        Event::TurnStarted(conduit_protocol::TurnStarted {
            display_names: Default::default(),
            queued_here: false,
            over: vec![],
            companion_ids: vec![],
            chat_id: "c1".into(),
            message_id: id.into(),
            model: "m".into(),
        })
    }

    /// A message with only what these tests set: every other field as the
    /// wire leaves it out.
    fn message(id: &str, role: &str, content: &str) -> ChatMessageDto {
        let model = (role == "assistant").then_some("m");
        serde_json::from_value(serde_json::json!({
            "id": id, "role": role, "content": content, "timestampMs": 1, "model": model,
        }))
        .expect("a message")
    }

    /// A question and its empty answer, open in a transcript.
    fn open(
        cx: &mut TestAppContext,
    ) -> (
        Entity<ChatStore>,
        Entity<Transcript>,
        &mut VisualTestContext,
    ) {
        let (store, transcript, cx, _) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                message("a1", "assistant", ""),
            ],
            cx,
        );
        (store, transcript, cx)
    }

    /// `messages` open in a transcript, with the fake daemon behind it.
    fn open_with(
        messages: Vec<ChatMessageDto>,
        cx: &mut TestAppContext,
    ) -> (
        Entity<ChatStore>,
        Entity<Transcript>,
        &mut VisualTestContext,
        FakeDaemon,
    ) {
        cx.update(|cx| {
            // Once, as the app: on a second one the kit puts its own text style back
            // after ours, with another gap between paragraphs.
            if !cx.has_global::<ConduitTheme>() {
                gpui_kit::init(cx);
            }
            install(
                ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
                cx,
            );
            cx.set_global(L10n::new("en"));
            cx.set_global(conduit_components::Strings::default());
        });
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat_result(messages));
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
        let cx = cx.add_empty_window();
        // As the kit's root, which the app's windows have.
        cx.update(|window, cx| {
            window.set_rem_size(gpui_kit::component::Theme::global(cx).font_size)
        });
        (store, transcript, cx, daemon)
    }

    /// [`open_with`], with what the window hears of the chat before that is read, as in the
    /// app: the page is there first, then the turn that runs in it is told again.
    fn open_hearing<'a>(
        chat: ChatResult,
        events: &[Event],
        cx: &'a mut TestAppContext,
    ) -> (
        Entity<ChatStore>,
        Entity<Transcript>,
        &'a mut VisualTestContext,
        FakeDaemon,
    ) {
        // Its settings; the chat itself is opened below.
        let (_, _, _, daemon) = open_with(vec![], cx);
        daemon.returns::<methods::ChatsGet>(chat);
        let rpc = daemon.rpc();
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
        for event in events {
            store.update(cx, |s, cx| s.on_event(event, cx));
        }
        cx.run_until_parked();
        let cx = cx.add_empty_window();
        cx.update(|window, cx| {
            window.set_rem_size(gpui_kit::component::Theme::global(cx).font_size)
        });
        (store, transcript, cx, daemon)
    }

    /// The chat `c1` holding `messages`, as the daemon answers it.
    fn chat_result(messages: Vec<ChatMessageDto>) -> ChatResult {
        ChatResult {
            chat: Some(ChatDetail {
                shared_link: None,
                has_older: false,
                hermes: None,
                abilities: Default::default(),
                temporary: false,
                share_id: None,
                read_only: false,
                summary: ChatSummary {
                    unread: false,
                    on_device: false,
                    answering: false,
                    awaiting_approval: false,
                    read_only: false,
                    stored_title: None,
                    id: "c1".into(),
                    title: "A chat".into(),
                    updated_at_ms: 1,
                    pinned: false,
                    archived: false,
                    folder_id: None,
                    model: None,
                    tags: vec![],
                    shared: false,
                    menu: Default::default(),
                },
                messages,
                system_prompt: None,
                tasks: vec![],
            }),
        }
    }

    /// A finished answer of `lines` paragraphs, optionally with suggestions.
    fn answer(id: &str, lines: usize, follow_ups: &[&str]) -> ChatMessageDto {
        let text = (1..=lines)
            .map(|i| format!("Line {i} of answer {id}."))
            .collect::<Vec<_>>()
            .join("\n\n");
        let mut blocks = vec![MessageBlockDto {
            markdown: Some(text.clone()),
            ..empty_block(MessageBlockKind::Text)
        }];
        if !follow_ups.is_empty() {
            blocks.push(MessageBlockDto {
                follow_ups: Some(follow_ups.iter().map(|f| f.to_string()).collect()),
                ..empty_block(MessageBlockKind::FollowUps)
            });
        }
        ChatMessageDto {
            blocks,
            ..message(id, "assistant", &text)
        }
    }

    /// One frame `ms` later.
    fn frame(transcript: &Entity<Transcript>, ms: u64, cx: &mut VisualTestContext) {
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(ms));
        draw(transcript, cx);
    }

    /// Row `ix`'s painted height.
    fn height(list: &ListState, ix: usize) -> f32 {
        let (top, bottom) = painted(list, ix).expect("the row is on screen");
        bottom - top
    }

    /// An answer open for editing keeps its row (and the draft in it) when
    /// the row cache of a long chat is pruned with it off screen.
    #[gpui_kit::test]
    fn the_answer_being_edited_outlives_a_prune_of_the_row_cache(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for i in 0..225 {
            messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
            messages.push(answer(&format!("a{i}"), 1, &[]));
        }
        let (store, transcript, cx, _daemon) = open_with(messages, cx);
        store.update(cx, |s, cx| {
            if let Some(d) = s.detail.get_mut() {
                d.abilities.branch = true;
            }
            for _ in 0..4 {
                s.load_older(cx);
            }
            s.begin_answer_edit("a0", "a0", String::new(), cx);
        });
        let rows = store.read_with(cx, |s, _| s.rows().len());
        assert!(rows > ROW_CACHE, "{rows} rows, not enough to prune");
        transcript.update(cx, |t, cx| {
            for ix in 0..rows {
                t.find_row_view(ix, cx);
            }
        });
        let view = |cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, _| match t.rows.get("a0") {
                Some(RowView::Assistant(e)) => Some(e.entity_id()),
                _ => None,
            })
        };
        let before = view(cx).expect("the edited answer's view");

        draw(&transcript, cx);

        assert_eq!(
            view(cx),
            Some(before),
            "the edited answer's row was dropped"
        );

        // A message being edited keeps its row too.
        store.update(cx, |s, cx| {
            s.end_answer_edit(cx);
            s.set_question_edit("u0", "Which clay?".into(), cx);
        });
        transcript.update(cx, |t, cx| {
            for ix in 0..rows {
                t.find_row_view(ix, cx);
            }
        });
        let question = |cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, _| match t.rows.get("u0") {
                Some(RowView::User(e)) => Some(e.entity_id()),
                _ => None,
            })
        };
        let before = question(cx).expect("the edited message's view");
        draw(&transcript, cx);
        assert_eq!(
            question(cx),
            Some(before),
            "the edited message's row was dropped"
        );
    }

    /// Answers are plain text with no model over them while one model
    /// answers the chat (the header's model line says which); once a second
    /// one has, the first answer and each change of model are named.
    #[gpui_kit::test]
    fn answers_carry_no_model_label_until_a_second_model_answers(cx: &mut TestAppContext) {
        let by = |id: &str, model: &str| ChatMessageDto {
            model: Some(model.into()),
            ..answer(id, 1, &[])
        };
        let (_, transcript, cx, _) = open_with(
            vec![
                message("u1", "user", "Which glaze for stoneware?"),
                by("a1", "pebble"),
                message("u2", "user", "And for porcelain?"),
                by("a2", "pebble"),
            ],
            cx,
        );
        draw(&transcript, cx);
        for selector in ["answer-speaker-a1", "answer-speaker-a2"] {
            assert!(
                cx.debug_bounds(selector).is_none(),
                "{selector}: labelled in a one-model chat"
            );
        }

        let (_, transcript, cx, _) = open_with(
            vec![
                message("u1", "user", "Which glaze for stoneware?"),
                by("a1", "pebble"),
                message("u2", "user", "And for porcelain?"),
                by("a2", "pebble"),
                message("u3", "user", "Ask the other model."),
                by("a3", "granite"),
            ],
            cx,
        );
        draw(&transcript, cx);
        for (selector, named) in [
            ("answer-speaker-a1", true),
            ("answer-speaker-a2", false),
            ("answer-speaker-a3", true),
        ] {
            assert_eq!(cx.debug_bounds(selector).is_some(), named, "{selector}");
        }
    }

    /// Well above the chat's end, a scroll-to-bottom button shows over the
    /// transcript's bottom edge; back at the end, it goes.
    #[gpui_kit::test]
    fn a_scroll_to_bottom_button_shows_away_from_the_end(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for i in 0..12 {
            messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
            messages.push(answer(&format!("a{i}"), 4, &[]));
        }
        let (_, transcript, cx, _) = open_with(messages, cx);
        draw(&transcript, cx);
        frame(&transcript, 200, cx);
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_none(),
            "shown at the end"
        );

        transcript.update(cx, |t, _| {
            t.stop_following();
            t.list.scroll_to(ListOffset {
                item_ix: 0,
                offset_in_item: px(0.),
            });
        });
        draw(&transcript, cx);
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_some(),
            "not shown away from the end"
        );

        transcript.update(cx, |t, cx| t.scroll_to_end(cx));
        draw(&transcript, cx);
        // Its fade runs only while frames are drawn.
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_none(),
            "still shown back at the end"
        );
    }

    /// A code line longer than the column stays one line and scrolls
    /// sideways inside its card, which keeps to the answer's width.
    #[gpui_kit::test]
    fn a_long_code_line_scrolls_inside_its_card(cx: &mut TestAppContext) {
        let long = format!("let tide = \"{}\";", "high-water-".repeat(30));
        let text = format!("Here it is:\n\n```rust\n{long}\n```\n");
        let reply = ChatMessageDto {
            blocks: vec![MessageBlockDto {
                markdown: Some(text.clone()),
                ..empty_block(MessageBlockKind::Text)
            }],
            ..message("a1", "assistant", &text)
        };
        let (_, transcript, cx, _) =
            open_with(vec![message("u1", "user", "Show me the line."), reply], cx);
        draw(&transcript, cx);
        let answer = cx.debug_bounds("answer-text-a1").expect("the answer");
        let card = cx.debug_bounds("code-card").expect("the code card");
        let code = cx.debug_bounds("code-card-text").expect("the code");
        assert!(
            card.size.width <= answer.size.width + px(0.5),
            "the card is {:?} wide in a {:?} answer",
            card.size.width,
            answer.size.width
        );
        assert!(
            code.size.width > card.size.width,
            "the line wrapped: {:?} in a {:?} card",
            code.size.width,
            card.size.width
        );
        assert!(
            f32::from(code.size.height) < 13. * 1.45 * 2.,
            "the line wrapped: {:?} tall",
            code.size.height
        );
    }

    /// A finished answer that fits the view but not the room above a
    /// composer floating over its bottom follows its end, as a taller one
    /// does: held at its start, its last lines would settle under the
    /// composer.
    #[gpui_kit::test]
    fn an_answer_that_fits_only_under_the_composer_is_not_held_at_its_start(
        cx: &mut TestAppContext,
    ) {
        const ROOM: f32 = 120.;
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        transcript.update(cx, |t, _| t.composer_room().set(ROOM));
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        frames_in(&transcript, VIEWPORT, cx);
        stream(&store, 10, cx);
        frames_in(&transcript, VIEWPORT, cx);
        complete_turn(&store, &daemon, &question, 10, cx);
        frames_in(&transcript, VIEWPORT, cx);
        frames_in(&transcript, VIEWPORT, cx);
        let top = f32::from(list.viewport_bounds().top());
        let (start, _) = painted(&list, 1).expect("the answer is on screen");
        let answer = answer_end(&transcript, &list, 1, cx) - start;
        assert!(
            answer < VIEWPORT && answer > VIEWPORT - ROOM,
            "the premise: {answer} fits the view but not above the composer"
        );
        let end = answer_end(&transcript, &list, 1, cx);
        let bottom = top + VIEWPORT - ROOM - BOTTOM_INSET;
        assert!(
            end <= bottom + 0.5,
            "the answer ends at {end}, under the composer (above it: {bottom})"
        );
    }

    /// Scrolling away from the end with the wheel (the list's own scroll
    /// handler, which runs while the list holds its state) shows the
    /// scroll-to-bottom button, and reads nothing of the list from inside
    /// that handler.
    #[gpui_kit::test]
    fn a_wheel_scroll_away_from_the_end_shows_the_button(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for i in 0..12 {
            messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
            messages.push(answer(&format!("a{i}"), 4, &[]));
        }
        let (_, transcript, cx, _) = open_with(messages, cx);
        draw(&transcript, cx);
        for _ in 0..10 {
            frame(&transcript, 16, cx);
        }
        cx.simulate_event(gpui_kit::ScrollEvent {
            position: point(px(400.), px(200.)),
            delta: gpui_kit::ScrollDelta::Pixels(point(px(0.), px(600.))),
            ..Default::default()
        });
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_some(),
            "not shown after scrolling away"
        );
    }

    /// Well above the end by more than the button's threshold, counted
    /// with the list's paddings (here a floating composer's room), the
    /// scroll-to-bottom button shows; nearer than that, it does not.
    #[gpui_kit::test]
    fn the_buttons_distance_from_the_end_counts_the_paddings(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for i in 0..12 {
            messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
            messages.push(answer(&format!("a{i}"), 4, &[]));
        }
        let (_, transcript, cx, _) = open_with(messages, cx);
        transcript.update(cx, |t, _| t.composer_room().set(60.));
        draw(&transcript, cx);
        transcript.update(cx, |t, cx| t.scroll_to_end(cx));
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        // 180 above the end: past the threshold, though the
        // scrollbar's extent (no paddings: 12 + 32 + 60 short) says 76.
        transcript.update(cx, |t, _| {
            t.stop_following();
            t.list.scroll_by(px(-180.));
        });
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_some(),
            "not shown 180 above the end"
        );
    }

    /// Rows that fit the view, overflowing only by the paddings (a tall
    /// floating composer): near that end, the button does not show.
    #[gpui_kit::test]
    fn no_button_near_an_end_the_paddings_alone_make(cx: &mut TestAppContext) {
        let (_, transcript, cx, _) = open_with(
            vec![message("u1", "user", "Which glaze?"), answer("a1", 5, &[])],
            cx,
        );
        draw(&transcript, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        transcript.update(cx, |t, _| {
            t.stop_following();
            t.list.scroll_to(ListOffset {
                item_ix: 0,
                offset_in_item: px(0.),
            });
        });
        draw(&transcript, cx);
        let rows: f32 = (0..2)
            .map(|ix| {
                f32::from(
                    list.bounds_for_item(ix)
                        .expect("the row is laid out")
                        .size
                        .height,
                )
            })
            .sum();
        // At the top, the padded end is 40 below: the scrollbar's extent (0,
        // rows fitting) plus the paddings would say more.
        let room = VIEWPORT + 40. - rows - 12. - BOTTOM_INSET;
        assert!(
            rows < VIEWPORT && room > 40.,
            "the premise: {rows} of rows fit, {room} of composer does not"
        );
        transcript.update(cx, |t, _| t.composer_room().set(room));
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        assert!(
            cx.debug_bounds("scroll-to-bottom").is_none(),
            "shown 40 from the end"
        );
    }

    /// An interpreter's card scrolled sideways keeps its place as more of
    /// its code arrives (its card goes by its place in the answer, not by
    /// its code).
    #[gpui_kit::test]
    fn an_interpreter_card_keeps_its_sideways_scroll_as_its_code_grows(cx: &mut TestAppContext) {
        let line = format!("tide = \"{}\"", "high-water-".repeat(30));
        let run = |code: &str| ChatMessageDto {
            blocks: vec![MessageBlockDto {
                code: Some(code.into()),
                language: Some("python".into()),
                pending: Some(true),
                ..empty_block(MessageBlockKind::CodeInterpreter)
            }],
            ..message("a1", "assistant", "")
        };
        let question = message("u1", "user", "Run it.");
        let (store, transcript, cx, daemon) = open_with(vec![question.clone(), run(&line)], cx);
        draw(&transcript, cx);
        transcript.update(cx, |t, cx| {
            if let Some(RowView::Assistant(row)) = t.rows.get("a1") {
                row.update(cx, |r, cx| {
                    let (card, _) = crate::views::chat::blocks::block_numbers(&r.item().blocks)[0];
                    r.toggle(&format!("x{card}"), cx)
                });
            }
        });
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        let text = cx.debug_bounds("code-card-text").expect("the card's code");
        let at_rest = f32::from(text.origin.x);
        let over = point(text.origin.x + px(60.), text.origin.y + px(5.));
        cx.simulate_mouse_move(over, None, gpui_kit::Modifiers::default());
        frame(&transcript, 16, cx);
        cx.simulate_event(gpui_kit::ScrollEvent {
            position: over,
            delta: gpui_kit::ScrollDelta::Pixels(point(px(-120.), px(0.))),
            ..Default::default()
        });
        frame(&transcript, 16, cx);
        let scrolled = f32::from(cx.debug_bounds("code-card-text").unwrap().origin.x);
        assert!(
            scrolled < at_rest - 50.,
            "not scrolled: {scrolled} from {at_rest}"
        );

        daemon.returns::<methods::ChatsGet>(chat_result(vec![
            question,
            run(&format!("{line}\nprint(tide)")),
        ]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        for _ in 0..5 {
            frame(&transcript, 16, cx);
        }
        assert_eq!(
            f32::from(cx.debug_bounds("code-card-text").unwrap().origin.x),
            scrolled,
            "the scroll went back"
        );
    }

    /// A composer floating over the transcript's bottom: the chat's end
    /// sits above it (and above the room a chat's end keeps for the fade).
    #[gpui_kit::test]
    fn the_chats_end_clears_a_composer_floating_over_it(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for i in 0..6 {
            messages.push(message(&format!("u{i}"), "user", "Which glaze?"));
            messages.push(answer(&format!("a{i}"), 3, &[]));
        }
        let (_, transcript, cx, _) = open_with(messages, cx);
        transcript.update(cx, |t, _| t.composer_room().set(60.));
        draw(&transcript, cx);
        transcript.update(cx, |t, cx| t.scroll_to_end(cx));
        for _ in 0..20 {
            frame(&transcript, 16, cx);
        }
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let last = list.item_count() - 1;
        let (_, end) = painted(&list, last).expect("the last row is on screen");
        let top = f32::from(list.viewport_bounds().top());
        assert!(
            end <= top + VIEWPORT - 60. - BOTTOM_INSET + 0.5,
            "the last row ends at {end}, under the composer"
        );
    }

    /// Messages Open WebUI's server wrote: one answered (drawn in its
    /// reply), one not yet (drawn in its own place). Each is drawn once,
    /// with none of a message's actions, and ↑ opens the user's last
    /// message, not one of them.
    #[gpui_kit::test]
    fn a_message_the_server_wrote_is_drawn_once_with_no_actions_and_up_skips_it(
        cx: &mut TestAppContext,
    ) {
        let report = |id: &str, parent: &str| ChatMessageDto {
            parent_id: Some(parent.into()),
            server_rows: vec![conduit_protocol::ServerWrittenRowDto {
                kind: conduit_protocol::ServerWrittenKind::Subagent,
                outcome: Some(conduit_protocol::SubAgentOutcome::Finished),
                title: "Count markers".into(),
                duration: "12.3s".into(),
                body: "There are 12 markers.".into(),
                exit_code: None,
                chat_id: None,
            }],
            ..message(id, "user", "[ASYNC SUBAGENT COMPLETE - deleg_1]")
        };
        let reply = |id: &str, parent: &str| ChatMessageDto {
            parent_id: Some(parent.into()),
            ..message(id, "assistant", "Twelve markers.")
        };
        let (_, transcript, cx, _) = open_with(
            vec![
                message("u1", "user", "Count the markers in the background."),
                reply("a1", "u1"),
                report("s1", "a1"),
                reply("a2", "s1"),
                report("s2", "a2"),
                // The server's, though no row reads it: still not the user's.
                ChatMessageDto {
                    parent_id: Some("s2".into()),
                    server_written: Some(conduit_protocol::ServerWrittenKind::Subagent),
                    ..message("x1", "user", "[ASYNC SUBAGENT COMPLETE - deleg_9]")
                },
            ],
            cx,
        );
        draw(&transcript, cx);
        for (selector, drawn) in [
            ("server-row-a2-0", true),
            ("server-row-s1-0", false),
            ("server-row-s2-0", true),
            ("question-actions-u1", true),
            ("question-actions-s1", false),
            ("question-actions-s2", false),
            ("question-actions-x1", false),
        ] {
            assert_eq!(cx.debug_bounds(selector).is_some(), drawn, "{selector}");
        }
        // Tab lands on it as on any row: it has the row's focus scope.
        let scoped = transcript.read_with(cx, |t, cx| {
            t.rows.get("x1").and_then(|r| r.row_focus(cx)).is_some()
        });
        assert!(scoped, "x1's row focus scope");

        let edited =
            cx.update(|window, cx| transcript.update(cx, |t, cx| t.edit_last_message(window, cx)));
        assert!(edited);
        let editing = |key: &str, cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, cx| match t.rows.get(key) {
                Some(RowView::User(row)) => row.read(cx).editing(),
                _ => false,
            })
        };
        assert!(editing("u1", cx), "↑ opened the user's last message");
        assert!(!editing("s2", cx));
        assert!(!editing("x1", cx));
    }

    #[gpui_kit::test]
    fn a_regenerate_keeps_the_old_answer_in_place_then_crossfades_into_the_new(
        cx: &mut TestAppContext,
    ) {
        let (store, transcript, cx, daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                answer("a1", 4, &["How long is a day there?", "Show it as code"]),
            ],
            cx,
        );
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        for _ in 0..3 {
            frame(&transcript, 16, cx);
        }
        let before = height(&list, 1);
        let view = |cx: &mut VisualTestContext, key: &str| {
            transcript.read_with(cx, |t, _| match t.rows.get(key) {
                Some(RowView::Assistant(e)) => Some(e.entity_id()),
                _ => None,
            })
        };
        let row = view(cx, "a1").expect("the answer's view");

        // Regenerate: dimmed, the waiting line where the actions were, the
        // suggestions fading where they stand. Nothing moves, through the
        // server taking the turn under a new id.
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        for _ in 0..20 {
            frame(&transcript, 16, cx);
            let h = height(&list, 1);
            assert!(
                (h - before).abs() < 0.5,
                "the old answer kept its height: {h} vs {before}"
            );
        }
        assert_eq!(
            view(cx, "a1"),
            Some(row),
            "the same view carries on, the new answer keeping the row's key"
        );

        // The first words: the old answer crossfades into them over 150 ms,
        // the height following from the old one's, never in one frame.
        let blocks = vec![MessageBlockDto {
            markdown: Some("The new answer.".into()),
            ..empty_block(MessageBlockKind::Text)
        }];
        store.update(cx, |s, cx| s.on_event(&blocks_event("a2", blocks), cx));
        draw(&transcript, cx);
        let mut heights = vec![height(&list, 1)];
        for _ in 0..14 {
            frame(&transcript, 16, cx);
            heights.push(height(&list, 1));
        }
        let end = *heights.last().unwrap();
        assert!(
            end < before * 0.6,
            "it ends at the new answer's height: {heights:?}"
        );
        assert!(
            heights[0] > before - 2.,
            "no collapse the frame it starts: {heights:?}"
        );
        let steps: Vec<f32> = heights.windows(2).map(|w| w[0] - w[1]).collect();
        let largest = steps.iter().copied().fold(0., f32::max);
        assert!(
            largest < (before - end) * 0.4,
            "eased, not cut: {heights:?}"
        );
        let landed = heights.iter().position(|h| (h - end).abs() < 0.5).unwrap();
        assert!(
            (7..=11).contains(&landed),
            "about 150 ms: {landed} frames, {heights:?}"
        );
    }

    /// A regenerate from start to stored copy, its events arriving before
    /// `turns.regenerate` replies and a copy saved mid-regenerate listing
    /// the old answer on its own: one row, one view, and nothing above it
    /// moves (the question's y, the scroll offset), frame by frame.
    #[gpui_kit::test]
    fn a_regenerate_never_moves_the_rows_above_it_through_the_end_of_the_stream(
        cx: &mut TestAppContext,
    ) {
        // A short chat (it starts at the top), as the capture's.
        let (store, transcript, cx, daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                answer("a1", 2, &["How long is a day there?"]),
            ],
            cx,
        );
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        for _ in 0..3 {
            frame(&transcript, 16, cx);
        }
        let (_, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end < VIEWPORT - BOTTOM_INSET - 60.,
            "short, with room for the new answer: {end}"
        );
        let view = |cx: &mut VisualTestContext| {
            transcript.read_with(cx, |t, _| {
                assert_eq!(t.keys, vec!["u1".to_string(), "a1".to_string()]);
                match t.rows.get("a1") {
                    Some(RowView::Assistant(e)) => e.entity_id(),
                    _ => panic!("the answer's view"),
                }
            })
        };
        let row = view(cx);
        let (top, _) = painted(&list, 0).expect("the question is on screen");
        let offset = list.logical_scroll_top();
        let mut frames = 0;
        let mut check = |cx: &mut VisualTestContext| {
            frame(&transcript, 16, cx);
            frames += 1;
            let (y, _) = painted(&list, 0).expect("the question stays on screen");
            assert!(
                (y - top).abs() < 0.5,
                "frame {frames}: the question moved {}",
                y - top
            );
            assert_eq!(
                list.logical_scroll_top(),
                offset,
                "frame {frames}: scrolled"
            );
            assert_eq!(view(cx), row, "frame {frames}: a new view");
        };

        // The first events come before the reply is read.
        let snapshot = |n: usize| {
            vec![MessageBlockDto {
                markdown: Some(
                    (1..=n)
                        .map(|i| format!("New line {i}."))
                        .collect::<Vec<_>>()
                        .join("\n\n"),
                ),
                ..empty_block(MessageBlockKind::Text)
            }]
        };
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            s.on_event(&started("a2"), cx);
        });
        check(cx);
        for n in 1..=3 {
            store.update(cx, |s, cx| s.on_event(&blocks_event("a2", snapshot(n)), cx));
            cx.run_until_parked();
            for _ in 0..6 {
                check(cx);
            }
        }

        // The end of the stream, then a copy saved mid-regenerate (the old
        // answer emptied, on its own, ahead of the question), then the
        // settled copy with the suggestions.
        let mut new = ChatMessageDto {
            blocks: snapshot(3),
            ..message("a2", "assistant", "New line 1.")
        };
        new.versions = vec![conduit_protocol::ChatMessageVersionDto {
            display_name: None,
            open_web_ui_links: false,
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: "a1".into(),
            content: "old".into(),
            shown_text: None,
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![],
        }];
        let detail = chat_result;
        daemon.returns::<methods::ChatsGet>(detail(vec![
            message("a1", "assistant", ""),
            message("u1", "user", "How far is the moon?"),
            new.clone(),
        ]));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    text: "New line 1.".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        for _ in 0..10 {
            check(cx);
        }
        new.blocks.push(MessageBlockDto {
            follow_ups: Some(vec!["Why?".into()]),
            ..empty_block(MessageBlockKind::FollowUps)
        });
        daemon.returns::<methods::ChatsGet>(detail(vec![
            message("u1", "user", "How far is the moon?"),
            new,
        ]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        for _ in 0..40 {
            check(cx);
        }
        store.read_with(cx, |s, _| assert!(s.live.is_none(), "settled"));
    }

    /// The end of an answer: its last words, then its actions and its
    /// suggestions together, the suggestions at their whole height in one
    /// frame (fading in), never uncovered a row at a time.
    #[gpui_kit::test]
    fn suggestions_come_in_whole_with_the_actions(cx: &mut TestAppContext) {
        let (store, transcript, cx, daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                message("a1", "assistant", ""),
            ],
            cx,
        );
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stream(&store, 2, cx);
        settle(&transcript, cx);
        let text = "Line 1 of the answer.\n\nLine 2 of the answer.";
        let finished = ChatMessageDto {
            blocks: vec![MessageBlockDto {
                markdown: Some(text.into()),
                ..empty_block(MessageBlockKind::Text)
            }],
            ..message("a1", "assistant", text)
        };
        let detail = |answer: ChatMessageDto| {
            chat_result(vec![message("u1", "user", "How far is the moon?"), answer])
        };
        daemon.returns::<methods::ChatsGet>(detail(finished.clone()));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: text.into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        let mut heights = vec![];
        for _ in 0..12 {
            frame(&transcript, 16, cx);
            heights.push(height(&list, 1));
        }
        // The suggestions, 300 ms after the turn.
        let mut with = finished;
        with.blocks.push(MessageBlockDto {
            follow_ups: Some(SUGGESTIONS.iter().map(|s| s.to_string()).collect()),
            ..empty_block(MessageBlockKind::FollowUps)
        });
        daemon.returns::<methods::ChatsGet>(detail(with));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        for _ in 0..30 {
            frame(&transcript, 16, cx);
            heights.push(height(&list, 1));
        }
        let before = heights[11];
        let after = *heights.last().unwrap();
        assert!(after > before + 60., "the suggestions came: {heights:?}");
        // From the answer's height to its height with the suggestions in one
        // step: no frame in between.
        let came = heights.iter().position(|h| *h > before + 0.5).unwrap();
        assert!(
            heights[came..].iter().all(|h| (*h - after).abs() < 0.5),
            "{heights:?}"
        );
    }

    /// The transcript in a real window, `VIEWPORT` tall, drawn a full frame
    /// at a time (element state, focus handles included, carries over).
    struct Hosted(Entity<Transcript>);

    impl Render for Hosted {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
                .w(px(800.))
                .h(px(VIEWPORT))
                .flex()
                .flex_col()
                .child(self.0.clone())
        }
    }

    fn real_frame(cx: &mut VisualTestContext) {
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(16));
        cx.update(|window, cx| window.draw(cx).clear(cx));
        cx.run_until_parked();
    }

    #[gpui_kit::test]
    fn tab_into_an_earlier_answer_brings_its_buttons_into_view(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for k in 0..4 {
            messages.push(message(&format!("u{k}"), "user", "Another question?"));
            messages.push(answer(&format!("a{k}"), 12, &[]));
        }
        let (_, transcript, _, _) = open_with(messages, cx);
        let host = transcript.clone();
        let (_, cx) = cx.add_window_view(move |_, _| Hosted(host));
        cx.update(|window, _| {
            window.set_focus_reveal_inset(Some(px(conduit_components::window::FOCUS_REVEAL_INSET)))
        });
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        for _ in 0..4 {
            real_frame(cx);
        }
        let top = f32::from(list.viewport_bounds().top()) + TOP_INSET;
        let bottom = f32::from(list.viewport_bounds().top()) + VIEWPORT;
        // An earlier answer taller than the window, scrolled so only its
        // last few points show at the top (its buttons under the fade), as
        // Shift-Tab from the answers below meets it.
        let ix = 5;
        list.scroll_to(gpui_kit::ListOffset {
            item_ix: ix,
            offset_in_item: px(0.),
        });
        real_frame(cx);
        let tall = height(&list, ix);
        assert!(tall > VIEWPORT, "taller than the window: {tall}");
        list.scroll_to(gpui_kit::ListOffset {
            item_ix: ix,
            offset_in_item: px(tall - 12.),
        });
        real_frame(cx);
        let (_, end) = painted(&list, ix).unwrap();
        assert!(
            end < top + 24.,
            "its buttons start out of view: {end} vs {top}"
        );
        let handle = transcript
            .read_with(cx, |t, cx| {
                t.rows.get("a2").and_then(|r| r.actions_focus(cx))
            })
            .expect("the earlier answer's actions are drawn");
        // Focus a click gave (the pointer was the last input) scrolls
        // nothing: what was clicked is in view, and moving it between press
        // and release would lose the click.
        let before = list.logical_scroll_top();
        cx.simulate_mouse_move(
            gpui_kit::point(px(200.), px(200.)),
            None,
            gpui_kit::Modifiers::none(),
        );
        cx.update(|window, cx| window.focus(&handle, cx));
        real_frame(cx);
        real_frame(cx);
        assert_eq!(list.logical_scroll_top(), before, "a click never scrolls");
        cx.update(|window, cx| window.blur(cx));
        real_frame(cx);
        // Focus the keyboard moves (as Tab does) brings the control in.
        cx.simulate_keystrokes("f13");
        cx.update(|window, cx| window.focus(&handle, cx));
        real_frame(cx);
        real_frame(cx);
        // Its action row (the bottom of the answer) is in view, 24 pt clear
        // of the top: not the top of the message, which would leave the
        // buttons off screen below.
        let (_, end) = painted(&list, ix).expect("on screen");
        let actions_top = end - rows::rhythm::ACTIONS_HEIGHT;
        assert!(actions_top >= top + 24. - 0.5, "{actions_top} vs top {top}");
        assert!(end <= bottom - 24. + 0.5, "{end} vs bottom {bottom}");
        // Focus that comes back to a control already in view moves nothing.
        let offset = list.logical_scroll_top();
        cx.update(|window, cx| window.blur(cx));
        real_frame(cx);
        cx.update(|window, cx| window.focus(&handle, cx));
        real_frame(cx);
        assert_eq!(list.logical_scroll_top(), offset);
    }

    /// The transcript over a stand-in for the composer's dock: one control,
    /// after the transcript in the window's Tab order.
    struct WithDock {
        transcript: Entity<Transcript>,
        dock: FocusHandle,
        button: FocusHandle,
    }

    impl Render for WithDock {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
                .w(px(800.))
                .h(px(VIEWPORT + 40.))
                .flex()
                .flex_col()
                .child(self.transcript.clone())
                .child(
                    div().track_focus(&self.dock).h(px(40.)).child(
                        div()
                            .id("dock-button")
                            .track_focus(&self.button)
                            .w(px(40.))
                            .h(px(20.)),
                    ),
                )
        }
    }

    #[test]
    fn a_tab_move_passes_over_the_rows_between_in_the_messages_order() {
        use Spot::*;
        // Back from the composer to the third of 8 rows: the 5 after it.
        assert_eq!(passed_over(true, Below, Row(2), 8), 3..8);
        // Back within a row, or within the composer: none.
        assert_eq!(passed_over(true, Row(4), Row(4), 8), 0..0);
        assert_eq!(passed_over(true, Below, Below, 8), 0..0);
        // Back from a row's first control round to the composer (nothing
        // above it drawn): every row above.
        assert_eq!(passed_over(true, Row(7), Below, 8), 0..7);
        assert_eq!(passed_over(true, Row(7), Row(7), 8), 0..0);
        // Forward past rows, and round from the last drawn to the toolbar.
        assert_eq!(passed_over(false, Row(1), Row(5), 8), 2..5);
        assert_eq!(passed_over(false, Row(5), Elsewhere, 8), 6..8);
        assert_eq!(passed_over(false, Row(5), Row(1), 8), 6..8);
        // From the toolbar: the window's own order.
        assert_eq!(passed_over(false, Elsewhere, Row(3), 8), 0..0);
    }

    #[gpui_kit::test]
    fn shift_tab_from_the_composer_reaches_the_rows_below_the_view(cx: &mut TestAppContext) {
        let mut messages = vec![];
        for k in 0..4 {
            messages.push(message(&format!("u{k}"), "user", "Another question?"));
            let follow_ups: &[&str] = if k == 3 { &["Why?", "How?"] } else { &[] };
            messages.push(answer(&format!("a{k}"), 12, follow_ups));
        }
        let (_, transcript, _, _) = open_with(messages, cx);
        let host = transcript.clone();
        let (view, cx) = cx.add_window_view(move |_, cx| WithDock {
            transcript: host,
            dock: cx.focus_handle(),
            button: cx.focus_handle().tab_stop(true),
        });
        cx.update(|window, _| {
            window.set_focus_reveal_inset(Some(px(conduit_components::window::FOCUS_REVEAL_INSET)))
        });
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let frames = |cx: &mut VisualTestContext, n: usize| {
            for _ in 0..n {
                real_frame(cx);
                cx.update(|window, cx| window.simulate_next_frame(cx));
            }
        };
        frames(cx, 4);
        // Read up to the third answer: the last question and the last
        // answer (with its suggestions) are below the view, not drawn.
        list.scroll_to(gpui_kit::ListOffset {
            item_ix: 5,
            offset_in_item: px(0.),
        });
        frames(cx, 2);
        assert_eq!(list.item_is_below_viewport(7), Some(true));
        assert_eq!(list.item_is_below_viewport(6), Some(true));
        let (dock, button) = view.read_with(cx, |v, _| (v.dock.clone(), v.button.clone()));
        // The keyboard in the composer.
        cx.simulate_keystrokes("f13");
        cx.update(|window, cx| window.focus(&button, cx));
        frames(cx, 1);
        let spot = |cx: &mut VisualTestContext| {
            let dock = dock.clone();
            cx.update(|window, cx| transcript.read(cx).spot(&dock, window, cx))
        };
        assert_eq!(spot(cx), Spot::Below);

        // Shift-Tab: the last answer's last control, scrolled into view.
        let step = |cx: &mut VisualTestContext| {
            let dock = dock.clone();
            cx.update(|window, cx| {
                transcript.update(cx, |t, cx| assert!(t.tab(true, dock, window, cx)))
            });
            frames(cx, 4);
        };
        step(cx);
        assert_eq!(spot(cx), Spot::Row(7), "the last answer, not the third");
        assert_eq!(list.item_is_below_viewport(7), Some(false), "in view");
        assert_eq!(list.item_is_above_viewport(7), Some(false), "in view");
        // Its last control (the last suggestion): one Tab on leaves the row.
        let landed = cx.update(|window, cx| window.focused(cx)).unwrap();
        cx.update(|window, cx| window.focus_next(cx));
        assert_eq!(spot(cx), Spot::Below, "the last of the answer's controls");
        cx.update(|window, cx| window.focus(&landed, cx));
        frames(cx, 1);
        // On up through it to the last question, then the third answer.
        let mut seen = vec![spot(cx)];
        for _ in 0..12 {
            step(cx);
            let now = spot(cx);
            if seen.last() != Some(&now) {
                seen.push(now);
            }
            if now == Spot::Row(5) {
                break;
            }
        }
        assert_eq!(
            seen,
            vec![Spot::Row(7), Spot::Row(6), Spot::Row(5)],
            "every row, in the messages' order"
        );
    }

    /// Streams the answer's next snapshot: `lines` paragraphs.
    fn stream(store: &Entity<ChatStore>, lines: usize, cx: &mut VisualTestContext) {
        stream_answer(store, "a1", lines, cx);
    }

    /// [`stream`] for the answer `id`.
    fn stream_answer(
        store: &Entity<ChatStore>,
        id: &str,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        let blocks = vec![MessageBlockDto {
            markdown: Some(streamed_text(lines)),
            ..empty_block(MessageBlockKind::Text)
        }];
        store.update(cx, |s, cx| s.on_event(&blocks_event(id, blocks), cx));
    }

    /// The next question is asked here, and `a2` is written, six paragraphs so far.
    fn asks_next(store: &Entity<ChatStore>, daemon: &FakeDaemon, cx: &mut VisualTestContext) {
        daemon.returns::<methods::TurnsSend>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        store.update(cx, |s, cx| {
            let ask = "And the sun?";
            let turn =
                crate::stores::chat::TurnOptions::default().into_turn(ask.into(), None, false);
            s.send(turn, crate::stores::chat::PendingMessage::new(ask), cx)
                .detach();
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&started("a2"), cx));
        stream_answer(store, "a2", 6, cx);
    }

    /// The text [`stream`] sends for `lines` paragraphs.
    fn streamed_text(lines: usize) -> String {
        (1..=lines)
            .map(|i| format!("Line {i} of the answer."))
            .collect::<Vec<_>>()
            .join("\n\n")
    }

    /// Lays the transcript out `VIEWPORT` tall, then again once the
    /// answer's text has been parsed (off the main thread).
    fn draw(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) {
        paint_once(transcript, cx);
        cx.run_until_parked();
        paint_once(transcript, cx);
    }

    /// One frame of the transcript, `VIEWPORT` tall.
    fn paint_once(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) {
        paint_in(transcript, VIEWPORT, cx);
    }

    /// One frame of the transcript, `height` tall.
    fn paint_in(transcript: &Entity<Transcript>, height: f32, cx: &mut VisualTestContext) {
        let view = transcript.clone();
        cx.draw(point(px(0.), px(0.)), size(px(800.), px(height)), |_, _| {
            div().flex().flex_col().size_full().child(view)
        });
    }

    /// Quick Ask's message area: an answer and its suggestions together
    /// are taller than it.
    const QUICK_ASK_VIEWPORT: f32 = 187.;

    /// Suggestions that take most of Quick Ask's area under a one-line
    /// answer (five: since the redesign each is a 28 pt row with no heading
    /// over them, where three took as much before), and one more.
    const SUGGESTIONS: &[&str] = &["Why?", "How?", "When?", "Where?", "Who?"];
    const MORE_SUGGESTIONS: &[&str] = &["Why?", "How?", "When?", "Where?", "Who?", "Which?"];

    /// Draws Quick Ask's message area for half a second of frames.
    fn quick_ask_frames(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) {
        frames_in(transcript, QUICK_ASK_VIEWPORT, cx);
    }

    /// Draws a message area `height` tall for half a second of frames.
    fn frames_in(transcript: &Entity<Transcript>, height: f32, cx: &mut VisualTestContext) {
        for _ in 0..30 {
            paint_in(transcript, height, cx);
            cx.run_until_parked();
            paint_in(transcript, height, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
    }

    /// The suggestions of the answer `a1` of `lines` paragraphs come.
    fn suggestions_come(
        store: &Entity<ChatStore>,
        daemon: &FakeDaemon,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        daemon.returns::<methods::ChatsGet>(chat_result(vec![
            message("u1", "user", "How far is the moon?"),
            answer("a1", lines, SUGGESTIONS),
        ]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
    }

    /// A finished answer whose suggestions do not fit under it shows from
    /// its first line, not scrolled away behind them.
    #[gpui_kit::test]
    fn suggestions_that_do_not_fit_leave_the_answers_start_in_view(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) = open_with(vec![question, answer("a1", 1, &[])], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let (start, _) = painted(&list, 1).expect("the answer is on screen");
        assert!(start >= top, "the answer starts at {start}, above {top}");

        suggestions_come(&store, &daemon, 1, cx);
        quick_ask_frames(&transcript, cx);
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end - start > QUICK_ASK_VIEWPORT,
            "the suggestions fit after all: {}",
            end - start
        );
        assert!(
            start >= top - 0.5,
            "the answer starts at {start}, above the view's top {top}"
        );
    }

    /// An answer already taller than the view when its suggestions come
    /// keeps its end at the view's bottom: they come in below it, where
    /// they would take most of Quick Ask's area.
    #[gpui_kit::test]
    fn suggestions_under_a_tall_answer_come_in_below_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) = open_with(vec![question, answer("a1", 12, &[])], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (start, _) = painted(&list, 1).expect("the answer is on screen");
        assert!(start < top, "the answer fits: it starts at {start}");

        suggestions_come(&store, &daemon, 12, cx);
        quick_ask_frames(&transcript, cx);
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, bottom {bottom}"
        );
    }

    /// Where the answer in row `ix` ends as last painted, its suggestions
    /// left out.
    fn answer_end(
        transcript: &Entity<Transcript>,
        list: &ListState,
        ix: usize,
        cx: &mut VisualTestContext,
    ) -> f32 {
        let (_, end) = painted(list, ix).expect("the answer is on screen");
        let suggestions =
            transcript.read_with(cx, |t, cx| t.rows[&t.keys[ix]].suggestions_height(cx));
        end - f32::from(suggestions)
    }

    /// The answer `a1` streams `lines` paragraphs in Quick Ask's area, then
    /// its turn ends with its suggestions.
    fn finish_in_quick_ask(
        store: &Entity<ChatStore>,
        transcript: &Entity<Transcript>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        quick_ask_frames(transcript, cx);
        stream(store, lines, cx);
        quick_ask_frames(transcript, cx);
        complete_turn(store, daemon, question, lines, cx);
        quick_ask_frames(transcript, cx);
        quick_ask_frames(transcript, cx);
    }
    /// A clearly taller answer in Quick Ask's area, its suggestions come:
    /// the view follows its end only until its last line is at the view's
    /// bottom. The suggestions, which would take most of the view, are one
    /// scroll below.
    fn stop_at_a_tall_answers_end(
        store: &Entity<ChatStore>,
        transcript: &Entity<Transcript>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        cx: &mut VisualTestContext,
    ) {
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        finish_in_quick_ask(store, transcript, daemon, question, 12, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let end = answer_end(transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, not at the view's bottom {bottom}"
        );
        let (_, below) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            below > top + QUICK_ASK_VIEWPORT,
            "the suggestions are in view: the row ends at {below}"
        );
        // At rest there: nothing asks for frames.
        cx.update(|window, cx| window.simulate_next_frame(cx));
        paint_in(transcript, QUICK_ASK_VIEWPORT, cx);
        let asked = cx.update(|window, cx| window.simulate_next_frame(cx));
        assert_eq!(asked, 0, "frames are still asked for at the answer's end");
    }

    #[gpui_kit::test]
    fn a_tall_answer_stops_with_its_last_line_at_the_views_bottom(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);
    }
    /// A tall answer at rest at its end whose suggestions alone change
    /// height (a fourth comes; both take most of the view): the remeasure
    /// keeps the view's place in proportion to the row, and the answer is
    /// laid out from its end again.
    #[gpui_kit::test]
    fn a_tall_answer_at_rest_at_its_end_keeps_it_there_as_its_suggestions_change(
        cx: &mut TestAppContext,
    ) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);
        let before = transcript.read_with(cx, |t, cx| t.rows[&t.keys[1]].suggestions_height(cx));

        daemon.returns::<methods::ChatsGet>(chat_result(vec![
            question,
            answer("a1", 12, MORE_SUGGESTIONS),
        ]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        quick_ask_frames(&transcript, cx);
        let after = transcript.read_with(cx, |t, cx| t.rows[&t.keys[1]].suggestions_height(cx));
        assert!(
            after > before,
            "the suggestions kept their height: {after:?}"
        );
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, not at the view's bottom {bottom}"
        );
    }

    /// A tall answer at rest at its end, then the view gets shorter with
    /// its width unchanged (no row changes height): the frame that draws it
    /// asks for the next, which lays the answer out from its end again.
    #[gpui_kit::test]
    fn a_tall_answer_at_rest_at_its_end_keeps_it_there_as_the_view_shrinks(
        cx: &mut TestAppContext,
    ) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);

        let shorter = QUICK_ASK_VIEWPORT - 40.;
        paint_in(&transcript, shorter, cx);
        let asked = cx.update(|window, cx| window.simulate_next_frame(cx));
        assert!(
            asked > 0,
            "no frame is asked for to lay the answer out again"
        );
        paint_in(&transcript, shorter, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + shorter - BOTTOM_INSET;
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, not at the view's bottom {bottom}"
        );
    }

    /// Under Reduce Motion, which follows the end at once, a tall answer
    /// stops at its end the same way.
    #[gpui_kit::test]
    fn under_reduce_motion_a_tall_answer_stops_at_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        cx.update(|_, cx| cx.set_reduce_motion(true));
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);
    }

    /// After a tall answer stops at its end, what comes next (here another
    /// device's turn) is followed to its end, as before.
    #[gpui_kit::test]
    fn a_turn_after_a_tall_answer_stopped_at_its_end_is_followed(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);

        asks_next(&store, &daemon, cx);
        cx.run_until_parked();
        // The page glides after an answer that is written.
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (_, end) = painted(&list, 3).expect("the new answer is on screen");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// After a tall answer stops at its end, a regenerated answer streaming
    /// in its place is followed, as before.
    #[gpui_kit::test]
    fn a_regenerate_after_a_tall_answer_stopped_at_its_end_is_followed(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stop_at_a_tall_answers_end(&store, &transcript, &daemon, &question, cx);

        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            s.on_event(&started("a2"), cx);
        });
        cx.run_until_parked();
        for n in 1..=16 {
            stream_answer(&store, "a2", n, cx);
            cx.run_until_parked();
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let (start, end) = painted(&list, 1).expect("the new answer is on screen");
        assert!(
            start < top,
            "the new answer was not followed: {start}..{end}"
        );
        assert!(
            end <= top + QUICK_ASK_VIEWPORT,
            "its end is below the view: {end}"
        );
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }
    /// Streams the answer `a1`, already streaming, on to `lines`
    /// paragraphs, then ends its turn while the eased follow is still under
    /// way: the stored copy comes with its suggestions.
    fn finish_mid_follow(
        store: &Entity<ChatStore>,
        transcript: &Entity<Transcript>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        stream(store, lines, cx);
        // Frames until the easing is under way with the answer's new lines
        // laid out: the view short of the end, the list's own following
        // paused.
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let mut under_way = false;
        for _ in 0..20 {
            paint_in(transcript, QUICK_ASK_VIEWPORT, cx);
            cx.run_until_parked();
            paint_in(transcript, QUICK_ASK_VIEWPORT, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            under_way =
                transcript.read_with(cx, |t, _| t.chase.is_some()) && !list.is_following_tail();
            if under_way {
                break;
            }
        }
        assert!(under_way, "the eased follow is not under way");
        complete_turn(store, daemon, question, lines, cx);
    }

    /// Ends the turn of the answer `a1`: its stored copy, of `lines`
    /// paragraphs, comes with its suggestions. Nothing is drawn.
    fn complete_turn(
        store: &Entity<ChatStore>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        let done = answer("a1", lines, SUGGESTIONS);
        complete_turn_with(store, daemon, question, done, cx);
    }

    /// Ends the turn of the answer `a1` with its stored copy `done`.
    fn complete_turn_with(
        store: &Entity<ChatStore>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        done: ChatMessageDto,
        cx: &mut VisualTestContext,
    ) {
        let text = done.content.clone();
        daemon.returns::<methods::ChatsGet>(chat_result(vec![question.clone(), done]));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text,
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
    }

    /// A short answer done while the view still eases after it shows from
    /// its first line, as one done at rest does, not where the easing
    /// stopped.
    #[gpui_kit::test]
    fn a_short_answer_done_mid_follow_shows_from_its_start(cx: &mut TestAppContext) {
        // A question of four paragraphs: the streaming answer outgrows the
        // view, so the easing is truly under way when the turn ends.
        let question = message(
            "u1",
            "user",
            "First part of the question.\n\nSecond part.\n\nThird part.\n\nFourth part.",
        );
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        finish_mid_follow(&store, &transcript, &daemon, &question, 2, cx);
        quick_ask_frames(&transcript, cx);
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end - start > QUICK_ASK_VIEWPORT,
            "the suggestions fit after all: {}",
            end - start
        );
        assert!(
            start >= top - 0.5,
            "the answer starts at {start}, above the view's top {top}"
        );
    }

    /// A short answer in Quick Ask's area, its suggestions come: held at
    /// its start, the rest below.
    fn hold_short_answer(
        store: &Entity<ChatStore>,
        transcript: &Entity<Transcript>,
        daemon: &FakeDaemon,
        cx: &mut VisualTestContext,
    ) {
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(transcript, cx);
        suggestions_come(store, daemon, 1, cx);
        quick_ask_frames(transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            start >= top - 0.5 && end > top + QUICK_ASK_VIEWPORT,
            "not held: {start}..{end}"
        );
    }

    /// After a short answer is held at its start, what comes after it (here
    /// another device's turn) is followed to its end, as before.
    #[gpui_kit::test]
    fn a_turn_after_a_held_answer_is_followed(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), answer("a1", 1, &[])], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        hold_short_answer(&store, &transcript, &daemon, cx);

        asks_next(&store, &daemon, cx);
        cx.run_until_parked();
        // The page glides after an answer that is written.
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (_, end) = painted(&list, 3).expect("the new answer is on screen");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// After a short answer is held at its start, a regenerated answer
    /// streaming in its place is followed, as before.
    #[gpui_kit::test]
    fn a_regenerate_after_a_held_answer_is_followed(cx: &mut TestAppContext) {
        let (store, transcript, cx, daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                answer("a1", 1, &[]),
            ],
            cx,
        );
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        hold_short_answer(&store, &transcript, &daemon, cx);

        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            s.on_event(&started("a2"), cx);
        });
        cx.run_until_parked();
        for n in 1..=12 {
            let text = (1..=n)
                .map(|i| format!("Line {i} of the new answer."))
                .collect::<Vec<_>>()
                .join("\n\n");
            store.update(cx, |s, cx| {
                s.on_event(
                    &blocks_event(
                        "a2",
                        vec![MessageBlockDto {
                            markdown: Some(text),
                            ..empty_block(MessageBlockKind::Text)
                        }],
                    ),
                    cx,
                )
            });
            cx.run_until_parked();
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            start < top,
            "the new answer was not followed: {start}..{end}"
        );
        assert!(
            end <= top + QUICK_ASK_VIEWPORT,
            "its end is below the view: {end}"
        );
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// A done chat fetched again with only its title changed holds no
    /// answer: the view stays as it was and follows its end, as the window
    /// grows shorter after.
    #[gpui_kit::test]
    fn a_refetch_that_changes_no_answer_leaves_the_view_following(cx: &mut TestAppContext) {
        let messages = vec![
            message("u1", "user", "How far is the moon?"),
            answer("a1", 1, SUGGESTIONS),
        ];
        let (store, transcript, cx, daemon) = open_with(messages.clone(), cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        for _ in 0..10 {
            frame(&transcript, 16, cx);
        }
        let (before, _) = painted(&list, 0).expect("the question is on screen");

        let mut renamed = chat_result(messages);
        if let Some(chat) = renamed.chat.as_mut() {
            chat.summary.title = "Moon distance".into();
        }
        daemon.returns::<methods::ChatsGet>(renamed);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        for _ in 0..10 {
            frame(&transcript, 16, cx);
        }
        let (after, _) = painted(&list, 0).expect("the question is on screen");
        assert!((after - before).abs() < 0.5, "moved: {before} to {after}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));

        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (_, end) = painted(&list, 1).expect("the answer is on screen");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// A short answer done while nothing draws (the panel hidden, say)
    /// still shows from its first line once drawing resumes: its row starts
    /// its wait for the suggestions only when it is next drawn.
    #[gpui_kit::test]
    fn a_short_answer_done_while_nothing_draws_shows_from_its_start(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        complete_turn(&store, &daemon, &question, 1, cx);
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(1000));
        quick_ask_frames(&transcript, cx);
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end - start > QUICK_ASK_VIEWPORT,
            "the suggestions fit after all: {}",
            end - start
        );
        assert!(
            start >= top - 0.5,
            "the answer starts at {start}, above the view's top {top}"
        );
    }

    /// Another device's turn arriving in the frame after the view came to
    /// rest is followed to its end.
    #[gpui_kit::test]
    fn a_turn_right_after_the_view_rests_is_followed(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), answer("a1", 1, &[])], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        suggestions_come(&store, &daemon, 1, cx);
        let mut held = false;
        for _ in 0..30 {
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            let applied =
                transcript.read_with(cx, |t, _| matches!(t.rest, Some(rest::Rest::At { .. })));
            if applied && !list.is_following_tail() {
                held = true;
                break;
            }
        }
        assert!(held, "the view never came to rest");

        asks_next(&store, &daemon, cx);
        cx.run_until_parked();
        // The page glides after an answer that is written.
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (_, end) = painted(&list, 3).expect("the new answer is on screen");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// An answer taller than the view, done while the easing has not yet
    /// carried its start out of view, follows its end, not held at its
    /// start.
    #[gpui_kit::test]
    fn a_tall_answer_done_with_its_start_in_view_follows_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        // Its rest in one go: frames until it is laid out taller than the
        // view, the easing just starting after it.
        stream(&store, 12, cx);
        let mut span = None;
        for _ in 0..20 {
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.run_until_parked();
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            if let Some((start, end)) = painted(&list, 1)
                && end - start > QUICK_ASK_VIEWPORT
            {
                span = Some((start, end));
                break;
            }
        }
        let (start, _) = span.expect("the answer never outgrew the view");
        assert!(start >= top, "its start already left the view: {start}");
        assert!(transcript.read_with(cx, |t, _| t.chase.is_some()));
        complete_turn(&store, &daemon, &question, 12, cx);
        quick_ask_frames(&transcript, cx);
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, bottom {bottom}"
        );
    }

    /// An answer whose stored copy comes taller than the view, with no
    /// layout between its end and that copy, follows its end: whether it
    /// fits is measured, not taken from how it was last drawn.
    #[gpui_kit::test]
    fn an_answer_that_outgrows_the_view_as_it_finishes_follows_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            start >= top && end - start < QUICK_ASK_VIEWPORT,
            "not short: {start}..{end}"
        );
        complete_turn(&store, &daemon, &question, 12, cx);
        quick_ask_frames(&transcript, cx);
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, bottom {bottom}"
        );
    }

    /// A short answer that starts and finishes while nothing draws (the
    /// panel hidden before its row was ever drawn) shows from its first
    /// line once drawing resumes.
    #[gpui_kit::test]
    fn a_short_answer_never_drawn_before_it_finished_shows_from_its_start(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) = open_with(vec![question.clone()], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        store.update(cx, |s, cx| s.on_event(&started("a1"), cx));
        stream(&store, 1, cx);
        complete_turn(&store, &daemon, &question, 1, cx);
        cx.executor()
            .advance_clock(std::time::Duration::from_millis(1000));
        quick_ask_frames(&transcript, cx);
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end - start > QUICK_ASK_VIEWPORT,
            "the suggestions fit after all: {}",
            end - start
        );
        assert!(
            start >= top - 0.5,
            "the answer starts at {start}, above the view's top {top}"
        );
    }

    /// Streams one line of the answer `a1`, then ends its turn with a stored
    /// copy of `lines` paragraphs that carries on from it, with suggestions:
    /// the row releases the rest of its text at a pace after the end.
    fn finish_paced(
        store: &Entity<ChatStore>,
        transcript: &Entity<Transcript>,
        daemon: &FakeDaemon,
        question: &ChatMessageDto,
        lines: usize,
        cx: &mut VisualTestContext,
    ) {
        stream(store, 1, cx);
        quick_ask_frames(transcript, cx);
        let text = streamed_text(lines);
        let done = ChatMessageDto {
            blocks: vec![
                MessageBlockDto {
                    markdown: Some(text.clone()),
                    ..empty_block(MessageBlockKind::Text)
                },
                MessageBlockDto {
                    follow_ups: Some(SUGGESTIONS.iter().map(|s| s.to_string()).collect()),
                    ..empty_block(MessageBlockKind::FollowUps)
                },
            ],
            ..message("a1", "assistant", &text)
        };
        complete_turn_with(store, daemon, question, done, cx);
    }

    /// An answer whose paced text, still short on the first layout after
    /// its turn ends, grows taller than the view follows its end: whether
    /// it fits is decided only once all of its text is out.
    #[gpui_kit::test]
    fn a_paced_answer_that_outgrows_the_view_follows_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        finish_paced(&store, &transcript, &daemon, &question, 14, cx);
        paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(
            end - start < QUICK_ASK_VIEWPORT,
            "its text came out at once: {start}..{end}"
        );
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, bottom {bottom}"
        );
    }
    /// A short answer held at its start, drawing paused right after the
    /// hold began and resumed past its window: the view rests at the
    /// answer's start, and a turn that comes next (from another device) is
    /// still followed.
    #[gpui_kit::test]
    fn a_turn_after_a_hold_paused_past_its_window_is_followed(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let done = answer("a1", 1, SUGGESTIONS);
        complete_turn_with(&store, &daemon, &question, done.clone(), cx);
        // Drawn until the frame the hold begins in (its text is paced out
        // first), and no further.
        let mut held = false;
        for _ in 0..60 {
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.run_until_parked();
            held = transcript.read_with(cx, |t, _| matches!(t.rest, Some(rest::Rest::At { .. })));
            if held {
                break;
            }
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
        assert!(held && !list.is_following_tail(), "not held at its start");

        // Drawing pauses, then resumes.
        cx.executor()
            .advance_clock(std::time::Duration::from_secs(2));
        cx.run_until_parked();
        quick_ask_frames(&transcript, cx);
        let (start, _) = painted(&list, 1).expect("the answer is on screen");
        assert!(start >= top - 0.5, "start {start}, top {top}");

        asks_next(&store, &daemon, cx);
        cx.run_until_parked();
        quick_ask_frames(&transcript, cx);
        quick_ask_frames(&transcript, cx);
        let (_, end) = painted(&list, 3).expect("the new answer is on screen");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));
    }

    /// Under Reduce Motion nothing animates, so nothing else draws the frame
    /// that brings the view to rest (an answer done with no suggestions has
    /// nothing to fade in): it is asked for once the answer has been laid
    /// out.
    #[gpui_kit::test]
    fn under_reduce_motion_the_frame_that_rests_the_view_is_asked_for(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        cx.update(|_, cx| cx.set_reduce_motion(true));
        quick_ask_frames(&transcript, cx);
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        complete_turn_with(&store, &daemon, &question, answer("a1", 1, &[]), cx);
        cx.update(|window, cx| window.simulate_next_frame(cx));
        // The store's change draws one frame; the next has to be asked
        // for.
        paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
        let asked = cx.update(|window, cx| window.simulate_next_frame(cx));
        assert!(asked > 0, "no frame was asked for");
        paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
        assert!(
            transcript.read_with(cx, |t, _| matches!(t.rest, Some(rest::Rest::At { .. }))),
            "the view does not rest in that frame"
        );
    }

    /// An answer done while the reader is up in the chat, its row below
    /// the view and never laid out, leaves nothing asking for frames.
    #[gpui_kit::test]
    fn an_answer_done_while_reading_above_asks_for_no_frames(cx: &mut TestAppContext) {
        let earlier = [
            message("u0", "user", "What makes the tides?"),
            answer("a0", 40, &[]),
        ];
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) = open_with(
            vec![
                earlier[0].clone(),
                earlier[1].clone(),
                question.clone(),
                message("a1", "assistant", ""),
            ],
            cx,
        );
        cx.update(|_, cx| cx.set_reduce_motion(true));
        quick_ask_frames(&transcript, cx);
        stream(&store, 1, cx);
        quick_ask_frames(&transcript, cx);
        // Up at the earlier answer's start: the newest row is far below.
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        transcript.update(cx, |t, _| t.stop_following());
        list.scroll_to(gpui_kit::ListOffset {
            item_ix: 1,
            offset_in_item: px(0.),
        });
        quick_ask_frames(&transcript, cx);

        daemon.returns::<methods::ChatsGet>(chat_result(vec![
            earlier[0].clone(),
            earlier[1].clone(),
            question.clone(),
            answer("a1", 1, &[]),
        ]));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: streamed_text(1),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        quick_ask_frames(&transcript, cx);
        cx.update(|window, cx| window.simulate_next_frame(cx));
        paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
        let asked = cx.update(|window, cx| window.simulate_next_frame(cx));
        assert_eq!(asked, 0, "a frame was asked for with nothing to measure");
    }

    /// A short answer beside a longer comparison column whose text is
    /// still paced out after the turn ends: the view follows until every
    /// column's text is out, and rests at the row's end.
    #[gpui_kit::test]
    fn a_short_answer_beside_a_longer_paced_column_follows_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) = open_with(vec![question.clone()], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(conduit_protocol::TurnStarted {
                    display_names: Default::default(),
                    queued_here: false,
                    over: vec![],
                    companion_ids: vec!["a1".into(), "b1".into()],
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    model: "m".into(),
                }),
                cx,
            )
        });
        stream_answer(&store, "a1", 1, cx);
        stream_answer(&store, "b1", 1, cx);
        quick_ask_frames(&transcript, cx);

        // The stored copy: the first model's answer as it streamed, the
        // second's going on from what it streamed.
        let short = streamed_text(1);
        let long = streamed_text(14);
        let text = |md: &str| MessageBlockDto {
            markdown: Some(md.into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let mut done = ChatMessageDto {
            blocks: vec![text(&short)],
            ..message("a1", "assistant", &short)
        };
        done.comparison = vec![
            conduit_protocol::ComparisonSlotDto {
                index: 0,
                answer_ids: vec!["a1".into()],
                model: Some("m".into()),
            },
            conduit_protocol::ComparisonSlotDto {
                index: 1,
                answer_ids: vec!["b1".into()],
                model: Some("n".into()),
            },
        ];
        done.versions = vec![conduit_protocol::ChatMessageVersionDto {
            display_name: None,
            open_web_ui_links: false,
            artifacts: vec![],
            slot: Some(1),
            merged: None,
            streaming: false,
            error_code: None,
            id: "b1".into(),
            content: long.clone(),
            shown_text: None,
            timestamp_ms: 1,
            model: Some("n".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![text(&long)],
        }];
        daemon.returns::<methods::ChatsGet>(chat_result(vec![question, done]));
        store.update(cx, |s, cx| {
            for (id, md) in [("a1", &short), ("b1", &long)] {
                s.on_event(
                    &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                        chat_id: "c1".into(),
                        message_id: id.into(),
                        text: md.clone(),
                        reasoning: None,
                        usage: None,
                    }),
                    cx,
                );
            }
        });
        cx.run_until_parked();
        for _ in 0..60 {
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.run_until_parked();
            paint_in(&transcript, QUICK_ASK_VIEWPORT, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            transcript.read_with(cx, |t, cx| {
                let rests = matches!(t.rest, Some(rest::Rest::At { .. }));
                assert!(
                    !rests || t.rows[&t.keys[1]].text_out(cx),
                    "at rest while a column's text was still coming out"
                );
            });
        }
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        let (start, end) = painted(&list, 1).expect("the answer is on screen");
        assert!(end - start > QUICK_ASK_VIEWPORT, "it fits: {start}..{end}");
        assert!((end - bottom).abs() < 0.5, "end {end}, bottom {bottom}");
    }

    /// A tall answer, followed past its start while it streamed, still
    /// follows its end when it is done mid-follow (the main window's long
    /// answers).
    #[gpui_kit::test]
    fn a_tall_answer_done_mid_follow_follows_its_end(cx: &mut TestAppContext) {
        let question = message("u1", "user", "How far is the moon?");
        let (store, transcript, cx, daemon) =
            open_with(vec![question.clone(), message("a1", "assistant", "")], cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        quick_ask_frames(&transcript, cx);
        let top = f32::from(list.viewport_bounds().top());
        let bottom = top + QUICK_ASK_VIEWPORT - BOTTOM_INSET;
        stream(&store, 12, cx);
        quick_ask_frames(&transcript, cx);
        let (start, _) = painted(&list, 1).expect("the answer is on screen");
        assert!(start < top, "the answer fits: it starts at {start}");
        finish_mid_follow(&store, &transcript, &daemon, &question, 13, cx);
        quick_ask_frames(&transcript, cx);
        let end = answer_end(&transcript, &list, 1, cx);
        assert!(
            (end - bottom).abs() < 0.5,
            "the answer ends at {end}, bottom {bottom}"
        );
    }

    /// Draws frames 16 ms apart until the view has caught up with the end
    /// (the eased follow) and held still, returning where the answer's end
    /// was painted in each frame.
    fn settle(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) -> Vec<f32> {
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let mut ends: Vec<f32> = vec![];
        for _ in 0..90 {
            draw(transcript, cx);
            if let Some((_, end)) = painted(&list, 1) {
                ends.push(end);
            }
            let still = ends.len() >= 4
                && ends[ends.len() - 4..]
                    .windows(2)
                    .all(|w| (w[0] - w[1]).abs() < 0.01);
            if transcript.read_with(cx, |t, _| t.chase.is_none()) || still {
                break;
            }
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
        ends
    }

    /// Where row `ix` is painted, top and bottom, if it is on screen. The
    /// list paints its top padding above the rows, which `bounds_for_item`
    /// leaves out.
    fn painted(list: &ListState, ix: usize) -> Option<(f32, f32)> {
        let b = list.bounds_for_item(ix)?;
        Some((
            f32::from(b.top()) + TOP_INSET,
            f32::from(b.bottom()) + TOP_INSET,
        ))
    }

    #[gpui_kit::test]
    fn a_short_chat_starts_at_the_top_and_a_tall_one_follows_its_end(cx: &mut TestAppContext) {
        let (store, transcript, cx) = open(cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let (mut fitting, mut overflowing) = (0, 0);
        for lines in 1..=80 {
            stream(&store, lines, cx);
            settle(&transcript, cx);
            let top = f32::from(list.viewport_bounds().top());
            // A tall chat's end stays one inset above the bottom, clear of
            // the fade over the composer.
            let bottom = top + VIEWPORT - BOTTOM_INSET;
            let (_, end) = painted(&list, 1).expect("the answer is on screen");
            let Some((start, _)) = painted(&list, 0) else {
                // The question has scrolled away: the end stays put.
                assert!(
                    (end - bottom).abs() < 0.5,
                    "{lines}: end {end}, bottom {bottom}"
                );
                overflowing += 1;
                if overflowing > 4 {
                    break;
                }
                continue;
            };
            // Short, the rows start under the inset; tall, they move up by
            // exactly what does not fit. Both at once: no jump as the
            // answer outgrows the window.
            let rows = end - start;
            let overflow = (TOP_INSET + rows + BOTTOM_INSET - VIEWPORT).max(0.);
            assert!(
                (start - (top + TOP_INSET - overflow)).abs() < 0.5,
                "{lines} lines: rows {rows} start at {start}, overflow {overflow}"
            );
            if overflow > 0. {
                assert!(
                    (end - bottom).abs() < 0.5,
                    "{lines}: end {end}, bottom {bottom}"
                );
                overflowing += 1;
            } else {
                assert!(end < bottom, "{lines}: a short chat leaves room below");
                fitting += 1;
            }
        }
        assert!(
            fitting > 0 && overflowing > 4,
            "fitting {fitting}, overflowing {overflowing}"
        );
        assert!(
            transcript.read_with(cx, |t, _| t.follows_end()),
            "it followed the answer to its end"
        );
    }

    #[gpui_kit::test]
    fn a_growing_answer_is_followed_smoothly_never_in_a_jump(cx: &mut TestAppContext) {
        let (store, transcript, cx) = open(cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stream(&store, 40, cx);
        settle(&transcript, cx);
        // The end, one inset above the bottom (clear of the composer fade).
        let bottom = f32::from(list.viewport_bounds().top()) + VIEWPORT - BOTTOM_INSET;
        let (top_before, before) = painted(&list, 1).unwrap();
        assert!((before - bottom).abs() < 0.5, "settled at the end");

        // Six more lines at once (about 140 pt).
        stream(&store, 46, cx);
        draw(&transcript, cx);
        // The frame the text lands in, nothing on screen moves: the new
        // lines are below the fold.
        let (top, _) = painted(&list, 1).unwrap();
        assert!(
            (top - top_before).abs() < 0.5,
            "the answer moved {}",
            top - top_before
        );
        // Then the new lines are released over the next frames (a steady
        // pace) and the view eases after them: the answer only ever moves
        // up, in steps far smaller than what it grew, and lands on the end.
        let mut tops = vec![top];
        let mut frames = 0;
        for _ in 0..60 {
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            draw(&transcript, cx);
            frames += 1;
            tops.push(painted(&list, 1).unwrap().0);
            let (_, end) = painted(&list, 1).unwrap();
            if (end - bottom).abs() < 0.5
                && transcript.read_with(cx, |t, _| t.chase.is_none() || t.list.is_following_tail())
                && frames > 8
            {
                break;
            }
        }
        let grown = height(&list, 1) - (before - top_before);
        assert!(grown > 100., "it grew {grown}");
        let steps: Vec<f32> = tops.windows(2).map(|w| w[0] - w[1]).collect();
        assert!(steps.iter().all(|d| *d >= -0.01), "never back: {steps:?}");
        let largest = steps.iter().copied().fold(0., f32::max);
        assert!(largest < grown * 0.3, "largest step {largest} of {grown}");
        let near = tops
            .iter()
            .position(|t| (t - (top_before - grown)).abs() < 2.)
            .unwrap_or(usize::MAX);
        assert!(
            (6..=30).contains(&near),
            "released and eased over ~100-500 ms: {near} frames, {tops:?}"
        );
        let (_, end) = painted(&list, 1).unwrap();
        assert!((end - bottom).abs() < 0.5, "at the end: {end} vs {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.follows_end()));

        // The answer finishes: the list follows on its own again.
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(conduit_protocol::TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: String::new(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        for _ in 0..6 {
            draw(&transcript, cx);
            cx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
        }
        assert!(transcript.read_with(cx, |t, _| t.chase.is_none()));
        assert!(list.is_following_tail(), "and following again");
    }

    /// The text states of answer `key`'s chunks, in order.
    fn chunk_states(
        transcript: &Entity<Transcript>,
        key: &str,
        cx: &mut VisualTestContext,
    ) -> Vec<Entity<gpui_kit::component::text::TextViewState>> {
        transcript.read_with(cx, |t, cx| {
            let Some(RowView::Assistant(view)) = t.rows.get(key) else {
                panic!("{key} is drawn");
            };
            let row = view.read(cx);
            (0..)
                .map_while(|k| row.texts.get(&format!("text0.{k}")).map(|(_, s)| s.clone()))
                .collect()
        })
    }

    #[gpui_kit::test]
    fn a_long_answer_lays_out_only_near_the_view_and_nothing_moves(cx: &mut TestAppContext) {
        let (_, transcript, cx, _daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                answer("a1", 600, &[]),
            ],
            cx,
        );
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        draw(&transcript, cx);
        let states = chunk_states(&transcript, "a1", cx);
        assert!(states.len() > 10, "{} chunks", states.len());
        let bounds = |cx: &mut VisualTestContext| -> Vec<Bounds<Pixels>> {
            cx.update(|_, cx| states.iter().map(|s| s.read(cx).bounds()).collect())
        };
        // The first frame lays out every chunk (none was measured yet):
        // where each sits in the answer, and the answer's height.
        let row = list.bounds_for_item(1).expect("the answer is on screen");
        let first = bounds(cx);
        let offsets: Vec<f32> = first
            .iter()
            .map(|b| f32::from(b.top() - row.top()))
            .collect();
        let heights: Vec<f32> = first.iter().map(|b| f32::from(b.size.height)).collect();
        let row_height = f32::from(row.size.height);
        assert!(row_height > VIEWPORT * 10., "a long answer: {row_height}");

        // Up through the answer a step at a time, then a jump past what is
        // laid out, then back down to its end.
        let mut moves: Vec<Option<f32>> = vec![Some(-90.); 60];
        moves.push(None);
        moves.extend(vec![Some(170.); 30]);
        let mut held = 0;
        for (frame_ix, step) in moves.into_iter().enumerate() {
            match step {
                Some(dy) => {
                    transcript.update(cx, |t, cx| t.scroll_by(px(dy), cx));
                    draw(&transcript, cx);
                }
                // The jump is checked on its first frame: a chunk it brings
                // into view is laid out in that frame, not the next.
                None => {
                    transcript.update(cx, |t, _| t.stop_following());
                    list.scroll_to(ListOffset {
                        item_ix: 1,
                        offset_in_item: px(row_height * 0.3),
                    });
                    paint_once(&transcript, cx);
                }
            }
            let row = list.bounds_for_item(1).expect("the answer is on screen");
            assert!(
                (f32::from(row.size.height) - row_height).abs() < 0.01,
                "{frame_ix}: the answer's height changed"
            );
            let view = list.viewport_bounds();
            let now = bounds(cx);
            // Layout snaps edges to device pixels (half toward zero).
            let scale = cx.update(|window, _| window.scale_factor());
            let snap = |y: f32| {
                let d = y * scale;
                (if d.fract().abs() == 0.5 {
                    d.trunc()
                } else {
                    d.round()
                }) / scale
            };
            for k in 0..states.len() {
                let top = snap(f32::from(row.top()) + offsets[k]);
                let on_screen =
                    top < f32::from(view.bottom()) && top + heights[k] > f32::from(view.top());
                let at = f32::from(now[k].top());
                if on_screen {
                    // Laid out this frame, exactly where the full layout put it.
                    assert!(
                        (at - top).abs() < 0.01,
                        "{frame_ix}: chunk {k} at {at}, not {top}"
                    );
                    assert!((f32::from(now[k].size.height) - heights[k]).abs() < 0.01);
                } else if (at - top).abs() > 0.01 {
                    held += 1;
                }
            }
        }
        assert!(held > 100, "chunks far from the view were held: {held}");
    }

    #[gpui_kit::test]
    fn a_selection_keeps_its_answer_laid_out_after_the_drag(cx: &mut TestAppContext) {
        let (_, transcript, cx, _daemon) = open_with(
            vec![
                message("u1", "user", "How far is the moon?"),
                answer("a1", 600, &[]),
            ],
            cx,
        );
        draw(&transcript, cx);
        draw(&transcript, cx);
        let states = chunk_states(&transcript, "a1", cx);
        let first = |cx: &mut VisualTestContext| cx.update(|_, cx| states[0].read(cx).bounds());
        // At the answer's end the first chunk is far above: held, so the
        // scroll does not move it.
        let before = first(cx);
        transcript.update(cx, |t, cx| t.scroll_by(px(-90.), cx));
        draw(&transcript, cx);
        assert_eq!(first(cx), before, "held while nothing is selected");

        // A selection made (the drag is over): laid out wherever it is.
        cx.update(|_, cx| states[0].update(cx, |s, cx| s.select_all(cx)));
        draw(&transcript, cx);
        let at = first(cx);
        transcript.update(cx, |t, cx| t.scroll_by(px(-90.), cx));
        draw(&transcript, cx);
        let moved = f32::from(first(cx).top() - at.top()).abs();
        assert!(
            (moved - 90.).abs() < 0.5,
            "laid out, so it follows: {moved}"
        );
        let copied = transcript.read_with(cx, |t, cx| t.selected_reply_text(cx));
        assert!(
            copied.is_some_and(|text| text.contains("Line 1 of answer a1.")),
            "the selection is kept"
        );
    }

    #[gpui_kit::test]
    fn another_text_in_a_chunk_is_measured_again_before_it_is_held(cx: &mut TestAppContext) {
        let first = answer("a1", 600, &[]);
        let text = first.blocks[0].markdown.clone().unwrap_or_default();
        // The same chunk as one paragraph: the same bytes (so the same
        // chunks after it), a much shorter height.
        let chunk = crate::views::chat::markdown::stable_chunks(&text)[0]
            .trim_end()
            .len();
        let other_text = format!("{}{}", text[..chunk].replace("\n\n", "  "), &text[chunk..]);
        assert_eq!(
            crate::views::chat::markdown::stable_chunks(&other_text)[0]
                .trim_end()
                .len(),
            chunk
        );
        let mut other = first.clone();
        other.blocks[0].markdown = Some(other_text.clone());
        other.content = other_text;
        let (store, transcript, cx, daemon) = open_with(
            vec![message("u1", "user", "How far is the moon?"), first],
            cx,
        );
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        draw(&transcript, cx);
        draw(&transcript, cx);
        let height = |cx: &mut VisualTestContext| {
            draw(&transcript, cx);
            f32::from(
                list.bounds_for_item(1)
                    .expect("the answer is on screen")
                    .size
                    .height,
            )
        };
        let before = height(cx);
        daemon.returns::<methods::ChatsGet>(chat_result(vec![
            message("u1", "user", "How far is the moon?"),
            other,
        ]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        height(cx);
        let after = height(cx);
        assert!(
            after < before - 200.,
            "the first chunk's new height counts: {before} -> {after}"
        );
    }

    #[gpui_kit::test]
    fn under_reduce_motion_the_end_is_followed_at_once(cx: &mut TestAppContext) {
        let (store, transcript, cx) = open(cx);
        cx.update(|_, cx| cx.set_reduce_motion(true));
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        stream(&store, 40, cx);
        draw(&transcript, cx);
        stream(&store, 46, cx);
        draw(&transcript, cx);
        let bottom = f32::from(list.viewport_bounds().top()) + VIEWPORT - BOTTOM_INSET;
        let (_, end) = painted(&list, 1).unwrap();
        assert!((end - bottom).abs() < 0.5, "{end} vs {bottom}");
        assert!(transcript.read_with(cx, |t, _| t.chase.is_none()));
    }
}

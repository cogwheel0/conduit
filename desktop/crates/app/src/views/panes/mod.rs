//! The main pane for the sidebar's other areas: what an item opens when it
//! is not a chat.
//!
//! [`AreaPane`] draws the toolbar every pane shares (the item's title, and
//! the sidebar's toggle while the sidebar is hidden) and hands the body to
//! the item's area, one module each, so an area's changes stay in its own
//! module:
//!
//! * notes ([`crate::views::notes`]), [`channels`], [`workspace`],
//!   [`terminal`], [`calendar`] and [`automations`], [`hermes`].
//!
//! An item no module draws shows a neutral page: the item's glyph, its
//! title and the area it is in.

pub mod automations;
pub mod calendar;
pub mod capabilities;
pub mod channels;
pub mod hermes;
pub mod hermes_jobs;
pub mod terminal;
pub mod workspace;

use std::collections::HashMap;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::heading;
use conduit_components::views::primitives::{GlassButton, TitleBlock};
use conduit_components::views::shell::{MainHeader, header, toolbar_capsule};
use conduit_components::window::{TOOLBAR_HEIGHT, leading_room, trailing_room};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, Entity, FontWeight, Role, SharedString, Subscription,
    Window, div, px,
};

use crate::actions::ToggleSidebar;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::layout::LayoutStore;
use crate::stores::navigation::AreaItem;
use crate::stores::session::CapabilitiesRead;
use crate::views::main_window::SidebarReveal;
use crate::views::notes::area::NotesArea;
use crate::views::sidebar::{area_label, item_icon, item_title};

/// The pane the main window shows for an area item.
pub struct AreaPane {
    stores: Stores,
    layout: Entity<LayoutStore>,
    /// The workspace's pane, once a section was shown.
    pub workspace: Option<Entity<crate::views::workspace::WorkspacePane>>,
    /// The open channel's pane, while a channel is shown.
    pub channel: Option<Entity<crate::views::channels::ChannelPane>>,
    /// What is written in the channels not shown.
    pub channel_words: crate::views::channels::words::KeptWords,
    /// The Notes section's list and note panes.
    pub notes: Entity<NotesArea>,
    /// The calendar's pane, once it was shown.
    pub calendar: Option<Entity<crate::views::calendar::CalendarPane>>,
    /// The Artifacts page, once it was shown.
    pub artifacts: Option<Entity<crate::views::artifacts::ArtifactsPane>>,
    /// Scheduled tasks' pane, once it was shown.
    pub tasks: Option<Entity<crate::views::tasks::TasksPane>>,
    /// The item the pane showed last, so an area that comes back is read
    /// again (as the phone's page is when it reopens).
    last_item: Option<AreaItem>,
    /// Each terminal server's pane, once opened: its shell and folder live
    /// on while another item shows, as mobile's terminal tab keeps alive.
    /// Dropped (and their handles let go) as soon as the account changes.
    terminals: HashMap<String, Entity<crate::views::terminal::pane::TerminalPane>>,
    /// The account the terminal panes belong to.
    terminals_account: Option<String>,
    /// The account session [`Self::terminals_account`] was last known in: it
    /// outlasts a reconnect to the same daemon, not another daemon.
    terminals_session: InSession,
    /// The Group Chat shown, while one is (its timeline and composer).
    pub room: Option<Entity<crate::views::hermes_room::HermesRoomPane>>,
    /// Hermes's Capabilities page, kept while it shows (its tab, search
    /// and chosen entries).
    pub capabilities: Option<Entity<capabilities::CapabilitiesPane>>,
    _subscriptions: Vec<Subscription>,
}

impl AreaPane {
    pub fn new(
        stores: Stores,
        layout: Entity<LayoutStore>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let notes = {
            let stores = stores.clone();
            cx.new(|cx| NotesArea::new(stores, window, cx))
        };
        let subscriptions = vec![
            // Capabilities starts afresh once left, for a chat as for
            // another page.
            cx.observe(&stores.navigation, |this, navigation, cx| {
                let shown =
                    crate::stores::navigation::Selection::Area(AreaItem::HermesCapabilities);
                if *navigation.read(cx).selection() != shown {
                    this.capabilities = None;
                }
            }),
            // Hidden Chats reads its list each time it opens; Scheduled
            // Agents is polled while it shows.
            cx.subscribe(&stores.navigation, |this, _, event, cx| {
                let crate::stores::navigation::NavigationEvent::Changed(selection) = event;
                if *selection == crate::stores::navigation::Selection::Area(AreaItem::HermesHidden)
                {
                    this.stores
                        .areas
                        .update(cx, |a, cx| a.refresh_hermes_hidden(cx));
                }
                let jobs =
                    *selection == crate::stores::navigation::Selection::Area(AreaItem::HermesJobs);
                this.stores
                    .hermes_admin
                    .update(cx, |a, cx| a.watch_jobs(jobs, cx));
            }),
            cx.observe(&stores.hermes_admin, |_, _, cx| cx.notify()),
            cx.observe(&stores.navigation, |this: &mut Self, nav, cx| {
                // A channel left (for a chat, say, which this pane does not
                // draw) closes at once: it is no longer in front.
                channels::on_navigation(this, cx);
                // A chat in between: an area that comes back is new again.
                if nav.read(cx).selected_item().is_none() {
                    this.last_item = None;
                }
                cx.notify()
            }),
            cx.observe(&stores.areas, |_, _, cx| cx.notify()),
            // Another account (or none): the last one's terminals go now,
            // not when the next terminal opens.
            cx.observe(&stores.accounts, |this: &mut Self, _, cx| {
                channels::follow_accounts(this, cx);
                this.follow_account(cx)
            }),
            cx.observe(&stores.hermes_rooms, |_, _, cx| cx.notify()),
            cx.observe(&layout, |_, _, cx| cx.notify()),
            cx.observe(&notes, |_, _, cx| cx.notify()),
        ];
        let this = cx.weak_entity();
        stores.accounts.update(cx, |accounts, _| {
            accounts.before_change(move |cx| match this.upgrade() {
                Some(pane) => channels::keep_before_leaving(&pane, cx),
                None => vec![],
            });
        });
        channels::asks_about_words(&stores, window, cx);
        let terminals_account = stores.accounts.read(cx).active().map(|a| a.id.clone());
        let terminals_session = InSession::now(&stores.accounts, cx);
        Self {
            stores,
            layout,
            workspace: None,
            channel: None,
            channel_words: Default::default(),
            notes,
            calendar: None,
            tasks: None,
            artifacts: None,
            last_item: None,
            terminals: HashMap::new(),
            terminals_account,
            terminals_session,
            room: None,
            capabilities: None,
            _subscriptions: subscriptions,
        }
    }

    /// The pane of terminal server `id`, made on first use.
    pub fn terminal(
        &mut self,
        id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<crate::views::terminal::pane::TerminalPane> {
        self.follow_account(cx);
        if let Some(pane) = self.terminals.get(id) {
            return pane.clone();
        }
        let stores = self.stores.clone();
        let server = id.to_string();
        let pane = cx
            .new(|cx| crate::views::terminal::pane::TerminalPane::new(stores, server, window, cx));
        self._subscriptions
            .push(cx.observe(&pane, |_, _, cx| cx.notify()));
        self.terminals.insert(id.to_string(), pane.clone());
        pane
    }

    /// When the account in use is another than the terminals', lets every
    /// terminal pane's handle go and closes the Computer viewer and the port
    /// previews: all of them hold the last account's terminal. While the
    /// account isn't known, as after a reconnect, they stay as long as the
    /// daemon is the one that has them: the shell's commands go on meanwhile.
    fn follow_account(&mut self, cx: &mut Context<Self>) {
        let accounts = self.stores.accounts.read(cx);
        if accounts.list.is_none() && self.terminals_session.lasts(cx) {
            return;
        }
        let account = accounts.active().map(|a| a.id.clone());
        self.terminals_session = InSession::now(&self.stores.accounts, cx);
        if account == self.terminals_account {
            return;
        }
        // Panes opened while no account was known are of none yet.
        let had = std::mem::replace(&mut self.terminals_account, account).is_some();
        if had {
            for (_, pane) in self.terminals.drain() {
                pane.update(cx, |p, cx| p.release(cx));
            }
            crate::views::terminal::close_account_windows(cx);
        }
        cx.notify();
    }

    /// The pane of the terminal server shown now, if any.
    pub fn shown_terminal(
        &self,
        cx: &App,
    ) -> Option<Entity<crate::views::terminal::pane::TerminalPane>> {
        match self.item(cx)? {
            AreaItem::Terminal(id) => self.terminals.get(&id).cloned(),
            _ => None,
        }
    }

    /// How far above the page's bottom a terminal's console ends, when the
    /// page is one: the shown server's, or the one Terminal's page opens in
    /// this frame ([`Self::settled_item`]). Its files are not.
    pub fn console_bottom(&self, cx: &App) -> Option<f32> {
        use crate::views::{sidebar_model::TerminalRow, terminal::pane::Mode};
        let id = match self.item(cx) {
            Some(AreaItem::Terminal(id)) => id,
            Some(AreaItem::TerminalServers) => {
                match crate::views::sidebar::terminal_state(&self.stores, cx) {
                    TerminalRow::Opens(id) => id,
                    _ => return None,
                }
            }
            _ => return None,
        };
        let Some(pane) = self.terminals.get(&id).map(|p| p.read(cx)) else {
            return Some(0.);
        };
        (pane.mode() == Mode::Console).then(|| pane.ports_height())
    }

    /// How far above the lower edge of the page shown a banner may lie, over none of its
    /// controls. None where an editor's Save is there: the banner stands on that
    /// ([`crate::views::status::with_notice`]).
    pub fn free_end(&self, cx: &App) -> Option<f32> {
        match self.item(cx)? {
            AreaItem::Workspace(_) => {
                let editing = (self.workspace.as_ref()).is_some_and(|w| w.read(cx).is_editing());
                (!editing).then_some(0.)
            }
            AreaItem::Note(_) => {
                let note = self.notes.read(cx).note_pane();
                Some(note.map_or(crate::views::notes::pane::FOOTER, |note| {
                    note.read(cx).free_end()
                }))
            }
            _ => Some(0.),
        }
    }

    /// The item shown, if the main window shows one.
    pub fn item(&self, cx: &App) -> Option<AreaItem> {
        self.stores.navigation.read(cx).selected_item().cloned()
    }

    /// The shown item's title, as its pane and toolbar say it.
    pub fn title(&self, cx: &App) -> Option<String> {
        let item = self.item(cx)?;
        Some(
            channels::shown_title(self, &item, cx)
                .unwrap_or_else(|| title_of(&item, &self.stores, cx)),
        )
    }
}

impl AreaPane {
    /// What the pane shows for `item` now, the selection following (not a
    /// step of history) so the pane, its switcher and the sidebar agree:
    /// * a workspace section the account may no longer manage (Back to it
    ///   after its permission went) shows as the Workspace row would open
    ///   it;
    /// * the workspace waiting for its sections shows the section once they
    ///   are known;
    /// * Terminal's page with nothing to open shows the server once one can.
    fn settled_item(&self, item: AreaItem, cx: &mut Context<Self>) -> AreaItem {
        let shown = match &item {
            AreaItem::Workspace(section) => {
                let allowed = crate::stores::areas::workspace_sections(
                    &self.stores.session.read(cx).capabilities(),
                );
                crate::views::sidebar_model::workspace_target(Some(*section), &allowed)
                    .map(AreaItem::Workspace)
            }
            AreaItem::WorkspaceSections => {
                crate::views::sidebar::workspace_shown(&self.stores, cx).map(AreaItem::Workspace)
            }
            AreaItem::TerminalServers => {
                match crate::views::sidebar::terminal_state(&self.stores, cx) {
                    crate::views::sidebar_model::TerminalRow::Opens(id) => {
                        Some(AreaItem::Terminal(id))
                    }
                    _ => None,
                }
            }
            _ => None,
        };
        match shown {
            Some(shown) if shown != item => {
                let navigation = self.stores.navigation.clone();
                let from = item.clone();
                let to = shown.clone();
                cx.defer(move |cx| navigation.update(cx, |n, cx| n.replace_item(&from, to, cx)));
                shown
            }
            _ => item,
        }
    }
}

/// A destination's page while it has nothing to show, in its old sidebar
/// section's words: being read, could not be read (Try Again), or nothing
/// to open.
pub fn state_page(
    id: &'static str,
    text: String,
    retry: Option<conduit_components::views::kit::ClickHandler>,
    t: &ConduitTheme,
    l: &L10n,
) -> AnyElement {
    let r = t.roles;
    div()
        .id("area-pane-body")
        .flex_1()
        .min_h_0()
        .flex()
        .flex_col()
        .items_center()
        .justify_center()
        .gap(px(10.))
        .px(px(32.))
        .pb(px(TOOLBAR_HEIGHT))
        .child(
            div()
                .id(id)
                .role(Role::Status)
                .aria_label(SharedString::from(text.clone()))
                .max_w(px(480.))
                .text_center()
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .child(SharedString::from(text)),
        )
        .when_some(retry, |d, retry| {
            d.child(
                conduit_components::views::kit::Button::new(
                    ElementId::Name(format!("{id}-retry").into()),
                    l.desktop_try_again(),
                )
                .on_click(retry),
            )
        })
        .into_any_element()
}

/// `text`'s width at `size` and `weight` in this window's font: a control's
/// known size, for deciding what a narrow header folds.
pub fn text_width(text: &str, size: f32, weight: FontWeight, window: &Window) -> f32 {
    let mut font = window.text_style().font();
    font.weight = weight;
    let run = gpui_kit::TextRun {
        len: text.len(),
        font,
        color: gpui_kit::black(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    f32::from(
        window
            .text_system()
            .shape_line(text.to_string().into(), px(size), &[run], None)
            .width,
    )
}

/// A page's title block without a picker: its title over where it is
/// (one line when `subtitle` is empty), read as the page's heading.
fn page_title(title: &str, subtitle: &str) -> AnyElement {
    TitleBlock::new(
        "area-pane-title",
        SharedString::from(title.to_string()),
        SharedString::from(subtitle.to_string()),
    )
    .pickable(false)
    .label(SharedString::from(title.to_string()))
    .into_any_element()
}

/// `item`'s title, from the account's lists ("Untitled" until listed).
pub fn title_of(item: &AreaItem, stores: &Stores, cx: &App) -> String {
    let areas = stores.areas.read(cx);
    let listed = match item {
        AreaItem::Note(id) => areas.note(id).map(|n| n.title.clone()),
        AreaItem::Channel(id) => areas
            .channel(id)
            .map(|c| crate::views::channels::display_title(c, cx.l10n())),
        AreaItem::HermesSession(id) => areas.hermes_session(id).map(|s| s.title.clone()),
        AreaItem::HermesHidden | AreaItem::HermesJobs | AreaItem::HermesCapabilities => None,
        AreaItem::HermesBot(name) => stores
            .hermes_rooms
            .read(cx)
            .bot(name)
            .map(|b| b.title.clone()),
        AreaItem::HermesRoom(id) => stores
            .hermes_rooms
            .read(cx)
            .room(id)
            .map(|r| r.name.clone()),
        AreaItem::Terminal(id) => areas
            .terminal(id)
            .map(|t| t.name.clone())
            .filter(|n| !n.trim().is_empty())
            .or_else(|| Some(id.clone())),
        AreaItem::AllNotes
        | AreaItem::Artifacts
        | AreaItem::Workspace(_)
        | AreaItem::WorkspaceSections
        | AreaItem::TerminalServers
        | AreaItem::Calendar
        | AreaItem::Automations => None,
    };
    item_title(item, listed.as_deref(), cx.l10n())
}

/// The page an area shows until its own pane lands: the item's glyph, its
/// title as the page's heading, and the area it is in.
pub fn placeholder(item: &AreaItem, title: &str, t: &ConduitTheme, l: &L10n) -> AnyElement {
    let r = t.roles;
    let area = area_label(item.area(), l);
    div()
        .id("area-pane-body")
        .role(Role::Group)
        .aria_label(SharedString::from(format!("{title}, {area}")))
        .flex_1()
        .min_h_0()
        .flex()
        .flex_col()
        .items_center()
        .justify_center()
        .gap(px(8.))
        .px(px(32.))
        .pb(px(TOOLBAR_HEIGHT))
        .child(icon(item_icon(item), 32., r.text_faint))
        .child(
            heading(
                "area-pane-title",
                SharedString::from(title.to_string()),
                1,
                22.,
                FontWeight::SEMIBOLD,
                r.text,
            )
            .max_w(px(480.))
            .text_center(),
        )
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .child(SharedString::from(area)),
        )
        .into_any_element()
}

impl Render for AreaPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let r = t.roles;
        let Some(item) = self.item(cx) else {
            channels::sync(self, None, window, cx);
            self.last_item = None;
            self.room = None;
            return div().size_full().bg(r.content).into_any_element();
        };
        let item = self.settled_item(item, cx);
        let returning = self.last_item.as_ref() == Some(&item);
        self.last_item = Some(item.clone());
        channels::sync(self, Some(&item), window, cx);
        // A Group Chat keeps its pane (its composer, its scroll) while it
        // stays shown.
        match &item {
            AreaItem::HermesRoom(id) => {
                // A pane holds one account's words for one gateway's room:
                // another key (an account or gateway change) gets its own.
                let key = self.stores.hermes_rooms.read(cx).room_key(id);
                if self.room.as_ref().is_none_or(|p| p.read(cx).key != key) {
                    let (stores, id) = (self.stores.clone(), id.clone());
                    self.room = Some(cx.new(|cx| {
                        crate::views::hermes_room::HermesRoomPane::new(stores, id, window, cx)
                    }));
                }
            }
            _ => self.room = None,
        }
        match &item {
            AreaItem::HermesCapabilities => {
                if self.capabilities.is_none() {
                    let stores = self.stores.clone();
                    self.capabilities =
                        Some(cx.new(|cx| capabilities::CapabilitiesPane::new(stores, window, cx)));
                }
            }
            _ => self.capabilities = None,
        }
        let title = channels::shown_title(self, &item, cx)
            .unwrap_or_else(|| title_of(&item, &self.stores, cx));
        // Notes in two columns: the header is the list column's ("Notes",
        // how many, from where) with New Note and the note's More.
        let notes_beside = matches!(item, AreaItem::AllNotes | AreaItem::Note(_))
            && crate::views::notes::columns::shown(
                crate::views::main_window::PaneWidth::of(window, cx),
                matches!(item, AreaItem::Note(_)),
            ) == crate::views::notes::columns::Shown::Both;
        let terminal = match &item {
            AreaItem::Terminal(id) => Some(self.terminal(id, window, cx)),
            _ => None,
        };
        // The shown item's own buttons, at the toolbar's trailing edge: a
        // note's or a channel's; a room's follow. A
        // terminal's sit beside its leading title instead (below).
        let trailing = match &item {
            AreaItem::Note(_) | AreaItem::AllNotes if notes_beside => None,
            AreaItem::Note(_) => self
                .notes
                .read(cx)
                .note_pane()
                .cloned()
                .and_then(|p| p.update(cx, |p, cx| p.toolbar(&t, cx)))
                .map(|trailing| {
                    toolbar_capsule(&t)
                        .p(px(2.))
                        .relative()
                        .child(trailing)
                        .into_any_element()
                }),
            _ => channels::toolbar_items(self, cx),
        };
        let body = match &item {
            AreaItem::AllNotes | AreaItem::Note(_) => self.notes.clone().into_any_element(),
            AreaItem::Artifacts => match &self.artifacts {
                Some(page) => {
                    if !returning {
                        page.update(cx, |p, cx| p.show(cx));
                    }
                    page.clone().into_any_element()
                }
                None => {
                    let stores = self.stores.clone();
                    let page = cx
                        .new(|cx| crate::views::artifacts::ArtifactsPane::new(stores, window, cx));
                    self.artifacts = Some(page.clone());
                    page.into_any_element()
                }
            },
            AreaItem::Channel(id) => channels::pane(self, id, &title, &t, &l),
            // Shown in the chat pane; here only while the main window
            // switches over.
            AreaItem::HermesSession(_) => placeholder(&item, &title, &t, &l),
            AreaItem::HermesHidden => hermes::hidden_pane(&self.stores, &t, &l, cx),
            AreaItem::HermesRoom(_) => match &self.room {
                Some(room) => room.clone().into_any_element(),
                None => placeholder(&item, &title, &t, &l),
            },
            // A bot opens its Bot Chat in the chat pane.
            AreaItem::HermesBot(_) => placeholder(&item, &title, &t, &l),
            AreaItem::HermesJobs => hermes_jobs::pane(&self.stores, cx),
            AreaItem::HermesCapabilities => match &self.capabilities {
                Some(page) => page.clone().into_any_element(),
                None => placeholder(&item, &title, &t, &l),
            },
            AreaItem::Workspace(section) => {
                workspace::pane(&mut self.workspace, &self.stores, *section, window, cx)
                    .into_any_element()
            }
            AreaItem::Terminal(_) => match &terminal {
                Some(pane) => terminal::pane(pane),
                None => placeholder(&item, &title, &t, &l),
            },
            // Waiting for the sections the account may manage; or there
            // are none after all (the row has gone too).
            // Says it is loading only while the read is out: a failed read
            // says so, and Try Again asks again.
            AreaItem::WorkspaceSections => {
                let session = self.stores.session.read(cx);
                if !session.capabilities().workspace {
                    state_page("workspace-none", l.workspace_denied(), None, &t, &l)
                } else if session.capabilities_read() == CapabilitiesRead::Failed {
                    let session = self.stores.session.downgrade();
                    state_page(
                        "workspace-failed",
                        l.desktop_action_failed(),
                        Some(Rc::new(move |_, _, cx| {
                            let _ = session.update(cx, |s, cx| s.refresh_capabilities(cx));
                        })),
                        &t,
                        &l,
                    )
                } else {
                    state_page("workspace-loading", l.loading_short(), None, &t, &l)
                }
            }
            AreaItem::TerminalServers => terminal::servers_state(&self.stores, &t, &l, cx),
            AreaItem::Calendar => {
                calendar::pane(&mut self.calendar, returning, &self.stores, window, cx)
                    .into_any_element()
            }
            AreaItem::Automations => {
                automations::pane(&mut self.tasks, returning, &self.stores, window, cx)
                    .into_any_element()
            }
        };
        // The redesign's header, as the chat's (SPEC "Header"): the
        // sidebar's glass toggle, the page's title block (title over where
        // it is), and the page's own controls in glass at the trailing
        // edge. In the flow: a page's body does not scroll under it.
        let sidebar_visible = self.layout.read(cx).state.sidebar_visible;
        let reveal = SidebarReveal::of(sidebar_visible, cx);
        let covered =
            (reveal < 1.).then(|| crate::views::main_window::SidebarWidth::of(cx) * reveal);
        let inset = match covered {
            Some(covered) => header::leading_inset(leading_room(cx), covered),
            None => header::EDGE,
        };
        let trailing_pad = header::EDGE + trailing_room(covered.is_none(), cx);
        let keys = conduit_components::views::focus::hints(cx);
        let room_actions = match &item {
            AreaItem::HermesRoom(id) => Some(crate::views::hermes_room::toolbar_actions(
                &self.stores,
                id,
                cx,
            ))
            .filter(|a| !a.is_empty()),
            _ => None,
        };
        // Where the page is, under its title (none where the title says
        // it already: Calendar, Scheduled Tasks).
        let area = match &item {
            // The connection whose capabilities they are.
            AreaItem::HermesCapabilities => self
                .stores
                .hermes_admin
                .read(cx)
                .active()
                .map(|c| crate::views::privacy::name(&c.name, cx).to_string())
                .unwrap_or_else(|| area_label(item.area(), &l)),
            _ => area_label(item.area(), &l),
        };
        let subtitle = if area == title { String::new() } else { area };
        let title_el: AnyElement = match &item {
            _ if notes_beside => crate::views::notes::columns::header_title(&self.stores, cx),
            // A room names itself with its bots' faces and who is at work;
            // a click opens Room Info.
            AreaItem::HermesRoom(id) => {
                crate::views::hermes_room::toolbar_title(&self.stores, id, &t, cx)
            }
            // A terminal's title picks its server: the title block opens a
            // menu of the account's terminal servers.
            AreaItem::Terminal(_) if terminal.is_some() => {
                let pane = terminal.clone().expect("matched");
                let shell = pane.read(cx).shell_title().map(str::to_string);
                let current = pane.read(cx).server_id().to_string();
                let focus = gpui_kit::Focusable::focus_handle(pane.read(cx), cx);
                TitleBlock::new(
                    "area-pane-title",
                    SharedString::from(title.clone()),
                    SharedString::from(shell.unwrap_or(subtitle.clone())),
                )
                .label(l.desktop_terminal_server_picker(&title))
                .on_click(Rc::new(move |e, window, cx| {
                    // The menu's command goes through the pane.
                    window.focus(&focus, cx);
                    crate::views::terminal::pane::server_menu(&current, e.position(), window, cx);
                }))
                .into_any_element()
            }
            // The workspace's sections, the one shown chosen (a menu when
            // they do not fit).
            AreaItem::Workspace(section) => {
                // The width the header lays out in (the window's insets,
                // the sidebar and the side pane already out), as folding
                // measures it.
                let room = header::title_room(
                    crate::views::main_window::PaneWidth::of(window, cx),
                    inset,
                    trailing_pad,
                    &t.metrics,
                );
                workspace::switcher(&self.stores, *section, room, window, cx)
                    .unwrap_or_else(|| page_title(&title, &subtitle))
            }
            // A note alone (the area too narrow for the list beside it):
            // a way back to All Notes before its name.
            AreaItem::Note(_)
                if crate::views::notes::columns::shown(
                    crate::views::main_window::PaneWidth::of(window, cx),
                    true,
                ) == crate::views::notes::columns::Shown::Note =>
            {
                let nav = self.stores.navigation.clone();
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(
                        GlassButton::new(
                            "notes-back",
                            IconName::ChevronLeft,
                            l.desktop_all_notes(),
                        )
                        .on_click(Rc::new(move |_, _, cx| {
                            nav.update(cx, |n, cx| n.open_item(AreaItem::AllNotes, cx))
                        })),
                    )
                    .child(page_title(&title, &subtitle))
                    .into_any_element()
            }
            // The item's name, as VoiceOver's headings list finds it (a
            // note's own title is a field).
            _ => page_title(&title, &subtitle),
        };
        let mut toolbar = MainHeader::new("area-pane-toolbar", SharedString::from(title.clone()))
            .leading(
                GlassButton::new(
                    "show-sidebar",
                    IconName::PanelLeft,
                    if sidebar_visible {
                        l.desktop_menu_hide_sidebar()
                    } else {
                        l.desktop_menu_show_sidebar()
                    },
                )
                .shortcut(keys.toggle_sidebar.clone())
                .on_click(Rc::new(|_, window, cx| {
                    window.dispatch_action(Box::new(ToggleSidebar), cx)
                })),
            )
            .title(title_el);
        if let Some(covered) = covered {
            toolbar = toolbar.sidebar_cover(covered);
        }
        // The page's own controls: a note's or a channel's (each in its
        // glass capsule), a room's, a terminal's. Narrow, a note's or a
        // terminal's fold whole into More once the title is at its least,
        // decided from this frame's width alone (their known sizes); a
        // channel's two and a room's two always fit.
        let note_pane = match &item {
            AreaItem::Note(_) if !notes_beside => self.notes.read(cx).note_pane().cloned(),
            _ => None,
        };
        let group_width = match (&note_pane, terminal.as_ref()) {
            (Some(note), _) => note.read(cx).toolbar_width(window, cx),
            (None, Some(pane)) => {
                crate::views::terminal::pane::TerminalPane::toolbar_width(pane, window, cx)
            }
            _ => 0.,
        };
        let folds = group_width > 0.
            && header::fold_count(
                crate::views::main_window::PaneWidth::of(window, cx),
                inset,
                header::end_room(covered.is_none(), cx),
                &t.metrics,
                0.,
                &[group_width],
                t.metrics.glass_button,
            ) > 0;
        if folds {
            let (note, term) = (note_pane.clone(), terminal.clone());
            toolbar = toolbar.trailing(
                GlassButton::new("header-more", IconName::Ellipsis, l.more()).on_click(Rc::new(
                    move |e, window, cx| {
                        let menu = match (&note, &term) {
                            (Some(note), _) => note.read(cx).toolbar_menu(cx),
                            (None, Some(pane)) => {
                                // Its commands go through the pane, as its
                                // server menu's do.
                                let focus = gpui_kit::Focusable::focus_handle(pane.read(cx), cx);
                                window.focus(&focus, cx);
                                Some(crate::views::terminal::pane::TerminalPane::toolbar_menu(
                                    pane, cx,
                                ))
                            }
                            _ => None,
                        };
                        if let Some(menu) = menu {
                            menu.show(e.position(), window, cx);
                        }
                    },
                )),
            );
        } else if let Some(pane) = terminal.as_ref() {
            toolbar = toolbar.trailing(crate::views::terminal::pane::TerminalPane::toolbar(
                pane, window, cx,
            ));
        }
        if let Some(el) = trailing.filter(|_| !(folds && note_pane.is_some())) {
            toolbar = toolbar.trailing(el);
        }
        if notes_beside {
            let note = self.notes.read(cx).note_pane().cloned();
            toolbar = toolbar.trailing(crate::views::notes::columns::header_pair(note, cx));
        }
        if let Some(actions) = room_actions {
            toolbar = toolbar.trailing(
                toolbar_capsule(&t)
                    .p(px(2.))
                    .flex()
                    .gap(px(2.))
                    .children(actions),
            );
        }
        div()
            .id("area-pane")
            .on_action(cx.listener(
                |this, a: &crate::views::terminal::pane::ToolbarCommand, window, cx| {
                    if let Some(AreaItem::Terminal(id)) = this.item(cx)
                        && let Some(pane) = this.terminals.get(&id).cloned()
                    {
                        pane.update(cx, |p, cx| p.run_toolbar(a, window, cx));
                    }
                },
            ))
            .on_action(cx.listener(
                |this, a: &crate::views::terminal::pane::SwitchServer, _, cx| {
                    let item = AreaItem::Terminal(a.0.clone());
                    this.stores
                        .navigation
                        .update(cx, |n, cx| n.open_item(item, cx));
                },
            ))
            .size_full()
            .flex()
            .flex_col()
            .bg(r.content)
            .child(toolbar)
            .child(body)
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{TerminalAttached, methods};
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::AreaPane;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::layout::LayoutStore;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A pane that attaches again lets the handle it replaces go: in a
    /// daemon that outlived the reconnect, that handle could still reach the
    /// machine and its Computer.
    #[gpui_kit::test]
    fn attaching_again_lets_the_replaced_handle_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        for handle in ["handle-first", "handle-second"] {
            daemon.once::<methods::TerminalAttach>(Ok(TerminalAttached {
                handle: handle.into(),
                cwd: "/".into(),
                supported: false,
                lists_shells: false,
                ports_open_in: conduit_protocol::TerminalPortsOpen::Computer,
            }));
        }
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
        let (area, vcx) =
            cx.add_window_view(move |window, cx| AreaPane::new(stores, layout, window, cx));
        let pane = vcx.update(|window, cx| area.update(cx, |a, cx| a.terminal("box", window, cx)));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TerminalDetach>().is_empty());

        pane.update(vcx, |p, cx| p.attach(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TerminalDetach>(),
            vec![serde_json::json!({"handle": "handle-first"})]
        );
        assert_eq!(
            pane.read_with(vcx, |p, _| p.handle().map(str::to_string)),
            Some("handle-second".into())
        );
    }

    /// The window's socket to the daemon drops and is back: the daemon that
    /// has the terminal keeps it, with the shell and what runs in it, and its
    /// windows stay. A new daemon, or another account by then, has another.
    #[gpui_kit::test]
    fn a_terminal_outlives_the_sockets_drop(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{other, two};
        use crate::stores::connection::{ConnectionEvent, DaemonPhase};
        use crate::stores::session::tests::{handshake, request};
        for (pid, accounts, stays) in [(7, two(), true), (8, two(), false), (7, other(), false)] {
            let what = format!("daemon {pid}, stays {stays}");
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsList>(two());
            daemon.returns::<methods::TerminalAttach>(TerminalAttached {
                handle: "0.h1".into(),
                cwd: "/".into(),
                supported: true,
                lists_shells: false,
                ports_open_in: conduit_protocol::TerminalPortsOpen::Computer,
            });
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                crate::views::test_globals(cx);
                Stores::for_test(daemon.rpc(), &scratch, cx)
            });
            let runs = |pid: u32, cx: &mut TestAppContext| {
                stores.connection.update(cx, |c, _| {
                    c.daemon = DaemonPhase::Running { pid, port: 1 };
                });
            };
            let event = || ConnectionEvent::Connected {
                handshake: Box::new(handshake(Some(false))),
                request: request(),
            };
            runs(7, cx);
            cx.update(|cx| stores.on_connection(&event(), cx));
            cx.run_until_parked();
            let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
            let of = stores.clone();
            let (area, vcx) =
                cx.add_window_view(move |window, cx| AreaPane::new(of, layout, window, cx));
            let pane =
                vcx.update(|window, cx| area.update(cx, |a, cx| a.terminal("box", window, cx)));
            vcx.run_until_parked();
            let (attached, windows) = vcx.update(|_, cx| {
                let windows = cx
                    .default_global::<crate::views::terminal::AccountWindows>()
                    .0;
                (daemon.calls::<methods::TerminalAttach>().len(), windows)
            });
            let lists = daemon.calls::<methods::TerminalList>().len();

            daemon.returns::<methods::AccountsList>(accounts);
            runs(pid, vcx);
            vcx.update(|_, cx| stores.on_connection(&event(), cx));
            stores.connection.update(vcx, |_, cx| cx.emit(event()));
            vcx.run_until_parked();

            let kept = area.read_with(vcx, |a, _| a.terminals.get("box") == Some(&pane));
            assert_eq!(kept, stays, "{what}: the page");
            let closed = vcx.update(|_, cx| {
                cx.default_global::<crate::views::terminal::AccountWindows>()
                    .0
                    != windows
            });
            assert_eq!(closed, !stays, "{what}: its windows");
            let detached = !daemon.calls::<methods::TerminalDetach>().is_empty();
            assert_eq!(detached, !stays, "{what}: the handle");
            if stays {
                let now = daemon.calls::<methods::TerminalAttach>().len();
                assert_eq!(now, attached, "{what}: attached again");
                // What changed meanwhile is read.
                assert!(daemon.calls::<methods::TerminalList>().len() > lists);
            }
        }
    }

    /// Which daemon has the windows is the connection's to say, not a terminal
    /// page's: none has to be open, also after the daemon was another one, and
    /// a page opened before the account list is back stays.
    #[gpui_kit::test]
    fn the_account_windows_outlive_a_drop_with_no_terminal_page(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::two;
        use crate::stores::connection::{ConnectionEvent, DaemonPhase};
        use crate::stores::session::tests::{handshake, request};
        for (restarts, opened) in [(false, false), (true, false), (false, true), (true, true)] {
            let what = format!("restarted before {restarts}, opened meanwhile {opened}");
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::AccountsList>(two());
            daemon.returns::<methods::TerminalAttach>(TerminalAttached {
                handle: "0.h1".into(),
                cwd: "/".into(),
                supported: true,
                lists_shells: false,
                ports_open_in: conduit_protocol::TerminalPortsOpen::Computer,
            });
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                crate::views::test_globals(cx);
                Stores::for_test(daemon.rpc(), &scratch, cx)
            });
            let connects = |pid: u32, cx: &mut gpui_kit::App| {
                stores.connection.update(cx, |c, _| {
                    c.daemon = DaemonPhase::Running { pid, port: 1 };
                });
                let event = ConnectionEvent::Connected {
                    handshake: Box::new(handshake(Some(false))),
                    request: request(),
                };
                stores.on_connection(&event, cx);
            };
            cx.update(|cx| connects(7, cx));
            cx.run_until_parked();
            let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
            let of = stores.clone();
            let (area, vcx) =
                cx.add_window_view(move |window, cx| AreaPane::new(of, layout, window, cx));
            let mut pid = 7;
            if restarts {
                vcx.update(|window, cx| area.update(cx, |a, cx| a.terminal("box", window, cx)));
                vcx.run_until_parked();
                pid = 8;
                vcx.update(|_, cx| connects(pid, cx));
                vcx.run_until_parked();
                let gone = area.read_with(vcx, |a, _| a.terminals.is_empty());
                assert!(gone, "{what}: the last daemon's page");
            }
            let count = |vcx: &mut gpui_kit::VisualTestContext| {
                vcx.update(|_, cx| {
                    cx.default_global::<crate::views::terminal::AccountWindows>()
                        .0
                })
            };
            let windows = count(vcx);
            let list = daemon.hold_one::<methods::AccountsList>(0);
            vcx.update(|_, cx| connects(pid, cx));
            vcx.run_until_parked();
            let page = opened.then(|| {
                vcx.update(|window, cx| area.update(cx, |a, cx| a.terminal("box", window, cx)))
            });
            vcx.run_until_parked();
            list.release();
            vcx.run_until_parked();
            assert_eq!(count(vcx), windows, "{what}: the windows");
            let shown = area.read_with(vcx, |a, _| a.terminals.get("box").cloned());
            assert_eq!(shown, page, "{what}: the page");
            if let Some(page) = page {
                let handle = page.read_with(vcx, |p, _| p.handle().map(str::to_string));
                assert_eq!(handle.as_deref(), Some("0.h1"), "{what}");
            }
        }
    }

    /// A port row opens what the daemon says: a preview where the server has
    /// its port proxy (Open WebUI before 0.14.2, or a direct terminal), and
    /// nothing for a machine whose server opens ports only in its own
    /// browser, which it lacks.
    #[gpui_kit::test]
    fn a_port_row_asks_for_a_preview_only_where_the_daemon_says(cx: &mut TestAppContext) {
        use conduit_protocol::TerminalPortsOpen;
        for (open_in, previews) in [
            (TerminalPortsOpen::Preview, 1),
            (TerminalPortsOpen::Listed, 0),
        ] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::TerminalAttach>(TerminalAttached {
                handle: "handle-avery".into(),
                cwd: "/".into(),
                supported: false,
                lists_shells: false,
                ports_open_in: open_in,
            });
            let temp = crate::temp_dir_for_test();
            let scratch = temp.path().to_path_buf();
            let stores = cx.update(|cx| {
                crate::views::test_globals(cx);
                Stores::for_test(daemon.rpc(), &scratch, cx)
            });
            stores.accounts.update(cx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
            });
            let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
            let (area, vcx) =
                cx.add_window_view(move |window, cx| AreaPane::new(stores, layout, window, cx));
            let pane =
                vcx.update(|window, cx| area.update(cx, |a, cx| a.terminal("box", window, cx)));
            vcx.run_until_parked();
            pane.update(vcx, |p, cx| p.open_port(5173, cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::TerminalPreviewPort>().len(),
                previews,
                "{open_in:?}"
            );
            assert!(daemon.calls::<methods::ComputerOpen>().is_empty());
        }
    }

    /// Another account signing in lets the last one's terminal go at once:
    /// its handle is detached without another terminal being opened.
    #[gpui_kit::test]
    fn an_account_change_lets_the_last_accounts_terminals_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(TerminalAttached {
            handle: "handle-avery".into(),
            cwd: "/".into(),
            supported: false,
            lists_shells: false,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
        let s = stores.clone();
        let (area, vcx) =
            cx.add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx));
        vcx.update(|window, cx| {
            area.update(cx, |a, cx| {
                a.terminal("box", window, cx);
            })
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TerminalDetach>().is_empty());

        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blair", true, true),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TerminalDetach>(),
            vec![serde_json::json!({"handle": "handle-avery"})],
            "the last account's terminal stayed attached"
        );
    }

    /// The terminals are the Open WebUI account's: when it is parked for a
    /// LibreChat account taking charge, they go with it.
    #[gpui_kit::test]
    fn the_open_webui_account_parked_for_librechat_takes_its_terminals(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(TerminalAttached {
            handle: "handle-avery".into(),
            cwd: "/".into(),
            supported: false,
            lists_shells: false,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let layout = cx.new(|_| LayoutStore::load(scratch.join("layout.json")));
        let s = stores.clone();
        let (area, vcx) =
            cx.add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx));
        vcx.update(|window, cx| {
            area.update(cx, |a, cx| {
                a.terminal("box", window, cx);
            })
        });
        vcx.run_until_parked();

        // LibreChat takes charge: the Open WebUI account is parked (no
        // longer the one in use).
        let mut parked = list(vec![account("a", "Avery", false, true)]);
        parked.primary = conduit_protocol::PrimaryAccount::LibreChat;
        parked.active_account_id = None;
        parked.active_libre_chat_account_id = Some("lc-blake".into());
        stores.accounts.update(vcx, |a, cx| a.adopt(parked, cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TerminalDetach>(),
            vec![serde_json::json!({"handle": "handle-avery"})],
            "the parked account's terminal stayed attached"
        );
    }
}

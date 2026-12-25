//! The main window's root: the routing gate over the session.
//!
//! * A blocking [`Status`] (fatal, or nothing routed yet) replaces the
//!   content with its status card.
//! * [`Route::Main`]: the main frame, the [`SidebarView`] beside the
//!   [`ChatPane`] or, for an item of another area, its
//!   [`AreaPane`], with the ⌘K [`PaletteView`] over both.
//!   First run and sign-in live in the setup window ([`crate::windows`]);
//!   the main window closes when a session ends, so it shows its status
//!   card only for the moment before.
//! * Over the content: the card for the oldest `ui.request` (answered with
//!   ⌥⌘↩ / ⌥⌘⌫), toasts, and the reconnect banner.
//! * Actions handled here: New Chat (⌘N) and New Temporary Chat (⇧⌘N),
//!   the palette (⌘K), Find in Chat (⌘F, ⌘G, ⇧⌘G) and Search Chats (⌥⌘F),
//!   the Go menu (Back ⌘[, Forward ⌘], the sidebar's sections ⌘1…),
//!   ⌘W (which only hides the window with "Close to the menu bar" on), and
//!   the sidebar's context-menu commands ([`ChatMenu`], [`MoveSelected`]).
//!
//! The sidebar's NSVisualEffectView follows the sidebar setting, the
//! density's width and the sidebar's visibility.
//!
//! Hiding or showing the sidebar slides it on the drawer curve, 220 ms in
//! and 200 ms out (`motion::specs::SIDEBAR_IN`, `SIDEBAR_OUT`),
//! interruptible, with the content reflowing
//! beside it; the toolbar's traffic-light room follows the same progress
//! ([`SidebarReveal`]). Under Reduce Motion it is instant.

use conduit_components::ActiveConduitTheme as _;
use conduit_components::chrome::{
    ActiveChrome, ButtonLayout, Chrome, ChromeStyle, ClientFrame, ControlLabels, MainMenu,
    content_insets,
};
use conduit_components::motion::{self, Reduced, specs};
#[cfg(target_os = "macos")]
use conduit_components::theme::SidebarStyle;
use conduit_components::views::shell::MainWindowFrame;
use conduit_protocol::BulkChatAction;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, FocusHandle, Focusable, Global, Role, SharedString,
    Subscription, Window, div, px,
};

use crate::actions::{
    AllowRequest, ArchiveChat, AskConduit, ChatSettings, CloseWindow, DeleteChat, DenyRequest,
    DuplicateChat, ExportChatAs, FindChats, FindInChat, FindNext, FindPrevious, GenerateChatTitle,
    GoBack, GoForward, GoToSection, MarkChatUnread, MoveChatTo, NewChat, NewFolder,
    NewTemporaryChat, NextChat, OpenPalette, PreviousChat, ReadAloud, RegenerateLastAnswer,
    RenameChat, SaveTemporaryChat, ShareChat, ShowBranches, StopGenerating, TogglePinChat,
    ToolSettings, VoiceCall,
};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::connection::Status;
use crate::stores::layout::LayoutStore;
use crate::stores::navigation::{Area, AreaItem, Selection};
use crate::stores::session::Route;
use crate::stores::settings::SettingsStore;
use crate::views::approvals::ApprovalsView;
use crate::views::chat_pane::ChatPane;
use crate::views::hermes_sessions::{HermesCommand, HermesMenu};
use crate::views::palette::PaletteView;
use crate::views::panes::AreaPane;
use crate::views::sidebar::{
    ActOnSelected, ChatCommand, ChatMenu, FolderMenu, MoveSelected, SidebarView,
};
use crate::views::sidebar_model::{History, TopRow};
use crate::views::status::{offline_banner, reconnect_banner, status_screen};
use crate::views::toasts::{toast_dock, toast_overlay};

/// How much of the sidebar shows (0…1) this frame, set by the main window
/// before its content draws: the chat toolbar keeps the traffic lights'
/// room as the sidebar slides away.
#[derive(Clone, Copy, Debug)]
pub struct SidebarReveal(pub f32);

impl Global for SidebarReveal {}

impl SidebarReveal {
    /// This frame's share, or the setting's when nothing set one.
    pub fn of(visible: bool, cx: &App) -> f32 {
        cx.try_global::<Self>()
            .map_or(if visible { 1. } else { 0. }, |r| r.0)
    }
}

/// The sidebar's width this frame, set by the main window before its
/// content draws: the width its edge kept (else the density's), as far as
/// the window leaves the content its room ([`crate::prefs::sidebar_width`]).
#[derive(Clone, Copy, Debug)]
pub struct SidebarWidth(pub f32);

impl Global for SidebarWidth {}

impl SidebarWidth {
    /// This frame's width, or the density's when nothing set one.
    pub fn of(cx: &App) -> f32 {
        cx.try_global::<Self>()
            .map_or(cx.conduit().metrics.sidebar_width, |w| w.0)
    }
}

/// The width of the window's content this frame, set by the main window
/// before its content draws: the window less the shadow GNOME's frame
/// leaves around a floating window ([`content_insets`]). The sidebar's and
/// the side pane's widest are measured against it.
#[derive(Clone, Copy, Debug)]
pub struct ContentWidth(pub f32);

impl Global for ContentWidth {}

impl ContentWidth {
    /// This frame's width, or the window's when nothing set one.
    pub fn of(window: &Window, cx: &App) -> f32 {
        cx.try_global::<Self>()
            .map_or(f32::from(window.viewport_size().width), |w| w.0)
    }
}

/// The width of the main pane this frame (the chat, or another area's
/// page), set by the main window before it draws: the window's content less
/// the sidebar's shown part and the side pane beside a chat. Headers fold
/// what does not fit from it, every frame, with nothing kept between frames.
#[derive(Clone, Copy, Debug)]
pub struct PaneWidth(pub f32);

impl Global for PaneWidth {}

impl PaneWidth {
    /// This frame's width, or the window's when nothing set one.
    pub fn of(window: &Window, cx: &App) -> f32 {
        cx.try_global::<Self>()
            .map_or(f32::from(window.viewport_size().width), |w| w.0)
    }

    /// The main pane's width beside a sidebar `sidebar` wide showing
    /// `reveal` of itself and a side pane `side` wide.
    pub fn compute(content: f32, sidebar: f32, reveal: f32, side: Option<f32>) -> f32 {
        (content - sidebar * reveal - side.unwrap_or(0.)).max(0.)
    }
}

/// What the window shows. When it changes, focus leaves the page that went
/// (as AppKit's first responder does when a window's content is swapped).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Page {
    Status,
    Main,
}

pub struct MainWindow {
    pub stores: Stores,
    settings: Entity<SettingsStore>,
    layout: Entity<LayoutStore>,
    pub chat_pane: Entity<ChatPane>,
    /// What an item of another area opens in.
    pub area_pane: Entity<AreaPane>,
    pub sidebar: Entity<SidebarView>,
    pub palette: Entity<PaletteView>,
    pub approvals: Entity<ApprovalsView>,
    /// Right of the chat: the open chat's artifacts.
    #[cfg(target_os = "macos")]
    pub side_pane: Entity<crate::views::side_pane::SidePane>,
    focus: FocusHandle,
    /// The page drawn last, and what it showed.
    page: Option<(Page, Selection)>,
    /// ☰, off the Mac (`menus::primary_menu`); the Mac has its menu bar.
    main_menu: Option<Entity<MainMenu>>,
    #[cfg(target_os = "macos")]
    material: crate::shell::macos::SidebarMaterial,
    /// Frames drawn without the sidebar while its material is still up.
    #[cfg(target_os = "macos")]
    material_hold: MaterialHold,
    /// Whether the sidebar showed Hermes's lists when last looked.
    shows_hermes: bool,
    /// Whether the key being dispatched is the Esc key.
    esc_key: std::rc::Rc<std::cell::Cell<bool>>,
    _subscriptions: Vec<Subscription>,
}

/// The sidebar's material leaves only after [`MaterialHold::FRAMES`] frames
/// drawn without the sidebar. AppKit shows a view's removal at once, while
/// GPUI's frames reach the screen a frame or more later: taken off in the
/// frame the sidebar went, the material left the sidebar GPUI still showed
/// over bare wallpaper for a frame (seen with Reduce Motion's instant hide).
/// Behind the content's opaque fill, a material kept a little longer shows
/// nothing; one asked for again meanwhile simply stays.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MaterialHold(u8);

/// What to do with the material this frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MaterialStep {
    /// Show it this wide, or take it off.
    Sync(Option<f64>),
    /// Keep it up, and draw again next frame.
    Hold,
}

impl MaterialHold {
    pub const FRAMES: u8 = 3;

    /// `want`: the material's width this frame (`None`: no sidebar);
    /// `shown`: whether it is up.
    pub fn step(&mut self, want: Option<f64>, shown: bool) -> MaterialStep {
        if want.is_some() || !shown || self.0 >= Self::FRAMES {
            self.0 = 0;
            return MaterialStep::Sync(want);
        }
        self.0 += 1;
        MaterialStep::Hold
    }
}

impl MainWindow {
    /// The window leaves the screen, hidden to the menu bar or closed,
    /// however that was asked for ([`crate::desktop::main_window_leaving`]):
    /// the chat or channel it shows is left, and the side pane's page stops (a
    /// hidden window draws nothing, so the drawing never lets it go; it is
    /// made again when the pane draws).
    pub fn leaving_screen(&mut self, cx: &mut Context<Self>) {
        self.chat_pane.update(cx, |p, cx| p.window_closing(cx));
        if let Some(channel) = self.area_pane.read(cx).channel.clone() {
            channel.update(cx, |c, cx| c.leave_front(cx));
        }
        self.release_side_pane(cx);
    }

    pub fn new(
        stores: Stores,
        settings: Entity<SettingsStore>,
        layout: Entity<LayoutStore>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let approvals = cx.new(|cx| ApprovalsView::new(stores.clone(), window, cx));
        let chat_pane = {
            let (stores, layout, approvals) = (stores.clone(), layout.clone(), approvals.clone());
            cx.new(|cx| ChatPane::new(stores, layout, approvals, window, cx))
        };
        let sidebar = cx.new(|cx| SidebarView::new(stores.clone(), window, cx));
        let area_pane = {
            let (stores, layout) = (stores.clone(), layout.clone());
            cx.new(|cx| AreaPane::new(stores, layout, window, cx))
        };
        let palette = cx.new(|cx| PaletteView::new(stores.clone(), window, cx));
        // The Chat menu greys its commands for one chat while chats are
        // chosen: it follows the choosing, not every redraw of the list.
        let mut choosing = false;
        let subscriptions = vec![
            cx.observe(&sidebar, move |_, sidebar, cx| {
                let now = sidebar.read(cx).has_selection();
                if now != choosing {
                    choosing = now;
                    cx.defer(crate::menus::refresh_menus);
                }
            }),
            cx.observe(&stores.connection, |_, _, cx| cx.notify()),
            cx.observe(&stores.session, |_, _, cx| cx.notify()),
            cx.observe(&stores.accounts, |_, _, cx| cx.notify()),
            cx.observe(&stores.toasts, |_, _, cx| cx.notify()),
            cx.observe(&approvals, |_, _, cx| cx.notify()),
            cx.observe(&stores.palette, |_, _, cx| cx.notify()),
            cx.observe(&stores.navigation, |_, _, cx| cx.notify()),
            cx.observe(&settings, |_, _, cx| cx.notify()),
            cx.observe(&layout, |this, _, cx| {
                this.follow_hermes(cx);
                cx.notify();
            }),
            cx.observe(&sidebar, |this, _, cx| this.follow_hermes(cx)),
            // Geometry and the system's light/dark.
            cx.observe_window_bounds(window, |this, window, cx| {
                let bounds = window.window_bounds();
                this.layout.update(cx, |l, cx| l.set_bounds(bounds, cx));
                // View › Enter or Exit Full Screen, after this update: the
                // menus read this window.
                let full_screen = window.is_fullscreen();
                cx.defer(move |cx| crate::menus::set_full_screen(full_screen, cx));
            }),
            // Keyboard Navigation may have been switched in System Settings.
            cx.observe_window_activation(window, |this, window, cx| {
                if window.is_window_active() {
                    crate::sync_keyboard_access(cx);
                    this.shows_hermes = false;
                    this.follow_hermes(cx);
                }
            }),
            cx.observe_window_appearance(window, {
                let settings = settings.clone();
                move |_, window, cx| {
                    let dark = matches!(
                        window.appearance(),
                        gpui_kit::WindowAppearance::Dark | gpui_kit::WindowAppearance::VibrantDark
                    );
                    settings.update(cx, |s, cx| s.set_system_dark(dark, cx));
                    // Off the Mac GPUI sets every dialog's title bar to the
                    // system's here; each asks for the app's again as it draws.
                    cx.refresh_windows();
                }
            }),
        ];
        let focus = cx.focus_handle();
        chat_pane.update(cx, |p, _| p.set_home(focus.clone()));
        let main_menu = ChromeStyle::native().map(|style| {
            let items: conduit_components::chrome::MenuItems =
                std::rc::Rc::new(move |window, cx| {
                    crate::menus::chrome_menu_items(style, window, cx)
                });
            let name = cx.l10n().desktop_main_menu();
            let home = focus.clone();
            cx.new(|cx| MainMenu::new(style, name, items, window, cx).home(home))
        });
        let mut subscriptions = subscriptions;
        // Whether the key being dispatched is Esc itself, for Stop
        // Generating's handler here (`close_live_on_esc`).
        let esc_key = std::rc::Rc::new(std::cell::Cell::new(false));
        subscriptions.push(cx.intercept_keystrokes({
            let esc_key = esc_key.clone();
            move |ev, _, cx| {
                let k = &ev.keystroke;
                if k.key == "escape" && !k.modifiers.modified() {
                    esc_key.set(true);
                    // Until this key's dispatch is over.
                    let esc_key = esc_key.clone();
                    cx.defer(move |_| esc_key.set(false));
                }
            }
        }));
        #[cfg(target_os = "macos")]
        let side_pane = {
            let pane = {
                let (stores, settings, layout) = (stores.clone(), settings.clone(), layout.clone());
                let shown_chat = chat_pane.downgrade();
                let on_screen: crate::views::side_pane::OnScreen = std::rc::Rc::new(move |cx| {
                    shown_chat
                        .upgrade()
                        .is_some_and(|p| p.read(cx).chat_on_screen())
                });
                cx.new(|cx| {
                    crate::views::side_pane::SidePane::new(stores, settings, layout, on_screen, cx)
                })
            };
            subscriptions.push(cx.observe(&pane, |_, _, cx| cx.notify()));
            // The pane follows the chat the chat pane shows, at once: the one
            // it opened as it was made (the chat restored at launch), then
            // each it opens.
            let store = chat_pane.read(cx).chat.as_ref().map(|c| c.store.clone());
            pane.update(cx, |p, cx| p.bind(store, cx));
            subscriptions.push(cx.observe(&chat_pane, |this, chat_pane, cx| {
                let store = chat_pane.read(cx).chat.as_ref().map(|c| c.store.clone());
                this.side_pane.update(cx, |p, cx| p.bind(store, cx));
            }));
            pane
        };
        if main_menu.is_some() {
            // The desktop's button-layout, and the frame's shadow and window
            // controls, which follow the window's focus and size.
            subscriptions.push(cx.observe_button_layout_changed(window, |_, _, cx| cx.notify()));
            subscriptions.push(cx.observe_window_activation(window, |_, _, cx| cx.notify()));
            subscriptions.push(cx.observe_window_bounds(window, |_, _, cx| cx.notify()));
        }
        window.focus(&focus, cx);
        Self {
            stores,
            settings,
            layout,
            chat_pane,
            area_pane,
            sidebar,
            palette,
            approvals,
            #[cfg(target_os = "macos")]
            side_pane,
            focus,
            page: None,
            main_menu,
            #[cfg(target_os = "macos")]
            material: Default::default(),
            #[cfg(target_os = "macos")]
            material_hold: MaterialHold::default(),
            shows_hermes: false,
            esc_key,
            _subscriptions: subscriptions,
        }
    }

    /// The route, as the window shows it.
    pub fn route(&self, cx: &App) -> Route {
        self.stores.session.read(cx).route(cx)
    }

    /// Esc closes the open chat's Live Updates popover, wherever the
    /// keyboard is in this window, once nothing nearer the focus took the
    /// key (the sidebar's search, Find in Chat, the palette, a menu): those
    /// close first. Then Live Updates, before Esc stops a running answer.
    /// Another key bound to Stop Generating, or the menu's item, goes on
    /// to stop the answer.
    fn close_live_on_esc(&mut self, cx: &mut Context<Self>) {
        let closed = self.esc_key.get()
            && self.shows_main(cx)
            && self.shows_chat(cx)
            && self.chat_pane.update(cx, |p, cx| p.close_live(cx));
        if !closed {
            cx.propagate();
        }
    }

    /// Whether the main frame shows (routed there, nothing blocking).
    pub fn shows_main(&self, cx: &App) -> bool {
        let route = self.route(cx);
        let error = self
            .stores
            .session
            .read(cx)
            .error
            .as_ref()
            .map(|e| e.to_string());
        let status = self
            .stores
            .connection
            .read(cx)
            .status(route != Route::Unknown, error.as_deref());
        route == Route::Main && !status.blocks(route != Route::Unknown)
    }

    /// ⌘K: opens the palette (or closes it when open).
    pub fn toggle_palette(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        self.palette.update(cx, |p, cx| {
            if p.is_open(cx) {
                p.close(window, cx)
            } else {
                p.open(window, cx)
            }
        });
    }

    /// Reads what of Hermes's lists failed as the sidebar comes to show
    /// them: opened, turned to Hermes's side, or back from a search.
    fn follow_hermes(&mut self, cx: &mut Context<Self>) {
        let sidebar = self.sidebar.read(cx);
        let shows = self.layout.read(cx).state.sidebar_visible
            && !self.stores.chat_list.read(cx).is_searching()
            && sidebar.areas(cx).contains(&Area::Hermes)
            && sidebar
                .shown_history(cx)
                .is_none_or(|history| history == History::Hermes);
        if shows && !self.shows_hermes {
            self.stores.look_at_hermes(cx);
        }
        self.shows_hermes = shows;
    }

    /// New Chat (⌘N, File › New Chat, the sidebar's button, the palette):
    /// a new chat, with the composer focused to type into.
    /// ⌥⌘↩ / ⌥⌘⌫: the approvals card answers first, else the open chat's
    /// prompt card (its first or second button: Allow or Deny, Submit or
    /// Skip).
    pub fn answer_request(&mut self, allow: bool, cx: &mut Context<Self>) {
        let answered = self
            .approvals
            .update(cx, |a, cx| if allow { a.allow(cx) } else { a.deny(cx) });
        // The chat's prompt card only while its chat is what the window
        // shows (another area keeps the chat, and its card, out of sight).
        if !answered && answers_chat_prompt(self.shows_main(cx), self.shows_chat(cx)) {
            let card = self.chat_pane.read(cx).prompt_card.clone();
            card.update(cx, |p, cx| {
                if allow {
                    p.primary(cx);
                } else {
                    p.secondary(cx);
                }
            });
        }
    }

    /// The window has just taken over from the setup window (Try the Demo,
    /// a sign-in): the composer has the keyboard, so typing goes into it.
    /// Over another area (a sign-in back to the note that was open), or a
    /// chat that draws a notice in its place (another user's), there is no
    /// composer on screen, so the window keeps its own focus.
    pub fn take_over(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.shows_chat(cx) && self.chat_pane.read(cx).composer_drawn(cx) {
            self.chat_pane
                .update(cx, |p, cx| p.focus_composer(window, cx));
        } else {
            window.focus(&self.focus, cx);
        }
    }

    pub fn new_chat(&mut self, temporary: bool, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        self.stores
            .navigation
            .update(cx, |n, cx| n.new_chat(temporary, cx));
        self.chat_pane
            .update(cx, |p, cx| p.focus_composer(window, cx));
    }

    /// A pinned model in the sidebar: a new chat, with that model picked
    /// once the composer shows the new chat.
    pub fn new_chat_with_model(
        &mut self,
        model_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.shows_main(cx) {
            return;
        }
        self.new_chat(false, window, cx);
        let store = self.chat_pane.read(cx).composer.read(cx).composer.clone();
        let id = model_id.to_string();
        // The pin is the model the message goes to: a one-message `@` model
        // and a comparison chosen before go.
        cx.defer(move |cx| {
            store.update(cx, |c, cx| {
                c.set_mention(None, cx);
                c.clear_compare(cx);
                c.select_model(&id, cx)
            })
        });
    }

    /// The open chat's id, when the Chat menu can act on it (not another
    /// user's).
    fn menu_chat(&self, cx: &App) -> Option<String> {
        let id = self.stores.navigation.read(cx).selected_chat()?;
        self.stores
            .chat_list
            .read(cx)
            .find(id)
            .filter(|c| !c.read_only)
            .map(|c| c.id.clone())
    }

    /// The open chat when it is another user's that may still be exported
    /// (the core's rule): Export Chat is the one Chat menu command for it.
    /// From the chat's detail, so its sidebar row need not be listed.
    pub(crate) fn read_only_export(&self, cx: &App) -> Option<String> {
        let id = self.stores.navigation.read(cx).selected_chat()?;
        let open = self.chat_pane.read(cx).read_only_export(cx)?;
        (open == id).then_some(open)
    }

    /// The open Hermes session, as the sidebar lists it.
    pub fn open_hermes(&self, cx: &App) -> Option<conduit_protocol::HermesSessionDto> {
        match self.stores.navigation.read(cx).selected_item()? {
            AreaItem::HermesSession(id) => self.stores.areas.read(cx).hermes_session(id).cloned(),
            _ => None,
        }
    }

    /// A Hermes session's command, from any of its menus: Rename shows the
    /// sidebar first (the name is edited in its row).
    pub fn run_hermes(
        &mut self,
        session_id: &str,
        command: HermesCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if command == HermesCommand::Rename && !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar
            .update(cx, |s, cx| s.run_hermes(session_id, command, window, cx));
    }

    /// A Chat menu command on the open chat (the sidebar carries it out, as
    /// its context menu's).
    fn chat_command(
        &mut self,
        command: impl FnOnce(&conduit_protocol::ChatSummary) -> ChatCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A Hermes session open: the same commands, on it.
        if let Some(session) = self.open_hermes(cx) {
            let probe = conduit_protocol::ChatSummary {
                id: session.chat_id.clone(),
                title: session.title.clone(),
                updated_at_ms: session.updated_at_ms.unwrap_or_default(),
                pinned: session.pinned,
                archived: session.archived,
                folder_id: None,
                model: None,
                tags: vec![],
                shared: false,
                read_only: false,
                unread: false,
                on_device: false,
                answering: false,
                awaiting_approval: false,
                menu: Default::default(),
            };
            let hermes = match command(&probe) {
                ChatCommand::Pin => Some(HermesCommand::Pin),
                ChatCommand::Unpin => Some(HermesCommand::Unpin),
                ChatCommand::Rename => Some(HermesCommand::Rename),
                ChatCommand::Archive => Some(HermesCommand::Archive),
                ChatCommand::Unarchive => Some(HermesCommand::Unarchive),
                ChatCommand::Delete => Some(HermesCommand::Delete),
                _ => None,
            };
            if let Some(hermes) = hermes {
                self.run_hermes(&session.id, hermes, window, cx);
            }
            return;
        }
        let Some(id) = self.menu_chat(cx) else {
            return;
        };
        let Some(chat) = self.stores.chat_list.read(cx).find(&id).cloned() else {
            return;
        };
        let command = command(&chat);
        // With several chats selected in the sidebar, Archive, Move to and
        // Delete… act on all of them (as Mail's Message menu does).
        if self
            .sidebar
            .update(cx, |s, cx| s.run_on_selection(&command, window, cx))
        {
            return;
        }
        // Renaming happens in the sidebar's row: show it first.
        if command == ChatCommand::Rename && !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar
            .update(cx, |s, cx| s.run(&id, command, window, cx));
    }

    /// Chat › Next Chat (⌃⇥) or Previous Chat (⌃⇧⇥): opens the chat after
    /// or before the open one in the sidebar's order, wrapping at the ends
    /// (from a new chat, the first or the last). A multiple selection ends,
    /// as an arrow ends Finder's.
    pub fn step_chat(&mut self, forward: bool, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        let open = self
            .stores
            .navigation
            .read(cx)
            .selected_chat()
            .map(String::from);
        let next = crate::views::sidebar_keys::step_chat(
            self.sidebar.read(cx).rows(),
            open.as_deref(),
            forward,
        );
        let Some(id) = next.filter(|n| open.as_deref() != Some(n.as_str())) else {
            return;
        };
        self.sidebar.update(cx, |s, cx| s.end_selection(cx));
        self.stores.navigation.update(cx, |n, cx| n.open(id, cx));
    }

    /// Edit › Find › Search Chats (⌥⌘F): the sidebar's search field (the
    /// sidebar shown first).
    pub fn find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        if !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar.update(cx, |s, cx| s.focus_search(window, cx));
    }

    /// The sidebar's search for `query` (Tags…'s Show conversations
    /// tagged), the sidebar shown first.
    pub fn search_chats(&mut self, query: &str, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        if !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar
            .update(cx, |s, cx| s.search_for(query, window, cx));
    }

    /// File › New Folder: the sidebar shown first, then a new folder named
    /// in place at the top of its Folders.
    pub fn new_folder(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        if !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar
            .update(cx, |s, cx| s.start_new_folder(None, window, cx));
    }

    /// Whether the main pane shows the chat pane (a chat, or a new one),
    /// not an item of another area.
    pub fn shows_chat(&self, cx: &App) -> bool {
        self.stores.navigation.read(cx).selection().is_chat()
    }

    /// Whether a step of history may be shown: its area is one the sidebar
    /// still shows.
    fn usable_step(
        &self,
        cx: &App,
    ) -> impl Fn(&crate::stores::navigation::Selection) -> bool + 'static {
        let areas = self.sidebar.read(cx).areas(cx);
        move |step| areas.contains(&step.area())
    }

    /// Go › Back (⌘[) or Forward (⌘]).
    pub fn go(&mut self, back: bool, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        let usable = self.usable_step(cx);
        self.stores.navigation.update(cx, |n, cx| {
            if back {
                n.go_back(usable, cx)
            } else {
                n.go_forward(usable, cx)
            }
        });
    }

    /// Go › a section (⌘1…): the `index`th area the account has, in
    /// 0.2.0's order, the sidebar shown first. A destination that is a top
    /// row now opens its pane, the keyboard on its row; Notes' opens every
    /// note (its section may be hidden).
    pub fn go_to_section(&mut self, index: usize, window: &mut Window, cx: &mut Context<Self>) {
        if !self.shows_main(cx) {
            return;
        }
        let order = self.sidebar.read(cx).areas(cx);
        let Some(area) = index.checked_sub(1).and_then(|i| order.get(i)).copied() else {
            return;
        };
        if !self.layout.read(cx).state.sidebar_visible {
            self.layout.update(cx, |l, cx| l.toggle_sidebar(cx));
        }
        self.sidebar
            .update(cx, |s, cx| match TopRow::of_area(area) {
                Some(row) => s.go_to_top(row, window, cx),
                None => s.go_to_area(area, window, cx),
            });
    }

    fn main_frame(
        &mut self,
        reveal: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let side = self.side_pane_beside_chat(reveal, window, cx);
        cx.set_global(PaneWidth(PaneWidth::compute(
            ContentWidth::of(window, cx),
            SidebarWidth::of(cx),
            reveal,
            side,
        )));
        let content: AnyElement = if self.shows_chat(cx) {
            let chat = self.chat_pane.clone().into_any_element();
            match self.side_pane(reveal, window, cx) {
                Some(pane) => div()
                    .size_full()
                    .flex()
                    .child(div().flex_1().min_w_0().h_full().child(chat))
                    .child(pane)
                    .into_any_element(),
                None => chat,
            }
        } else {
            self.release_side_pane(cx);
            // Under the page, in the layout: over nothing of it, its own
            // message box included. Over a console's bottom edge instead,
            // above its ports: fewer rows would redraw a full-screen
            // program. A card over the page takes them ([`Self::render`]).
            let console = self.area_pane.read(cx).console_bottom(cx);
            let toasts = (!self.approvals.read(cx).has_request(cx))
                .then(|| toast_dock(&self.stores.toasts, 4., window, cx))
                .flatten();
            div()
                .size_full()
                .flex()
                .flex_col()
                .relative()
                .child(
                    div()
                        .debug_selector(|| "area-page".into())
                        .flex_1()
                        .min_h_0()
                        .child(self.area_pane.clone()),
                )
                .children(toasts.map(|d| {
                    d.flex_none().px(px(16.)).when_some(console, |d, bottom| {
                        d.absolute().bottom(px(bottom)).left_0()
                    })
                }))
                .into_any_element()
        };
        let mut frame = MainWindowFrame::new(content)
            .sidebar_reveal(reveal)
            .sidebar_width(SidebarWidth::of(cx));
        if !self.shows_chat(cx) {
            let area = self.stores.navigation.read(cx).selection().area();
            frame = frame.content_label(crate::views::sidebar::area_label(area, cx.l10n()));
        }
        if reveal > 0. {
            frame = frame.sidebar(self.sidebar.clone());
        }
        // Its trailing edge, while it shows whole: drag, double-click, keys.
        if reveal >= 1. {
            frame = frame.sidebar_edge(self.sidebar_edge(window, cx));
        }
        // Always drawn: it fades out after it closes (and draws nothing
        // once gone).
        frame = frame.overlay(self.palette.clone());
        frame.into_any_element()
    }
}

impl MainWindow {
    /// The sidebar's trailing edge, over its border: it resizes the
    /// sidebar between its range and what the window leaves the content.
    fn sidebar_edge(&self, window: &Window, cx: &App) -> AnyElement {
        use conduit_components::views::split_edge::{Sizes, SplitEdge};
        let width = SidebarWidth::of(cx);
        let max = crate::prefs::sidebar_max_width(ContentWidth::of(window, cx));
        let (resize, reset) = (self.layout.clone(), self.layout.clone());
        div()
            .absolute()
            .top_0()
            .bottom_0()
            .left(px(width - 3.))
            .child(SplitEdge::new(
                "sidebar-edge",
                cx.l10n().desktop_resize_sidebar(),
                Sizes::Before,
                width,
                (crate::prefs::SIDEBAR_MIN_WIDTH, max),
                crate::prefs::SIDEBAR_WIDTH_STEP,
                std::rc::Rc::new(move |w, _, cx| {
                    resize.update(cx, |l, cx| l.set_sidebar_width(w, cx))
                }),
                std::rc::Rc::new(move |_, cx| reset.update(cx, |l, cx| l.reset_sidebar_width(cx))),
            ))
            .into_any_element()
    }

    /// The side pane beside the chat, when it is open and the window has
    /// room for it beside a chat column ([`crate::views::side_pane::fitted_width`]);
    /// otherwise its page is let go.
    #[cfg(target_os = "macos")]
    fn side_pane(
        &mut self,
        reveal: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let open = self.layout.read(cx).state.side_pane_open;
        let width = open
            .then(|| self.side_pane_width(reveal, window, cx))
            .flatten();
        match width {
            Some(width) => Some(
                self.side_pane
                    .update(cx, |p, cx| p.element(width, window, cx)),
            ),
            None => {
                self.release_side_pane(cx);
                None
            }
        }
    }

    /// The width the side pane takes in this window, open or not, with the
    /// sidebar showing `reveal` of itself; `None` when the window has no
    /// room for it beside a chat column.
    #[cfg(target_os = "macos")]
    fn side_pane_width(&self, reveal: f32, window: &Window, cx: &App) -> Option<f32> {
        let wanted = self.layout.read(cx).state.side_pane_width;
        let sidebar = SidebarWidth::of(cx) * reveal;
        let available = ContentWidth::of(window, cx) - sidebar;
        crate::views::side_pane::fitted_width(available, wanted)
    }

    /// The side pane's width beside the chat this frame, when it shows.
    #[cfg(target_os = "macos")]
    fn side_pane_beside_chat(&self, reveal: f32, window: &Window, cx: &App) -> Option<f32> {
        (self.shows_chat(cx) && self.layout.read(cx).state.side_pane_open)
            .then(|| self.side_pane_width(reveal, window, cx))
            .flatten()
    }

    #[cfg(not(target_os = "macos"))]
    fn side_pane_beside_chat(&self, _: f32, _: &Window, _: &App) -> Option<f32> {
        None
    }

    /// Whether the side pane has room in this window now: Preview on a block
    /// opens it there, else in a Preview window.
    #[cfg(target_os = "macos")]
    pub fn side_pane_fits(&self, window: &Window, cx: &App) -> bool {
        let visible = self.layout.read(cx).state.sidebar_visible;
        let reveal = SidebarReveal::of(visible, cx);
        self.side_pane_width(reveal, window, cx).is_some()
    }

    #[cfg(not(target_os = "macos"))]
    fn side_pane(&mut self, _: f32, _: &mut Window, _: &mut Context<Self>) -> Option<AnyElement> {
        None
    }

    /// The side pane is not drawn: its page stops.
    fn release_side_pane(&mut self, cx: &mut Context<Self>) {
        #[cfg(target_os = "macos")]
        self.side_pane.update(cx, |p, _| p.release());
        #[cfg(not(target_os = "macos"))]
        let _ = cx;
    }
}

/// Whether the approvals card floats over the window: everywhere but the
/// chat pane, which docks it above its composer.
fn floats_approvals(shows_main: bool, shows_chat: bool) -> bool {
    !(shows_main && shows_chat)
}

impl Focusable for MainWindow {
    fn focus_handle(&self, _: &gpui_kit::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for MainWindow {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let route = self.route(cx);
        let session_error = self
            .stores
            .session
            .read(cx)
            .error
            .as_ref()
            .map(|e| e.to_string());
        let status = self
            .stores
            .connection
            .read(cx)
            .status(route != Route::Unknown, session_error.as_deref());
        let blocked = status.blocks(route != Route::Unknown);
        let sidebar_visible = self.layout.read(cx).state.sidebar_visible;
        let chrome = self.chrome(window, cx);
        cx.set_global(ActiveChrome(chrome.clone()));
        let t = cx.conduit().clone();
        let shows_main = !blocked && route == Route::Main;
        let reveal = motion::tween_with(
            "sidebar-reveal",
            if sidebar_visible { 1. } else { 0. },
            specs::SIDEBAR_IN,
            specs::SIDEBAR_OUT,
            Reduced::Snap,
            window,
            cx,
        );
        cx.set_global(SidebarReveal(reveal));
        let insets = chrome
            .as_ref()
            .map(|c| {
                content_insets(
                    c.style,
                    c.decorations,
                    c.maximized,
                    conduit_components::chrome::controls::shadow_reach(cx),
                )
            })
            .unwrap_or_default();
        let content_width = f32::from(window.viewport_size().width) - insets.left - insets.right;
        cx.set_global(ContentWidth(content_width));
        let sidebar_width = crate::prefs::sidebar_width(
            self.layout.read(cx).state.sidebar_width,
            t.metrics.sidebar_width,
            content_width,
        );
        cx.set_global(SidebarWidth(sidebar_width));
        let shows_sidebar = shows_main && reveal > 0.;

        // The material stays full width while any of the sidebar shows:
        // the opaque content beside the sliding sidebar covers the rest.
        // (Resized each frame it would run ahead of GPUI's frames, which
        // AppKit shows a frame or two later, and the desktop would show
        // through the gap.)
        #[cfg(target_os = "macos")]
        {
            let want = (shows_sidebar && t.prefs.sidebar == SidebarStyle::Material)
                .then_some(f64::from(sidebar_width));
            match self.material_hold.step(want, self.material.is_shown()) {
                MaterialStep::Sync(want) => self.material.sync(window, want),
                MaterialStep::Hold => window.request_animation_frame(),
            }
        }
        #[cfg(not(target_os = "macos"))]
        let _ = &t;
        // The list's faded ends are a mask on the window's content: off
        // while the sidebar is not drawn.
        if !shows_sidebar {
            self.sidebar.read(cx).clear_edges(window);
        }

        let (page, content): (Page, AnyElement) = if shows_main {
            (
                Page::Main,
                self.main_frame(if shows_sidebar { reveal } else { 0. }, window, cx),
            )
        } else {
            self.release_side_pane(cx);
            // Blocked, not routed yet, or a session that just ended (the
            // setup window is taking over). Off the Mac the window keeps its
            // own controls and a header to drag it by.
            let card = status_screen(&status, &self.stores.connection, cx);
            let card = match &chrome {
                Some(c) => card
                    .relative()
                    .child(
                        conduit_components::chrome::header_drag(
                            "status-titlebar",
                            Some(c.style),
                            window,
                            cx,
                        )
                        .absolute()
                        .top_0()
                        .left_0()
                        .right_0()
                        .h(px(conduit_components::window::TOOLBAR_HEIGHT)),
                    )
                    .child(conduit_components::chrome::corner_controls(c, false))
                    .into_any_element(),
                None => card.into_any_element(),
            };
            (Page::Status, card)
        };
        // A field of the page that went (the server form's address, after
        // Connect; the composer, for another area's pane) would keep focus
        // out of sight. Keys and actions would then start at no element
        // under this one, past the window's own handlers, and Tab would
        // find no way into the new page. Once that page (or the window's
        // first) is drawn, focus left on the window itself, or on nothing
        // drawn, goes to the chat's message box when the page is a chat that
        // has one, else to the window. Focus somewhere on the page (the
        // sidebar's list or search field, a name field, the find bar) stays
        // where it is. Focus is the window's own: it activates nothing.
        let shown = (page, self.stores.navigation.read(cx).selection().clone());
        if self.page.as_ref().is_none_or(|p| *p != shown) {
            let root = self.focus.clone();
            let chat =
                (shown.0 == Page::Main && shown.1.is_chat()).then(|| self.chat_pane.downgrade());
            window.on_next_frame(move |window, cx| {
                if root.contains_focused(window, cx) && !root.is_focused(window) {
                    return;
                }
                match chat
                    .and_then(|pane| pane.upgrade())
                    .filter(|pane| pane.read(cx).composer_drawn(cx))
                {
                    Some(pane) => pane.update(cx, |p, cx| p.focus_composer(window, cx)),
                    None => window.focus(&root, cx),
                }
            });
        }
        self.page = Some(shown);
        let banner = match status {
            Status::Reconnecting { .. } if !blocked => Some(reconnect_banner(
                cx.l10n().desktop_core_reconnecting().into(),
                cx,
            )),
            Status::Connecting | Status::CoreStarting if !blocked => Some(reconnect_banner(
                cx.l10n().desktop_core_connecting().into(),
                cx,
            )),
            // Opened from what the daemon stored, with the server out of
            // reach: say so, as the phone does, until it answers again.
            _ if shows_main && self.stores.session.read(cx).server_unreachable(cx) => {
                Some(offline_banner(cx.l10n().desktop_offline().into(), cx))
            }
            // After an update: What's New, until it is read or closed.
            _ if shows_main => crate::views::release_notes::banner(window, cx),
            _ => None,
        };
        // On the main frame the chat pane docks the card above its composer;
        // over another area's pane it floats, as it does off the main frame.
        let floats = floats_approvals(shows_main, self.shows_chat(cx));
        let approvals =
            (!blocked && floats && self.approvals.read(cx).has_request(cx)).then(|| {
                div()
                    .absolute()
                    .bottom(px(20.))
                    .left_0()
                    .right_0()
                    .flex()
                    .flex_col()
                    .items_center()
                    .px(px(20.))
                    .children(
                        shows_main
                            .then(|| toast_dock(&self.stores.toasts, 0., window, cx))
                            .flatten(),
                    )
                    .child(self.approvals.clone())
            });
        // On the main frame the chat pane docks toasts above its composer,
        // and another area has them under it ([`Self::main_frame`]).
        let toasts = if shows_main {
            None
        } else {
            toast_overlay(&self.stores.toasts, window, cx)
        };
        // Centred in the content pane, beside the sidebar (as far as it
        // has slid in).
        let banner = banner.map(|b| b.when(shows_sidebar, |d| d.pl(px(sidebar_width * reveal))));
        // A window with nothing focused sends actions to its root only, past
        // these handlers (and the menus would read as unavailable): keep
        // focus somewhere.
        if window.focused(cx).is_none() {
            window.focus(&self.focus, cx);
        }
        // A menu item is greyed only when no handler answers its action:
        // AppKit asks GPUI whether the action is available, and an item's
        // `disabled` never reaches it. So a command that would do nothing
        // gets no handler, by the rules the menus are built with.
        let open_chat = self.menu_chat(cx).filter(|_| shows_main).and_then(|id| {
            let list = self.stores.chat_list.read(cx);
            list.find(&id).map(|c| (c.archived, c.menu.clone()))
        });
        let chat_menu = open_chat.is_some();
        let (archived, offered) = open_chat.unwrap_or_default();
        let read_only_export = shows_main && self.read_only_export(cx).is_some();
        // With chats chosen, a command for one chat is left undone.
        let choosing = self.sidebar.read(cx).has_selection();
        let acts = |command: ChatCommand| {
            chat_menu && (!choosing || crate::views::sidebar::bulk_action(&command).is_some())
        };
        let archive = if archived {
            ChatCommand::Unarchive
        } else {
            ChatCommand::Archive
        };
        let (can_go_back, can_go_forward) = {
            let usable = self.usable_step(cx);
            let navigation = self.stores.navigation.read(cx);
            (
                shows_main && navigation.can_go_back(&usable),
                shows_main && navigation.can_go_forward(&usable),
            )
        };
        // Find in Chat: over any open chat, read-only ones too.
        let findable = shows_main && self.shows_chat(cx) && self.chat_pane.read(cx).chat.is_some();
        let makes_folders = shows_main && self.sidebar.read(cx).can_make_folders(cx);
        let makes_channels = shows_main && self.stores.areas.read(cx).channels_can_create;
        let makes_rooms = shows_main && self.stores.hermes_rooms.read(cx).can_create();
        // The chat pane's commands, as `menus::menu_state` reads them.
        let pane = self.chat_pane.read(cx);
        let asks_conduit = shows_main && pane.can_ask_conduit(cx);
        let reads_aloud = shows_main && pane.can_read_aloud(cx);
        let calls =
            self.stores.call.read(cx).is_active() || (shows_main && pane.call_startable(cx));
        let chat_settings = shows_main && pane.can_open_chat_settings(cx);
        let tool_settings = shows_main && !pane.settings_offer.tool_targets.is_empty();
        let (settings, speech) = (self.settings.clone(), self.stores.speech.clone());

        // A click on no control focuses the window itself (closing the model
        // picker, Stop): named, so VoiceOver says where focus went.
        let root = div()
            .id("main-window")
            .role(Role::Group)
            .aria_label(SharedString::from(cx.l10n().app_title()))
            .key_context("ConduitMainWindow")
            .track_focus(&self.focus)
            .on_action(cx.listener(|this, _: &StopGenerating, _, cx| this.close_live_on_esc(cx)))
            .on_action(cx.listener(|this, _: &AllowRequest, _, cx| {
                this.answer_request(true, cx);
            }))
            // The MCP servers' menus shown from Capabilities (Add from
            // Catalog's picks): taken here, where the page lives.
            .on_action(
                cx.listener(|this, a: &crate::actions::SettingsChoice, window, cx| {
                    use crate::views::settings::hermes::{CATALOG_MENU, MCP_MENU};
                    if a.menu == CATALOG_MENU || a.menu == MCP_MENU {
                        crate::views::settings::hermes::choose(
                            &this.stores,
                            &a.menu,
                            &a.value,
                            window,
                            cx,
                        );
                    }
                }),
            )
            .on_action(cx.listener(|this, _: &DenyRequest, _, cx| {
                this.answer_request(false, cx);
            }))
            .on_action(
                cx.listener(|this, _: &NewChat, window, cx| this.new_chat(false, window, cx)),
            )
            .on_action(
                cx.listener(|this, a: &crate::actions::NewChatWithModel, window, cx| {
                    this.new_chat_with_model(&a.model_id, window, cx)
                }),
            )
            .on_action(
                cx.listener(|this, _: &NewTemporaryChat, window, cx| {
                    this.new_chat(true, window, cx)
                }),
            )
            // ⌘W: with "Close to the menu bar" on, the window only hides.
            .on_action(cx.listener(|this, _: &CloseWindow, window, cx| {
                if crate::desktop::closes_to_menu_bar(cx) {
                    log::info!("close window: hiding the main window");
                    crate::desktop::hide_main(cx);
                } else {
                    this.leaving_screen(cx);
                    window.remove_window();
                }
            }))
            .on_action(
                cx.listener(|this, _: &OpenPalette, window, cx| this.toggle_palette(window, cx)),
            )
            .on_action(cx.listener(|this, a: &ChatMenu, window, cx| {
                let (id, command) = (a.chat_id.clone(), a.command.clone());
                this.sidebar
                    .update(cx, |s, cx| s.run(&id, command, window, cx));
            }))
            .on_action(
                cx.listener(|this, a: &crate::actions::HermesSwitchConnection, _, cx| {
                    let id = a.connection_id.clone();
                    let name = this
                        .stores
                        .hermes_admin
                        .read(cx)
                        .connections
                        .as_ref()
                        .and_then(|l| l.connections.iter().find(|c| c.id == id))
                        .map(|c| c.name.clone());
                    crate::stores::hermes_admin::activate(&this.stores, &id, cx);
                    if let Some(name) = name {
                        let text = cx.l10n().desktop_hermes_using_connection(&name);
                        this.stores.toasts.update(cx, |t, cx| {
                            t.show(conduit_protocol::NoticeLevel::Success, text, cx)
                        });
                    }
                }),
            )
            .on_action(cx.listener(
                |this, a: &crate::views::account_menu::AccountMenuPick, window, cx| {
                    crate::views::account_menu::run(&this.stores, a, window, cx);
                },
            ))
            .on_action(
                cx.listener(|_, _: &crate::actions::OpenHermesSettings, _, cx| {
                    crate::open_settings(Some(crate::views::settings::Tab::Hermes), cx);
                }),
            )
            .on_action(cx.listener(|this, a: &HermesMenu, window, cx| {
                let (id, command) = (a.session_id.clone(), a.command);
                this.run_hermes(&id, command, window, cx);
            }))
            .on_action(cx.listener(
                |this, a: &crate::views::hermes_rooms::RoomMenu, window, cx| {
                    crate::views::hermes_rooms::run(
                        &this.stores,
                        &a.room_id,
                        a.command,
                        window,
                        cx,
                    );
                },
            ))
            .on_action(
                cx.listener(|this, a: &crate::views::hermes_rooms::OpenBotChat, _, cx| {
                    crate::views::hermes_rooms::open_bot(&this.stores, &a.name, cx);
                }),
            )
            .on_action(cx.listener(|this, a: &MoveSelected, window, cx| {
                let folder = a.folder_id.clone();
                this.sidebar
                    .update(cx, |s, cx| s.bulk(BulkChatAction::Move, folder, window, cx));
            }))
            .on_action(cx.listener(|this, a: &ActOnSelected, window, cx| {
                let action = a.action;
                this.sidebar
                    .update(cx, |s, cx| s.bulk(action, None, window, cx));
            }))
            // The Chats heading's menu.
            .on_action(
                cx.listener(|this, a: &crate::views::sidebar::ShowChats, _, cx| {
                    let shown = a.shown;
                    this.sidebar
                        .update(cx, |s, cx| s.set_chats_shown(shown, cx));
                }),
            )
            .on_action(
                cx.listener(|this, _: &crate::views::sidebar::MarkAllChatsRead, _, cx| {
                    this.sidebar.update(cx, |s, cx| s.mark_all_chats_read(cx));
                }),
            )
            .on_action(cx.listener(
                |this, _: &crate::views::sidebar::MarkAllHermesRead, _, cx| {
                    this.sidebar.update(cx, |s, cx| s.mark_all_hermes_read(cx));
                },
            ))
            .on_action(
                cx.listener(|this, _: &crate::views::sidebar::SelectChats, window, cx| {
                    this.sidebar.update(cx, |s, cx| s.select_chats(window, cx));
                }),
            )
            // Hermes's filter menu (the sidebar's Conversations heading).
            .on_action(
                cx.listener(|this, a: &crate::views::sidebar::HermesListFilter, _, cx| {
                    let (filter, on) = (a.filter, a.on);
                    this.sidebar
                        .update(cx, |s, cx| s.set_hermes_filter(filter, on, cx));
                }),
            )
            // A channel's menu (the sidebar's row, the pane's More), a
            // message's, and New Channel….
            .on_action(cx.listener(
                |this, a: &crate::views::channels::ChannelMenu, window, cx| {
                    let shown = this
                        .area_pane
                        .read(cx)
                        .channel
                        .clone()
                        .and_then(|p| p.read(cx).summary(cx));
                    crate::views::channels::run_channel_command(&this.stores, a, shown, window, cx)
                },
            ))
            .on_action(cx.listener(
                |this, a: &crate::views::channels::MessageMenu, window, cx| {
                    if let Some(pane) = this.area_pane.read(cx).channel.clone() {
                        pane.update(cx, |p, cx| p.run_message(a, window, cx));
                    }
                },
            ))
            // File › New Channel… and the sidebar's +: greyed where the
            // account may not make one (no handler answers it then).
            .when(makes_channels, |d| {
                d.on_action(cx.listener(
                    |this, _: &crate::views::channels::NewChannel, window, cx| {
                        crate::views::channels::form::open_new(this.stores.clone(), window, cx)
                    },
                ))
            })
            .on_action(cx.listener(|this, a: &FolderMenu, window, cx| {
                let (id, command) = (a.folder_id.clone(), a.command.clone());
                this.sidebar
                    .update(cx, |s, cx| s.run_folder(&id, command, window, cx));
            }))
            .when(can_go_back, |d| {
                d.on_action(cx.listener(|this, _: &GoBack, _, cx| this.go(true, cx)))
            })
            .when(can_go_forward, |d| {
                d.on_action(cx.listener(|this, _: &GoForward, _, cx| this.go(false, cx)))
            })
            .when(shows_main, |d| {
                d
                    // Go › Move Focus to Next and Previous Area: the window's
                    // next or previous stop, as Tab and Shift-Tab, out of a
                    // view that keeps Tab (the terminal's console) too.
                    .on_action(cx.listener(
                        |_, _: &crate::actions::MoveFocusToNextArea, window, cx| {
                            window.focus_next(cx);
                        },
                    ))
                    .on_action(cx.listener(
                        |_, _: &crate::actions::MoveFocusToPreviousArea, window, cx| {
                            window.focus_prev(cx);
                        },
                    ))
                    .on_action(cx.listener(|this, a: &GoToSection, window, cx| {
                        this.go_to_section(a.index, window, cx)
                    }))
                    .on_action(cx.listener(|this, _: &FindChats, window, cx| this.find(window, cx)))
                    // A Hermes session is no stored chat (no Chat menu
                    // gate): the pane checks it has a context window.
                    .on_action(cx.listener(
                        |this, _: &crate::actions::ShowContextUsage, window, cx| {
                            this.chat_pane.update(cx, |p, cx| {
                                p.show_context_usage(window, cx);
                            });
                        },
                    ))
                    .on_action(
                        cx.listener(|this, _: &crate::actions::CompactChat, window, cx| {
                            this.chat_pane
                                .update(cx, |p, cx| p.compact_chat(window, cx));
                        }),
                    )
                    .on_action(cx.listener(
                        |this, _: &crate::actions::ShowCheckpoints, window, cx| {
                            this.chat_pane.update(cx, |p, cx| {
                                p.show_checkpoints(window, cx);
                            });
                        },
                    ))
                    .on_action(cx.listener(|this, _: &NextChat, _, cx| this.step_chat(true, cx)))
                    .on_action(
                        cx.listener(|this, _: &PreviousChat, _, cx| this.step_chat(false, cx)),
                    )
            })
            // File › New Room… (and the Rooms heading's "+" and menus).
            .when(makes_rooms, |d| {
                d.on_action(cx.listener(
                    |this, _: &crate::views::hermes_rooms::NewRoom, window, cx| {
                        crate::views::hermes_room_sheets::open_create(
                            this.stores.clone(),
                            window,
                            cx,
                        );
                    },
                ))
            })
            // File › New Folder (and the sidebar list's own menu).
            .when(makes_folders, |d| {
                d.on_action(
                    cx.listener(|this, _: &NewFolder, window, cx| this.new_folder(window, cx)),
                )
            })
            .when(findable, |d| {
                d.on_action(cx.listener(|this, _: &FindInChat, window, cx| {
                    this.chat_pane.update(cx, |p, cx| p.open_find(window, cx));
                }))
                .on_action(cx.listener(|this, _: &FindNext, window, cx| {
                    this.chat_pane
                        .update(cx, |p, cx| p.find_step(true, window, cx));
                }))
                .on_action(cx.listener(|this, _: &FindPrevious, window, cx| {
                    this.chat_pane
                        .update(cx, |p, cx| p.find_step(false, window, cx));
                }))
            })
            // The Chat menu: available only with a chat open that takes
            // changes, and what that chat offers.
            .when(acts(ChatCommand::Rename), |d| {
                d.on_action(cx.listener(|this, _: &RenameChat, window, cx| {
                    this.chat_command(|_| ChatCommand::Rename, window, cx)
                }))
            })
            .when(acts(ChatCommand::Pin), |d| {
                d.on_action(cx.listener(|this, _: &TogglePinChat, window, cx| {
                    this.chat_command(
                        |c| {
                            if c.pinned {
                                ChatCommand::Unpin
                            } else {
                                ChatCommand::Pin
                            }
                        },
                        window,
                        cx,
                    )
                }))
            })
            .when(acts(archive), |d| {
                d.on_action(cx.listener(|this, _: &ArchiveChat, window, cx| {
                    this.chat_command(
                        |c| {
                            if c.archived {
                                ChatCommand::Unarchive
                            } else {
                                ChatCommand::Archive
                            }
                        },
                        window,
                        cx,
                    )
                }))
            })
            .when(acts(ChatCommand::Delete), |d| {
                d.on_action(cx.listener(|this, _: &DeleteChat, window, cx| {
                    this.chat_command(|_| ChatCommand::Delete, window, cx)
                }))
            })
            .when(offered.share && acts(ChatCommand::Share), |d| {
                d.on_action(cx.listener(|this, _: &ShareChat, window, cx| {
                    this.chat_command(|_| ChatCommand::Share, window, cx)
                }))
            })
            .when(offered.mark_unread && acts(ChatCommand::MarkUnread), |d| {
                d.on_action(cx.listener(|this, _: &MarkChatUnread, window, cx| {
                    this.chat_command(
                        |c| {
                            if c.unread {
                                ChatCommand::MarkRead
                            } else {
                                ChatCommand::MarkUnread
                            }
                        },
                        window,
                        cx,
                    )
                }))
            })
            .when(
                offered.generate_title && acts(ChatCommand::GenerateTitle),
                |d| {
                    d.on_action(cx.listener(|this, _: &GenerateChatTitle, window, cx| {
                        this.chat_command(|_| ChatCommand::GenerateTitle, window, cx)
                    }))
                },
            )
            .when(acts(ChatCommand::Duplicate), |d| {
                d.on_action(cx.listener(|this, _: &DuplicateChat, window, cx| {
                    this.chat_command(|_| ChatCommand::Duplicate, window, cx)
                }))
            })
            .when(
                (offered.export
                    && acts(ChatCommand::Export(
                        conduit_protocol::ChatExportFormat::Json,
                    )))
                    || (read_only_export && !choosing),
                |d| {
                    d.on_action(cx.listener(|this, a: &ExportChatAs, window, cx| {
                        let command = ChatCommand::Export(a.format);
                        match this.read_only_export(cx) {
                            Some(id) => this
                                .sidebar
                                .update(cx, |s, cx| s.run(&id, command, window, cx)),
                            None => this.chat_command(move |_| command, window, cx),
                        }
                    }))
                },
            )
            .when(chat_menu && self.chat_pane.read(cx).branches(cx), |d| {
                d.on_action(cx.listener(|this, _: &ShowBranches, window, cx| {
                    this.chat_pane.update(cx, |p, cx| {
                        p.show_branches(window, cx);
                    });
                }))
            })
            .when(chat_menu, |d| {
                d.on_action(cx.listener(|this, a: &MoveChatTo, window, cx| {
                    let folder = a.folder_id.clone();
                    this.chat_command(
                        move |_| match folder {
                            Some(f) => ChatCommand::MoveTo(f),
                            None => ChatCommand::RemoveFromFolder,
                        },
                        window,
                        cx,
                    )
                }))
            })
            // Regenerate: with an answer to run again, and not in a chat a
            // coding agent answers, which takes only new messages at its end.
            .when(
                chat_menu && self.chat_pane.read(cx).can_regenerate_last(cx),
                |d| {
                    d.on_action(cx.listener(|this, _: &RegenerateLastAnswer, _, cx| {
                        this.chat_pane.update(cx, |p, cx| p.regenerate_last(cx));
                    }))
                },
            )
            // Save Chat: a temporary chat with messages is open.
            .when(self.chat_pane.read(cx).can_save_temporary(cx), |d| {
                d.on_action(cx.listener(|this, _: &SaveTemporaryChat, window, cx| {
                    this.chat_pane
                        .update(cx, |p, cx| p.save_temporary(window, cx));
                }))
            })
            .when(asks_conduit, |d| {
                d.on_action(cx.listener(|this, _: &AskConduit, window, cx| {
                    this.chat_pane.update(cx, |p, cx| p.ask_conduit(window, cx));
                }))
            })
            .when(reads_aloud, |d| {
                d.on_action(cx.listener(|this, _: &ReadAloud, _, cx| {
                    this.chat_pane.update(cx, |p, cx| p.read_aloud_last(cx));
                }))
            })
            // Start Voice Call, or End Voice Call while one is on.
            .when(calls, |d| {
                d.on_action(cx.listener(|this, _: &VoiceCall, _, cx| {
                    this.chat_pane.update(cx, |p, cx| p.toggle_call(cx));
                }))
            })
            // ⌘I is Get Info: the chat's settings (the sidebar's list takes
            // it first for a folder its keyboard is on).
            .when(chat_settings, |d| {
                d.on_action(cx.listener(|this, _: &ChatSettings, window, cx| {
                    this.chat_pane
                        .update(cx, |p, cx| p.open_chat_settings(window, cx));
                }))
            })
            .when(tool_settings, |d| {
                d.on_action(cx.listener(|this, _: &ToolSettings, window, cx| {
                    this.chat_pane
                        .update(cx, |p, cx| p.open_tool_settings(window, cx));
                }))
            })
            .map(|d| crate::menus::app_commands(d, &settings, &speech, cx))
            .relative()
            .size_full()
            // Inline web views drawn this frame (embeds in the transcript)
            // are counted between these two; the rest hide.
            .child(crate::views::chat::inline_web::frame_start())
            .child(content)
            .children(approvals)
            .children(toasts)
            .children(banner)
            .child(crate::views::chat::inline_web::frame_end());
        match chrome {
            Some(c) => ClientFrame::new(
                c.style,
                c.decorations,
                c.maximized,
                window.is_window_active(),
                root,
            )
            .into_any_element(),
            None => root.into_any_element(),
        }
    }
}

impl MainWindow {
    /// The window's chrome this frame, off the Mac: ☰, the window controls
    /// as the desktop lays them out, and who draws the frame.
    fn chrome(&self, window: &Window, cx: &App) -> Option<Chrome> {
        let menu = self.main_menu.clone()?;
        let style = menu.read(cx).style();
        let offered = window.window_controls();
        let buttons = match style {
            ChromeStyle::Windows => ButtonLayout::windows(),
            ChromeStyle::Gnome => cx
                .button_layout()
                .map(|l| ButtonLayout::from_gpui(l, offered.minimize, offered.maximize))
                .unwrap_or_else(ButtonLayout::gnome),
        };
        let l = cx.l10n();
        Some(Chrome {
            style,
            buttons,
            decorations: window.window_decorations(),
            maximized: window.is_maximized(),
            menu,
            labels: control_labels(style, l),
            title: l.app_title().into(),
            // As File › Close Window (which may only hide it).
            on_close: Some(std::rc::Rc::new(|_, window, cx| {
                window.dispatch_action(Box::new(CloseWindow), cx)
            })),
        })
    }
}

/// Whether ⌥⌘↩ / ⌥⌘⌫ may answer the open chat's prompt card: only while
/// the chat pane is on screen.
fn answers_chat_prompt(shows_main: bool, shows_chat: bool) -> bool {
    shows_main && shows_chat
}

/// The window controls' names, in each platform's words.
pub(crate) fn control_labels(style: ChromeStyle, l: &crate::l10n::L10n) -> ControlLabels {
    ControlLabels {
        minimize: l.desktop_minimize_window().into(),
        maximize: l.desktop_maximize_window().into(),
        restore: match style {
            ChromeStyle::Windows => l.desktop_restore_down(),
            ChromeStyle::Gnome => l.desktop_restore_window(),
        }
        .into(),
        close: l.desktop_close_window().into(),
    }
}

#[cfg(test)]
mod control_label_tests {
    use super::{ChromeStyle, control_labels};
    use crate::l10n::L10n;

    #[test]
    fn windows_names_its_restore_button_restore_down_and_gnome_restore() {
        let en = L10n::new("en");
        assert_eq!(
            control_labels(ChromeStyle::Windows, &en).restore,
            "Restore Down"
        );
        assert_eq!(control_labels(ChromeStyle::Gnome, &en).restore, "Restore");
        // In Windows' own words for the language.
        let de = L10n::new("de");
        assert_eq!(
            control_labels(ChromeStyle::Windows, &de).restore,
            "Verkleinern"
        );
        assert_eq!(
            control_labels(ChromeStyle::Gnome, &de).restore,
            "Wiederherstellen"
        );
    }
}

#[cfg(test)]
mod material_tests {
    use super::{MaterialHold, MaterialStep};

    #[test]
    fn the_material_leaves_only_after_frames_without_the_sidebar() {
        let mut hold = MaterialHold::default();
        assert_eq!(hold.step(Some(260.), false), MaterialStep::Sync(Some(260.)));
        assert_eq!(hold.step(Some(260.), true), MaterialStep::Sync(Some(260.)));
        // The sidebar went (Reduce Motion's instant hide): kept up while the
        // frames without it reach the screen, then taken off.
        for _ in 0..MaterialHold::FRAMES {
            assert_eq!(hold.step(None, true), MaterialStep::Hold);
        }
        assert_eq!(hold.step(None, true), MaterialStep::Sync(None));
        assert_eq!(hold.step(None, false), MaterialStep::Sync(None));
        // Back before it left: it stays, and the next hide waits again.
        assert_eq!(hold.step(None, true), MaterialStep::Hold);
        assert_eq!(hold.step(Some(260.), true), MaterialStep::Sync(Some(260.)));
        assert_eq!(hold.step(None, true), MaterialStep::Hold);
    }
}

#[cfg(test)]
mod approvals_tests {
    #[test]
    fn a_request_floats_over_every_pane_but_the_chats() {
        assert!(!super::floats_approvals(true, true));
        assert!(
            super::floats_approvals(true, false),
            "a note hides a chat's request"
        );
        assert!(super::floats_approvals(false, false));
    }

    #[test]
    fn a_hidden_chats_prompt_never_takes_the_shortcut() {
        assert!(super::answers_chat_prompt(true, true));
        assert!(
            !super::answers_chat_prompt(true, false),
            "a note's pane answered the chat"
        );
        assert!(!super::answers_chat_prompt(false, false));
    }
}

/// The menu bar greys an action item only when no handler on the focus path
/// answers its action (AppKit's validation asks GPUI, which ignores the
/// item's `disabled`), so these check the window itself.
#[cfg(test)]
pub(crate) mod chat_menu_tests {
    mod main_name;

    use chrono::Local;
    use gpui_kit::{Action, Entity, TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sidebar_keys::Pick;

    /// Two chats whose menus offer everything, one whose menu offers
    /// nothing, an archived one, another user's (read-only), and a folder.
    /// Only A has branches.
    pub(crate) fn chats() -> FakeDaemon {
        use conduit_protocol::methods;
        let now = Local::now().timestamp_millis();
        let all = serde_json::json!({
            "share": true, "duplicate": true, "move": true,
            "markUnread": true, "generateTitle": true, "export": true,
        });
        let chats = serde_json::json!([
            {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now, "menu": all},
            {"id": "chat-b", "title": "Bread starter", "updatedAtMs": now - 1, "menu": all},
            {"id": "chat-c", "title": "Kiln notes", "updatedAtMs": now - 2},
            {"id": "chat-d", "title": "Old maps", "updatedAtMs": now - 3, "archived": true, "menu": all},
            {"id": "chat-e", "title": "Shared survey", "updatedAtMs": now - 4, "readOnly": true,
             "menu": {"export": true}},
        ]);
        let list: conduit_protocol::ChatList = serde_json::from_value(serde_json::json!({
            "chats": chats,
            "folders": [{"id": "recipes", "name": "Recipes", "canWrite": true}],
        }))
        .unwrap();
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list);
        daemon.on::<methods::ChatsGet>(move |params| {
            let summary = chats
                .as_array()
                .and_then(|c| c.iter().find(|c| c["id"] == params["id"]))
                .cloned();
            Ok(
                serde_json::json!({"chat": summary.map(|summary| serde_json::json!({
                    "abilities": {"branch": summary["id"] == "chat-a"},
                    "summary": summary,
                }))}),
            )
        });
        daemon
    }

    /// ⌘1… keep 0.2.0's order (Chats, Hermes, Notes, Terminal, Channels,
    /// Workspace, Calendar, Scheduled Tasks, each the account has), for
    /// each setup; a destination's number opens its row's pane, and a
    /// number past the last does nothing.
    #[gpui_kit::test]
    fn each_go_shortcut_lands_on_the_row_it_names(cx: &mut TestAppContext) {
        use crate::stores::navigation::{AreaItem, Selection};
        use crate::views::sidebar_keys::KeyRow;
        use conduit_protocol::Capabilities;
        let daemon = chats();
        let (stores, _settings, view, vcx) = bench_with_settings(&daemon, cx);
        let set = |caps: Capabilities, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(caps);
                cx.notify();
            });
            vcx.run_until_parked();
        };
        let go = |n: usize, vcx: &mut VisualTestContext| {
            view.update_in(vcx, |v, window, cx| v.go_to_section(n, window, cx));
            vcx.run_until_parked();
            let cursor = view.read_with(vcx, |v, cx| v.sidebar.read(cx).cursor().cloned());
            let shown = stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone());
            (cursor, shown)
        };
        // An Open WebUI user with Notes, Calendar and Channels.
        set(
            Capabilities {
                notes: true,
                calendar: true,
                channels: true,
                ..Default::default()
            },
            vcx,
        );
        // ⌘1: the chats sit under their own headings (no Chats heading):
        // the keyboard lands on a chat, the one on screen here.
        assert_eq!(go(1, vcx).0, Some(KeyRow::Chat("chat-a".into())));
        // Notes' number opens every note: its section may be hidden.
        assert_eq!(
            go(2, vcx),
            (
                Some(KeyRow::Top(TopRow::Notes)),
                Selection::Area(AreaItem::AllNotes)
            )
        );
        // Channels is a destination row, its channels under it.
        assert_eq!(go(3, vcx).0, Some(KeyRow::Top(TopRow::Channels)));
        assert_eq!(
            go(4, vcx),
            (
                Some(KeyRow::Top(TopRow::Calendar)),
                Selection::Area(AreaItem::Calendar)
            )
        );
        let before = go(4, vcx);
        assert_eq!(go(5, vcx), before, "⌘5 names nothing");
        // A destination's number ends a search, as a section's does.
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| {
            s.search
                .update(cx, |i, cx| i.set_value("bread", window, cx));
        });
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("bread", cx));
        assert!(stores.chat_list.read_with(vcx, |c, _| c.is_searching()));
        go(2, vcx);
        assert!(
            !stores.chat_list.read_with(vcx, |c, _| c.is_searching()),
            "⌘2 (Notes) stayed on the search's chats"
        );
        // Without Notes, Calendar is ⌘2, as it was in 0.2.0.
        set(
            Capabilities {
                calendar: true,
                ..Default::default()
            },
            vcx,
        );
        assert_eq!(go(2, vcx).0, Some(KeyRow::Top(TopRow::Calendar)));
        // LibreChat or Direct: no other area; ⌘1 is Chats (beside the
        // fixture's folder, its chats under their own headings) and ⌘2
        // names nothing.
        set(Capabilities::default(), vcx);
        let chats = go(1, vcx);
        assert!(matches!(chats.0, Some(KeyRow::Chat(_))), "{chats:?}");
        assert_eq!(go(2, vcx), chats);
    }

    /// The destination rows are the list's own rows, one area for moving
    /// between areas: with the keyboard on one, Next Area and Tab leave the
    /// sidebar (as from any row) and Previous Area comes back to it; from
    /// the search field Next Area leaves too, Tab reaches the list, and
    /// Shift-Tab from the list reaches the field while it is open.
    #[gpui_kit::test]
    fn the_destination_rows_and_the_list_are_one_area_for_focus_moves(cx: &mut TestAppContext) {
        use crate::actions::{MoveFocusToNextArea, MoveFocusToPreviousArea};
        use crate::stores::navigation::Area;
        use crate::views::sidebar_keys::KeyRow;
        use crate::views::sidebar_model::TopRow;
        use conduit_protocol::Capabilities;
        let daemon = chats();
        let (stores, _settings, view, vcx) = bench_with_settings(&daemon, cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(Capabilities {
                notes: true,
                calendar: true,
                ..Default::default()
            });
            cx.notify();
        });
        vcx.run_until_parked();
        // Focus listeners hear an active window only.
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        // Where focus is: the list, the search field, or outside the
        // sidebar's source list.
        let at = |vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| {
                let s = sidebar.read(cx);
                let search = gpui_kit::Focusable::focus_handle(s.search.read(cx), cx);
                if s.list_focus.is_focused(window) {
                    "list"
                } else if search.is_focused(window) {
                    "search"
                } else {
                    "outside"
                }
            })
        };
        let step = |action: Box<dyn Action>, vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.update(|window, cx| window.dispatch_action(action, cx));
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        };
        let cursor =
            |vcx: &mut VisualTestContext| sidebar.read_with(vcx, |s, _| s.cursor().cloned());
        sidebar.update_in(vcx, |s, window, cx| s.go_to_top(TopRow::Notes, window, cx));
        vcx.run_until_parked();
        assert_eq!(at(vcx), "list");
        step(Box::new(MoveFocusToNextArea), vcx);
        assert_eq!(
            at(vcx),
            "outside",
            "Next Area from a destination row stayed in the sidebar"
        );
        step(Box::new(MoveFocusToPreviousArea), vcx);
        assert_eq!(at(vcx), "list", "Previous Area came back somewhere else");
        assert_eq!(
            cursor(vcx),
            Some(KeyRow::Top(TopRow::Notes)),
            "the cursor left its destination row"
        );
        // Tab from a destination row (the window's own Tab): as from the
        // list.
        let tab = |forward: bool, vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.update(|window, cx| {
                if forward {
                    window.focus_next(cx)
                } else {
                    window.focus_prev(cx)
                }
            });
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        };
        sidebar.update_in(vcx, |s, window, cx| s.go_to_top(TopRow::Notes, window, cx));
        vcx.run_until_parked();
        tab(true, vcx);
        assert_eq!(at(vcx), "outside");
        // The search field, open: Next Area leaves the sidebar; Tab reaches
        // the list, and Tab again leaves (no loop back up).
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        assert_eq!(at(vcx), "search");
        step(Box::new(MoveFocusToNextArea), vcx);
        assert_eq!(
            at(vcx),
            "outside",
            "Next Area from search stayed in the sidebar"
        );
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        tab(true, vcx);
        assert_eq!(at(vcx), "list", "Tab from search went somewhere else");
        // Shift-Tab from the list: the open search field.
        tab(false, vcx);
        assert_eq!(at(vcx), "search");
        tab(true, vcx);
        tab(true, vcx);
        assert_eq!(at(vcx), "outside", "Tab from the list looped back");
        // From a list row: out, and back to the list.
        sidebar.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
        vcx.run_until_parked();
        assert_eq!(at(vcx), "list");
        step(Box::new(MoveFocusToNextArea), vcx);
        assert_eq!(at(vcx), "outside");
        step(Box::new(MoveFocusToPreviousArea), vcx);
        assert_eq!(at(vcx), "list");
        assert!(!matches!(cursor(vcx), Some(KeyRow::Top(_))));
    }

    /// A destination row always opens its page, and the page shows the
    /// destination once there is something to show: the workspace once its
    /// sections are known, the terminal once a server can open.
    #[gpui_kit::test]
    fn a_destination_page_shows_its_content_once_known(cx: &mut TestAppContext) {
        use crate::stores::navigation::{Area, AreaItem, Selection, WorkspaceSection};
        use conduit_protocol::Capabilities;
        let daemon = chats();
        let (stores, _settings, view, vcx) = bench_with_settings(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        let shown = |vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone())
        };
        // The server status says Workspace, the section flags are not in.
        let caps = |sections: bool| Capabilities {
            workspace: true,
            workspace_prompts: sections,
            terminal: true,
            ..Default::default()
        };
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(caps(false));
            cx.notify();
        });
        stores.areas.update(vcx, |a, _| a.terminals = None);
        vcx.run_until_parked();
        sidebar.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Workspace, window, cx)
        });
        assert_eq!(shown(vcx), Selection::Area(AreaItem::WorkspaceSections));
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(caps(true));
            cx.notify();
        });
        assert_eq!(
            shown(vcx),
            Selection::Area(AreaItem::Workspace(WorkspaceSection::Prompts))
        );
        sidebar.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Terminal, window, cx)
        });
        assert_eq!(shown(vcx), Selection::Area(AreaItem::TerminalServers));
        stores.areas.update(vcx, |a, cx| {
            a.failed.remove(&Area::Terminal);
            a.terminals = Some(vec![conduit_protocol::TerminalServerDto {
                id: "box".into(),
                name: "Box".into(),
                kind: "system".into(),
                requires_saved_chat: false,
                device: false,
            }]);
            cx.notify();
        });
        assert_eq!(
            shown(vcx),
            Selection::Area(AreaItem::Terminal("box".into()))
        );
    }

    /// The workspace switcher's pop-up form sends its choice from a native
    /// menu, from wherever focus is: often nowhere in the main window (the
    /// sidebar's rows take none), where the window's own handlers are never
    /// reached. The choice opens the section all the same.
    #[gpui_kit::test]
    fn a_section_picked_from_the_pop_up_opens_wherever_focus_is(cx: &mut TestAppContext) {
        use crate::stores::navigation::{AreaItem, Selection, WorkspaceSection::*};
        use crate::views::panes::workspace::ShowWorkspaceSection;
        let daemon = chats();
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores.clone(), settings, view, vcx);
        vcx.update(|_, cx| crate::register_actions(cx));
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Workspace(Tools), cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| cx.dispatch_action(&ShowWorkspaceSection(Knowledge)));
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            Selection::Area(AreaItem::Workspace(Knowledge))
        );
    }

    /// Back to a workspace section the account may no longer manage shows
    /// the section the Workspace row would open instead, and the selection
    /// (which the switcher marks) says the same.
    #[gpui_kit::test]
    fn back_to_a_withdrawn_workspace_section_shows_an_allowed_one(cx: &mut TestAppContext) {
        use crate::stores::navigation::{AreaItem, Selection, WorkspaceSection::*};
        use conduit_protocol::Capabilities;
        let daemon = chats();
        let (stores, _settings, view, vcx) = bench_with_settings(&daemon, cx);
        let set = |tools: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(Capabilities {
                    workspace: true,
                    workspace_models: true,
                    workspace_knowledge: true,
                    workspace_tools: tools,
                    ..Default::default()
                });
                cx.notify();
            });
            vcx.run_until_parked();
        };
        set(true, vcx);
        for section in [Tools, Models] {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::Workspace(section), cx));
            vcx.run_until_parked();
        }
        set(false, vcx);
        view.update(vcx, |v, cx| v.go(true, cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            Selection::Area(AreaItem::Workspace(Models))
        );
    }

    /// The sidebar's trailing edge: a drag sets its width (kept, and the
    /// content takes the rest), a double-click puts back the default, and
    /// a window too narrow for the kept width shows less until it widens.
    #[gpui_kit::test]
    fn the_sidebars_edge_drags_resets_and_gives_way_to_a_narrow_window(cx: &mut TestAppContext) {
        use gpui_kit::{Modifiers, MouseButton, MouseDownEvent, MouseUpEvent, point, size};
        let daemon = chats();
        let (_stores, view, vcx) = bench(&daemon, cx);
        vcx.simulate_resize(size(px(1280.), px(860.)));
        vcx.run_until_parked();
        let layout = view.read_with(vcx, |v, _| v.layout.clone());
        let shown = |vcx: &mut VisualTestContext| {
            view.update(vcx, |_, cx| cx.notify());
            vcx.run_until_parked();
            vcx.update(|_, cx| SidebarWidth::of(cx))
        };
        let kept =
            |vcx: &mut VisualTestContext| layout.read_with(vcx, |l, _| l.state.sidebar_width);
        let default = vcx.update(|_, cx| cx.conduit().metrics.sidebar_width);
        assert_eq!(shown(vcx), default);
        let none = Modifiers::default();
        let at = |x: f32| point(px(x), px(400.));
        vcx.simulate_mouse_down(at(default), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(340.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_up(at(340.), MouseButton::Left, none);
        vcx.run_until_parked();
        assert_eq!(kept(vcx), Some(340.));
        assert_eq!(shown(vcx), 340.);
        // Past the widest: stops there.
        vcx.simulate_mouse_down(at(340.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(900.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_up(at(900.), MouseButton::Left, none);
        vcx.run_until_parked();
        assert_eq!(shown(vcx), crate::prefs::SIDEBAR_MAX_WIDTH);
        // A narrow window shows less; the kept width comes back with room.
        vcx.simulate_resize(size(px(720.), px(600.)));
        assert_eq!(shown(vcx), 720. - crate::prefs::SIDEBAR_CONTENT_MIN_WIDTH);
        assert_eq!(kept(vcx), Some(crate::prefs::SIDEBAR_MAX_WIDTH));
        vcx.simulate_resize(size(px(1280.), px(860.)));
        assert_eq!(shown(vcx), crate::prefs::SIDEBAR_MAX_WIDTH);
        // A double-click on the edge: the default again.
        let edge = crate::prefs::SIDEBAR_MAX_WIDTH;
        for _ in 0..1 {
            vcx.simulate_event(MouseDownEvent {
                button: MouseButton::Left,
                position: at(edge),
                modifiers: none,
                click_count: 2,
                first_mouse: false,
            });
            vcx.simulate_event(MouseUpEvent {
                button: MouseButton::Left,
                position: at(edge),
                modifiers: none,
                click_count: 2,
            });
        }
        vcx.run_until_parked();
        assert_eq!(kept(vcx), None);
        assert_eq!(shown(vcx), default);
    }

    /// The main window going full screen (F11, View › Enter Full Screen)
    /// reaches the View menu: its bounds change while the window is being
    /// updated, and the menus read the main window.
    #[gpui_kit::test]
    fn going_full_screen_reaches_the_view_menu(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores, settings, view, vcx);
        vcx.update(|window, _| window.toggle_fullscreen());
        vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1280.), gpui_kit::px(800.)));
        vcx.run_until_parked();
        assert!(
            vcx.cx.update(|cx| crate::menus::menu_state(cx).full_screen),
            "the View menu still offers Enter Full Screen"
        );
    }

    /// A link to a thread, clicked: its channel opens in the main window with
    /// the thread beside it.
    #[gpui_kit::test]
    fn a_clicked_link_to_a_thread_opens_it_in_its_channel(cx: &mut TestAppContext) {
        use conduit_protocol::{ChannelLinkTarget, methods};
        let daemon = chats();
        daemon.returns::<methods::ChannelsResolveLink>(ChannelLinkTarget {
            channel_id: Some("c1".into()),
            thread_id: Some("m7".into()),
        });
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores, settings, view.clone(), vcx);
        vcx.cx
            .update(|cx| crate::views::channels::link::clicked("/channels/c1?thread=m7", true, cx));
        vcx.run_until_parked();
        let threads: Vec<_> = daemon
            .calls::<methods::ChannelsMessages>()
            .into_iter()
            .filter(|c| c["parentId"] == "m7" && c["channelId"] == "c1")
            .collect();
        assert_eq!(threads.len(), 1);
        view.read_with(vcx, |v, cx| {
            assert!(v.area_pane.read(cx).channel.is_some());
        });
    }

    /// `conduit://clipboard`, then a chat link, in one batch: the chat
    /// opened after the new chat keeps its own draft, and the clipboard's
    /// text goes nowhere (its new chat isn't shown any more).
    #[gpui_kit::test]
    fn a_link_after_a_new_chat_in_one_batch_keeps_its_own_draft(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores.clone(), settings, view.clone(), vcx);
        vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(
            "Copied packing list".into(),
        ));
        // From the app, as a link arrives: inside `vcx.update` the window is
        // taken, and the request can't reach the main view.
        vcx.cx
            .update(|cx| crate::desktop::handle_urls(vec!["conduit://clipboard".into()], cx));
        vcx.run_until_parked();
        let text = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.read(cx).text(cx))
        };
        assert_eq!(text(vcx), "Copied packing list", "alone, it lands");
        vcx.cx.update(|cx| {
            crate::desktop::handle_urls(
                vec!["conduit://clipboard".into(), "conduit://chat/chat-a".into()],
                cx,
            )
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(stores.navigation.read(cx).selected_chat(), Some("chat-a"));
            assert_eq!(v.chat_pane.read(cx).composer.read(cx).text(cx), "");
        });
    }

    /// `conduit://clipboard`, then `conduit://new?q=Later`, in one batch: the
    /// clipboard's request starts the new chat over as it comes in, so its
    /// late start-over never takes the later request's text away.
    #[gpui_kit::test]
    fn a_new_chat_link_after_the_clipboard_in_one_batch_keeps_its_text(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores, settings, view.clone(), vcx);
        vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(
            "Copied packing list".into(),
        ));
        vcx.cx.update(|cx| {
            crate::desktop::handle_urls(
                vec!["conduit://clipboard".into(), "conduit://new?q=Later".into()],
                cx,
            )
        });
        vcx.run_until_parked();
        let text = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.read(cx).text(cx));
        assert!(
            text.ends_with("Later"),
            "the later link's text was lost: {text:?}"
        );
    }

    type Drafts = std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, String>>>;

    /// Drafts kept as the daemon keeps them: `drafts.save` stores a draft's
    /// text by its chat and folder, and `drafts.get` reads it back.
    fn keep_drafts(daemon: &FakeDaemon) -> Drafts {
        use conduit_protocol::methods;
        let stored = Drafts::default();
        let key = |p: &serde_json::Value| format!("{}/{}", p["chatId"], p["folderId"]);
        let saving = stored.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            let text = p["text"].as_str().unwrap_or_default().to_string();
            saving.lock().unwrap().insert(key(p), text.clone());
            Ok(serde_json::json!({"text": text, "stored": true}))
        });
        let reading = stored.clone();
        daemon.on::<methods::DraftsGet>(move |p| {
            let text = reading.lock().unwrap().get(&key(p)).cloned();
            Ok(serde_json::json!({"text": text.unwrap_or_default(), "stored": true}))
        });
        stored
    }

    /// The new chat's stored draft (no chat yet, no folder).
    fn new_chats_draft(drafts: &Drafts) -> Option<String> {
        drafts.lock().unwrap().get("null/null").cloned()
    }

    fn wait_past_saves(vcx: &mut VisualTestContext) {
        for _ in 0..2 {
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(500));
            vcx.run_until_parked();
        }
    }

    fn composer_text(
        pane: &Entity<crate::views::chat_pane::ChatPane>,
        vcx: &mut VisualTestContext,
    ) -> String {
        pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
    }

    /// Whether Send would send (online: the bench has no connection).
    fn sends(
        pane: &Entity<crate::views::chat_pane::ChatPane>,
        vcx: &mut VisualTestContext,
    ) -> bool {
        pane.update_in(vcx, |p, _, cx| {
            p.composer.update(cx, |c, _| c.offline = false);
            p.composer.read(cx).can_send(cx)
        })
    }

    /// a's window on a new chat with unsent words, saved as typing saves
    /// them, links taken as the app takes them.
    fn unsent_words<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (
        Drafts,
        Stores,
        Entity<crate::views::chat_pane::ChatPane>,
        &'a mut VisualTestContext,
    ) {
        let drafts = keep_drafts(daemon);
        daemon.returns::<conduit_protocol::methods::ModelsList>(
            serde_json::from_value(serde_json::json!({
                "models": [{"id": "m", "name": "M"}], "selectedId": "m"
            }))
            .unwrap(),
        );
        let (stores, settings, view, vcx) = bench_with_settings(daemon, cx);
        crate::install_main_for_test(stores.clone(), settings, view.clone(), vcx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        pane.update_in(vcx, |p, window, cx| {
            p.composer
                .update(cx, |c, cx| c.set_text("Unsent words", window, cx))
        });
        wait_past_saves(vcx);
        assert_eq!(new_chats_draft(&drafts).as_deref(), Some("Unsent words"));
        assert!(sends(&pane, vcx), "the unsent words could be sent");
        (drafts, stores, pane, vcx)
    }

    /// A fresh request (`conduit://clipboard`) that a chat link after it in
    /// the same batch drops leaves the new chat's unsent words as they were:
    /// never saved over, back in the box when the new chat shows again, and
    /// Send takes them.
    #[gpui_kit::test]
    fn a_dropped_fresh_request_keeps_the_new_chats_unsent_words(cx: &mut TestAppContext) {
        let daemon = chats();
        let (drafts, stores, pane, vcx) = unsent_words(&daemon, cx);
        vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(
            "Copied packing list".into(),
        ));
        vcx.cx.update(|cx| {
            crate::desktop::handle_urls(
                vec!["conduit://clipboard".into(), "conduit://chat/chat-a".into()],
                cx,
            )
        });
        wait_past_saves(vcx);
        assert_eq!(
            new_chats_draft(&drafts).as_deref(),
            Some("Unsent words"),
            "the unsent words were saved over"
        );
        stores
            .navigation
            .update(vcx, |n, cx| n.go_back(|_| true, cx));
        wait_past_saves(vcx);
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            crate::stores::navigation::Selection::New { temporary: false }
        );
        assert_eq!(composer_text(&pane, vcx), "Unsent words");
        assert!(
            sends(&pane, vcx),
            "Send still waits for the dropped request"
        );
    }

    /// A fresh request read under another account (Send Link's page, read
    /// while b was in charge) starts nothing over in a's new chat: its
    /// unsent words stay in the box and in storage, and Send takes them.
    #[gpui_kit::test]
    fn a_fresh_request_for_another_account_leaves_the_draft_alone(cx: &mut TestAppContext) {
        use crate::shell::deep_link::{Compose, OpenRequest, ReadUnder};
        let daemon = chats();
        let (drafts, _stores, pane, vcx) = unsent_words(&daemon, cx);
        let page = Compose {
            text: Some("Page read under b".into()),
            owner: Some(ReadUnder(Some("b".into()))),
            ..Compose::default()
        };
        vcx.cx
            .update(|cx| crate::desktop::open_request(OpenRequest::Compose(Box::new(page)), cx));
        wait_past_saves(vcx);
        assert_eq!(composer_text(&pane, vcx), "Unsent words");
        assert_eq!(new_chats_draft(&drafts).as_deref(), Some("Unsent words"));
        assert!(sends(&pane, vcx), "Send waits for b's page");
    }

    /// Open With's files are looked at off the UI thread; the user moves to
    /// Notes meanwhile: the files go nowhere, though the composer still
    /// holds the new chat's draft.
    #[gpui_kit::test]
    fn open_with_files_go_nowhere_after_a_move_to_notes(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, settings, view, vcx) = bench_with_settings(&daemon, cx);
        crate::install_main_for_test(stores.clone(), settings, view.clone(), vcx);
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        let _ = std::fs::create_dir_all(&dir);
        let file = dir.join("Packing list.txt");
        let _ = std::fs::write(&file, b"Tent, stove");
        let link = url::Url::from_file_path(&file).unwrap().to_string();
        let has_files = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |v, cx| {
                !v.chat_pane
                    .read(cx)
                    .composer_store
                    .read(cx)
                    .attachments
                    .is_empty()
            })
        };
        vcx.cx
            .update(|cx| crate::desktop::handle_urls(vec![link.clone()], cx));
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(crate::stores::navigation::AreaItem::AllNotes, cx)
        });
        vcx.run_until_parked();
        assert!(!has_files(vcx), "the files landed after the move to Notes");
        vcx.cx
            .update(|cx| crate::desktop::handle_urls(vec![link], cx));
        vcx.run_until_parked();
        assert!(has_files(vcx), "left alone, they land");
    }

    /// After Try the Demo or a sign-in, the main window takes over from
    /// the setup window with the composer focused, so typing goes into the
    /// chat (A1b: focus stayed on the window, and keys went nowhere).
    #[gpui_kit::test]
    fn taking_over_from_the_setup_window_focuses_the_composer(cx: &mut TestAppContext) {
        let daemon = chats();
        let (_, main, vcx) = bench(&daemon, cx);
        main.update_in(vcx, |m, window, cx| m.take_over(window, cx));
        vcx.run_until_parked();
        assert!(
            composer_focused(&main, vcx),
            "focus stayed on the window, not in the composer"
        );
    }

    /// A sign-in that comes back to another area (a note open as the
    /// session expired) leaves the composer alone: it isn't drawn, and keys
    /// sent to it would miss the area shown.
    #[gpui_kit::test]
    fn taking_over_on_another_area_leaves_the_hidden_composer_alone(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(crate::stores::navigation::AreaItem::AllNotes, cx)
        });
        vcx.run_until_parked();
        main.update_in(vcx, |m, window, cx| m.take_over(window, cx));
        vcx.run_until_parked();
        assert!(
            !composer_focused(&main, vcx),
            "the hidden composer took focus"
        );
        assert!(
            main.update_in(vcx, |m, window, _| m.focus.is_focused(window)),
            "the window lost its own focus"
        );
    }

    /// Another user's chat draws a notice in place of the composer: taking
    /// over there leaves the composer alone too.
    #[gpui_kit::test]
    fn taking_over_on_a_read_only_chat_leaves_the_hidden_composer_alone(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        main.update_in(vcx, |m, window, cx| m.take_over(window, cx));
        vcx.run_until_parked();
        assert!(
            !composer_focused(&main, vcx),
            "the hidden composer took focus"
        );
        assert!(
            main.update_in(vcx, |m, window, _| m.focus.is_focused(window)),
            "the window lost its own focus"
        );
    }

    /// A pinned model in the sidebar starts a new chat, and picks the model
    /// for that new chat (never for the chat that was open).
    #[gpui_kit::test]
    fn a_pinned_model_starts_a_new_chat_with_it(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let composer = main.read_with(vcx, |m, cx| {
            m.chat_pane.read(cx).composer.read(cx).composer.clone()
        });
        // A one-message model and a comparison, chosen before.
        let other: conduit_protocol::ModelSummary =
            serde_json::from_value(serde_json::json!({"id": "wren", "name": "Wren"})).unwrap();
        composer.update(vcx, |c, cx| {
            c.set_mention(Some(other.clone()), cx);
            c.toggle_compare_with(other, cx);
        });
        main.update_in(vcx, |m, window, cx| {
            window.dispatch_action(
                Box::new(crate::actions::NewChatWithModel {
                    model_id: "kestrel".into(),
                }),
                cx,
            );
            let _ = m;
        });
        vcx.run_until_parked();
        stores.navigation.read_with(vcx, |n, _| {
            assert!(
                matches!(
                    n.selection(),
                    crate::stores::navigation::Selection::New { temporary: false }
                ),
                "{:?}",
                n.selection()
            )
        });
        let picks = daemon.calls::<methods::ModelsSelect>();
        let pick = picks.last().expect("the model was picked");
        assert_eq!(pick["id"], "kestrel");
        assert!(pick.get("chatId").is_none_or(|c| c.is_null()), "{pick}");
        composer.read_with(vcx, |c, _| {
            assert!(c.mention.is_none(), "the @ model would answer instead");
            assert!(c.compare_with.is_empty(), "a comparison would answer too");
        });
    }

    /// With Hermes beside the account, a Go number shows its own history:
    /// Go › Chats the account's, Go › Hermes Hermes's on its first row.
    #[gpui_kit::test]
    fn go_shows_its_own_history(cx: &mut TestAppContext) {
        use crate::views::sidebar_keys::KeyRow;
        use crate::views::sidebar_model::History;
        let daemon = chats();
        let (stores, view, vcx) = bench(&daemon, cx);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                ..Default::default()
            });
            cx.notify();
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
        vcx.run_until_parked();
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        // Go › Hermes (⌘2: Chats, Hermes): Hermes's list, its first row;
        // Go › Chats (⌘1): the account's again.
        view.update_in(vcx, |v, window, cx| v.go_to_section(2, window, cx));
        vcx.run_until_parked();
        sidebar.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Hermes));
            let first = s.rows().iter().find_map(KeyRow::of);
            assert_eq!(s.cursor().cloned(), first, "{:?}", s.rows());
        });
        view.update_in(vcx, |v, window, cx| v.go_to_section(1, window, cx));
        vcx.run_until_parked();
        sidebar.read_with(vcx, |s, cx| {
            assert_eq!(s.shown_history(cx), Some(History::Chats));
        });
    }

    fn composer_focused(main: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> bool {
        main.update_in(vcx, |m, window, cx| {
            let input = m.chat_pane.read(cx).composer.read(cx).input.clone();
            gpui_kit::Focusable::focus_handle(input.read(cx), cx).is_focused(window)
        })
    }

    pub(crate) fn bench<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
        let (stores, _, view, vcx) = bench_with_settings(daemon, cx);
        (stores, view, vcx)
    }

    fn bench_with_settings<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (
        Stores,
        Entity<SettingsStore>,
        Entity<MainWindow>,
        &'a mut VisualTestContext,
    ) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores
            .connection
            .update(cx, |c, _| c.set_starting_for_test());
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        stores.session.update(cx, |s, cx| {
            s.preview_route(Some(crate::stores::session::Route::Main), cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let layout = cx.new(|_| LayoutStore::load(scratch.join("window-state.json")));
        let (s, prefs) = (stores.clone(), settings.clone());
        let (view, vcx) =
            cx.add_window_view(move |window, cx| MainWindow::new(s, prefs, layout, window, cx));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        (stores, settings, view, vcx)
    }

    /// The chat's model takes calls, has settings to show and a tool with
    /// personal settings.
    fn offer_everything(daemon: &FakeDaemon) {
        use conduit_protocol::methods;
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(serde_json::json!({
                "models": [{"id": "m", "name": "M"}], "selectedId": "m"
            }))
            .unwrap(),
        );
        daemon.returns::<methods::ComposerOptions>(
            serde_json::from_value(serde_json::json!({"voiceCall": true})).unwrap(),
        );
        daemon.returns::<methods::ChatSettingsGet>(
            serde_json::from_value(serde_json::json!({
                "entry": "editor",
                "systemPrompt": {"key": "system", "kind": "text"}
            }))
            .unwrap(),
        );
        daemon.returns::<methods::ValvesTargets>(
            serde_json::from_value(serde_json::json!({
                "advanced": true,
                "targets": [{"kind": "tool", "id": "tool-tides", "label": "Tides"}]
            }))
            .unwrap(),
        );
    }

    /// The composer lists the models, online.
    fn list_models_online(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| c.refresh_models(cx));
            // The bench has no connection to say it is online.
            p.composer.update(cx, |c, cx| {
                c.offline = false;
                cx.notify()
            });
        });
        vcx.run_until_parked();
    }

    fn available(vcx: &mut VisualTestContext, action: &dyn Action) -> bool {
        vcx.update(|window, cx| window.is_action_available(action, cx))
    }

    fn json_export() -> ExportChatAs {
        ExportChatAs {
            format: conduit_protocol::ChatExportFormat::Json,
        }
    }

    /// With chats chosen, Rename… and the other commands for one chat
    /// have no handler (a selection never falls through to the open chat),
    /// while Archive, Move to, Remove from Folder and Delete… act on all of
    /// the chosen chats.
    #[gpui_kit::test]
    fn chosen_chats_leave_the_commands_for_one_chat_unavailable(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let one_chat: [(&str, Box<dyn Action>); 7] = [
            ("Rename…", Box::new(RenameChat)),
            ("Pin", Box::new(TogglePinChat)),
            ("Mark as Unread", Box::new(MarkChatUnread)),
            ("Generate Title", Box::new(GenerateChatTitle)),
            ("Duplicate Chat", Box::new(DuplicateChat)),
            ("Share Chat…", Box::new(ShareChat)),
            ("Export Chat", Box::new(json_export())),
        ];
        let on_all: [(&str, Box<dyn Action>); 4] = [
            ("Archive", Box::new(ArchiveChat)),
            ("Delete…", Box::new(DeleteChat)),
            (
                "Move to",
                Box::new(MoveChatTo {
                    folder_id: Some("recipes".into()),
                }),
            ),
            (
                "Remove from Folder",
                Box::new(MoveChatTo { folder_id: None }),
            ),
        ];
        for (name, action) in one_chat.iter().chain(&on_all) {
            assert!(
                available(vcx, action.as_ref()),
                "{name} is off, nothing chosen"
            );
        }

        // ⌘-click on B, A open: both chosen.
        let sidebar = main.read_with(vcx, |m, _| m.sidebar.clone());
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-b", Pick::Toggle, cx));
        vcx.run_until_parked();
        assert!(sidebar.read_with(vcx, |s, _| s.has_selection()));
        for (name, action) in &one_chat {
            assert!(
                !available(vcx, action.as_ref()),
                "{name} is on with chats chosen"
            );
        }
        for (name, action) in &on_all {
            assert!(
                available(vcx, action.as_ref()),
                "{name} is off with chats chosen"
            );
        }

        // The selection ends: the open chat's commands come back.
        sidebar.update(vcx, |s, cx| s.end_selection(cx));
        vcx.run_until_parked();
        for (name, action) in &one_chat {
            assert!(available(vcx, action.as_ref()), "{name} is still off");
        }
    }

    /// An archived chat open with chats chosen (Select Chats… on another):
    /// its Unarchive is for that chat alone.
    #[gpui_kit::test]
    fn chosen_chats_leave_an_archived_chats_unarchive_unavailable(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-d", cx));
        vcx.run_until_parked();
        assert!(available(vcx, &ArchiveChat), "Unarchive is off");
        let sidebar = main.read_with(vcx, |m, _| m.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| {
            s.run("chat-b", ChatCommand::Select, window, cx)
        });
        vcx.run_until_parked();
        assert!(sidebar.read_with(vcx, |s, _| s.has_selection()));
        assert!(!available(vcx, &ArchiveChat), "Unarchive is on");
    }

    /// Share, Mark as Unread, Generate Title and Export Chat only where
    /// the open chat's menu offers them, Show Branches… only where its
    /// detail allows branches.
    #[gpui_kit::test]
    fn commands_the_open_chat_does_not_offer_are_unavailable(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, _, vcx) = bench(&daemon, cx);
        let offered: [(&str, Box<dyn Action>); 4] = [
            ("Share Chat…", Box::new(ShareChat)),
            ("Mark as Unread", Box::new(MarkChatUnread)),
            ("Generate Title", Box::new(GenerateChatTitle)),
            ("Export Chat", Box::new(json_export())),
        ];
        stores.navigation.update(vcx, |n, cx| n.open("chat-c", cx));
        vcx.run_until_parked();
        assert!(available(vcx, &RenameChat), "no chat menu at all");
        for (name, action) in &offered {
            assert!(
                !available(vcx, action.as_ref()),
                "{name} is on, not offered"
            );
        }
        assert!(!available(vcx, &ShowBranches), "Show Branches… is on");
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        for (name, action) in &offered {
            assert!(available(vcx, action.as_ref()), "{name} is off, offered");
        }
        assert!(available(vcx, &ShowBranches), "Show Branches… is off");
    }

    /// Another user's chat open: Export Chat alone (the core's rule offers
    /// it there too), and it asks for that chat's file.
    #[gpui_kit::test]
    fn another_users_chat_offers_export_alone(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, _, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        let changes: [(&str, Box<dyn Action>); 5] = [
            ("Rename…", Box::new(RenameChat)),
            ("Pin", Box::new(TogglePinChat)),
            ("Archive", Box::new(ArchiveChat)),
            ("Delete…", Box::new(DeleteChat)),
            ("Share Chat…", Box::new(ShareChat)),
        ];
        for (name, action) in &changes {
            assert!(!available(vcx, action.as_ref()), "{name} is on");
        }
        assert!(available(vcx, &json_export()), "Export Chat is off");
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        vcx.dispatch_action(json_export());
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::ChatsExport>();
        assert_eq!(asked.len(), 1, "no export asked for");
        assert_eq!(asked[0]["chatId"], "chat-e");
    }

    /// Another user's chat whose details arrive after the menu bar was
    /// installed for it: the installed Chat menu offers Export Chat once
    /// they are in.
    #[gpui_kit::test]
    fn export_is_in_the_installed_menu_once_the_details_arrive(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.update(|_, cx| {
            crate::install_state_for_test(stores.clone(), cx);
            cx.global_mut::<crate::AppState>().main_view = Some(main.clone());
        });
        let held = daemon.hold::<methods::ChatsGet>();
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| crate::menus::refresh_menus(cx));
        let installed = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| crate::menus::tests::installed_read_only_export(cx))
        };
        assert_eq!(installed(vcx), Some(false), "offered before the details");
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            installed(vcx),
            Some(true),
            "the menu bar was not installed again"
        );
    }

    /// Another user's chat whose row is not listed (its shared folder
    /// closed): Chat › Export Chat is still on, and asks for its file.
    #[gpui_kit::test]
    fn another_users_unlisted_chat_still_offers_export(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        stores.chat_list.update(vcx, |c, cx| {
            if let Some(list) = c.list.as_mut() {
                list.chats.retain(|c| c.id != "chat-e");
            }
            cx.notify();
        });
        vcx.run_until_parked();
        assert!(
            stores
                .chat_list
                .read_with(vcx, |c, _| c.find("chat-e").is_none()),
            "the chat still has a row"
        );
        assert!(available(vcx, &json_export()), "Export Chat is off");
        vcx.update(|_, cx| {
            crate::install_state_for_test(stores.clone(), cx);
            cx.global_mut::<crate::AppState>().main_view = Some(main.clone());
        });
        assert!(
            vcx.update(|_, cx| crate::menus::menu_state(cx).read_only_export),
            "the Chat menu greys Export Chat"
        );
        vcx.dispatch_action(json_export());
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::ChatsExport>();
        assert_eq!(asked.len(), 1, "no export asked for");
        assert_eq!(asked[0]["chatId"], "chat-e");
    }

    /// Go › Back and Forward only with a step to go to.
    #[gpui_kit::test]
    fn back_and_forward_are_available_only_with_a_step_to_go_to(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, _, vcx) = bench(&daemon, cx);
        assert!(!available(vcx, &GoBack), "Back with no step before");
        assert!(!available(vcx, &GoForward), "Forward with no step after");
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        assert!(available(vcx, &GoBack), "Back is off after a step");
        assert!(!available(vcx, &GoForward), "Forward at the newest step");
        vcx.dispatch_action(GoBack);
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
            None,
            "Back did not go back"
        );
        assert!(!available(vcx, &GoBack), "Back at the first step");
        assert!(available(vcx, &GoForward), "Forward is off after Back");
    }

    /// View › Actual Size, Zoom In and Zoom Out, as AppKit asks (the app's
    /// own handlers too): each only while its step would change the text
    /// size. ⌘− still steps it in the main window.
    #[gpui_kit::test]
    fn zoom_items_are_available_only_while_the_text_size_can_change(cx: &mut TestAppContext) {
        use crate::actions::{ActualSize, ZoomIn, ZoomOut};
        use crate::menus::appkit_enables;
        use crate::prefs::{TEXT_SIZE_MAX, TEXT_SIZE_MIN};
        let daemon = chats();
        let (_, settings, _, vcx) = bench_with_settings(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        let size = |size: Option<f32>, vcx: &mut VisualTestContext| {
            settings.update(vcx, |s, cx| s.set_appearance(|a| a.text_size = size, cx));
            vcx.run_until_parked();
        };
        size(None, vcx);
        assert!(
            !appkit_enables(vcx, &ActualSize),
            "Actual Size is on at the actual size"
        );
        assert!(appkit_enables(vcx, &ZoomIn), "Zoom In is off");
        assert!(appkit_enables(vcx, &ZoomOut), "Zoom Out is off");
        size(Some(TEXT_SIZE_MAX), vcx);
        assert!(
            !appkit_enables(vcx, &ZoomIn),
            "Zoom In is on at the largest size"
        );
        assert!(appkit_enables(vcx, &ActualSize), "Actual Size is off");
        assert!(appkit_enables(vcx, &ZoomOut), "Zoom Out is off");
        size(Some(TEXT_SIZE_MIN), vcx);
        assert!(
            !appkit_enables(vcx, &ZoomOut),
            "Zoom Out is on at the smallest size"
        );
        assert!(appkit_enables(vcx, &ZoomIn), "Zoom In is off");

        size(Some(TEXT_SIZE_MAX), vcx);
        vcx.dispatch_action(ZoomOut);
        vcx.run_until_parked();
        assert_eq!(
            settings.read_with(vcx, |s, _| s.prefs.appearance.text_size),
            Some(TEXT_SIZE_MAX - 1.),
            "⌘− did not step the text size"
        );
    }

    /// Chat › Stop Speaking only while something is read (Settings' preview
    /// too), and ⌘. stops it from the main window.
    #[gpui_kit::test]
    fn stop_speaking_is_available_only_while_something_is_read(cx: &mut TestAppContext) {
        use conduit_protocol::{SpeechProgress, SpeechState, SpeechStatus, methods};

        use crate::actions::StopSpeaking;
        use crate::menus::appkit_enables;
        let daemon = chats();
        let (stores, _, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        assert!(
            !appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is on with nothing read"
        );
        daemon.returns::<methods::SpeechGet>(SpeechState {
            progress: SpeechProgress {
                status: SpeechStatus::Speaking,
                reading: 1,
                message_id: Some("preview".into()),
                ..Default::default()
            },
            sentences: vec![],
        });
        daemon.returns::<methods::SpeechStop>(SpeechState {
            progress: SpeechProgress {
                reading: 1,
                ..Default::default()
            },
            sentences: vec![],
        });
        stores.speech.update(vcx, |s, cx| s.refresh(cx));
        vcx.run_until_parked();
        assert!(
            appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is off while reading"
        );
        vcx.dispatch_action(StopSpeaking);
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::SpeechStop>().len(),
            1,
            "⌘. ended nothing"
        );
        assert!(
            !appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is on after the reading ended"
        );
    }

    /// Chat › Ask Conduit, Read Aloud, Start Voice Call, Chat Settings… and
    /// Tool Settings… only where the menu offers them, as AppKit asks (the
    /// app answered them all, so every one was on with no chat open).
    #[gpui_kit::test]
    fn the_open_chats_commands_are_available_only_where_they_act(cx: &mut TestAppContext) {
        use conduit_protocol::methods;

        use crate::menus::appkit_enables;
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        let in_chat: [(&str, Box<dyn Action>); 2] = [
            ("Ask Conduit", Box::new(AskConduit)),
            ("Read Aloud", Box::new(ReadAloud)),
        ];
        let offered: [(&str, Box<dyn Action>); 3] = [
            ("Start Voice Call", Box::new(VoiceCall)),
            ("Chat Settings…", Box::new(ChatSettings)),
            ("Tool Settings…", Box::new(ToolSettings)),
        ];
        for (name, action) in in_chat.iter().chain(&offered) {
            assert!(
                !appkit_enables(vcx, action.as_ref()),
                "{name} is on with no chat open"
            );
        }

        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        for (name, action) in &in_chat {
            assert!(
                appkit_enables(vcx, action.as_ref()),
                "{name} is off in an open chat"
            );
        }
        for (name, action) in &offered {
            assert!(
                !appkit_enables(vcx, action.as_ref()),
                "{name} is on, not offered"
            );
        }
        // Another user's chat is read, but has no composer to ask in.
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        assert!(
            appkit_enables(vcx, &ReadAloud),
            "Read Aloud is off, read-only"
        );
        assert!(
            !appkit_enables(vcx, &AskConduit),
            "Ask Conduit is on with no composer"
        );
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();

        offer_everything(&daemon);
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        list_models_online(&pane, vcx);
        for (name, action) in &offered {
            assert!(
                appkit_enables(vcx, action.as_ref()),
                "{name} is off, offered"
            );
        }
        // ⌥⌘V still starts the call from the main window.
        vcx.dispatch_action(VoiceCall);
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::CallsStart>().len(),
            1,
            "Start Voice Call started nothing"
        );
    }

    /// Chat › Regenerate is greyed while there is no answer to run again: in
    /// a chat without one, and once the newest may have done its work.
    #[gpui_kit::test]
    fn regenerate_is_on_only_with_an_answer_to_run_again(cx: &mut TestAppContext) {
        use conduit_protocol::{Event, TurnFailed};

        use crate::menus::appkit_enables;
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        // Until its options answer, a chat counts as a coding agent's.
        offer_everything(&daemon);
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        list_models_online(&pane, vcx);
        assert!(!appkit_enables(vcx, &RegenerateLastAnswer), "an empty chat");
        let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        for (id, kind, on) in [
            ("a1", "failure.serverProblem", true),
            ("a2", "failure.hermesUnsure", false),
        ] {
            store.update(vcx, |s, cx| {
                let failed = TurnFailed {
                    chat_id: "chat-a".into(),
                    message_id: id.into(),
                    code: "server.error".into(),
                    args: [("type".to_string(), kind.to_string())].into(),
                    partial_text: String::new(),
                };
                s.on_event(&Event::TurnFailed(failed), cx);
            });
            vcx.run_until_parked();
            assert_eq!(appkit_enables(vcx, &RegenerateLastAnswer), on, "{kind}");
        }
    }

    /// ⌘I (Chat › Chat Settings…) with the sidebar's keyboard on a row:
    /// a folder whose menu offers its settings opens them; on a chat row
    /// it is the open chat's, so it is off when that chat offers none.
    #[gpui_kit::test]
    fn chat_settings_in_the_sidebar_is_available_only_where_it_acts(cx: &mut TestAppContext) {
        use crate::menus::appkit_enables;
        use crate::views::folder_settings::FolderSettingsSheet;
        use crate::views::sidebar_keys::{KeyRow, ListKey};
        let daemon = chats();
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        stores.navigation.update(vcx, |n, cx| n.open("chat-c", cx));
        vcx.run_until_parked();
        let sidebar = main.read_with(vcx, |m, _| m.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.focus_list(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            sidebar.read_with(vcx, |s, _| s.cursor().cloned()),
            Some(KeyRow::Chat("chat-c".into()))
        );
        assert!(
            !appkit_enables(vcx, &ChatSettings),
            "Chat Settings… is on, on a chat that offers none"
        );

        let folder = KeyRow::Folder("recipes".into());
        let rows = sidebar.read_with(vcx, |s, _| s.rows().len());
        for _ in 0..rows {
            if sidebar.read_with(vcx, |s, _| s.cursor() == Some(&folder)) {
                break;
            }
            sidebar.update(vcx, |s, cx| s.key(ListKey::Up, cx));
            vcx.run_until_parked();
        }
        assert_eq!(
            sidebar.read_with(vcx, |s, _| s.cursor().cloned()),
            Some(folder)
        );
        assert!(
            appkit_enables(vcx, &ChatSettings),
            "Chat Settings… is off on a folder with settings"
        );
        vcx.dispatch_action(ChatSettings);
        vcx.run_until_parked();
        assert!(
            vcx.update(|_, cx| crate::views::sheet::current::<FolderSettingsSheet>(cx))
                .is_some(),
            "⌘I did not open the folder's settings"
        );
    }

    /// Start Voice Call is the composer's call button: never in a chat with
    /// no composer (another user's), whatever its model takes. A chat with
    /// one takes it.
    #[gpui_kit::test]
    fn start_voice_call_is_off_in_a_chat_with_no_composer(cx: &mut TestAppContext) {
        use crate::menus::appkit_enables;
        let daemon = chats();
        offer_everything(&daemon);
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        vcx.run_until_parked();
        list_models_online(&pane, vcx);
        assert!(
            pane.read_with(vcx, |p, cx| p.composer_store.read(cx).call_ready()),
            "the model takes no calls"
        );
        assert!(
            !appkit_enables(vcx, &VoiceCall),
            "Start Voice Call is on in a chat with no composer"
        );
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        assert!(
            appkit_enables(vcx, &VoiceCall),
            "Start Voice Call is off in a chat with a composer"
        );
    }

    /// Chat Settings… is off while a new chat's first message is on its way
    /// (its settings went with it, and the chat it makes is not open yet):
    /// on before the send, and again once the chat opens.
    #[gpui_kit::test]
    fn chat_settings_waits_for_a_new_chats_first_message(cx: &mut TestAppContext) {
        use conduit_protocol::methods;

        use crate::menus::appkit_enables;
        let daemon = chats();
        offer_everything(&daemon);
        daemon.returns::<methods::TurnsSend>(
            serde_json::from_value(serde_json::json!({
                "chatId": "chat-a", "userMessageId": "m1", "assistantMessageId": "a1"
            }))
            .unwrap(),
        );
        let (stores, main, vcx) = bench(&daemon, cx);
        vcx.cx.update(crate::register_actions);
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        list_models_online(&pane, vcx);
        assert!(
            appkit_enables(vcx, &ChatSettings),
            "Chat Settings… is off before the first message"
        );
        let held = daemon.hold::<methods::TurnsSend>();
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Plan the trip".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        assert!(
            !appkit_enables(vcx, &ChatSettings),
            "Chat Settings… is on while the first message is on its way"
        );
        drop(held);
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
            Some("chat-a".into()),
            "the chat did not open"
        );
        assert!(
            appkit_enables(vcx, &ChatSettings),
            "Chat Settings… is off once the chat opened"
        );
    }

    /// ⌘W (Window › Close Window) takes the main window off the screen:
    /// the chat it shows is read then, and an answer that finishes after
    /// it is not read when the app quits.
    #[gpui_kit::test]
    fn close_window_reads_the_chat_it_shows_and_nothing_after(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        daemon.on::<methods::ChatsMarkUnread>(|_| Ok(serde_json::json!({"chats": []})));
        let (stores, main, vcx) = bench(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
        // Its answer finished while it was open.
        daemon.on::<methods::ChatsList>(|_| {
            Ok(serde_json::json!({"chats": [
                {"id": "chat-a", "title": "Tide tables", "updatedAtMs": 1, "unread": true},
            ]}))
        });
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();

        vcx.dispatch_action(CloseWindow);
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsMarkUnread>(),
            vec![serde_json::json!({"chatId": "chat-a", "unread": false, "explicit": false})],
            "closing the window did not read its chat"
        );
        assert!(
            pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_none(),
            "quitting read the chat of a closed window"
        );
    }

    /// The main windows open now: the test's, and any the app opened (in
    /// its root view, as `open_main` opens them).
    fn main_windows(vcx: &mut VisualTestContext) -> usize {
        vcx.cx.update(|cx| {
            cx.windows()
                .iter()
                .filter(|w| {
                    w.downcast::<MainWindow>().is_some()
                        || w.downcast::<gpui_kit::base::Root>().is_some()
                })
                .count()
        })
    }

    fn selection(stores: &Stores, vcx: &mut VisualTestContext) -> Selection {
        stores
            .navigation
            .read_with(&vcx.cx, |n, _| n.selection().clone())
    }

    /// The window draws what changed, then the frame after it.
    fn redraw(vcx: &mut VisualTestContext) {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| window.simulate_next_frame(cx));
        vcx.run_until_parked();
    }

    /// The main window with the app's handlers and keys, as the app runs
    /// it, on a chat whose composer has the keyboard, with Scheduled Tasks
    /// offered.
    fn bench_on_a_chat<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
        use conduit_protocol::{Capabilities, methods};
        daemon.returns::<methods::AutomationsList>(Default::default());
        let (stores, settings, view, vcx) = bench_with_settings(daemon, cx);
        crate::install_main_for_test(stores.clone(), settings, view.clone(), vcx);
        vcx.update(|_, cx| {
            crate::register_actions(cx);
            cx.bind_keys([
                gpui_kit::KeyBinding::new("ctrl-n", NewChat, None),
                gpui_kit::KeyBinding::new("ctrl-shift-n", NewTemporaryChat, None),
                gpui_kit::KeyBinding::new("ctrl-k", OpenPalette, None),
            ]);
        });
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(Capabilities {
                automations: true,
                scheduled_tasks: true,
                ..Default::default()
            });
            cx.notify();
        });
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |m, window, cx| m.take_over(window, cx));
        redraw(vcx);
        (stores, view, vcx)
    }

    /// The composer had the keyboard and the Scheduled Tasks row was
    /// clicked (a row takes no focus).
    fn to_scheduled_tasks(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::ScheduledTasks, window, cx)
        });
        redraw(vcx);
    }

    /// How a command reached the window: as its row or menu item sends it,
    /// or by its key.
    #[derive(Clone, Copy, Debug)]
    enum Sent {
        Row,
        Key,
    }

    /// New Chat, New Temporary Chat and the palette, sent as a row or a
    /// menu item sends them (from the focus) and by their keys.
    fn send(
        command: &dyn Action,
        sent: Sent,
        _view: &Entity<MainWindow>,
        vcx: &mut VisualTestContext,
    ) {
        match sent {
            // The sidebar's round compose button sends it as it is.
            Sent::Row if command.partial_eq(&NewChat) => {
                vcx.update(|window, cx| window.dispatch_action(Box::new(NewChat), cx));
            }
            Sent::Row => {
                let command = command.boxed_clone();
                vcx.update(|window, cx| window.dispatch_action(command, cx));
            }
            Sent::Key if command.partial_eq(&NewChat) => vcx.simulate_keystrokes("ctrl-n"),
            Sent::Key if command.partial_eq(&NewTemporaryChat) => {
                vcx.simulate_keystrokes("ctrl-shift-n")
            }
            Sent::Key => vcx.simulate_keystrokes("ctrl-k"),
        }
        vcx.run_until_parked();
    }

    /// What the command did, read off the main window: the chat it shows,
    /// and whether the palette is up.
    fn acted(
        command: &dyn Action,
        stores: &Stores,
        view: &Entity<MainWindow>,
        vcx: &mut VisualTestContext,
    ) -> bool {
        if command.partial_eq(&OpenPalette) {
            let palette = view.read_with(vcx, |v, _| v.palette.clone());
            let open = palette.read_with(vcx, |p, cx| p.is_open(cx));
            if open {
                view.update_in(vcx, |m, window, cx| m.toggle_palette(window, cx));
                vcx.run_until_parked();
            }
            return open;
        }
        let temporary = command.partial_eq(&NewTemporaryChat);
        selection(stores, vcx) == Selection::New { temporary }
    }

    fn commands() -> [Box<dyn Action>; 3] {
        [
            Box::new(NewChat),
            Box::new(NewTemporaryChat),
            Box::new(OpenPalette),
        ]
    }

    /// F1 of 0.2.1's release check: with Scheduled Tasks showing, New Chat
    /// (its row, Ctrl+N) opened a second main window. The composer that had
    /// the keyboard went with the chat, so the command started at no element
    /// of the window and reached the app's handler, which took the window,
    /// busy with that very command, for closed. Each command stays in the
    /// one main window and does what it says there.
    #[gpui_kit::test]
    fn new_chat_on_the_scheduled_tasks_page_stays_in_the_main_window(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        for command in commands() {
            for sent in [Sent::Row, Sent::Key] {
                stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
                vcx.run_until_parked();
                view.update_in(vcx, |m, window, cx| m.take_over(window, cx));
                redraw(vcx);
                to_scheduled_tasks(&view, vcx);
                send(command.as_ref(), sent, &view, vcx);
                let case = format!("{} by {sent:?}", command.name());
                assert_eq!(main_windows(vcx), 1, "{case}: another main window opened");
                assert!(
                    acted(command.as_ref(), &stores, &view, vcx),
                    "{case}: the main window did nothing"
                );
            }
        }
    }

    /// The page that went took the keyboard with it: once the new page is
    /// drawn, the window has it, so its own keys and commands answer.
    #[gpui_kit::test]
    fn the_keyboard_stays_in_the_window_when_its_page_goes(cx: &mut TestAppContext) {
        let daemon = chats();
        let (_, view, vcx) = bench_on_a_chat(&daemon, cx);
        to_scheduled_tasks(&view, vcx);
        assert!(
            view.update_in(vcx, |m, window, cx| m.focus.contains_focused(window, cx)),
            "the keyboard stayed with the chat's composer, no longer drawn"
        );
    }

    /// Focus nowhere in the main window (on nothing it draws, as after a
    /// native menu), the commands still reach it: from inside its own update
    /// it is busy, not closed, and the command runs once that update ends.
    #[gpui_kit::test]
    fn commands_from_outside_the_windows_handlers_stay_in_the_main_window(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        for command in commands() {
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let _outside = focus_outside(vcx);
            send(command.as_ref(), Sent::Row, &view, vcx);
            let case = command.name();
            assert_eq!(main_windows(vcx), 1, "{case}: another main window opened");
            assert!(
                acted(command.as_ref(), &stores, &view, vcx),
                "{case}: the main window did nothing"
            );
        }
    }

    /// Focus on an element the window doesn't draw: commands sent from it
    /// start at none of the window's handlers.
    fn focus_outside(vcx: &mut VisualTestContext) -> gpui_kit::FocusHandle {
        vcx.update(|window, cx| {
            let outside = cx.focus_handle();
            window.focus(&outside, cx);
            outside
        })
    }

    /// The app's handlers for the menus' commands, when focus is outside
    /// the main window's own: sent from inside the main window, they did
    /// nothing at all. Each now acts.
    #[gpui_kit::test]
    fn the_menus_commands_from_outside_the_windows_handlers_act(cx: &mut TestAppContext) {
        use crate::views::hermes_sessions::{HermesCommand, HermesMenu};
        use crate::views::notes::{NoteCommand, NoteMenu};
        use crate::views::sidebar::{
            ActOnSelected, ChatCommand, FolderCommand, FolderMenu, MoveSelected,
        };
        use conduit_protocol::BulkChatAction;
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        let layout = view.read_with(vcx, |v, _| v.layout.clone());
        let choosing =
            |vcx: &mut VisualTestContext| sidebar.read_with(vcx, |s, _| s.has_selection());
        let select = |vcx: &mut VisualTestContext| {
            sidebar.update_in(vcx, |s, window, cx| {
                s.run("chat-a", ChatCommand::Select, window, cx)
            });
            vcx.run_until_parked();
        };
        let run = |action: Box<dyn Action>, vcx: &mut VisualTestContext| {
            let _outside = focus_outside(vcx);
            vcx.update(|window, cx| window.dispatch_action(action, cx));
            vcx.run_until_parked();
        };

        run(
            Box::new(ChatMenu {
                chat_id: "chat-a".into(),
                command: ChatCommand::Select,
            }),
            vcx,
        );
        assert!(choosing(vcx), "ChatMenu: Select chose nothing");

        run(
            Box::new(ActOnSelected {
                action: BulkChatAction::Archive,
            }),
            vcx,
        );
        assert!(
            !choosing(vcx),
            "ActOnSelected: the chosen chats were left as they were"
        );

        select(vcx);
        run(
            Box::new(MoveSelected {
                folder_id: Some("recipes".into()),
            }),
            vcx,
        );
        assert!(
            !choosing(vcx),
            "MoveSelected: the chosen chats were left as they were"
        );

        run(
            Box::new(FolderMenu {
                folder_id: "recipes".into(),
                command: FolderCommand::NewChat,
            }),
            vcx,
        );
        assert_eq!(
            selection(&stores, vcx),
            Selection::New { temporary: false },
            "FolderMenu: no new chat"
        );

        run(
            Box::new(NoteMenu {
                note_id: "note-1".into(),
                command: NoteCommand::Open,
            }),
            vcx,
        );
        assert_eq!(
            selection(&stores, vcx),
            Selection::Area(AreaItem::Note("note-1".into())),
            "NoteMenu: the note didn't open"
        );

        // Rename shows the sidebar first, to rename the row in.
        layout.update(&mut vcx.cx, |l, cx| l.toggle_sidebar(cx));
        run(
            Box::new(HermesMenu {
                session_id: "session-1".into(),
                command: HermesCommand::Rename,
            }),
            vcx,
        );
        assert!(
            layout.read_with(&vcx.cx, |l, _| l.state.sidebar_visible),
            "HermesMenu: Rename left the sidebar hidden"
        );
        assert_eq!(main_windows(vcx), 1);
    }

    /// A window that answers none of these commands itself, as Settings.
    struct Plain(gpui_kit::FocusHandle);

    impl Render for Plain {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div().track_focus(&self.0).size_full()
        }
    }

    fn plain_window(vcx: &mut VisualTestContext) -> gpui_kit::WindowHandle<Plain> {
        vcx.cx.update(|cx| {
            cx.open_window(Default::default(), |window, cx| {
                cx.new(|cx| {
                    let focus = cx.focus_handle();
                    window.focus(&focus, cx);
                    Plain(focus)
                })
            })
            .unwrap()
        })
    }

    fn new_chat_from(plain: gpui_kit::WindowHandle<Plain>, vcx: &mut VisualTestContext) {
        vcx.cx.update(|cx| {
            plain
                .update(cx, |_, window, cx| {
                    window.dispatch_action(Box::new(NewChat), cx)
                })
                .unwrap()
        });
        vcx.run_until_parked();
    }

    /// New Chat from Settings: the main window starts it, and one is
    /// opened only when there is none (closed, not to the menu bar).
    #[gpui_kit::test]
    fn new_chat_from_settings_uses_the_one_main_window(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, _view, vcx) = bench_on_a_chat(&daemon, cx);
        let plain = plain_window(vcx);
        new_chat_from(plain, vcx);
        assert_eq!(main_windows(vcx), 1, "with the main window open");
        assert_eq!(selection(&stores, vcx), Selection::New { temporary: false });

        stores
            .navigation
            .update(&mut vcx.cx, |n, cx| n.open("chat-a", cx));
        let main = vcx.window_handle();
        vcx.cx.update(|cx| {
            main.update(cx, |_, window, _| window.remove_window())
                .unwrap()
        });
        vcx.cx.run_until_parked();
        assert_eq!(main_windows(vcx), 0);
        new_chat_from(plain, vcx);
        assert_eq!(main_windows(vcx), 1, "with the main window closed");
        assert_eq!(selection(&stores, vcx), Selection::New { temporary: false });
    }

    /// Composer focused on chat A, then the Notes page (the window takes
    /// the keyboard back from the composer, which isn't drawn there).
    fn chat_then_notes<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (Stores, Entity<MainWindow>, &'a mut VisualTestContext) {
        let (stores, view, vcx) = bench_on_a_chat(daemon, cx);
        stores.session.update(vcx, |s, cx| {
            let mut caps = s.system_capabilities.clone().unwrap_or_default();
            caps.notes = true;
            s.system_capabilities = Some(caps);
            cx.notify();
        });
        vcx.run_until_parked();
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Notes, window, cx)
        });
        redraw(vcx);
        (stores, view, vcx)
    }

    fn focused(vcx: &mut VisualTestContext) -> Option<gpui_kit::FocusHandle> {
        vcx.update(|window, cx| window.focused(cx))
    }

    /// N1 of 0.2.2's release check: after a page, back to the same chat by
    /// its row or by Back, typing was dropped until the message box was
    /// clicked. The message box has the keyboard, and what is typed lands
    /// in it.
    #[gpui_kit::test]
    fn back_to_a_chat_from_a_page_puts_the_keyboard_in_its_message_box(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-a", Pick::Only, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-a".into()));
        assert!(
            composer_focused(&view, vcx),
            "by its row: the keyboard stayed on the window"
        );
        vcx.simulate_input("q");
        assert!(
            composer_text(&pane, vcx).ends_with('q'),
            "by its row: the typed key was dropped"
        );

        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| {
            s.activate_top(TopRow::Notes, window, cx)
        });
        redraw(vcx);
        view.update(vcx, |m, cx| m.go(true, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-a".into()));
        assert!(
            composer_focused(&view, vcx),
            "by Back: the keyboard stayed on the window"
        );
    }

    /// The search field keeps the keyboard when a hit is clicked, from a
    /// page, as it does from a chat.
    #[gpui_kit::test]
    fn the_search_field_keeps_the_keyboard_when_a_chat_opens(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        let search = focused(vcx);
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-a", Pick::Only, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-a".into()));
        assert!(focused(vcx) == search, "the search field lost the keyboard");
    }

    /// A name field keeps the keyboard when Back opens a chat.
    #[gpui_kit::test]
    fn a_name_field_keeps_the_keyboard_when_a_chat_opens(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.start_rename("chat-b", window, cx));
        vcx.run_until_parked();
        let name = focused(vcx);
        view.update(vcx, |m, cx| m.go(true, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-a".into()));
        assert!(focused(vcx) == name, "the name field lost the keyboard");
    }

    /// Arrowing through the list opens each chat it reaches and keeps the
    /// keyboard in the list.
    #[gpui_kit::test]
    fn arrowing_through_the_list_keeps_the_keyboard_in_it(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.focus_list(window, cx));
        vcx.run_until_parked();
        let list = focused(vcx);
        for _ in 0..12 {
            if selection(&stores, vcx).is_chat() {
                break;
            }
            vcx.simulate_keystrokes("down");
            redraw(vcx);
        }
        assert!(selection(&stores, vcx).is_chat(), "arrowing opened no chat");
        assert!(focused(vcx) == list, "the list lost the keyboard");
    }

    /// A chat with its voice call open shows the call's strip where the
    /// message box goes: back to it from a page, the keyboard stays on the
    /// window (not on the message box, which isn't drawn, where keys and
    /// commands would start past the window's handlers), and New Chat sent
    /// then stays in the one main window.
    #[gpui_kit::test]
    fn back_to_a_chat_with_its_call_open_leaves_the_keyboard_on_the_window(
        cx: &mut TestAppContext,
    ) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        daemon.returns::<methods::CallsStart>(
            serde_json::from_value(serde_json::json!({
                "phase": "starting", "call": 1, "chatId": "chat-a"
            }))
            .unwrap(),
        );
        stores.call.update(vcx, |c, cx| {
            c.start(Some("chat-a".into()), None, None, false, cx)
        });
        vcx.run_until_parked();
        assert!(stores.call.read_with(vcx, |c, _| c.is_shown()));
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-a", Pick::Only, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-a".into()));
        assert!(
            !composer_focused(&view, vcx),
            "the message box, not drawn, took the keyboard"
        );
        assert!(
            view.update_in(vcx, |m, window, _| m.focus.is_focused(window)),
            "the window lost the keyboard"
        );
        send(&NewChat, Sent::Row, &view, vcx);
        assert_eq!(main_windows(vcx), 1, "New Chat opened another main window");
    }

    /// A chat whose details come back read-only after it is shown: the
    /// message box gives way to the notice while it has the keyboard, and
    /// the window takes the keyboard back, so its keys answer.
    #[gpui_kit::test]
    fn a_chat_found_read_only_gives_the_keyboard_back_to_the_window(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let held = daemon.hold::<methods::ChatsGet>();
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-e", Pick::Only, cx));
        redraw(vcx);
        assert!(composer_focused(&view, vcx), "not yet known read-only");
        held.release();
        redraw(vcx);
        assert!(
            !composer_focused(&view, vcx),
            "the message box, gone, kept the keyboard"
        );
        assert!(
            view.update_in(vcx, |m, window, _| m.focus.is_focused(window)),
            "the window didn't take the keyboard back"
        );
        send(&NewChat, Sent::Key, &view, vcx);
        assert_eq!(selection(&stores, vcx), Selection::New { temporary: false });
        assert_eq!(main_windows(vcx), 1);
    }

    /// A voice call opening in the chat while its message box has the
    /// keyboard: the call's strip takes the box's place, and the window
    /// takes the keyboard back.
    #[gpui_kit::test]
    fn a_call_opening_gives_the_keyboard_back_to_the_window(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        assert!(composer_focused(&view, vcx));
        daemon.returns::<methods::CallsStart>(
            serde_json::from_value(serde_json::json!({
                "phase": "starting", "call": 1, "chatId": "chat-a"
            }))
            .unwrap(),
        );
        stores.call.update(vcx, |c, cx| {
            c.start(Some("chat-a".into()), None, None, false, cx)
        });
        redraw(vcx);
        assert!(
            !composer_focused(&view, vcx),
            "the message box, under the call's strip, kept the keyboard"
        );
        assert!(
            view.update_in(vcx, |m, window, _| m.focus.is_focused(window)),
            "the window didn't take the keyboard back"
        );
    }

    /// As the app draws it: the chat's details come back read-only and the
    /// window draws once, with nothing else to draw it again. The keyboard
    /// is already under the window's handlers then: a command only the
    /// window answers (a pinned model's New Chat) reaches it.
    #[gpui_kit::test]
    fn a_chat_found_read_only_answers_the_windows_commands_after_one_draw(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        let held = daemon.hold::<methods::ChatsGet>();
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-e", Pick::Only, cx));
        redraw(vcx);
        assert!(composer_focused(&view, vcx), "not yet known read-only");
        // The answer lands and the window draws the notice once (the test
        // platform draws a dirty window as it runs); nothing draws it again.
        held.release();
        vcx.run_until_parked();
        vcx.update(|window, cx| {
            window.dispatch_action(
                Box::new(crate::actions::NewChatWithModel {
                    model_id: "m".into(),
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        assert_eq!(
            selection(&stores, vcx),
            Selection::New { temporary: false },
            "the window's command went past its handlers"
        );
    }

    /// New Chat from another user's (read-only) chat, with the sidebar's
    /// search field focused: the command asks for the message box, and gets
    /// the new chat's, not the read-only chat's it left.
    #[gpui_kit::test]
    fn new_chat_from_a_read_only_chat_puts_the_keyboard_in_the_new_message_box(
        cx: &mut TestAppContext,
    ) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-e", cx));
        redraw(vcx);
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        send(&NewChat, Sent::Row, &view, vcx);
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::New { temporary: false });
        assert!(
            composer_focused(&view, vcx),
            "New Chat left the keyboard where it was"
        );
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        vcx.simulate_input("q");
        assert!(
            composer_text(&pane, vcx).ends_with('q'),
            "the typed key went elsewhere"
        );
    }

    /// A chat on screen as the window opens (a relaunch, signed in): the
    /// message box has the keyboard once the first frame is drawn, so
    /// typing goes into it instead of nowhere.
    #[gpui_kit::test]
    fn a_chat_shown_at_launch_has_the_keyboard_in_its_message_box(cx: &mut TestAppContext) {
        let daemon = chats();
        let (_, main, vcx) = bench(&daemon, cx);
        redraw(vcx);
        assert!(
            composer_focused(&main, vcx),
            "the window kept the keyboard at launch"
        );
    }

    /// One batch of links, a chat's and then a note's: the chat's request
    /// for the message box goes with the note, so it never takes the
    /// keyboard later from the search field, when that chat is opened again
    /// by its row.
    #[gpui_kit::test]
    fn a_request_for_the_message_box_goes_when_the_navigation_leaves(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = chat_then_notes(&daemon, cx);
        vcx.cx.update(|cx| {
            crate::desktop::handle_urls(
                vec![
                    "conduit://chat/chat-b".into(),
                    "conduit://note/note-1".into(),
                ],
                cx,
            )
        });
        vcx.run_until_parked();
        redraw(vcx);
        assert_eq!(
            selection(&stores, vcx),
            Selection::Area(AreaItem::Note("note-1".into()))
        );
        let sidebar = view.read_with(vcx, |v, _| v.sidebar.clone());
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        vcx.run_until_parked();
        let search = focused(vcx);
        sidebar.update(vcx, |s, cx| s.pick_chat("chat-b", Pick::Only, cx));
        redraw(vcx);
        assert_eq!(selection(&stores, vcx), Selection::Chat("chat-b".into()));
        assert!(
            focused(vcx) == search,
            "an old link's request took the keyboard from the search field"
        );
    }
}

#[cfg(test)]
mod capabilities_tests;

#[cfg(test)]
mod area_toasts_tests;

#[cfg(test)]
mod terminal_attach_tests;

#[cfg(test)]
mod channel_front_tests;

#[cfg(test)]
mod hermes_look_tests;

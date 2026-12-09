//! The native menu bar (Conduit / File / Edit / View / Chat / Window /
//! Help) and the key bindings behind it.
//!
//! Menus follow the app's state ([`MenuState`]): View offers "Hide Sidebar"
//! or "Show Sidebar" and "Enter" or "Exit Full Screen", and greys out the
//! zoom item that would go past the text size's bounds; the Chat menu acts
//! on the open chat (pinned or not, its folder) and is disabled without one.
//! [`refresh_menus`] rebuilds the bar only when that state changes.
//!
//! The Chat menu lists the chat's commands in the order the sidebar's
//! context menu and the toolbar's More menu do ([`CHAT_COMMAND_ORDER`]), as
//! Mail keeps its Message menu and context menu in step.
//!
//! Items whose action has no handler where focus is show disabled: GPUI's
//! macOS menus validate each item against the actions available, and an
//! item's own `disabled` never reaches AppKit (only a submenu's is applied,
//! in [`install`]). So an item that greys out has no handler on the app
//! (`App::on_action` answers always): a window takes it only while it acts,
//! by the rule the item is built with ([`app_commands`] for the zoom items
//! and Stop Speaking). Each item
//! shows the first chord bound to its action, so New Chat reads ⌘N while
//! ⇧⌘O keeps working.

use gpui_kit::component::input::{Copy, Cut, Paste, Redo, SelectAll, Undo};
use gpui_kit::prelude::FluentBuilder;
use gpui_kit::{
    App, Entity, Global, InteractiveElement, KeyBinding, Menu, MenuItem, OsAction, SharedString,
    SystemMenuType,
};

use conduit_components::chrome::ChromeStyle;
use conduit_components::chrome::menu::{ChromeMenuItem, ZoomPart, ZoomRow};
use conduit_components::views::focus::ShortcutHints;

use crate::AppState;
use crate::actions::*;
use crate::keymap::{
    AreaKey, FixedCommand, KeyOs, KeyStroke, Keymap, ShortcutAction, app_chords, area_stroke,
    area_stroke_on, console_app_chords, describe, fixed_shortcuts, fixed_stroke, from_gpui,
    new_chat_alias, shell_chords, to_gpui, to_gpui_on,
};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::prefs::{Appearance, TEXT_SIZE_MAX, TEXT_SIZE_MIN};
use crate::stores::navigation::Area;
use crate::stores::settings::SettingsStore;
use crate::stores::speech::SpeechStore;
use crate::views::sidebar::ChatCommand;

/// GPUI Kit's own key bindings, captured after `gpui_kit::init` so a
/// keymap rebuild can restore them.
pub struct KitBindings(pub Vec<KeyBinding>);

impl Global for KitBindings {}

impl KitBindings {
    pub fn capture(cx: &mut App) {
        let bindings = cx.key_bindings().borrow().bindings().cloned().collect();
        cx.set_global(Self(bindings));
    }
}

/// The key context of the sidebar's chat list while it has focus.
pub const SIDEBAR_LIST_CONTEXT: &str = "ConduitSidebarList";

/// The fixed chords (not rebindable, as macOS fixes them): ⌘F finds in the
/// open chat, ⌥⌘F searches the chats (Mail's Mailbox Search).
pub fn find_stroke() -> KeyStroke {
    KeyStroke::new("f").primary()
}

/// Edit › Find › Search Chats: the sidebar's search field.
pub fn search_chats_stroke() -> KeyStroke {
    KeyStroke::new("f").primary().alt()
}

/// The chat commands in the one order every chat menu shows them: the
/// Chat menu, the sidebar's context menu and the toolbar's More menu.
/// `MoveTo` stands for the Move To submenu; a menu leaves out what does not
/// apply (Remove from Folder for a chat in none, Select in the menu bar).
/// Fork and Hide are a Hermes session's (its chat menus fill the slots
/// they share with every chat: Pin, Rename…, Archive and Delete…);
/// Duplicate is a server's copy of the chat (Open WebUI's Clone,
/// LibreChat's duplicate), offered as the core says.
pub const CHAT_COMMAND_ORDER: [ChatCommandSlot; 15] = [
    ChatCommandSlot::Pin,
    ChatCommandSlot::MarkUnread,
    ChatCommandSlot::Rename,
    ChatCommandSlot::Duplicate,
    ChatCommandSlot::GenerateTitle,
    ChatCommandSlot::Tags,
    ChatCommandSlot::Share,
    ChatCommandSlot::Export,
    ChatCommandSlot::Fork,
    ChatCommandSlot::MoveTo,
    ChatCommandSlot::RemoveFromFolder,
    ChatCommandSlot::Archive,
    ChatCommandSlot::Hide,
    ChatCommandSlot::Select,
    ChatCommandSlot::Delete,
];

/// A place in [`CHAT_COMMAND_ORDER`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChatCommandSlot {
    /// Pin or Unpin.
    Pin,
    /// Mark as Unread or Mark as Read.
    MarkUnread,
    Rename,
    /// Duplicate Chat (a LibreChat chat's copy, on its server).
    Duplicate,
    GenerateTitle,
    /// Tags… (an Open WebUI chat's).
    Tags,
    Share,
    /// The Export submenu (Backup, Transcript).
    Export,
    /// A Hermes session's Fork.
    Fork,
    MoveTo,
    RemoveFromFolder,
    /// Archive or Unarchive.
    Archive,
    /// A Hermes session's Hide (Unhide in Hidden Chats).
    Hide,
    Select,
    Delete,
}

impl ChatCommandSlot {
    /// The slot a sidebar command fills.
    pub fn of(command: &ChatCommand) -> Self {
        match command {
            ChatCommand::Pin | ChatCommand::Unpin => Self::Pin,
            ChatCommand::Rename => Self::Rename,
            ChatCommand::Duplicate => Self::Duplicate,
            ChatCommand::MarkUnread | ChatCommand::MarkRead => Self::MarkUnread,
            ChatCommand::GenerateTitle => Self::GenerateTitle,
            ChatCommand::Tags => Self::Tags,
            ChatCommand::Export(_) => Self::Export,
            ChatCommand::Share => Self::Share,
            ChatCommand::MoveTo(_) => Self::MoveTo,
            ChatCommand::RemoveFromFolder => Self::RemoveFromFolder,
            ChatCommand::Archive | ChatCommand::Unarchive => Self::Archive,
            ChatCommand::Select => Self::Select,
            ChatCommand::Delete => Self::Delete,
        }
    }

    /// Where it stands in the order.
    pub fn rank(self) -> usize {
        CHAT_COMMAND_ORDER
            .iter()
            .position(|s| *s == self)
            .unwrap_or(usize::MAX)
    }
}

/// A View menu zoom step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ZoomStep {
    /// Back to the density's own size.
    Actual,
    In,
    Out,
}

/// Applies `step` to the message text size (Settings › Appearance › Text
/// Size), a point at a time within its bounds. False when nothing changed.
pub fn zoom(appearance: &mut Appearance, step: ZoomStep) -> bool {
    let now = appearance.effective_text_size();
    let next = match step {
        ZoomStep::Actual => {
            return appearance.text_size.take().is_some();
        }
        ZoomStep::In => (now.round() + 1.).min(TEXT_SIZE_MAX),
        ZoomStep::Out => (now.round() - 1.).max(TEXT_SIZE_MIN),
    };
    if (next - now).abs() < 0.01 {
        return false;
    }
    appearance.text_size = Some(next);
    true
}

/// Which zoom items can act: in, out, back to the actual size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ZoomState {
    pub can_zoom_in: bool,
    pub can_zoom_out: bool,
    pub can_reset: bool,
}

impl ZoomState {
    pub fn of(appearance: &Appearance) -> Self {
        let size = appearance.effective_text_size();
        Self {
            can_zoom_in: size < TEXT_SIZE_MAX - 0.01,
            can_zoom_out: size > TEXT_SIZE_MIN + 0.01,
            can_reset: appearance.text_size.is_some(),
        }
    }
}

impl Default for ZoomState {
    fn default() -> Self {
        Self {
            can_zoom_in: true,
            can_zoom_out: true,
            can_reset: false,
        }
    }
}

/// View › Actual Size, Zoom In and Zoom Out (the message text size) and
/// Chat › Stop Speaking (the reading), on the root of a window that shows
/// chat text: the main window, Settings (Appearance shows the size change,
/// Audio's preview reads) and Quick Ask. Each only while it would act, by
/// the rule its item is built with ([`ZoomState`], `SpeechStore::is_active`
/// in [`menu_state`]), so AppKit greys it otherwise.
pub fn app_commands<E: InteractiveElement + FluentBuilder>(
    el: E,
    settings: &Entity<SettingsStore>,
    speech: &Entity<SpeechStore>,
    cx: &App,
) -> E {
    let zoom = ZoomState::of(&settings.read(cx).prefs.appearance);
    el.when(zoom.can_reset, |el| {
        let settings = settings.clone();
        el.on_action(move |_: &ActualSize, _, cx| zoom_text(&settings, ZoomStep::Actual, cx))
    })
    .when(zoom.can_zoom_in, |el| {
        let settings = settings.clone();
        el.on_action(move |_: &ZoomIn, _, cx| zoom_text(&settings, ZoomStep::In, cx))
    })
    .when(zoom.can_zoom_out, |el| {
        let settings = settings.clone();
        el.on_action(move |_: &ZoomOut, _, cx| zoom_text(&settings, ZoomStep::Out, cx))
    })
    .when(speech.read(cx).is_active(), |el| {
        let speech = speech.clone();
        el.on_action(move |_: &StopSpeaking, _, cx| speech.update(cx, |s, cx| s.stop(cx)))
    })
}

/// Steps Settings › Appearance › Text Size (View › Zoom In and the rest).
fn zoom_text(settings: &Entity<SettingsStore>, step: ZoomStep, cx: &mut App) {
    settings.update(cx, |s, cx| {
        s.set_appearance(
            |a| {
                zoom(a, step);
            },
            cx,
        )
    });
}

/// Rebuilds every key binding: Kit's, the fixed macOS ones, and the live
/// rebindable shortcuts; then the tooltips' copy of them.
pub fn bind_keys(keymap: &Keymap, cx: &mut App) {
    let kit = cx
        .try_global::<KitBindings>()
        .map(|k| k.0.clone())
        .unwrap_or_default();
    cx.clear_key_bindings();
    cx.bind_keys(kit);
    let mut fixed = vec![];
    for (command, stroke) in fixed_shortcuts() {
        for context in fixed_contexts(command) {
            match KeyBinding::load(
                &to_gpui(&stroke),
                fixed_action(command),
                context.map(predicate),
                false,
                None,
                cx,
            ) {
                Ok(b) => fixed.push(b),
                Err(e) => log::warn!("cannot bind {command:?}: {e:?}"),
            }
        }
    }
    // Edit › Clear Scrollback in a terminal's console: Terminal's own
    // ⌥⌘K (its ⌘K, Clear to Start, stays the palette here).
    let console = crate::views::terminal::console::CONSOLE_CONTEXT;
    if let Ok(b) = KeyBinding::load(
        &to_gpui(&area_stroke(AreaKey::TerminalClearScrollback)),
        Box::new(crate::views::terminal::console::ClearScrollback),
        Some(predicate(console)),
        false,
        None,
        cx,
    ) {
        fixed.push(b);
    }
    cx.bind_keys(fixed);
    cx.bind_keys([
        // Tab through the chat in the messages' order, rows off screen
        // included (the window's own order holds only what is drawn).
        KeyBinding::new(
            "tab",
            crate::actions::FocusNextControl,
            Some(crate::views::chat_pane::CHAT_PANE_CONTEXT),
        ),
        KeyBinding::new(
            "shift-tab",
            crate::actions::FocusPreviousControl,
            Some(crate::views::chat_pane::CHAT_PANE_CONTEXT),
        ),
    ]);
    cx.bind_keys(crate::views::sidebar::top_rows_bindings());
    let table = keymap.table();
    let mut bindings = vec![];
    for shortcut in &table {
        let saved = keymap
            .overrides
            .get(shortcut.action.name())
            .and_then(|e| crate::keymap::decode(e))
            .map(|s| crate::keymap::for_os(s, KeyOs::CURRENT));
        if saved.is_some_and(|s| s != shortcut.stroke) {
            log::warn!(
                "{}: its saved shortcut is another command's here; not used",
                shortcut.action.name()
            );
        }
        if !shortcut.action.is_live() {
            continue;
        }
        // A bare key would eat that letter out of every text field; it is
        // bound once the views can tell typing apart.
        if !shortcut.while_typing {
            log::info!("{} is a bare key; not bound", shortcut.action.name());
            continue;
        }
        match KeyBinding::load(
            &to_gpui(&shortcut.stroke),
            for_shortcut(shortcut.action),
            None,
            false,
            None,
            cx,
        ) {
            Ok(b) => bindings.push(b),
            Err(e) => log::warn!("cannot bind {}: {e:?}", shortcut.action.name()),
        }
    }
    // ⇧⌘O, Open WebUI's New Chat, keeps working beside ⌘N while nothing
    // else has it (bound after, so menus show ⌘N).
    let alias = new_chat_alias();
    if table.iter().all(|s| s.stroke != alias)
        && let Ok(b) = KeyBinding::load(&to_gpui(&alias), Box::new(NewChat), None, false, None, cx)
    {
        bindings.push(b);
    }
    // Window › Quick Ask shows its chord. With the global shortcut on, the
    // system hot key takes the press before any window sees it; this
    // binding answers while Conduit is in front either way (as any menu
    // item's shortcut), and labels the menu item.
    if let Some(stroke) = quick_ask_stroke(cx)
        && table.iter().all(|s| s.stroke != stroke)
        && let Ok(b) = KeyBinding::load(
            &to_gpui(&stroke),
            Box::new(ToggleQuickAsk),
            None,
            false,
            None,
            cx,
        )
    {
        bindings.push(b);
    }
    cx.bind_keys(bindings);
    // Notes: the editor's and the list's own keys, and ⌘N as New
    // Note while the Notes section is shown (Notes' File › New Note).
    // Bound after the shortcut table: GPUI ranks a binding without a
    // context as deep as the focus, and the later of two equals wins, so
    // bound before, New Chat would take ⌘N and the palette ⌘K (Link).
    cx.bind_keys(crate::views::notes::editor::bindings());
    cx.bind_keys(crate::views::notes::list::bindings());
    cx.bind_keys(crate::views::settings::hermes_model::bindings());
    let new_note = to_gpui(&area_stroke(AreaKey::NewNote));
    let new_note: Vec<KeyBinding> = [
        crate::views::notes::list::NOTES_LIST_CONTEXT,
        crate::views::notes::pane::NOTE_PANE_CONTEXT,
    ]
    .into_iter()
    .filter_map(|context| {
        KeyBinding::load(
            &new_note,
            Box::new(crate::views::notes::NewNote),
            Some(predicate(context)),
            false,
            None,
            cx,
        )
        .ok()
    })
    .collect();
    cx.bind_keys(new_note);
    bind_console_keys(KeyOs::CURRENT, keymap, quick_ask_stroke(cx).as_ref(), cx);
    // The app's own prompts (Windows and Linux), last: their Esc must win
    // over Stop Generating's, which has no context.
    if !KeyOs::CURRENT.is_mac() {
        cx.bind_keys(crate::shell::app_prompt::bindings());
        cx.bind_keys(crate::shell::date_picker::bindings());
        let chords = app_chords(keymap, quick_ask_stroke(cx).as_ref(), KeyOs::CURRENT);
        let guard = crate::shell::app_prompt::guard_bindings(&chords, KeyOs::CURRENT, cx);
        cx.bind_keys(guard);
    }
    cx.set_global(shortcut_hints(keymap, quick_ask_stroke(cx).as_ref()));
}

/// Off the Mac, a terminal's console takes the Edit commands with Shift
/// (the Mac's menu bar answers ⌘C there), and gives the shell Ctrl and a
/// letter, whatever the app binds them to elsewhere ([`shell_chords`]).
/// Bound last: GPUI ranks a binding without a context as deep as the
/// focus, and the later of two equals wins.
pub fn bind_console_keys(os: KeyOs, keymap: &Keymap, quick_ask: Option<&KeyStroke>, cx: &mut App) {
    use gpui_kit::component::input::{Copy, Paste, SelectAll};
    let console = crate::views::terminal::console::CONSOLE_CONTEXT;
    cx.set_global(crate::views::terminal::console::AppKeys {
        os,
        chords: console_app_chords(keymap, quick_ask, os),
    });
    if os.is_mac() {
        return;
    }
    let edit: [(AreaKey, Box<dyn gpui_kit::Action>); 4] = [
        (AreaKey::TerminalCopy, Box::new(Copy)),
        (AreaKey::TerminalPaste, Box::new(Paste)),
        (AreaKey::TerminalSelectAll, Box::new(SelectAll)),
        (AreaKey::TerminalFind, Box::new(FindInChat)),
    ];
    let mut bindings = vec![];
    for stroke in shell_chords(os) {
        match KeyBinding::load(
            &to_gpui_on(&stroke, os),
            Box::new(gpui_kit::NoAction),
            Some(predicate(console)),
            false,
            None,
            cx,
        ) {
            Ok(b) => bindings.push(b),
            Err(e) => log::warn!("cannot leave {stroke:?} to the shell: {e:?}"),
        }
    }
    for (key, action) in edit {
        match KeyBinding::load(
            &to_gpui_on(&area_stroke_on(key, os), os),
            action,
            Some(predicate(console)),
            false,
            None,
            cx,
        ) {
            Ok(b) => bindings.push(b),
            Err(e) => log::warn!("cannot bind {key:?}: {e:?}"),
        }
    }
    cx.bind_keys(bindings);
}

/// A key context predicate the app writes (always well formed).
fn predicate(context: &str) -> std::rc::Rc<gpui_kit::KeyBindingContextPredicate> {
    std::rc::Rc::new(
        gpui_kit::KeyBindingContextPredicate::parse(context)
            .unwrap_or_else(|e| panic!("{context}: {e:?}")),
    )
}

/// Where a fixed chord is bound: everywhere, and from a text field too
/// where a field would otherwise take it; Delete only in the sidebar's
/// list (a text field keeps ⌘⌫ for deleting to the start of the line).
fn fixed_contexts(command: FixedCommand) -> &'static [Option<&'static str>] {
    use FixedCommand as F;
    match command {
        // Edit › Find › Find…: also from a text field, where Kit's own ⌘F
        // (search inside a code editor) would otherwise take it. Chat ›
        // Stop Speaking: ⌘., the Mac's Cancel, from a text field too.
        F::FindInChat | F::StopSpeaking => &[None, Some("Input")],
        F::DeleteChat => &[Some(SIDEBAR_LIST_CONTEXT)],
        _ => &[None],
    }
}

/// The action a fixed chord fires.
pub fn fixed_action(command: FixedCommand) -> Box<dyn gpui_kit::Action> {
    use FixedCommand as F;
    match command {
        F::NewTemporaryChat => Box::new(NewTemporaryChat),
        F::SearchChats => Box::new(FindChats),
        F::DeleteChat => Box::new(DeleteChat),
        F::NextChat => Box::new(NextChat),
        F::PreviousChat => Box::new(PreviousChat),
        F::Regenerate => Box::new(RegenerateLastAnswer),
        F::StopSpeaking => Box::new(crate::actions::StopSpeaking),
        F::ExpandEditor => Box::new(crate::actions::ExpandEditor),
        F::AskConduit => Box::new(crate::actions::AskConduit),
        F::ChatSettings => Box::new(crate::actions::ChatSettings),
        F::FindInChat => Box::new(FindInChat),
        F::FindNext => Box::new(FindNext),
        F::FindPrevious => Box::new(FindPrevious),
        F::ActualSize => Box::new(ActualSize),
        F::ZoomIn => Box::new(ZoomIn),
        F::ZoomOut => Box::new(ZoomOut),
        F::Settings => Box::new(OpenSettings),
        F::Quit => Box::new(Quit),
        F::Hide => Box::new(Hide),
        F::HideOthers => Box::new(HideOthers),
        F::CloseWindow => Box::new(CloseWindow),
        F::Minimize => Box::new(Minimize),
        F::FullScreen => Box::new(ToggleFullScreen),
        F::Back => Box::new(GoBack),
        F::Forward => Box::new(GoForward),
        F::GoToSection(n) => Box::new(GoToSection {
            index: usize::from(n),
        }),
        F::NextArea => Box::new(crate::actions::MoveFocusToNextArea),
        F::PreviousArea => Box::new(crate::actions::MoveFocusToPreviousArea),
    }
}

/// The Quick Ask chord (Settings › Desktop), global or not.
fn quick_ask_stroke(cx: &App) -> Option<KeyStroke> {
    let settings = cx.try_global::<AppState>()?.settings.read(cx);
    Some(settings.prefs.desktop.quick_ask_stroke())
}

/// The chords tooltips show, as menus write them.
pub fn shortcut_hints(keymap: &Keymap, quick_ask: Option<&KeyStroke>) -> ShortcutHints {
    let mac = cfg!(target_os = "macos");
    let table = keymap.table();
    let chord = |action: ShortcutAction| -> Option<SharedString> {
        table
            .iter()
            .find(|s| s.action == action && action.is_live() && s.while_typing)
            .map(|s| describe(&s.stroke, mac).into())
    };
    ShortcutHints {
        new_chat: chord(ShortcutAction::NewChat),
        toggle_sidebar: chord(ShortcutAction::ToggleSidebar),
        settings: Some(describe(&KeyStroke::new(",").primary(), mac).into()),
        palette: chord(ShortcutAction::OpenPalette),
        model_picker: chord(ShortcutAction::FocusModelPicker),
        stop: chord(ShortcutAction::StopGenerating),
        send: Some(describe(&KeyStroke::new("enter"), mac).into()),
        copy_last_reply: chord(ShortcutAction::CopyLastResponse),
        quick_ask: quick_ask.map(|s| describe(s, mac).into()),
        // The sidebar's search field teaches its own chord.
        find: Some(describe(&search_chats_stroke(), mac).into()),
        temporary_chat: Some(describe(&fixed_stroke(FixedCommand::NewTemporaryChat), mac).into()),
        regenerate: Some(describe(&fixed_stroke(FixedCommand::Regenerate), mac).into()),
        dictate: chord(ShortcutAction::Dictate),
        read_aloud: chord(ShortcutAction::ReadAloud),
        voice_call: chord(ShortcutAction::VoiceCall),
    }
}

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

/// What the menu bar follows.
#[derive(Clone, Debug, PartialEq)]
pub struct MenuState {
    /// The Go menu's sections: the areas the sidebar shows, in its order
    /// (⌘1 the first). Empty without the main frame.
    pub areas: Vec<Area>,
    pub can_go_back: bool,
    pub can_go_forward: bool,
    pub sidebar_visible: bool,
    /// View › Show or Hide Side Pane: whether it is open; `None` where the
    /// side pane is not offered (off the Mac).
    pub side_pane: Option<bool>,
    pub full_screen: bool,
    /// The open chat, when it takes changes (not another user's).
    pub chat: Option<ChatMenuState>,
    /// The open Hermes session, whose commands the Chat menu has instead.
    pub hermes: Option<conduit_protocol::HermesSessionDto>,
    /// Chats are chosen in the sidebar: Archive, Move to and Delete… act
    /// on them, and the commands for one chat are off
    /// (`SidebarView::on_selection`).
    pub choosing: bool,
    /// Folders a chat may be filed in: `(id, name)`, by name.
    pub folders: Vec<(String, String)>,
    /// The View menu's zoom items.
    pub zoom: ZoomState,
    /// Chat › Chat Settings… and Tool Settings… have something to show.
    pub chat_settings: bool,
    pub tool_settings: bool,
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
            hermes: None,
            choosing: false,
            folders: vec![],
            zoom: ZoomState::default(),
            chat_settings: false,
            tool_settings: false,
            save_chat: false,
            hermes_context: false,
            compact: false,
            hermes_checkpoints: false,
            hermes_gateway: false,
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

/// The menu bar as last installed, and whether the main window is full
/// screen (its bounds observer reports it).
#[derive(Default)]
struct MenuSnapshot {
    state: Option<MenuState>,
    full_screen: bool,
}

impl Global for MenuSnapshot {}

/// The main window entered or left full screen.
pub fn set_full_screen(full_screen: bool, cx: &mut App) {
    if cx.default_global::<MenuSnapshot>().full_screen != full_screen {
        cx.global_mut::<MenuSnapshot>().full_screen = full_screen;
        refresh_menus(cx);
    }
}

/// The state the menus should show now.
pub fn menu_state(cx: &App) -> MenuState {
    let full_screen = cx
        .try_global::<MenuSnapshot>()
        .is_some_and(|s| s.full_screen);
    let Some(state) = cx.try_global::<AppState>() else {
        return MenuState {
            full_screen,
            ..MenuState::default()
        };
    };
    let sidebar_visible = state.layout.read(cx).state.sidebar_visible;
    let side_pane =
        crate::views::side_pane::OFFERED.then(|| state.layout.read(cx).state.side_pane_open);
    let zoom = ZoomState::of(&state.settings.read(cx).prefs.appearance);
    let chat_list = state.stores.chat_list.read(cx);
    let branches = state
        .main_view
        .as_ref()
        .is_some_and(|v| v.read(cx).chat_pane.read(cx).branches(cx));
    let chat = state
        .stores
        .navigation
        .read(cx)
        .selected_chat()
        .and_then(|id| chat_list.find(id))
        .filter(|c| !c.read_only)
        .map(|c| ChatMenuState {
            pinned: c.pinned,
            archived: c.archived,
            folder_id: c.folder_id.clone(),
            unread: c.unread,
            offered: c.menu.clone(),
            branches,
        });
    let mut folders: Vec<(String, String)> = chat_list
        .list
        .as_ref()
        .map(|l| {
            l.folders
                .iter()
                .filter(|f| f.can_write)
                .map(|f| (f.id.clone(), f.name.clone()))
                .collect()
        })
        .unwrap_or_default();
    folders.sort_by_key(|(_, name)| name.to_lowercase());
    let main = state
        .main_view
        .as_ref()
        .is_some_and(|v| v.read(cx).shows_main(cx));
    let areas = if main {
        crate::stores::areas::visible_areas(&state.stores.session.read(cx).capabilities())
    } else {
        vec![]
    };
    let usable = |step: &crate::stores::navigation::Selection| areas.contains(&step.area());
    let navigation = state.stores.navigation.read(cx);
    let (can_go_back, can_go_forward) = (
        main && navigation.can_go_back(usable),
        main && navigation.can_go_forward(usable),
    );
    let offer = state
        .main_view
        .as_ref()
        .filter(|_| main)
        .map(|v| v.read(cx).chat_pane.read(cx).settings_offer.clone())
        .unwrap_or_default();
    let save_chat = state
        .main_view
        .as_ref()
        .filter(|_| main)
        .is_some_and(|v| v.read(cx).chat_pane.read(cx).can_save_temporary(cx));
    let hermes = match navigation.selected_item() {
        Some(crate::stores::navigation::AreaItem::HermesSession(id)) if main => {
            state.stores.areas.read(cx).hermes_session(id).cloned()
        }
        _ => None,
    };
    let dictating = state.main_view.as_ref().filter(|_| main).is_some_and(|v| {
        let composer = v.read(cx).chat_pane.read(cx).composer.clone();
        composer.read(cx).dictating(cx)
    });
    let choosing = state
        .main_view
        .as_ref()
        .filter(|_| main)
        .is_some_and(|v| v.read(cx).sidebar.read(cx).has_selection());
    let hermes_filters = state
        .main_view
        .as_ref()
        .filter(|_| areas.contains(&Area::Hermes))
        .map(|v| v.read(cx).sidebar.read(cx).hermes_filters(cx))
        .unwrap_or_default();
    MenuState {
        hermes_filters,
        areas,
        can_go_back,
        can_go_forward,
        sidebar_visible,
        side_pane,
        full_screen,
        chat,
        hermes,
        choosing,
        folders,
        zoom,
        chat_settings: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).can_open_chat_settings(cx)),
        tool_settings: !offer.tool_targets.is_empty(),
        save_chat,
        hermes_context: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).hermes_context(cx)),
        compact: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).can_compact(cx)),
        hermes_checkpoints: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).hermes_checkpoints(cx)),
        hermes_gateway: crate::views::sidebar::hermes_gateway(&state.stores, cx),
        dictating,
        ask_conduit: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).can_ask_conduit(cx)),
        read_aloud: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).can_read_aloud(cx)),
        speaking: state.stores.speech.read(cx).is_active(),
        in_call: state.stores.call.read(cx).is_active(),
        call_ready: state
            .main_view
            .as_ref()
            .filter(|_| main)
            .is_some_and(|v| v.read(cx).chat_pane.read(cx).call_startable(cx)),
        admin_panel: admin_panel_offered(&state.stores, cx),
    }
}

/// The account in use is an admin on its Open WebUI server (Admin Panel…
/// in the app menu and in the sidebar's account menu).
pub fn admin_panel_offered(stores: &crate::stores::Stores, cx: &App) -> bool {
    let session = stores.session.read(cx);
    session.capabilities().admin_panel
        && !session.hermes_only(cx)
        && stores.accounts.read(cx).active().is_some()
}

/// Installs the menus again when what they show has changed.
pub fn refresh_menus(cx: &mut App) {
    let state = menu_state(cx);
    if cx
        .try_global::<MenuSnapshot>()
        .and_then(|s| s.state.as_ref())
        == Some(&state)
    {
        return;
    }
    install(state, cx);
}

/// Installs the localized menu bar.
pub fn set_menus(cx: &mut App) {
    let state = menu_state(cx);
    install(state, cx);
}

fn install(state: MenuState, cx: &mut App) {
    let l: L10n = cx.l10n().clone();
    let menus = build_menus(&l, &state);
    let move_disabled = move_to_disabled(&state);
    let export_disabled = export_disabled(&state);
    cx.default_global::<MenuSnapshot>().state = Some(state);
    cx.set_menus(menus);
    // GPUI's `disabled` on a submenu does not reach AppKit, which enables
    // every item holding a submenu.
    #[cfg(target_os = "macos")]
    {
        let mut off = vec![];
        if move_disabled {
            off.push(l.desktop_menu_move_to());
        }
        if export_disabled {
            off.push(l.chat_export_action());
        }
        if !off.is_empty() {
            crate::shell::macos::disable_submenus(&l.desktop_menu_chat(), &off);
        }
        // GPUI writes "tab" as the key equivalent's text (AppKit draws T).
        crate::shell::macos::tab_key_equivalents(
            &l.desktop_menu_chat(),
            &[
                (l.desktop_menu_previous_chat(), true),
                (l.desktop_menu_next_chat(), false),
            ],
        );
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (move_disabled, export_disabled);
}

/// Chat › Export Chat has nothing to export: no chat open, or one whose
/// backend offers no export (the core's rule, as the menu item reads it).
pub fn export_disabled(state: &MenuState) -> bool {
    !state.chat.as_ref().is_some_and(|c| c.offered.export)
        || taken_by_selection(
            state,
            &ChatCommand::Export(conduit_protocol::ChatExportFormat::Json),
        )
}

/// A command for one chat while chats are chosen: they take it and leave
/// it undone, so its item is greyed.
fn taken_by_selection(state: &MenuState, command: &ChatCommand) -> bool {
    state.choosing && crate::views::sidebar::bulk_action(command).is_none()
}

/// Chat › Move to has nothing to act on: no chat open (or another user's),
/// or no folder to file it in.
pub fn move_to_disabled(state: &MenuState) -> bool {
    !state.chat.as_ref().is_some_and(|c| c.offered.r#move) || state.folders.is_empty()
}

/// The menu bar for `state`, in `l`'s words.
pub fn build_menus(l10n: &L10n, state: &MenuState) -> Vec<Menu> {
    let notes = state.areas.contains(&Area::Notes);
    let mut menus = vec![
        Menu::new("Conduit").items(
            [
                MenuItem::action(l10n.about_conduit(), About),
                MenuItem::action(l10n.desktop_check_for_updates(), CheckForUpdates),
                MenuItem::separator(),
                MenuItem::action(l10n.desktop_menu_settings(), OpenSettings),
            ]
            .into_iter()
            .chain(admin_item(l10n, state))
            .chain([
                MenuItem::separator(),
                MenuItem::os_submenu(l10n.desktop_menu_services(), SystemMenuType::Services),
                MenuItem::separator(),
                MenuItem::action(l10n.desktop_menu_hide(), Hide),
                MenuItem::action(l10n.desktop_menu_hide_others(), HideOthers),
                MenuItem::action(l10n.desktop_menu_show_all(), ShowAll),
                MenuItem::separator(),
                MenuItem::action(l10n.desktop_menu_quit(), Quit),
            ]),
        ),
        Menu::new(l10n.file()).items(file_menu_items(l10n, state)),
        Menu::new(l10n.edit()).items(edit_menu_items(l10n)),
        Menu::new(l10n.desktop_menu_view()).items(view_menu_items(l10n, state)),
        Menu::new(l10n.desktop_menu_go()).items(go_menu_items(l10n, state)),
        Menu::new(l10n.desktop_menu_chat()).items(chat_menu_items(l10n, state)),
        Menu::new(l10n.desktop_menu_window()).items([
            MenuItem::action(l10n.desktop_minimize_window(), Minimize),
            MenuItem::action(l10n.desktop_menu_zoom(), Zoom),
            MenuItem::separator(),
            MenuItem::action(l10n.desktop_tray_quick_ask(), ToggleQuickAsk),
            MenuItem::separator(),
            MenuItem::action(l10n.desktop_menu_bring_all_to_front(), BringAllToFront),
        ]),
        Menu::new(l10n.desktop_menu_help()).items(help_menu_items(l10n)),
    ];
    if notes {
        // Format, after Edit, as Notes' and TextEdit's: greyed unless a
        // note is being edited (the editor answers its actions).
        menus.insert(3, format_menu(l10n));
    }
    menus
}

/// Admin Panel…, for an admin of the Open WebUI account in use.
fn admin_item(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    if state.admin_panel {
        vec![MenuItem::action(
            l10n.desktop_admin_panel_menu(),
            crate::actions::OpenAdminPanel,
        )]
    } else {
        vec![]
    }
}

/// File: the new items, then Close Window.
fn file_menu_items(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    let mut items: Vec<MenuItem> = [
        MenuItem::action(l10n.new_chat(), NewChat),
        MenuItem::action(l10n.desktop_new_temporary_chat(), NewTemporaryChat),
        // Finder's and Notes' New Folder: greyed where folders cannot
        // be made (no handler answers it then).
        MenuItem::action(l10n.desktop_new_folder(), NewFolder),
        // New Channel… likewise, for an account that may make one.
        MenuItem::action(
            l10n.desktop_new_channel(),
            crate::views::channels::NewChannel,
        ),
    ]
    .into_iter()
    // With Hermes on: New Room…, greyed where no room can be made.
    .chain(state.areas.contains(&Area::Hermes).then(|| {
        MenuItem::action(
            l10n.desktop_hermes_new_room_menu(),
            crate::views::hermes_rooms::NewRoom,
        )
    }))
    .chain([
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_close_window(), CloseWindow),
    ])
    .collect();
    if state.areas.contains(&Area::Notes) {
        // File › New Note, after New Temporary Chat (⌘N while the Notes
        // section is shown, as Notes' own).
        items.insert(
            2,
            MenuItem::action(l10n.desktop_new_note(), crate::views::notes::NewNote),
        );
    }
    items
}

fn edit_menu_items(l10n: &L10n) -> Vec<MenuItem> {
    vec![
        MenuItem::os_action(l10n.desktop_menu_undo(), Undo, OsAction::Undo),
        MenuItem::os_action(l10n.desktop_menu_redo(), Redo, OsAction::Redo),
        MenuItem::separator(),
        MenuItem::os_action(l10n.desktop_menu_cut(), Cut, OsAction::Cut),
        MenuItem::os_action(l10n.copy(), Copy, OsAction::Copy),
        MenuItem::os_action(l10n.desktop_menu_paste(), Paste, OsAction::Paste),
        MenuItem::os_action(
            l10n.desktop_menu_select_all(),
            SelectAll,
            OsAction::SelectAll,
        ),
        // Terminal's Clear Scrollback, greyed where no console has the
        // keys (no handler answers it then).
        MenuItem::action(
            l10n.desktop_terminal_clear_scrollback(),
            crate::views::terminal::console::ClearScrollback,
        ),
        MenuItem::separator(),
        // Mail's Find submenu: find in what is open, then search the
        // whole list.
        MenuItem::submenu(Menu::new(l10n.desktop_menu_find_submenu()).items([
            MenuItem::action(l10n.desktop_menu_find(), FindInChat),
            MenuItem::action(l10n.desktop_find_next(), FindNext),
            MenuItem::action(l10n.desktop_find_previous(), FindPrevious),
            MenuItem::separator(),
            MenuItem::action(l10n.desktop_menu_search_chats(), FindChats),
        ])),
    ]
}

fn view_menu_items(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    let zoom = state.zoom;
    vec![MenuItem::action(
        if state.sidebar_visible {
            l10n.desktop_menu_hide_sidebar()
        } else {
            l10n.desktop_menu_show_sidebar()
        },
        ToggleSidebar,
    )]
    .into_iter()
    .chain(state.side_pane.map(|open| {
        MenuItem::action(
            if open {
                l10n.desktop_menu_hide_side_pane()
            } else {
                l10n.desktop_menu_show_side_pane()
            },
            ToggleSidePane,
        )
    }))
    .chain(hermes_filter_items(l10n, &state.hermes_filters))
    .chain([
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_search_chats_and_commands(), OpenPalette),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_actual_size(), ActualSize).disabled(!zoom.can_reset),
        MenuItem::action(l10n.desktop_menu_zoom_in(), ZoomIn).disabled(!zoom.can_zoom_in),
        MenuItem::action(l10n.desktop_menu_zoom_out(), ZoomOut).disabled(!zoom.can_zoom_out),
        MenuItem::separator(),
        MenuItem::action(
            if state.full_screen {
                l10n.desktop_menu_exit_full_screen()
            } else {
                l10n.desktop_menu_enter_full_screen()
            },
            ToggleFullScreen,
        ),
    ])
    .collect()
}

/// View's Hermes list filters, after the sidebar's own command: as the
/// funnel's menu, a checkmark each.
fn hermes_filter_items(
    l10n: &L10n,
    filters: &[(crate::views::sidebar::HermesFilter, bool)],
) -> Vec<MenuItem> {
    use crate::views::sidebar::{HermesFilter, HermesListFilter};
    if filters.is_empty() {
        return vec![];
    }
    std::iter::once(MenuItem::separator())
        .chain(filters.iter().map(|&(filter, on)| {
            let label = match filter {
                HermesFilter::Archived => l10n.desktop_menu_hermes_show_archived(),
                HermesFilter::ScheduledRuns => l10n.hermes_show_scheduled_runs(),
            };
            MenuItem::action(label, HermesListFilter { filter, on: !on }).checked(on)
        }))
        .collect()
}

fn help_menu_items(l10n: &L10n) -> Vec<MenuItem> {
    vec![
        MenuItem::action(l10n.desktop_menu_conduit_help(), OpenHelp),
        MenuItem::action(l10n.desktop_menu_keyboard_shortcuts(), ShowShortcuts),
    ]
}

/// ☰ off the Mac, in place of the menu bar (`zoom_percent`: the message
/// text size against the density's own, for GNOME's zoom row).
/// * Windows: File's items, then Edit, View, Go and Chat as submenus, then
///   Quick Ask, Settings…, Help (with the Conduit menu's About and Check for
///   Updates…) and Exit.
/// * GNOME's primary menu: the new items but New Chat (the sidebar's first
///   row, or the header bar's button while the sidebar hides), a zoom row, Preferences, Keyboard Shortcuts, Help and
///   About; no Quit, as GNOME apps leave it to Ctrl+Q.
pub fn primary_menu(
    l10n: &L10n,
    state: &MenuState,
    style: ChromeStyle,
    zoom_percent: u32,
) -> Vec<ChromeMenuItem> {
    use conduit_components::chrome::menu::{from_gpui, tidy};
    let submenu =
        |name: String, items: Vec<MenuItem>| ChromeMenuItem::submenu(name, from_gpui(items));
    let items = match style {
        ChromeStyle::Windows => {
            let mut items = from_gpui(file_menu_items(l10n, state));
            items.extend([
                ChromeMenuItem::Separator,
                submenu(l10n.edit(), edit_menu_items(l10n)),
            ]);
            if state.areas.contains(&Area::Notes) {
                let format = format_menu(l10n);
                items.push(submenu(format.name.to_string(), format.items));
            }
            items.extend([
                submenu(l10n.desktop_menu_view(), view_menu_items(l10n, state)),
                submenu(l10n.desktop_menu_go(), go_menu_items(l10n, state)),
                submenu(l10n.desktop_menu_chat(), chat_menu_items(l10n, state)),
                ChromeMenuItem::Separator,
                ChromeMenuItem::action(l10n.desktop_tray_quick_ask(), ToggleQuickAsk),
                ChromeMenuItem::action(l10n.desktop_menu_settings(), OpenSettings),
            ]);
            items.extend(from_gpui(admin_item(l10n, state)));
            items.extend([
                submenu(
                    l10n.desktop_menu_help(),
                    help_menu_items(l10n)
                        .into_iter()
                        .chain([
                            MenuItem::separator(),
                            MenuItem::action(l10n.desktop_check_for_updates(), CheckForUpdates),
                            MenuItem::action(l10n.about_conduit(), About),
                        ])
                        .collect(),
                ),
                ChromeMenuItem::Separator,
                ChromeMenuItem::action(l10n.desktop_menu_exit(), Quit),
            ]);
            items
        }
        ChromeStyle::Gnome => {
            // File's new items; New Chat is the sidebar's first row (the
            // header bar's button while it hides), and Close Window the
            // window controls'.
            let mut items: Vec<ChromeMenuItem> = from_gpui(file_menu_items(l10n, state))
                .into_iter()
                .filter(|i| match i {
                    ChromeMenuItem::Action { action, .. } => {
                        !action.partial_eq(&NewChat) && !action.partial_eq(&CloseWindow)
                    }
                    _ => true,
                })
                .collect();
            let zoom = state.zoom;
            items.extend([
                ChromeMenuItem::Separator,
                ChromeMenuItem::Zoom(ZoomRow {
                    level: format!("{zoom_percent}%").into(),
                    out: ZoomPart {
                        label: l10n.desktop_menu_zoom_out().into(),
                        action: Box::new(ZoomOut),
                        disabled: !zoom.can_zoom_out,
                    },
                    reset: ZoomPart {
                        label: l10n.desktop_menu_actual_size().into(),
                        action: Box::new(ActualSize),
                        disabled: !zoom.can_reset,
                    },
                    zoom_in: ZoomPart {
                        label: l10n.desktop_menu_zoom_in().into(),
                        action: Box::new(ZoomIn),
                        disabled: !zoom.can_zoom_in,
                    },
                }),
                ChromeMenuItem::Separator,
                ChromeMenuItem::action(l10n.desktop_menu_preferences(), OpenSettings),
            ]);
            items.extend(from_gpui(admin_item(l10n, state)));
            items.extend([
                ChromeMenuItem::action(l10n.desktop_menu_keyboard_shortcuts(), ShowShortcuts),
                ChromeMenuItem::action(l10n.desktop_menu_help(), OpenHelp),
                ChromeMenuItem::action(l10n.about_conduit(), About),
            ]);
            items
        }
    };
    tidy(items)
}

/// ☰'s items as they stand, with focus where it is in `window` (☰ hasn't
/// taken it yet): each with the chord its action has there, and Edit ›
/// Copy greyed where it would copy nothing.
pub fn chrome_menu_items(
    style: ChromeStyle,
    window: &mut gpui_kit::Window,
    cx: &mut App,
) -> Vec<ChromeMenuItem> {
    let contexts = window.context_stack();
    let copies = copy_available(
        &contexts,
        gpui_kit::base::TextSelection::has_selection(window, cx),
    );
    let l = cx.l10n().clone();
    let state = menu_state(cx);
    let percent = cx
        .try_global::<AppState>()
        .map_or(100, |s| zoom_percent(&s.settings.read(cx).prefs.appearance));
    let items = primary_menu(&l, &state, style, percent);
    let keymap = cx.key_bindings();
    let keymap = keymap.borrow();
    let items = conduit_components::chrome::menu::with_shortcuts(items, &mut |action| {
        let binding = shown_binding(&keymap, action, &contexts)?;
        let [stroke] = binding.keystrokes() else {
            return None;
        };
        // The keys as the OS writes them (Windows shows Ctrl+Shift+= for a
        // binding of Ctrl++ on a US layout).
        let shown = gpui_kit::Keystroke {
            modifiers: *stroke.modifiers(),
            key: stroke.key().to_string(),
            key_char: None,
        };
        from_gpui(&shown).map(|s| describe(&s, cfg!(target_os = "macos")).into())
    });
    conduit_components::chrome::menu::grey(items, &mut |action| copies || !action.partial_eq(&Copy))
}

/// The binding ☰ writes beside `action`, with focus where `contexts` say:
/// its first chord (one bound everywhere first) that does `action` there,
/// or does nothing else there (a key of one area, as the Format menu's,
/// which the Mac's menu bar shows too). A chord another command answers
/// there is that command's: ⌘N is New Chat outside Notes and New Note in
/// it, as the Mac binds them.
fn shown_binding(
    keymap: &gpui_kit::Keymap,
    action: &dyn gpui_kit::Action,
    contexts: &[gpui_kit::KeyContext],
) -> Option<KeyBinding> {
    let mut bindings: Vec<&KeyBinding> = keymap.bindings_for_action(action).collect();
    bindings.sort_by_key(|b| b.predicate().is_some());
    bindings
        .into_iter()
        .find(|b| {
            let [stroke] = b.keystrokes() else {
                return false;
            };
            let (answers, _) = keymap.bindings_for_input(&[stroke.inner().clone()], contexts);
            answers
                .first()
                .is_none_or(|first| first.action().partial_eq(action))
        })
        .cloned()
}

/// Whether Edit › Copy would copy anything with focus where `contexts`
/// say, `selection` telling whether text is selected in the window: a text
/// field, the terminal's console and a note copy their own selection, and
/// GPUI Kit's root copies selected text. Elsewhere only the root answers
/// Copy, on every window, and finds nothing to copy.
fn copy_available(contexts: &[gpui_kit::KeyContext], selection: bool) -> bool {
    use crate::views::notes::editor::EDITOR_CONTEXT;
    use crate::views::terminal::console::CONSOLE_CONTEXT;
    selection
        || contexts.iter().any(|c| {
            c.contains("Input") || c.contains(CONSOLE_CONTEXT) || c.contains(EDITOR_CONTEXT)
        })
}

/// GNOME's zoom row's size: the message text size against the density's
/// own, as a percentage.
pub fn zoom_percent(appearance: &Appearance) -> u32 {
    let own = conduit_components::theme::Metrics::for_density(appearance.density.into()).body;
    (appearance.effective_text_size() / own * 100.).round() as u32
}

/// The Format menu: a note's paragraph styles, text styles, lists and
/// blocks, with the editor's keys.
fn format_menu(l10n: &L10n) -> Menu {
    use crate::views::notes::editor as e;
    Menu::new(l10n.desktop_note_format()).items([
        MenuItem::action(l10n.desktop_note_style_title(), e::Title),
        MenuItem::action(l10n.desktop_note_style_heading(), e::Heading),
        MenuItem::action(l10n.desktop_note_style_subheading(), e::Subheading),
        MenuItem::action(l10n.desktop_note_style_body(), e::Body),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_note_bold(), e::ToggleBold),
        MenuItem::action(l10n.desktop_note_italic(), e::ToggleItalic),
        MenuItem::action(l10n.desktop_note_strikethrough(), e::ToggleStrike),
        MenuItem::action(l10n.desktop_note_code(), e::ToggleCode),
        MenuItem::action(l10n.desktop_add_link_ellipsis(), e::AddLink),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_note_bulleted_list(), e::BulletList),
        MenuItem::action(l10n.desktop_note_numbered_list(), e::NumberedList),
        MenuItem::action(l10n.desktop_note_checklist(), e::Checklist),
        MenuItem::action(l10n.desktop_note_mark_checked(), e::ToggleChecked),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_note_quote(), e::QuoteBlock),
        MenuItem::action(l10n.desktop_note_code_block(), e::CodeBlock),
    ])
}

/// The Go menu, as Finder's: Back and Forward, then each area the account
/// has, in 0.2.0's order (a destination that is a top row now keeps its
/// number), ⌘1 for the first.
fn go_menu_items(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    let mut items = vec![
        MenuItem::action(l10n.desktop_menu_back(), GoBack).disabled(!state.can_go_back),
        MenuItem::action(l10n.desktop_menu_forward(), GoForward).disabled(!state.can_go_forward),
    ];
    if !state.areas.is_empty() {
        items.push(MenuItem::separator());
    }
    for (i, area) in state.areas.iter().take(GO_SECTIONS).enumerate() {
        items.push(MenuItem::action(
            crate::views::sidebar::area_label(*area, l10n),
            GoToSection { index: i + 1 },
        ));
    }
    // The keyboard's way between the window's areas, and out of the
    // terminal, whose Tab is the shell's.
    items.push(MenuItem::separator());
    items.push(MenuItem::action(
        l10n.desktop_menu_next_area(),
        crate::actions::MoveFocusToNextArea,
    ));
    items.push(MenuItem::action(
        l10n.desktop_menu_previous_area(),
        crate::actions::MoveFocusToPreviousArea,
    ));
    items
}

/// The Chat menu: the open chat's commands in [`CHAT_COMMAND_ORDER`] (as its
/// context menu lists them), then its sheets (Chat Settings…, Tool
/// Settings…, Show Branches…, Save Chat) just before Delete…, as the
/// toolbar's More menu has them, then the model and the message field, then
/// the answer's.
fn chat_menu_items(l10n: &L10n, state: &MenuState) -> Vec<MenuItem> {
    let no_chat = state.chat.is_none();
    let swallowed = |command: ChatCommand| taken_by_selection(state, &command);
    let chat = state.chat.clone();
    let offered = chat.as_ref().map(|c| c.offered.clone()).unwrap_or_default();
    let filed = chat
        .as_ref()
        .is_some_and(|c| c.folder_id.is_some() && c.offered.r#move);
    let move_to = state
        .folders
        .iter()
        .map(|(id, name)| {
            MenuItem::action(
                name.clone(),
                MoveChatTo {
                    folder_id: Some(id.clone()),
                },
            )
            .checked(chat.as_ref().and_then(|c| c.folder_id.as_deref()) == Some(id.as_str()))
        })
        .collect::<Vec<_>>();
    let move_disabled = move_to_disabled(state);
    let mut move_to = Some(move_to);
    let mut items = vec![];
    // A Hermes session: its own commands, in the same slots.
    let hermes = state.hermes.as_ref().map(|session| {
        (
            session.id.clone(),
            crate::views::hermes_sessions::commands(session, state.hermes_gateway),
        )
    });
    for slot in CHAT_COMMAND_ORDER {
        if let Some((session_id, commands)) = &hermes {
            for command in commands.iter().filter(|c| c.slot() == slot) {
                if slot == ChatCommandSlot::Delete {
                    items.push(MenuItem::separator());
                    // The open session's own sheet, as the toolbar's More
                    // has it before Delete….
                    if state.hermes_context {
                        items.push(MenuItem::action(
                            l10n.desktop_hermes_context_usage_menu(),
                            crate::actions::ShowContextUsage,
                        ));
                    }
                    if state.hermes_checkpoints {
                        items.push(MenuItem::action(
                            l10n.desktop_hermes_checkpoints_menu(),
                            crate::actions::ShowCheckpoints,
                        ));
                    }
                    if state.hermes_context || state.hermes_checkpoints {
                        items.push(MenuItem::separator());
                    }
                }
                items.push(MenuItem::action(
                    command.label(l10n),
                    crate::views::hermes_sessions::HermesMenu {
                        session_id: session_id.clone(),
                        command: *command,
                    },
                ));
            }
            continue;
        }
        match slot {
            ChatCommandSlot::Pin => items.push(
                MenuItem::action(
                    if chat.as_ref().is_some_and(|c| c.pinned) {
                        l10n.desktop_unpin_chat()
                    } else {
                        l10n.desktop_pin_chat()
                    },
                    TogglePinChat,
                )
                .disabled(no_chat || swallowed(ChatCommand::Pin)),
            ),
            ChatCommandSlot::Rename => items.push(
                MenuItem::action(l10n.desktop_menu_rename_chat(), RenameChat)
                    .disabled(no_chat || swallowed(ChatCommand::Rename)),
            ),
            // Only a LibreChat chat has it.
            ChatCommandSlot::Duplicate if offered.duplicate => items.push(
                MenuItem::action(l10n.libre_chat_duplicate_chat(), DuplicateChat)
                    .disabled(swallowed(ChatCommand::Duplicate)),
            ),
            ChatCommandSlot::Duplicate => {}
            ChatCommandSlot::MarkUnread => items.push(
                MenuItem::action(
                    if chat.as_ref().is_some_and(|c| c.unread) {
                        l10n.desktop_mark_as_read()
                    } else {
                        l10n.mark_as_unread()
                    },
                    MarkChatUnread,
                )
                .disabled(!offered.mark_unread || swallowed(ChatCommand::MarkUnread)),
            ),
            ChatCommandSlot::GenerateTitle => items.push(
                MenuItem::action(l10n.generate_title(), GenerateChatTitle)
                    .disabled(!offered.generate_title || swallowed(ChatCommand::GenerateTitle)),
            ),
            ChatCommandSlot::Export => items.push(MenuItem::submenu(
                Menu::new(l10n.chat_export_action())
                    .items(vec![
                        MenuItem::action(
                            format!("{}…", l10n.chat_export_json()),
                            ExportChatAs {
                                format: conduit_protocol::ChatExportFormat::Json,
                            },
                        ),
                        MenuItem::action(
                            format!("{}…", l10n.chat_export_markdown()),
                            ExportChatAs {
                                format: conduit_protocol::ChatExportFormat::Markdown,
                            },
                        ),
                    ])
                    .disabled(export_disabled(state)),
            )),
            ChatCommandSlot::Share => items.push(
                MenuItem::action(l10n.desktop_share_chat_sheet(), ShareChat)
                    .disabled(!offered.share || swallowed(ChatCommand::Share)),
            ),
            ChatCommandSlot::MoveTo => items.push(MenuItem::submenu(
                Menu::new(l10n.desktop_menu_move_to())
                    .items(move_to.take().unwrap_or_default())
                    .disabled(move_disabled),
            )),
            ChatCommandSlot::RemoveFromFolder if filed => items.push(MenuItem::action(
                l10n.desktop_menu_remove_from_folder(),
                MoveChatTo { folder_id: None },
            )),
            ChatCommandSlot::RemoveFromFolder => {}
            ChatCommandSlot::Archive => {
                let archived = chat.as_ref().is_some_and(|c| c.archived);
                items.push(
                    MenuItem::action(
                        if archived {
                            l10n.unarchive()
                        } else {
                            l10n.desktop_archive_chat()
                        },
                        ArchiveChat,
                    )
                    .disabled(
                        no_chat
                            || swallowed(if archived {
                                ChatCommand::Unarchive
                            } else {
                                ChatCommand::Archive
                            }),
                    ),
                )
            }
            // Selecting is the sidebar's own mode: its menus only. Fork and
            // Hide are a Hermes session's. Tags… is in the chat's own
            // menus (the sidebar's and the toolbar's More).
            ChatCommandSlot::Select
            | ChatCommandSlot::Fork
            | ChatCommandSlot::Hide
            | ChatCommandSlot::Tags => {}
            ChatCommandSlot::Delete => {
                items.extend([
                    MenuItem::separator(),
                    MenuItem::action(
                        l10n.desktop_chat_settings_menu(),
                        crate::actions::ChatSettings,
                    )
                    .disabled(!state.chat_settings),
                    MenuItem::action(
                        l10n.desktop_tool_settings_menu(),
                        crate::actions::ToolSettings,
                    )
                    .disabled(!state.tool_settings),
                    MenuItem::action(l10n.desktop_menu_show_branches(), ShowBranches)
                        .disabled(!chat.as_ref().is_some_and(|c| c.branches)),
                ]);
                // Only a Hermes chat has a context window to show, and
                // checkpoints.
                if state.hermes_context {
                    items.push(MenuItem::action(
                        l10n.desktop_hermes_context_usage_menu(),
                        crate::actions::ShowContextUsage,
                    ));
                }
                // An Open WebUI chat its server compacts.
                if state.compact {
                    items.push(MenuItem::action(
                        l10n.desktop_compact_chat_menu(),
                        crate::actions::CompactChat,
                    ));
                }
                if state.hermes_checkpoints {
                    items.push(MenuItem::action(
                        l10n.desktop_hermes_checkpoints_menu(),
                        crate::actions::ShowCheckpoints,
                    ));
                }
                items.extend([
                    MenuItem::action(l10n.save_chat(), SaveTemporaryChat)
                        .disabled(!state.save_chat),
                    MenuItem::separator(),
                    MenuItem::action(l10n.desktop_menu_delete_chat(), DeleteChat).disabled(no_chat),
                ]);
            }
        }
    }
    items.extend([
        MenuItem::separator(),
        // The chat before or after in the sidebar (Safari's Show Previous
        // Tab and Show Next Tab, in that order).
        MenuItem::action(l10n.desktop_menu_previous_chat(), PreviousChat),
        MenuItem::action(l10n.desktop_menu_next_chat(), NextChat),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_choose_model(), FocusModelPicker),
        MenuItem::action(l10n.desktop_shortcut_focus_composer(), FocusComposer),
        MenuItem::action(l10n.desktop_expand_editor(), crate::actions::ExpandEditor),
        MenuItem::action(
            if state.dictating {
                l10n.desktop_stop_dictation()
            } else {
                l10n.start_dictation()
            },
            crate::actions::Dictate,
        ),
        MenuItem::action(l10n.ask_conduit_action(), crate::actions::AskConduit)
            .disabled(!state.ask_conduit),
        MenuItem::separator(),
        MenuItem::action(l10n.regenerate(), RegenerateLastAnswer).disabled(no_chat),
        MenuItem::action(l10n.desktop_stop_generating(), StopGenerating),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_read_aloud(), crate::actions::ReadAloud)
            .disabled(!state.read_aloud),
        MenuItem::action(l10n.desktop_stop_speaking(), crate::actions::StopSpeaking)
            .disabled(!state.speaking),
        MenuItem::action(
            if state.in_call {
                l10n.desktop_end_voice_call()
            } else {
                l10n.desktop_start_voice_call()
            },
            crate::actions::VoiceCall,
        )
        .disabled(!state.in_call && !state.call_ready),
        MenuItem::separator(),
        MenuItem::action(l10n.desktop_menu_copy_last_reply(), CopyLastResponse),
        MenuItem::action(l10n.desktop_menu_copy_last_code_block(), CopyLastCodeBlock),
    ]);
    items
}

/// Whether AppKit enables the menu item for `action` with `vcx`'s window in
/// front: its validation asks `App::is_action_available` (the key window's
/// focus path, then the app's own handlers), outside any window update.
#[cfg(test)]
pub(crate) fn appkit_enables(
    vcx: &mut gpui_kit::VisualTestContext,
    action: &dyn gpui_kit::Action,
) -> bool {
    vcx.update(|window, _| window.activate_window());
    vcx.cx.update(|cx| cx.is_action_available(action))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn titles(menu: &Menu) -> Vec<String> {
        menu.items
            .iter()
            .map(|i| match i {
                MenuItem::Separator => "—".to_string(),
                MenuItem::Action { name, .. } => name.to_string(),
                MenuItem::Submenu(m) => format!("{} ▸", m.name),
                MenuItem::SystemMenu(m) => format!("{} ▸", m.name),
            })
            .collect()
    }

    fn menu<'a>(menus: &'a [Menu], name: &str) -> &'a Menu {
        menus.iter().find(|m| m.name.as_ref() == name).unwrap()
    }

    fn submenu<'a>(menu: &'a Menu, name: &str) -> &'a Menu {
        menu.items
            .iter()
            .find_map(|i| match i {
                MenuItem::Submenu(m) if m.name.as_ref() == name => Some(m),
                _ => None,
            })
            .unwrap()
    }

    fn disabled(menu: &Menu, name: &str) -> bool {
        menu.items
            .iter()
            .find_map(|i| match i {
                MenuItem::Action {
                    name: n, disabled, ..
                } if n.as_ref() == name => Some(*disabled),
                _ => None,
            })
            .unwrap_or_else(|| panic!("no {name}"))
    }

    /// View holds Hermes's list filters, ticked as they are, while Hermes
    /// is set up; nothing of them otherwise.
    #[test]
    fn view_offers_hermes_list_filters_while_hermes_is_set_up() {
        use crate::views::sidebar::HermesFilter;
        let l = L10n::new("en");
        let plain = build_menus(&l, &MenuState::default());
        assert!(
            !titles(menu(&plain, "View"))
                .iter()
                .any(|t| t.contains("Scheduled Runs"))
        );
        let hermes = build_menus(
            &l,
            &MenuState {
                hermes_filters: vec![
                    (HermesFilter::Archived, true),
                    (HermesFilter::ScheduledRuns, false),
                ],
                ..MenuState::default()
            },
        );
        let view = menu(&hermes, "View");
        let at = |name: &str| {
            view.items
                .iter()
                .find(|i| matches!(i, MenuItem::Action { name: n, .. } if n.as_ref() == name))
                .unwrap_or_else(|| panic!("no {name}: {:?}", titles(view)))
        };
        assert!(at("Show Archived Hermes Chats").is_checked());
        assert!(!at("Show Scheduled Runs").is_checked());
    }

    fn open_chat(folder: Option<&str>) -> MenuState {
        MenuState {
            chat: Some(ChatMenuState {
                pinned: true,
                archived: false,
                folder_id: folder.map(str::to_string),
                unread: false,
                // An Open WebUI chat's, as the core offers them.
                offered: conduit_protocol::ChatMenuAbilities {
                    share: true,
                    duplicate: false,
                    r#move: true,
                    mark_unread: true,
                    generate_title: true,
                    export: true,
                    tags: true,
                },
                branches: true,
            }),
            folders: vec![("f1".into(), "Garden".into()), ("f2".into(), "Work".into())],
            ..MenuState::default()
        }
    }

    /// A drawn menu's rows, as `titles` writes the Mac's (submenus with
    /// their rows, greyed rows marked).
    fn drawn(items: &[ChromeMenuItem]) -> Vec<String> {
        items
            .iter()
            .map(|i| match i {
                ChromeMenuItem::Action {
                    label, disabled, ..
                } => format!("{label}{}", if *disabled { " (off)" } else { "" }),
                ChromeMenuItem::Submenu { label, items, .. } => {
                    format!("{label} ▸ [{}]", drawn(items).join(", "))
                }
                ChromeMenuItem::Separator => "—".into(),
                ChromeMenuItem::Zoom(row) => format!(
                    "[{} | {} | {}]",
                    row.out.label, row.level, row.zoom_in.label
                ),
            })
            .collect()
    }

    /// The Mac's `name` menu for `state`, its rows as ☰ draws them.
    fn mac_drawn(l: &L10n, state: &MenuState, name: &str) -> Vec<String> {
        let menu = build_menus(l, state)
            .into_iter()
            .find(|m| m.name.as_ref() == name)
            .unwrap();
        drawn(&conduit_components::chrome::menu::from_gpui(menu.items))
    }

    #[test]
    fn windows_main_menu_holds_file_then_the_menus_as_submenus() {
        let l = L10n::new("en");
        let state = open_chat(None);
        let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
        let sub = |name: &str| format!("{name} ▸ [{}]", mac_drawn(&l, &state, name).join(", "));
        let mut expected = mac_drawn(&l, &state, "File");
        expected.extend([
            "—".to_string(),
            sub("Edit"),
            sub("View"),
            sub("Go"),
            sub("Chat"),
            "—".into(),
            "Quick Ask".into(),
            "Settings…".into(),
            "Help ▸ [Conduit Help, Keyboard Shortcuts, —, Check for Updates…, About Conduit]"
                .into(),
            "—".into(),
            "Exit".into(),
        ]);
        assert_eq!(rows, expected);
        // File's own items lead it, as the design pass mocked.
        assert_eq!(
            rows[..4],
            [
                "New Chat",
                "New Temporary Chat",
                "New Folder",
                "New Channel…"
            ]
        );
    }

    #[test]
    fn windows_main_menu_takes_notes_format_menu_after_edit() {
        let l = L10n::new("en");
        let state = MenuState {
            areas: vec![Area::Chats, Area::Notes],
            ..MenuState::default()
        };
        let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
        assert_eq!(rows[2], "New Note");
        let edit = rows.iter().position(|r| r.starts_with("Edit ▸")).unwrap();
        assert!(rows[edit + 1].starts_with("Format ▸"), "{rows:?}");
    }

    #[test]
    fn gnome_primary_menu_has_the_new_items_a_zoom_row_and_the_app_items() {
        let l = L10n::new("en");
        let state = MenuState {
            areas: vec![Area::Chats, Area::Hermes],
            ..MenuState::default()
        };
        let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Gnome, 115));
        assert_eq!(
            rows,
            [
                // No New Chat: the sidebar's first row is it.
                "New Temporary Chat",
                "New Folder",
                "New Channel…",
                "New Room…",
                "—",
                "[Zoom Out | 115% | Zoom In]",
                "—",
                "Preferences",
                "Keyboard Shortcuts",
                "Help",
                "About Conduit",
            ]
        );
    }

    /// Admin Panel… follows Settings… for an admin of the account in use,
    /// in the Mac's app menu and in ☰ on Windows and GNOME; nobody else
    /// sees it at all.
    #[test]
    fn admin_panel_is_offered_only_to_an_admin_after_settings() {
        let l = L10n::new("en");
        let admin = MenuState {
            admin_panel: true,
            ..MenuState::default()
        };
        let member = MenuState::default();
        let app = |state: &MenuState| titles(menu(&build_menus(&l, state), "Conduit"));
        let settings = app(&admin).iter().position(|t| t == "Settings…").unwrap();
        assert_eq!(app(&admin)[settings + 1], "Admin Panel…");
        assert!(!app(&member).iter().any(|t| t == "Admin Panel…"));
        for style in [ChromeStyle::Windows, ChromeStyle::Gnome] {
            let rows = drawn(&primary_menu(&l, &admin, style, 100));
            let at = rows
                .iter()
                .position(|r| r == "Settings…" || r == "Preferences")
                .unwrap();
            assert_eq!(rows[at + 1], "Admin Panel…", "{style:?}");
            let rows = drawn(&primary_menu(&l, &member, style, 100));
            assert!(!rows.iter().any(|r| r == "Admin Panel…"), "{style:?}");
        }
    }

    /// ☰'s own words come from the catalogs, in each platform's terms.
    #[test]
    fn the_main_menus_own_words_are_the_platforms_in_each_language() {
        let l = L10n::new("de");
        let state = MenuState::default();
        let windows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
        assert_eq!(windows.last().map(String::as_str), Some("Beenden"));
        let gnome = drawn(&primary_menu(&l, &state, ChromeStyle::Gnome, 100));
        assert!(gnome.iter().any(|r| r == "Einstellungen"), "{gnome:?}");
    }

    #[test]
    fn gnome_zoom_row_follows_the_text_size_bounds() {
        let l = L10n::new("en");
        let at = |zoom: ZoomState| {
            let items = primary_menu(
                &l,
                &MenuState {
                    zoom,
                    ..MenuState::default()
                },
                ChromeStyle::Gnome,
                100,
            );
            items
                .into_iter()
                .find_map(|i| match i {
                    ChromeMenuItem::Zoom(row) => {
                        Some([row.out.disabled, row.reset.disabled, row.zoom_in.disabled])
                    }
                    _ => None,
                })
                .unwrap()
        };
        assert_eq!(at(ZoomState::default()), [false, true, false]);
        assert_eq!(
            at(ZoomState {
                can_zoom_in: false,
                can_zoom_out: true,
                can_reset: true,
            }),
            [false, false, true]
        );
    }

    /// Chat › Read Aloud follows the main window showing a chat, not the
    /// chat commands: a read-only chat, a temporary one and a Hermes
    /// session's are read too, as their answers' own Read Aloud does.
    #[test]
    fn read_aloud_follows_a_shown_chat_not_the_chat_commands() {
        let l = L10n::new("en");
        // A read-only chat: no chat commands, still read aloud.
        let read_only = build_menus(
            &l,
            &MenuState {
                read_aloud: true,
                ..MenuState::default()
            },
        );
        assert!(!disabled(menu(&read_only, "Chat"), "Read Aloud"));
        // No chat shown: nothing to read.
        let none = build_menus(&l, &MenuState::default());
        assert!(disabled(menu(&none, "Chat"), "Read Aloud"));
    }

    /// Chat › Ask Conduit follows a shown chat with a composer, not the
    /// chat commands: a temporary chat and a Hermes session's take it, as
    /// their answers' own Ask Conduit does, with no chat commands.
    #[test]
    fn ask_conduit_follows_a_chat_with_a_composer_not_the_chat_commands() {
        let l = L10n::new("en");
        let temporary = build_menus(
            &l,
            &MenuState {
                ask_conduit: true,
                ..MenuState::default()
            },
        );
        assert!(!disabled(menu(&temporary, "Chat"), "Ask Conduit"));
        assert!(disabled(menu(&temporary, "Chat"), "Rename…"));
        let no_composer = build_menus(&l, &open_chat(None));
        assert!(disabled(menu(&no_composer, "Chat"), "Ask Conduit"));
    }

    #[test]
    fn go_lists_back_forward_and_the_shown_sections_in_order() {
        let l = L10n::new("en");
        let none = build_menus(&l, &MenuState::default());
        // Moving focus between the window's areas is always there: the
        // keyboard's way out of the terminal, whose Tab is the shell's.
        let focus = ["Move Focus to Next Area", "Move Focus to Previous Area"];
        assert_eq!(
            titles(menu(&none, "Go")),
            ["Back", "Forward", "—", focus[0], focus[1]]
        );
        assert!(disabled(menu(&none, "Go"), "Back"));
        let state = MenuState {
            areas: vec![Area::Chats, Area::Notes, Area::Channels, Area::Calendar],
            can_go_back: true,
            ..MenuState::default()
        };
        let menus = build_menus(&l, &state);
        let go = menu(&menus, "Go");
        // 0.2.0's order, the top rows' destinations among the sections.
        assert_eq!(
            titles(go),
            [
                "Back", "Forward", "—", "Chats", "Notes", "Channels", "Calendar", "—", focus[0],
                focus[1]
            ]
        );
        assert!(!disabled(go, "Back"));
        assert!(disabled(go, "Forward"));
        // Between View and Chat, as Finder's sits after View.
        let names: Vec<String> = menus.iter().map(|m| m.name.to_string()).collect();
        let at = |n: &str| names.iter().position(|m| m == n).unwrap();
        assert_eq!(at("Go"), at("View") + 1);
        assert_eq!(at("Chat"), at("Go") + 1);
    }

    #[test]
    fn view_names_what_the_sidebar_toggle_will_do() {
        let l = L10n::new("en");
        let shown = build_menus(&l, &MenuState::default());
        assert_eq!(titles(menu(&shown, "View"))[0], "Hide Sidebar");
        assert_eq!(
            titles(menu(&shown, "View")).last().map(String::as_str),
            Some("Enter Full Screen")
        );
        let hidden = build_menus(
            &l,
            &MenuState {
                sidebar_visible: false,
                full_screen: true,
                ..MenuState::default()
            },
        );
        assert_eq!(titles(menu(&hidden, "View"))[0], "Show Sidebar");
        assert_eq!(
            titles(menu(&hidden, "View")).last().map(String::as_str),
            Some("Exit Full Screen")
        );
    }

    /// View › Show or Hide Side Pane, after the sidebar's, only where the
    /// side pane is offered.
    #[test]
    fn view_offers_the_side_pane_only_where_it_is_offered() {
        let l = L10n::new("en");
        let view = |side_pane| {
            let menus = build_menus(
                &l,
                &MenuState {
                    side_pane,
                    ..MenuState::default()
                },
            );
            titles(menu(&menus, "View"))
        };
        assert_eq!(view(Some(false))[1], "Show Side Pane");
        assert_eq!(view(Some(true))[1], "Hide Side Pane");
        assert!(!view(None).iter().any(|t| t.contains("Side Pane")));
    }

    #[test]
    fn every_bound_command_has_a_menu_item() {
        let l = L10n::new("en");
        let menus = build_menus(&l, &open_chat(None));
        assert_eq!(
            titles(menu(&menus, "File")),
            [
                "New Chat",
                "New Temporary Chat",
                "New Folder",
                "New Channel…",
                "—",
                "Close Window"
            ]
        );
        assert_eq!(
            titles(menu(&menus, "View")),
            [
                "Hide Sidebar",
                "—",
                "Search Chats and Commands…",
                "—",
                "Actual Size",
                "Zoom In",
                "Zoom Out",
                "—",
                "Enter Full Screen"
            ]
        );
        assert_eq!(
            titles(submenu(menu(&menus, "Edit"), "Find")),
            ["Find…", "Find Next", "Find Previous", "—", "Search Chats"]
        );
        let chat = titles(menu(&menus, "Chat"));
        for item in [
            "Choose a Model…",
            "Go to Message Field",
            "Regenerate",
            "Stop Generating",
            "Share Chat…",
        ] {
            assert!(chat.iter().any(|t| t == item), "{item} in {chat:?}");
        }
    }

    #[test]
    fn notes_add_new_note_and_a_format_menu() {
        let l = L10n::new("en");
        let state = MenuState {
            areas: vec![Area::Chats, Area::Notes],
            ..MenuState::default()
        };
        let menus = build_menus(&l, &state);
        assert_eq!(
            titles(menu(&menus, "File"))[..4],
            ["New Chat", "New Temporary Chat", "New Note", "New Folder"]
        );
        let names: Vec<String> = menus.iter().map(|m| m.name.to_string()).collect();
        let edit = names.iter().position(|n| n == "Edit").unwrap();
        assert_eq!(names[edit + 1], "Format");
        let format = titles(menu(&menus, "Format"));
        for item in [
            "Title",
            "Bold",
            "Add Link…",
            "Checklist",
            "Mark as Checked",
            "Code Block",
        ] {
            assert!(format.iter().any(|t| t == item), "{item} in {format:?}");
        }
        // Without notes, neither.
        let none = build_menus(&l, &MenuState::default());
        assert!(none.iter().all(|m| m.name.as_ref() != "Format"));
    }

    #[test]
    fn the_chat_menu_follows_the_open_chat() {
        let l = L10n::new("en");
        let none = build_menus(&l, &MenuState::default());
        let chat_menu = menu(&none, "Chat");
        // Every item that changes the chat is off without one, and the
        // settings sheets while there is nothing to show in them.
        for name in [
            "Rename…",
            "Delete…",
            "Regenerate",
            "Share Chat…",
            "Pin",
            "Ask Conduit",
            "Chat Settings…",
            "Tool Settings…",
            "Mark as Unread",
            "Generate Title",
            "Show Branches…",
            "Save Chat",
        ] {
            assert!(disabled(chat_menu, name), "{name}");
        }
        // A stored chat: nothing to save.
        assert!(disabled(
            menu(&build_menus(&l, &open_chat(None)), "Chat"),
            "Save Chat"
        ));
        let offered = build_menus(
            &l,
            &MenuState {
                chat_settings: true,
                tool_settings: true,
                save_chat: true,
                ..open_chat(None)
            },
        );
        assert!(!disabled(menu(&offered, "Chat"), "Chat Settings…"));
        assert!(!disabled(menu(&offered, "Chat"), "Tool Settings…"));
        assert!(!disabled(menu(&offered, "Chat"), "Save Chat"));
        // Export, as Move to, is told to AppKit too: off without a chat
        // the server holds.
        assert!(export_disabled(&MenuState::default()));
        assert!(!export_disabled(&open_chat(None)));
        // Move to too (AppKit is told again after the bar is installed,
        // since it enables any item holding a submenu).
        assert!(move_to_disabled(&MenuState::default()));
        assert!(submenu(chat_menu, "Move to").disabled);
        assert!(!move_to_disabled(&open_chat(None)));
        let no_folders = MenuState {
            folders: vec![],
            ..open_chat(None)
        };
        assert!(move_to_disabled(&no_folders));
        // Previous and Next Chat work from a new chat too (the first or
        // the last chat).
        assert!(!disabled(chat_menu, "Next Chat"));
        assert!(!disabled(chat_menu, "Previous Chat"));
        let filed = build_menus(&l, &open_chat(Some("f1")));
        let items = titles(menu(&filed, "Chat"));
        assert_eq!(
            items,
            [
                "Unpin",
                "Mark as Unread",
                "Rename…",
                "Generate Title",
                "Share Chat…",
                "Export Chat ▸",
                "Move to ▸",
                "Remove from Folder",
                "Archive",
                "—",
                "Chat Settings…",
                "Tool Settings…",
                "Show Branches…",
                "Save Chat",
                "—",
                "Delete…",
                "—",
                "Previous Chat",
                "Next Chat",
                "—",
                "Choose a Model…",
                "Go to Message Field",
                "Expand Editor",
                "Start Dictation",
                "Ask Conduit",
                "—",
                "Regenerate",
                "Stop Generating",
                "—",
                "Read Aloud",
                "Stop Speaking",
                "Start Voice Call",
                "—",
                "Copy Last Answer",
                "Copy Last Code Block"
            ]
        );
        // While dictating, the same item stops it.
        let dictating = build_menus(
            &l,
            &MenuState {
                dictating: true,
                ..open_chat(None)
            },
        );
        assert!(titles(menu(&dictating, "Chat")).contains(&"Stop Dictation".to_string()));
        // A call on: the same item ends it.
        let calling = build_menus(
            &l,
            &MenuState {
                in_call: true,
                ..open_chat(None)
            },
        );
        assert!(titles(menu(&calling, "Chat")).contains(&"End Voice Call".to_string()));
        assert!(titles(menu(&dictating, "Chat")).contains(&"Start Voice Call".to_string()));
        // Start Voice Call as the composer's call button: only when the core
        // admits a call; End Voice Call always.
        assert!(disabled(menu(&dictating, "Chat"), "Start Voice Call"));
        let ready = build_menus(
            &l,
            &MenuState {
                call_ready: true,
                ..open_chat(None)
            },
        );
        assert!(!disabled(menu(&ready, "Chat"), "Start Voice Call"));
        assert!(!disabled(menu(&calling, "Chat"), "End Voice Call"));
        let move_to = submenu(menu(&filed, "Chat"), "Move to");
        assert_eq!(titles(move_to), ["Garden", "Work"]);
        assert!(move_to.items[0].is_checked());
        assert!(!move_to.items[1].is_checked());
        // Not in a folder: nothing to remove it from.
        let loose = build_menus(&l, &open_chat(None));
        assert!(
            !titles(menu(&loose, "Chat"))
                .iter()
                .any(|t| t == "Remove from Folder")
        );
        // Without a server to hold the link, Share Chat is off.
        let mut local = open_chat(None);
        local.chat.as_mut().unwrap().offered.share = false;
        assert!(disabled(
            menu(&build_menus(&l, &local), "Chat"),
            "Share Chat…"
        ));
        // A Hermes session with a context window: Context & Usage… before
        // Delete…, as an ordinary chat's sheets are.
        let hermes = build_menus(
            &l,
            &MenuState {
                hermes: Some(conduit_protocol::HermesSessionDto {
                    id: "s1".into(),
                    chat_id: "local:hermes_s1".into(),
                    title: "Pond plants".into(),
                    preview: None,
                    list_title: None,
                    updated_at_ms: None,
                    pinned: false,
                    archived: false,
                    hidden: false,
                    source: None,
                    running: false,
                    unread: None,
                }),
                hermes_context: true,
                ..MenuState::default()
            },
        );
        let items = titles(menu(&hermes, "Chat"));
        let context = items.iter().position(|t| t == "Context & Usage…");
        let delete = items.iter().position(|t| t == "Delete…");
        assert!(
            context.is_some_and(|c| delete.is_some_and(|d| c < d)),
            "{items:?}"
        );
        assert!(!disabled(menu(&hermes, "Chat"), "Context & Usage…"));
    }

    #[test]
    fn a_hermes_sessions_chat_menu_has_its_commands_and_context_before_delete() {
        let l = L10n::new("en");
        let session: conduit_protocol::HermesSessionDto = serde_json::from_value(
            serde_json::json!({"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}),
        )
        .expect("a session");
        let state = MenuState {
            hermes: Some(session),
            hermes_context: true,
            ..open_chat(None)
        };
        let items = titles(menu(&build_menus(&l, &state), "Chat"));
        let head: Vec<&str> = items
            .iter()
            .take_while(|t| *t != "Previous Chat")
            .map(String::as_str)
            .collect();
        assert_eq!(
            head,
            [
                "Pin",
                "Rename…",
                "Fork",
                "Archive",
                "Hide",
                "—",
                "Context & Usage…",
                "—",
                "Delete…",
                "—"
            ]
        );
        // Without a context window to read, Delete… stands alone.
        let state = MenuState {
            hermes_context: false,
            ..state
        };
        let items = titles(menu(&build_menus(&l, &state), "Chat"));
        assert!(!items.iter().any(|t| t == "Context & Usage…"));
    }

    #[test]
    fn a_gateways_session_adds_read_state_export_and_checkpoints() {
        let l = L10n::new("en");
        let session: conduit_protocol::HermesSessionDto =
            serde_json::from_value(serde_json::json!({
                "id": "s1",
                "chatId": "local:hermes_s1",
                "title": "Tide tables",
                "unread": true,
            }))
            .expect("a session");
        let state = MenuState {
            hermes: Some(session),
            hermes_context: true,
            hermes_checkpoints: true,
            hermes_gateway: true,
            ..open_chat(None)
        };
        let items = titles(menu(&build_menus(&l, &state), "Chat"));
        let head: Vec<&str> = items
            .iter()
            .take_while(|t| *t != "Previous Chat")
            .map(String::as_str)
            .collect();
        assert_eq!(
            head,
            [
                "Pin",
                "Mark as Read",
                "Rename…",
                "Export Chat…",
                "Fork",
                "Archive",
                "Hide",
                "—",
                "Context & Usage…",
                "Checkpoints…",
                "—",
                "Delete…",
                "—"
            ]
        );
    }

    #[test]
    fn duplicate_is_offered_only_as_the_core_says() {
        let l = L10n::new("en");
        let none = titles(menu(&build_menus(&l, &open_chat(None)), "Chat"));
        assert!(!none.iter().any(|t| t == "Duplicate Chat"));
        let mut lc = open_chat(None);
        if let Some(chat) = lc.chat.as_mut() {
            // As the core offers them (a LibreChat chat, or an Open WebUI
            // one the account may clone).
            chat.offered = conduit_protocol::ChatMenuAbilities {
                share: true,
                duplicate: true,
                ..Default::default()
            };
        }
        lc.folders.clear();
        let names = titles(menu(&build_menus(&l, &lc), "Chat"));
        let at = |t: &str| names.iter().position(|n| n == t);
        // After Rename…, before Share Chat…, as on the phone.
        assert!(at("Duplicate Chat").is_some());
        assert!(at("Rename…") < at("Duplicate Chat"));
        assert!(at("Duplicate Chat") < at("Share Chat…"));
    }

    #[test]
    fn chat_commands_keep_one_order() {
        // The order is total and every command has a place in it.
        let ranks: Vec<usize> = CHAT_COMMAND_ORDER.iter().map(|s| s.rank()).collect();
        assert_eq!(ranks, (0..CHAT_COMMAND_ORDER.len()).collect::<Vec<_>>());
        for command in [
            ChatCommand::Pin,
            ChatCommand::Unpin,
            ChatCommand::Rename,
            ChatCommand::Duplicate,
            ChatCommand::MarkUnread,
            ChatCommand::MarkRead,
            ChatCommand::GenerateTitle,
            ChatCommand::Tags,
            ChatCommand::Export(conduit_protocol::ChatExportFormat::Json),
            ChatCommand::Share,
            ChatCommand::MoveTo("f".into()),
            ChatCommand::RemoveFromFolder,
            ChatCommand::Archive,
            ChatCommand::Unarchive,
            ChatCommand::Select,
            ChatCommand::Delete,
        ] {
            assert!(ChatCommandSlot::of(&command).rank() < CHAT_COMMAND_ORDER.len());
        }
        // The menu bar's chat commands come in that order (a subset of it).
        let l = L10n::new("en");
        let filed = build_menus(&l, &open_chat(Some("f1")));
        let names = titles(menu(&filed, "Chat"));
        let slot = |t: &str| match t {
            "Pin" | "Unpin" => Some(ChatCommandSlot::Pin),
            "Mark as Unread" | "Mark as Read" => Some(ChatCommandSlot::MarkUnread),
            "Rename…" => Some(ChatCommandSlot::Rename),
            "Duplicate Chat" => Some(ChatCommandSlot::Duplicate),
            "Generate Title" => Some(ChatCommandSlot::GenerateTitle),
            "Share Chat…" => Some(ChatCommandSlot::Share),
            "Export Chat ▸" => Some(ChatCommandSlot::Export),
            "Move to ▸" => Some(ChatCommandSlot::MoveTo),
            "Remove from Folder" => Some(ChatCommandSlot::RemoveFromFolder),
            "Archive" | "Unarchive" => Some(ChatCommandSlot::Archive),
            "Delete…" => Some(ChatCommandSlot::Delete),
            _ => None,
        };
        let order: Vec<usize> = names
            .iter()
            .filter_map(|t| slot(t))
            .map(|s| s.rank())
            .collect();
        assert_eq!(order.len(), 10);
        assert!(order.windows(2).all(|w| w[0] < w[1]), "{names:?}");
    }

    #[test]
    fn menus_end_in_an_ellipsis_only_when_they_ask_for_more() {
        let l = L10n::new("en");
        let menus = build_menus(&l, &open_chat(None));
        let find = titles(submenu(menu(&menus, "Edit"), "Find"));
        assert_eq!(find[0], "Find…");
        let help = titles(menu(&menus, "Help"));
        assert_eq!(help[1], "Keyboard Shortcuts");
        // No item uses three dots for an ellipsis.
        for m in &menus {
            for t in titles(m) {
                assert!(!t.contains("..."), "{t}");
            }
        }
    }

    #[test]
    fn zoom_steps_a_point_within_the_text_size_bounds() {
        let mut a = Appearance::default();
        let start = a.effective_text_size();
        assert_eq!(
            ZoomState::of(&a),
            ZoomState {
                can_zoom_in: true,
                can_zoom_out: true,
                can_reset: false
            }
        );
        assert!(zoom(&mut a, ZoomStep::In));
        assert_eq!(a.effective_text_size(), start + 1.);
        assert!(ZoomState::of(&a).can_reset);
        assert!(zoom(&mut a, ZoomStep::Out));
        assert!(zoom(&mut a, ZoomStep::Out));
        assert_eq!(a.effective_text_size(), start - 1.);
        // Actual Size follows the density again.
        assert!(zoom(&mut a, ZoomStep::Actual));
        assert_eq!(a.text_size, None);
        assert!(!zoom(&mut a, ZoomStep::Actual), "already actual");
        // It stops at the bounds, and the menu greys the item out there.
        for _ in 0..40 {
            zoom(&mut a, ZoomStep::In);
        }
        assert_eq!(a.effective_text_size(), TEXT_SIZE_MAX);
        assert!(!zoom(&mut a, ZoomStep::In));
        assert!(!ZoomState::of(&a).can_zoom_in);
        for _ in 0..40 {
            zoom(&mut a, ZoomStep::Out);
        }
        assert_eq!(a.effective_text_size(), TEXT_SIZE_MIN);
        assert!(!ZoomState::of(&a).can_zoom_out);
        let l = L10n::new("en");
        let menus = build_menus(
            &l,
            &MenuState {
                zoom: ZoomState::of(&a),
                ..MenuState::default()
            },
        );
        let view = menu(&menus, "View");
        assert!(disabled(view, "Zoom Out"));
        assert!(!disabled(view, "Zoom In"));
        assert!(!disabled(view, "Actual Size"));
    }

    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn find_and_zoom_chords_are_bound_as_macos_writes_them(cx: &mut gpui_kit::TestAppContext) {
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            let first = |action: &dyn gpui_kit::Action| -> String {
                cx.key_bindings()
                    .borrow()
                    .bindings_for_action(action)
                    .find(|b| b.predicate().is_none())
                    .map(|b| {
                        b.keystrokes()
                            .iter()
                            .map(|k| k.unparse(gpui_kit::OperatingSystem::Mac))
                            .collect::<Vec<_>>()
                            .join(" ")
                    })
                    .unwrap_or_default()
            };
            assert_eq!(first(&FindInChat), "cmd-f");
            assert_eq!(first(&FindNext), "cmd-g");
            assert_eq!(first(&FindPrevious), "cmd-shift-g");
            assert_eq!(first(&FindChats), "alt-cmd-f");
            assert_eq!(first(&NewTemporaryChat), "cmd-shift-n");
            assert_eq!(first(&NextChat), "ctrl-tab");
            assert_eq!(first(&PreviousChat), "ctrl-shift-tab");
            assert_eq!(first(&RegenerateLastAnswer), "cmd-r");
            assert_eq!(first(&ActualSize), "cmd-0");
            assert_eq!(first(&ZoomIn), "cmd-+");
            assert_eq!(first(&ZoomOut), "cmd--");
            // The rebindable ones label their menu items too.
            assert_eq!(first(&OpenPalette), "cmd-k");
            assert_eq!(first(&FocusModelPicker), "cmd-shift-m");
            assert_eq!(first(&FocusComposer), "shift-escape");
        });
    }

    /// The Notes editor's keys off the Mac: the Format chords Settings ›
    /// Keyboard lists, with Ctrl, and nothing on the Windows or Super key,
    /// on Ctrl+Alt (AltGr) or twice.
    #[test]
    fn the_notes_editor_keys_off_the_mac() {
        use crate::keymap::{AreaKey as K, KeyOs, area_shortcuts_on, from_gpui_on};
        use crate::views::notes::editor as e;
        use gpui_kit::Action as _;
        for os in [KeyOs::Windows, KeyOs::Linux] {
            let bindings = e::bindings_on(os);
            let mut seen = std::collections::HashSet::new();
            for b in &bindings {
                let ks = b.keystrokes()[0].inner();
                assert!(!ks.modifiers.platform, "{os:?}: {ks:?}");
                assert!(
                    !(ks.modifiers.control && ks.modifiers.alt),
                    "{os:?}: {ks:?} is AltGr's"
                );
                assert!(seen.insert(ks.clone()), "{os:?}: {ks:?} twice");
            }
            let action_for = |stroke: &KeyStroke| -> Option<&'static str> {
                bindings
                    .iter()
                    .find(|b| from_gpui_on(b.keystrokes()[0].inner(), os).as_ref() == Some(stroke))
                    .map(|b| b.action().name())
            };
            for (key, stroke) in area_shortcuts_on(os) {
                let action: &dyn gpui_kit::Action = match key {
                    K::Title => &e::Title,
                    K::Heading => &e::Heading,
                    K::Subheading => &e::Subheading,
                    K::Body => &e::Body,
                    K::Bold => &e::ToggleBold,
                    K::Italic => &e::ToggleItalic,
                    K::Strikethrough => &e::ToggleStrike,
                    K::Code => &e::ToggleCode,
                    K::Link => &e::AddLink,
                    K::BulletedList => &e::BulletList,
                    K::NumberedList => &e::NumberedList,
                    K::Checklist => &e::Checklist,
                    K::MarkChecked => &e::ToggleChecked,
                    K::Quote => &e::QuoteBlock,
                    K::CodeBlock => &e::CodeBlock,
                    _ => continue,
                };
                assert_eq!(action_for(&stroke), Some(action.name()), "{os:?}: {key:?}");
            }
            // Windows' and Linux's text keys: Home and End for the line,
            // Ctrl with an arrow for a word; the Mac's Emacs keys are not
            // there to take Ctrl+A (Select All) and Ctrl+E (Code).
            let ks = |s: &'static str| gpui_kit::Keystroke::parse(s).unwrap();
            let name = |s: &'static str| {
                bindings
                    .iter()
                    .find(|b| b.keystrokes()[0].inner() == &ks(s))
                    .map(|b| b.action().name())
            };
            assert_eq!(name("home"), Some(e::MoveLineStart.name()));
            assert_eq!(name("ctrl-end"), Some(e::MoveDocEnd.name()));
            assert_eq!(name("ctrl-left"), Some(e::MoveWordLeft.name()));
            assert_eq!(name("ctrl-a"), Some(e::SelectAll.name()));
            assert_eq!(name("ctrl-e"), Some(e::ToggleCode.name()));
            assert_eq!(name("ctrl-y"), Some(e::Redo.name()));
            let list = crate::views::notes::list::bindings_on(os);
            assert!(
                list.iter()
                    .any(|b| b.keystrokes()[0].inner() == &ks("delete"))
            );
        }
    }

    /// Off the Mac a terminal's console gives Ctrl and a letter to the
    /// shell, whatever the app binds them to elsewhere (Regenerate's
    /// Ctrl+R is the shell's history search there), and takes its Copy,
    /// Paste, Select All and Find with Shift.
    #[gpui_kit::test]
    fn off_the_mac_the_console_leaves_ctrl_letters_to_the_shell(cx: &mut gpui_kit::TestAppContext) {
        use gpui_kit::Action as _;
        use gpui_kit::component::input::{Copy, Paste};
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            // Off the Mac the table binds Regenerate as Ctrl+R everywhere.
            cx.bind_keys([KeyBinding::new("ctrl-r", RegenerateLastAnswer, None)]);
            bind_console_keys(crate::keymap::KeyOs::Linux, &Keymap::default(), None, cx);
            let winner = |stroke: &'static str, stack: &[&str]| -> Option<&'static str> {
                let input = [gpui_kit::Keystroke::parse(stroke).unwrap()];
                let contexts: Vec<gpui_kit::KeyContext> = stack
                    .iter()
                    .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
                    .collect();
                let (bindings, _) = cx
                    .key_bindings()
                    .borrow()
                    .bindings_for_input(&input, &contexts);
                bindings.first().map(|b| b.action().name())
            };
            let console = ["Window", crate::views::terminal::console::CONSOLE_CONTEXT];
            assert_eq!(
                winner("ctrl-r", &["Window"]),
                Some(RegenerateLastAnswer.name())
            );
            assert_eq!(winner("ctrl-r", &console), None, "the shell's");
            assert_eq!(winner("ctrl-shift-c", &console), Some(Copy.name()));
            assert_eq!(winner("ctrl-shift-v", &console), Some(Paste.name()));
            assert_eq!(winner("ctrl-shift-f", &console), Some(FindInChat.name()));
            assert_eq!(winner("ctrl-tab", &console), Some(NextChat.name()));
        });
    }

    /// Settings › Keyboard's Notes keys are the ones Notes binds, on every
    /// OS.
    #[gpui_kit::test]
    fn the_notes_chords_settings_shows_are_bound(cx: &mut gpui_kit::TestAppContext) {
        use crate::keymap::AreaKey as K;
        use crate::views::notes::editor as e;
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            for (key, stroke) in crate::keymap::area_shortcuts() {
                let action: Box<dyn gpui_kit::Action> = match key {
                    K::NewNote => Box::new(crate::views::notes::NewNote),
                    K::Title => Box::new(e::Title),
                    K::Heading => Box::new(e::Heading),
                    K::Subheading => Box::new(e::Subheading),
                    K::Body => Box::new(e::Body),
                    K::Bold => Box::new(e::ToggleBold),
                    K::Italic => Box::new(e::ToggleItalic),
                    K::Strikethrough => Box::new(e::ToggleStrike),
                    K::Code => Box::new(e::ToggleCode),
                    K::Link => Box::new(e::AddLink),
                    K::BulletedList => Box::new(e::BulletList),
                    K::NumberedList => Box::new(e::NumberedList),
                    K::Checklist => Box::new(e::Checklist),
                    K::MarkChecked => Box::new(e::ToggleChecked),
                    K::Quote => Box::new(e::QuoteBlock),
                    K::CodeBlock => Box::new(e::CodeBlock),
                    K::TerminalFind => Box::new(FindInChat),
                    K::TerminalClearScrollback => {
                        Box::new(crate::views::terminal::console::ClearScrollback)
                    }
                    // The Workspace editor, the Calendar, Scheduled Tasks,
                    // a room's field, the scheduled agent sheet and a
                    // terminal's PDF window take theirs in their own key
                    // handlers; the console answers the Edit menu's Copy,
                    // Paste and Select All.
                    K::SaveWorkspaceItem
                    | K::SavePdf
                    | K::CalendarEarlier
                    | K::CalendarLater
                    | K::CalendarToday
                    | K::DeleteCalendarItem
                    | K::SaveCalendarEvent
                    | K::DeleteScheduledTask
                    | K::SaveScheduledTask
                    | K::TerminalCopy
                    | K::TerminalPaste
                    | K::TerminalSelectAll
                    | K::SendInRoom
                    | K::SaveHermesJob
                    // The sidebar's list takes it in its own key handler.
                    | K::SwitchHistory => continue,
                };
                let bound = cx
                    .key_bindings()
                    .borrow()
                    .bindings_for_action(action.as_ref())
                    .any(|b| {
                        b.keystrokes().len() == 1
                            && crate::keymap::from_gpui(b.keystrokes()[0].inner()).as_ref()
                                == Some(&stroke)
                    });
                assert!(bound, "{key:?} is not bound to {stroke:?}");
            }
        });
    }

    /// In Notes, ⌘N is New Note and the editor's ⌘K is Add Link, though
    /// the shortcut table gives both chords to New Chat and the palette
    /// everywhere else.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn notes_keys_win_over_the_shortcut_table(cx: &mut gpui_kit::TestAppContext) {
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            let winner = |stroke: &'static str, stack: &[&str]| -> &'static str {
                let input = [gpui_kit::Keystroke::parse(stroke).unwrap()];
                let contexts: Vec<gpui_kit::KeyContext> = stack
                    .iter()
                    .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
                    .collect();
                let (bindings, _) = cx
                    .key_bindings()
                    .borrow()
                    .bindings_for_input(&input, &contexts);
                bindings.first().map_or("", |b| b.action().name())
            };
            use crate::views::notes::{editor, list, pane};
            use gpui_kit::Action as _;
            let new_note = crate::views::notes::NewNote.name();
            assert_eq!(
                winner("cmd-n", &["Window", list::NOTES_LIST_CONTEXT]),
                new_note
            );
            assert_eq!(
                winner("cmd-n", &["Window", pane::NOTE_PANE_CONTEXT]),
                new_note
            );
            assert_eq!(
                winner(
                    "cmd-k",
                    &["Window", pane::NOTE_PANE_CONTEXT, editor::EDITOR_CONTEXT]
                ),
                editor::AddLink.name()
            );
            // Elsewhere the table's own.
            assert_eq!(winner("cmd-n", &["Window"]), NewChat.name());
        });
    }

    fn contexts(stack: &[&str]) -> Vec<gpui_kit::KeyContext> {
        stack
            .iter()
            .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
            .collect()
    }

    /// ☰ writes a chord beside a command only where the chord does that
    /// command: New Chat's outside Notes and New Note's in it, as the Mac
    /// binds them (C-3: ☰ wrote Ctrl+N beside both).
    #[gpui_kit::test]
    fn the_main_menu_writes_a_chord_only_where_it_does_that_command(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::views::notes::{NewNote, editor, list, pane};
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            let keymap = cx.key_bindings();
            let keymap = keymap.borrow();
            let chord = |action: &dyn gpui_kit::Action, stack: &[&str]| {
                shown_binding(&keymap, action, &contexts(stack))
                    .and_then(|b| from_gpui(b.keystrokes().first()?.inner()))
            };
            let shows =
                |action: &dyn gpui_kit::Action, stack: &[&str]| chord(action, stack).is_some();
            let new_chat = Keymap::default().stroke(ShortcutAction::NewChat);
            let chat = ["Window"];
            let notes = ["Window", list::NOTES_LIST_CONTEXT];
            let note = ["Window", pane::NOTE_PANE_CONTEXT, editor::EDITOR_CONTEXT];
            assert_eq!(chord(&NewChat, &chat), Some(new_chat.clone()));
            assert!(!shows(&NewNote, &chat), "New Note wrote New Chat's chord");
            assert_eq!(chord(&NewNote, &notes), Some(new_chat));
            // There ⌘N makes a note; New Chat's other chord still works.
            assert_eq!(
                chord(&NewChat, &notes),
                Some(crate::keymap::new_chat_alias()),
                "in Notes the chord makes a note"
            );
            // The palette's chord is the editor's Add Link in a note.
            assert!(shows(&editor::AddLink, &note));
            assert!(!shows(&editor::AddLink, &chat));
            // A chord no other command takes stays beside its command.
            assert!(shows(&editor::ToggleStrike, &chat));
        });
    }

    /// ☰'s Edit › Copy is offered only where it would copy something: in a
    /// text field, the terminal's console or a note, or with text selected
    /// (C5: with nothing focused it was enabled and did nothing).
    #[test]
    fn copy_is_offered_only_where_it_would_copy_something() {
        use crate::views::notes::editor::EDITOR_CONTEXT;
        use crate::views::terminal::console::CONSOLE_CONTEXT;
        assert!(!copy_available(&contexts(&["Window"]), false));
        assert!(
            copy_available(&contexts(&["Window"]), true),
            "selected text"
        );
        assert!(copy_available(&contexts(&["Window", "Input"]), false));
        assert!(copy_available(
            &contexts(&["Window", CONSOLE_CONTEXT]),
            false
        ));
        assert!(copy_available(
            &contexts(&["Window", EDITOR_CONTEXT]),
            false
        ));
    }

    /// Settings › Keyboard's fixed chords are the ones bound (it shows
    /// them, and refuses them to other commands), on every OS.
    #[gpui_kit::test]
    fn the_fixed_chords_settings_shows_are_bound(cx: &mut gpui_kit::TestAppContext) {
        cx.update(|cx| {
            cx.set_global(L10n::new("en"));
            bind_keys(&Keymap::default(), cx);
            for (command, stroke) in crate::keymap::fixed_shortcuts() {
                let action = fixed_action(command);
                let bound = cx
                    .key_bindings()
                    .borrow()
                    .bindings_for_action(action.as_ref())
                    .any(|b| {
                        b.keystrokes().len() == 1
                            && crate::keymap::from_gpui(b.keystrokes()[0].inner()).as_ref()
                                == Some(&stroke)
                    });
                assert!(bound, "{command:?} is not bound to {stroke:?}");
            }
        });
    }

    #[test]
    fn tooltips_learn_the_bound_chords() {
        let keymap = Keymap::default();
        let hints = shortcut_hints(&keymap, Some(&KeyStroke::new(" ").primary().shift()));
        if cfg!(target_os = "macos") {
            assert_eq!(hints.new_chat.as_deref(), Some("⌘N"));
            assert_eq!(hints.toggle_sidebar.as_deref(), Some("⌃⌘S"));
            assert_eq!(hints.settings.as_deref(), Some("⌘,"));
            // The sidebar's search field: ⌥⌘F, since ⌘F finds in the chat.
            assert_eq!(hints.find.as_deref(), Some("⌥⌘F"));
            assert_eq!(hints.quick_ask.as_deref(), Some("⇧⌘Space"));
            assert_eq!(hints.stop.as_deref(), Some("⎋"));
            // Every icon control whose command has a chord teaches it.
            assert_eq!(hints.temporary_chat.as_deref(), Some("⇧⌘N"));
            assert_eq!(hints.regenerate.as_deref(), Some("⌘R"));
            assert_eq!(hints.copy_last_reply.as_deref(), Some("⇧⌘C"));
            assert_eq!(hints.model_picker.as_deref(), Some("⇧⌘M"));
        }
        // A rebound shortcut is what the tooltip teaches.
        let mut k = Keymap::default();
        k.set(ShortcutAction::NewChat, KeyStroke::new("j").primary())
            .unwrap();
        assert_eq!(
            shortcut_hints(&k, None).new_chat.as_deref(),
            Some(describe(&KeyStroke::new("j").primary(), cfg!(target_os = "macos")).as_str())
        );
        assert!(shortcut_hints(&k, None).quick_ask.is_none());
    }
}

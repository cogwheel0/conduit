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
    // A drawn menu's own keys (Esc, Return, the arrows), last for the same
    // reason: while it is open it has focus, and its Esc closes it.
    let menu_keys: Vec<KeyBinding> = cx
        .try_global::<KitBindings>()
        .map(|k| {
            k.0.iter()
                .filter(|b| b.predicate().is_some_and(|p| p.to_string() == "PopupMenu"))
                .cloned()
                .collect()
        })
        .unwrap_or_default();
    cx.bind_keys(menu_keys);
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
    /// The open chat is another user's, and may still be exported.
    pub read_only_export: bool,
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
            read_only_export: false,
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
    // Export for another user's chat: from its detail, its row listed or not.
    let (branches, read_only_export) = state.main_view.as_ref().map_or((false, false), |v| {
        let (main, pane) = (v.read(cx), v.read(cx).chat_pane.read(cx));
        (pane.branches(cx), main.read_only_export(cx).is_some())
    });
    let open = state
        .stores
        .navigation
        .read(cx)
        .selected_chat()
        .and_then(|id| chat_list.find(id));
    let chat = open.filter(|c| !c.read_only).map(|c| ChatMenuState {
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
        read_only_export,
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
/// backend offers no export (the core's rule, as the menu item reads it;
/// it offers another user's chat too).
pub fn export_disabled(state: &MenuState) -> bool {
    !(state.read_only_export || state.chat.as_ref().is_some_and(|c| c.offered.export))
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
pub(crate) mod tests;

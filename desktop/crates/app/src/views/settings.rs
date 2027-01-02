//! The Settings window: a System Settings layout with working tabs, in
//! a Mac app's order (General first).
//!
//! * **General** (`Tab::Desktop`): close to the menu bar (with its
//!   menu-bar item), open at login (`SMAppService`, with the system's
//!   status), the Quick Ask shortcut (on/off, rebindable with conflict
//!   checks, and a note when another app holds it).
//! * **Notifications** ([`notifications`]): the phone's page (what notifies
//!   and how), and the account's webhook destinations behind Advanced.
//! * **Accounts**: the saved accounts with the active one marked; Switch,
//!   Sign in again, a row menu to sign out of (and remove) one, and Add
//!   Account (a window sheet, [`crate::views::add_account`]). Signing out
//!   lives here only.
//! * **Direct connections** and **Hermes**: the same forms onboarding uses.
//! * **Appearance**: light/dark/system, every palette in `palettes.json`,
//!   the sidebar material or surface, density, message text size.
//! * **Language**: the system's or one the app speaks.
//! * **Keyboard**: every shortcut, grouped as the menus are (Chats,
//!   Messages, Find & View, Window): the rebindable ones in recorder fields
//!   with conflict detection, the fixed ones as text, and Quick Ask's.
//! * **Data**: clear local data (asked with a native sheet) and export the
//!   diagnostic report.
//! * **About**: the version, the server's name and version, What's New,
//!   the source repository and open-source licenses, Support Conduit, and
//!   updates (Check Now and check automatically; see [`crate::updates`]).
//!
//! The phone's Settings pages, in the phone's groups (see [`Tab::ALL`]):
//! **Profile**, **Personalization** and **Connection** for the account
//! ([`profile`], [`personalization`], [`connection`]); **Chat** and
//! **Audio** with Appearance ([`chats`], [`audio`]); and **Personal
//! Connections** and **Data Controls** behind Advanced ([`connections`],
//! [`data_controls`]). Accounts ends with Sign Out (this
//! account, or all of them).

pub mod account_security;
pub mod audio;
pub mod chats;
pub mod connection;
pub mod connection_editor;
pub mod connections;
pub mod controls;
pub mod data_controls;
pub mod hermes;
pub mod hermes_agent;
pub mod hermes_fallbacks;
pub mod hermes_model;
pub mod hermes_tasks;
pub mod interface;
pub mod librechat_memories;
pub mod librechat_server;
pub mod notifications;
mod page_scroll;
pub mod personalization;
pub mod profile;
mod server_lines;
pub mod server_sheet;
pub mod tailscale;
pub mod user_variables;
pub mod webhook_editor;
pub mod window_chrome;

use conduit_components::views::kit::{settings_row, settings_warning_row};
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::motion::specs;
use conduit_components::strings::ActiveStrings as _;
use conduit_components::theme;
#[cfg(target_os = "macos")]
use conduit_components::theme::SidebarStyle;
use conduit_components::views::focus::{
    ControlExt as _, RadioGroupExt as _, Ring, radio_option_id,
};
use conduit_components::views::kit::{
    Button, IconButton, Segment, Segmented, SelectHandler, Switch,
};
use conduit_components::views::settings::{
    PaletteChoice, SchemeTile, SettingsTab, SettingsWindow, palette_picker_with, scheme_tiles,
    settings_section, stepper_with,
};
use conduit_components::views::shortcut_field::ShortcutField;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, FocusHandle, Focusable, Role, SharedString, Subscription,
    Window, div, px,
};

use crate::actions::{RemoveAccount, SetLocale, SettingsChoice};
use crate::desktop::Desktop;
use crate::keymap::{self, FixedCommand, KeyGroup, KeyRow, ShortcutAction, describe};
use crate::l10n::{ActiveL10n as _, L10n, LOCALES, locale};
use crate::prefs::{
    DEFAULT_QUICK_ASK_SHORTCUT, DensityChoice, SidebarChoice, TEXT_SIZE_MAX, TEXT_SIZE_MIN,
    ThemeMode,
};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::connection::ConnectionStore;
use crate::stores::settings::{RecordMessage, SettingsStore};
use crate::stores::shell::{HotkeyState, LoginState};
use crate::views::accounts::{
    accounts_sections, kept_only_here, leaving_all_sheet, remove_account, sign_out_message,
    sign_outs,
};
use crate::views::add_account::{self, AddAccountSheet};
use crate::views::direct::pane::DirectPane;
use crate::views::forms;
use crate::views::privacy;
use crate::views::server_form::{ServerForm, ServerFormEvent};
use crate::views::status::diagnostics_state;

/// Width of the Settings window's category sidebar (SPEC: 220).
pub const SETTINGS_SIDEBAR: f32 = conduit_components::views::settings::SETTINGS_SIDEBAR_WIDTH;
/// The Settings window's size (SPEC: 900 × 640).
pub const SETTINGS_SIZE: (f32, f32) = conduit_components::views::settings::SETTINGS_WINDOW_SIZE;

/// The `SettingsChoice` menu an account row's Server Settings… sends (the
/// server's id).
pub const SERVER_SETTINGS_MENU: &str = "server-settings";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tab {
    Appearance,
    Language,
    Accounts,
    Direct,
    Hermes,
    Keyboard,
    Desktop,
    Data,
    About,
    Profile,
    Personalization,
    Connection,
    Chats,
    Audio,
    DataControls,
    Notifications,
    PersonalConnections,
    Tailscale,
    /// The connections at a glance: Open WebUI's servers, Direct, Hermes,
    /// each opening its own page.
    Connections,
}

impl Tab {
    /// The redesign's four groups (INSPIRATION.md, as the phone's cards):
    /// the account and its connections (Accounts, Connections, Tailscale),
    /// the app (General, Notifications, AI and Memory), how it looks and
    /// reads (Appearance, Language, Chats, Voice, Keyboard), and Data and
    /// About. Then the pages no category lists: Profile (the account item
    /// opens it) and the deep pages each category's rows push.
    pub const ALL: [Self; 19] = [
        Self::Accounts,
        Self::Connections,
        Self::Tailscale,
        Self::Desktop,
        Self::Notifications,
        Self::Personalization,
        Self::Appearance,
        Self::Language,
        Self::Chats,
        Self::Audio,
        Self::Keyboard,
        Self::Data,
        Self::About,
        Self::Profile,
        Self::Connection,
        Self::Direct,
        Self::Hermes,
        Self::PersonalConnections,
        Self::DataControls,
    ];

    /// The page Settings opens on when nothing asks for another: General.
    pub const FIRST: Self = Self::Desktop;

    /// The group the category sits in (the list puts room between groups).
    fn group(self) -> u8 {
        match self {
            Self::Accounts | Self::Connections | Self::Tailscale => 0,
            Self::Desktop | Self::Notifications | Self::Personalization => 1,
            Self::Appearance | Self::Language | Self::Chats | Self::Audio | Self::Keyboard => 2,
            Self::Data | Self::About => 3,
            // Not listed: the account item, or a parent's row, opens them.
            Self::Profile
            | Self::Connection
            | Self::Direct
            | Self::Hermes
            | Self::PersonalConnections
            | Self::DataControls => 4,
        }
    }

    /// The page a deep page was pushed from (its back control and ⌘[ go
    /// there); `None` for a category's own page and for Profile.
    pub fn parent(self) -> Option<Self> {
        match self {
            Self::Connection | Self::Direct | Self::Hermes | Self::PersonalConnections => {
                Some(Self::Connections)
            }
            Self::DataControls => Some(Self::Data),
            _ => None,
        }
    }

    /// Whether the sidebar lists it as a category (Profile is the account
    /// item; deep pages are reached from their parent's rows).
    pub fn is_category(self) -> bool {
        self.group() < 4
    }

    /// The sidebar item that shows selected while this page shows: its
    /// own, its parent's, or (Profile) none of the categories.
    pub fn category(self) -> Self {
        self.parent().unwrap_or(self)
    }

    /// The pages shown now, as the phone gates its pages: the account's own
    /// pages need an Open WebUI account, AI and Memory an Open WebUI
    /// account or a Direct connection (not Hermes alone), and Data Controls
    /// and Personal Connections Advanced too.
    pub fn visible(stores: &Stores, cx: &App) -> Vec<Self> {
        let open_webui = stores.accounts.read(cx).active().is_some();
        let hermes_only = stores.session.read(cx).hermes_only(cx);
        let advanced = stores
            .app_settings
            .read(cx)
            .settings()
            .advanced_features_enabled;
        Self::visible_for(open_webui, hermes_only, advanced)
    }

    /// [`Self::visible`] for what is signed in and turned on.
    pub fn visible_for(open_webui: bool, hermes_only: bool, advanced: bool) -> Vec<Self> {
        Self::ALL
            .into_iter()
            .filter(|tab| match tab {
                Self::Profile | Self::Connection => open_webui,
                Self::Personalization => open_webui || !hermes_only,
                Self::DataControls | Self::PersonalConnections => open_webui && advanced,
                _ => true,
            })
            .collect()
    }

    /// The tab a `conduit://settings/<tab>` link names (`general` too, the
    /// Desktop tab's name now).
    pub fn from_id(id: &str) -> Option<Self> {
        if id == "general" {
            return Some(Self::Desktop);
        }
        Self::ALL.into_iter().find(|t| t.id() == id)
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::Appearance => "appearance",
            Self::Language => "language",
            Self::Accounts => "accounts",
            Self::Direct => "direct",
            Self::Hermes => "hermes",
            Self::Keyboard => "keyboard",
            Self::Desktop => "desktop",
            Self::Data => "data",
            Self::About => "about",
            Self::Profile => "profile",
            Self::Personalization => "personalization",
            Self::Connection => "connection",
            Self::Chats => "chat",
            Self::Audio => "audio",
            Self::DataControls => "data-controls",
            Self::Notifications => "notifications",
            Self::PersonalConnections => "personal-connections",
            Self::Tailscale => "tailscale",
            Self::Connections => "connections",
        }
    }

    fn icon(self) -> IconName {
        match self {
            Self::Appearance => IconName::Palette,
            Self::Language => IconName::Globe,
            Self::Accounts => IconName::Users,
            Self::Direct => IconName::Zap,
            Self::Hermes => IconName::Bot,
            Self::Keyboard => IconName::Keyboard,
            // General, as System Settings draws it.
            Self::Desktop => IconName::Settings,
            Self::Data => IconName::Database,
            Self::About => IconName::Info,
            Self::Profile => IconName::CircleUser,
            Self::Personalization => IconName::Brain,
            Self::Connection => IconName::Wifi,
            Self::Chats => IconName::MessageSquare,
            Self::Audio => IconName::AudioLines,
            Self::DataControls => IconName::DatabaseBackup,
            Self::Notifications => IconName::Bell,
            Self::PersonalConnections => IconName::Network,
            Self::Tailscale => IconName::Network,
            Self::Connections => IconName::Plug,
        }
    }

    pub fn label(self, l10n: &L10n) -> String {
        match self {
            Self::Appearance => l10n.desktop_settings_appearance_tab(),
            Self::Language => l10n.app_language(),
            Self::Accounts => l10n.desktop_settings_accounts_tab(),
            Self::Direct => l10n.desktop_settings_direct_tab(),
            Self::Hermes => l10n.desktop_hermes_agent(),
            Self::Keyboard => l10n.desktop_settings_keyboard_tab(),
            Self::Desktop => l10n.desktop_settings_desktop_tab(),
            Self::Data => l10n.desktop_settings_data_tab(),
            Self::About => l10n.about_app(),
            Self::Profile => l10n.profile_title(),
            // The phone's name for the page (its prompt, memories, model).
            Self::Personalization => l10n.ai_and_memory_title(),
            Self::Connection => l10n.settings_data_and_connection(),
            Self::Chats => l10n.chat_settings(),
            Self::Audio => l10n.voice(),
            Self::DataControls => l10n.chat_data_controls_title(),
            Self::Notifications => l10n.notifications_title(),
            Self::PersonalConnections => l10n.personal_connections_title(),
            Self::Tailscale => l10n.tailscale_title(),
            Self::Connections => l10n.desktop_settings_connections_tab(),
        }
    }
}

/// Applies a control's selected index to the appearance.
type AppearanceEdit = Rc<dyn Fn(&mut crate::prefs::Appearance, usize)>;

/// A shortcut's name in Settings › Keyboard.
pub fn shortcut_label(action: ShortcutAction, l10n: &L10n) -> String {
    use ShortcutAction as A;
    match action {
        A::NewChat => l10n.new_chat(),
        A::OpenPalette => l10n.desktop_shortcut_open_palette(),
        A::FocusComposer => l10n.desktop_shortcut_focus_composer(),
        A::FocusModelPicker => l10n.desktop_shortcut_focus_model_picker(),
        A::StopGenerating => l10n.desktop_stop_generating(),
        A::OpenSettings => l10n.desktop_shortcut_open_settings(),
        A::ShowShortcuts => l10n.desktop_shortcut_show_shortcuts(),
        A::CopyLastResponse => l10n.desktop_shortcut_copy_last_response(),
        A::CopyLastCodeBlock => l10n.desktop_shortcut_copy_last_code_block(),
        A::AllowRequest => l10n.desktop_shortcut_allow_request(),
        A::DenyRequest => l10n.desktop_shortcut_deny_request(),
        A::Dictate => l10n.desktop_shortcut_dictate(),
        A::ToggleSidebar => l10n.desktop_shortcut_toggle_sidebar(),
        A::ReadAloud => l10n.desktop_read_aloud(),
        A::VoiceCall => l10n.voice_call_title(),
        A::ToggleSidePane => l10n.desktop_shortcut_toggle_side_pane(),
    }
}

/// A shortcut's glyph in Settings › Keyboard (one per meaning: the same
/// glyph as the Settings row or menu item for the same thing).
pub fn shortcut_icon(action: ShortcutAction) -> Option<IconName> {
    use ShortcutAction as A;
    Some(match action {
        A::NewChat => IconName::SquarePen,
        A::OpenPalette => IconName::Command,
        A::FocusComposer => IconName::TextCursorInput,
        A::FocusModelPicker => IconName::Cpu,
        A::StopGenerating => IconName::Square,
        A::OpenSettings => IconName::Settings,
        A::ShowShortcuts => IconName::Keyboard,
        A::CopyLastResponse => IconName::Copy,
        A::CopyLastCodeBlock => IconName::SquareCode,
        A::AllowRequest => IconName::Check,
        A::DenyRequest => IconName::X,
        A::Dictate => IconName::Mic,
        A::ToggleSidebar => IconName::PanelLeft,
        A::ReadAloud => IconName::Play,
        A::VoiceCall => IconName::AudioWaveform,
        A::ToggleSidePane => IconName::PanelRight,
    })
}

/// A fixed command's glyph in Settings › Keyboard; none where no glyph
/// says it (Quit, Actual Size, Select All).
pub fn fixed_icon(command: FixedCommand) -> Option<IconName> {
    use FixedCommand as F;
    Some(match command {
        F::NewTemporaryChat => IconName::ClockFading,
        F::SearchChats | F::FindInChat => IconName::Search,
        F::DeleteChat => IconName::Trash,
        F::NextChat | F::FindNext => IconName::ArrowDown,
        F::PreviousChat | F::FindPrevious => IconName::ArrowUp,
        F::Regenerate => IconName::RotateCcw,
        F::StopSpeaking => IconName::Square,
        F::ExpandEditor | F::FullScreen => IconName::Maximize2,
        F::AskConduit => IconName::Sparkles,
        F::ChatSettings => IconName::SlidersHorizontal,
        F::ZoomIn => IconName::ZoomIn,
        F::ZoomOut => IconName::ZoomOut,
        F::Settings => IconName::Settings,
        F::Hide | F::HideOthers => IconName::EyeOff,
        F::CloseWindow => IconName::X,
        F::Minimize => IconName::Minimize2,
        F::Back => IconName::ArrowLeft,
        F::Forward => IconName::ArrowRight,
        F::GoToSection(_) => IconName::Hash,
        F::NextArea | F::PreviousArea => IconName::Columns2,
        F::ActualSize | F::Quit => return None,
    })
}

/// An area key's glyph in Settings › Keyboard (the Format menu's own).
pub fn area_icon(key: keymap::AreaKey) -> Option<IconName> {
    use keymap::AreaKey as K;
    Some(match key {
        K::NewNote => IconName::NotebookPen,
        K::Title => IconName::Heading1,
        K::Heading => IconName::Heading2,
        K::Subheading => IconName::Heading3,
        K::Body => IconName::Pilcrow,
        K::Bold => IconName::Bold,
        K::Italic => IconName::Italic,
        K::Strikethrough => IconName::Strikethrough,
        K::Code => IconName::Code,
        K::Link => IconName::Link,
        K::BulletedList => IconName::List,
        K::NumberedList => IconName::ListOrdered,
        K::Checklist => IconName::ListChecks,
        K::MarkChecked => IconName::Check,
        K::Quote => IconName::TextQuote,
        K::CodeBlock => IconName::SquareCode,
        K::SaveWorkspaceItem | K::SaveCalendarEvent | K::SaveScheduledTask | K::SaveHermesJob => {
            IconName::Save
        }
        K::CalendarEarlier => IconName::ArrowLeft,
        K::CalendarLater => IconName::ArrowRight,
        K::CalendarToday => IconName::Calendar,
        K::DeleteCalendarItem | K::DeleteScheduledTask => IconName::Trash,
        K::TerminalFind => IconName::Search,
        K::TerminalCopy => IconName::Copy,
        K::TerminalClearScrollback => IconName::Trash,
        K::SavePdf => IconName::FileDown,
        K::SendInRoom => IconName::ArrowUp,
        K::TerminalPaste | K::TerminalSelectAll | K::SwitchHistory => return None,
    })
}

/// Two sentences as one footer: a space between them, none after a
/// full-width stop (Chinese, Japanese).
pub fn join_sentences(first: &str, second: &str) -> String {
    if first.ends_with('。') {
        format!("{first}{second}")
    } else {
        format!("{first} {second}")
    }
}

/// A fixed command's name in Settings › Keyboard (the menu item's, where it
/// reads alone).
pub fn fixed_label(command: FixedCommand, l10n: &L10n) -> String {
    use FixedCommand as F;
    match command {
        F::NewTemporaryChat => l10n.desktop_new_temporary_chat(),
        F::SearchChats => l10n.desktop_menu_search_chats(),
        F::DeleteChat => l10n.desktop_keyboard_delete_chat(),
        F::NextChat => l10n.desktop_menu_next_chat(),
        F::PreviousChat => l10n.desktop_menu_previous_chat(),
        F::Regenerate => l10n.regenerate(),
        F::StopSpeaking => l10n.desktop_stop_speaking(),
        F::ExpandEditor => l10n.desktop_expand_editor(),
        F::AskConduit => l10n.ask_conduit_action(),
        F::ChatSettings => l10n.chat_settings_title(),
        F::FindInChat => l10n.desktop_keyboard_find_in_chat(),
        F::FindNext => l10n.desktop_find_next(),
        F::FindPrevious => l10n.desktop_find_previous(),
        F::ActualSize => l10n.desktop_menu_actual_size(),
        F::ZoomIn => l10n.desktop_menu_zoom_in(),
        F::ZoomOut => l10n.desktop_menu_zoom_out(),
        F::Settings => l10n.desktop_shortcut_open_settings(),
        F::Quit => l10n.desktop_menu_quit(),
        F::Hide => l10n.desktop_menu_hide(),
        F::HideOthers => l10n.desktop_menu_hide_others(),
        F::CloseWindow => l10n.desktop_menu_close_window(),
        F::Minimize => l10n.desktop_minimize_window(),
        F::FullScreen => l10n.desktop_menu_enter_full_screen(),
        F::Back => l10n.desktop_menu_back(),
        F::Forward => l10n.desktop_menu_forward(),
        F::GoToSection(_) => l10n.desktop_keyboard_go_to_section(),
        F::NextArea => l10n.desktop_menu_next_area(),
        F::PreviousArea => l10n.desktop_menu_previous_area(),
    }
}

/// An area key's name in Settings › Keyboard: the Format menu's item, the
/// File menu's New Note, Save.
pub fn area_key_label(key: keymap::AreaKey, l10n: &L10n) -> String {
    use keymap::AreaKey as K;
    match key {
        K::NewNote => l10n.desktop_new_note(),
        K::Title => l10n.desktop_note_style_title(),
        K::Heading => l10n.desktop_note_style_heading(),
        K::Subheading => l10n.desktop_note_style_subheading(),
        K::Body => l10n.desktop_note_style_body(),
        K::Bold => l10n.desktop_note_bold(),
        K::Italic => l10n.desktop_note_italic(),
        K::Strikethrough => l10n.desktop_note_strikethrough(),
        K::Code => l10n.desktop_note_code(),
        K::Link => l10n.desktop_add_link_ellipsis(),
        K::BulletedList => l10n.desktop_note_bulleted_list(),
        K::NumberedList => l10n.desktop_note_numbered_list(),
        K::Checklist => l10n.desktop_note_checklist(),
        K::MarkChecked => l10n.desktop_note_mark_checked(),
        K::Quote => l10n.desktop_note_quote(),
        K::CodeBlock => l10n.desktop_note_code_block(),
        K::SaveWorkspaceItem | K::SaveCalendarEvent | K::SaveScheduledTask => l10n.save(),
        K::CalendarEarlier => l10n.desktop_keyboard_calendar_earlier(),
        K::CalendarLater => l10n.desktop_keyboard_calendar_later(),
        K::CalendarToday => l10n.calendar_today(),
        K::DeleteCalendarItem | K::DeleteScheduledTask => l10n.desktop_delete_ellipsis(),
        K::TerminalFind => l10n.desktop_menu_find(),
        K::TerminalCopy => l10n.copy(),
        K::TerminalPaste => l10n.terminal_paste_action(),
        K::TerminalSelectAll => l10n.desktop_menu_select_all(),
        K::TerminalClearScrollback => l10n.desktop_terminal_clear_scrollback(),
        K::SavePdf => l10n.desktop_preview_save(),
        K::SendInRoom => l10n.send(),
        K::SaveHermesJob => l10n.save(),
        K::SwitchHistory => l10n.desktop_keyboard_switch_history(),
    }
}

/// A fixed chord: the same keycap as a recorder field's, dimmed and with
/// nothing to click (the pane's footer says why).
fn fixed_keys(command: FixedCommand, keys: String, label: String) -> ShortcutField {
    ShortcutField::new(
        SharedString::from(format!("fixed-{command:?}")),
        keys,
        label,
        SharedString::default(),
    )
    .fixed(true)
}

/// What signing out of every account removes, from this Mac or this
/// computer.
fn sign_out_all_message(l10n: &L10n) -> String {
    crate::l10n::mac_or_pc(
        l10n.desktop_sign_out_all_message(),
        l10n.desktop_sign_out_all_message_pc(),
    )
}

/// Clear Local Data's message: "this Mac" on the Mac, "this computer"
/// elsewhere.
fn clear_local_data_body(l10n: &L10n) -> String {
    if cfg!(target_os = "macos") {
        l10n.desktop_clear_local_data_confirm_body()
    } else {
        l10n.desktop_clear_local_data_confirm_body_pc()
    }
}

/// What Clear Local Data removes, from this Mac or this computer.
fn clear_local_data_hint(l10n: &L10n) -> String {
    if cfg!(target_os = "macos") {
        l10n.desktop_clear_local_data_hint()
    } else {
        l10n.desktop_clear_local_data_hint_pc()
    }
}

/// Where the diagnostic report is shown: Finder, File Explorer, or its
/// folder in the Linux desktop's file manager.
fn export_diagnostics_hint(l10n: &L10n) -> String {
    match crate::keymap::KeyOs::CURRENT {
        crate::keymap::KeyOs::Mac => l10n.desktop_export_diagnostics_hint(),
        crate::keymap::KeyOs::Windows => l10n.desktop_export_diagnostics_hint_windows(),
        crate::keymap::KeyOs::Linux => l10n.desktop_export_diagnostics_hint_linux(),
    }
}

/// A palette's localized name.
fn palette_label(id: &str, l10n: &L10n) -> String {
    match id {
        "conduit" => l10n.theme_palette_conduit_label(),
        // Named for their colours on the Mac, not for other products.
        "claude" => l10n.desktop_palette_clay(),
        "t3_chat" => l10n.desktop_palette_berry(),
        "catppuccin" => l10n.theme_palette_catppuccin_label(),
        "tangerine" => l10n.theme_palette_tangerine_label(),
        other => other.to_string(),
    }
}

/// Add Account's sheet: its window, hung from Settings' title bar.
#[derive(Clone)]
pub struct AddSheet {
    pub handle: gpui_kit::AnyWindowHandle,
    pub view: Entity<AddAccountSheet>,
}

impl AddSheet {
    /// The server form in the sheet.
    pub fn form(&self, cx: &App) -> Entity<ServerForm> {
        self.view.read(cx).form.clone()
    }
}

/// Ends a sheet's window (it slides up) and closes it, between GPUI
/// borrows (AppKit calls back into GPUI as the parent takes the keyboard).
pub fn end_sheet_window(handle: gpui_kit::AnyWindowHandle, cx: &mut App) {
    // The main window's sheet host no longer has it down.
    crate::views::sheet::forget(handle, cx);
    #[cfg(target_os = "macos")]
    let ns = handle
        .update(cx, |_, w, _| crate::shell::macos::ns_window(w))
        .ok()
        .flatten();
    cx.spawn(async move |cx| {
        #[cfg(target_os = "macos")]
        if let Some(ns) = ns {
            crate::shell::macos::end_sheet(&ns);
        }
        let _ = handle.update(cx, |_, window, _| window.remove_window());
    })
    .detach();
}

pub struct SettingsView {
    settings: Entity<SettingsStore>,
    connection: Entity<ConnectionStore>,
    stores: Stores,
    pub direct: Option<Entity<DirectPane>>,
    pub profile: Option<Entity<profile::ProfilePane>>,
    pub personalization: Option<Entity<personalization::PersonalizationPane>>,
    pub chats: Option<Entity<chats::ChatsPane>>,
    pub audio: Option<Entity<audio::AudioPane>>,
    /// Settings › Hermes Agent's gateway setting fields.
    hermes_agent: Option<Entity<hermes_agent::AgentFields>>,
    pub data_controls: Option<Entity<data_controls::DataControlsPane>>,
    pub notifications: Option<Entity<notifications::NotificationsPane>>,
    pub personal_connections: Option<Entity<connections::PersonalConnectionsPane>>,
    pub tailscale: Option<Entity<tailscale::TailscalePane>>,
    /// About's server rows and links (`settings.about`).
    pub about_info: Option<conduit_protocol::AboutInfo>,
    /// The account the panes above were made for: another one starts them
    /// over, so nothing of the last account's is shown or saved to it.
    account: Option<String>,
    /// About's last fetch failed: asked again when About shows next.
    about_failed: bool,
    /// Bumped per account: an About answer for the last one is dropped.
    about_round: u64,
    pub tab: Tab,
    /// When the pane last changed by a click or key in the window (the new
    /// one fades in); `None` while it shows the pane it opened with.
    switched: Option<std::time::Instant>,
    /// How the page came: 1 pushed (a deep page, from the right), -1 back
    /// (from the left), 0 a category beside the last (a cross-fade).
    transition: i8,
    scroll: page_scroll::PageScroll,
    focus: FocusHandle,
    /// The sidebar's search field: what it holds filters the categories.
    pub search: Entity<InputState>,
    /// The key being dispatched is Esc itself (set before its bindings
    /// run): only then is Stop Generating, which the app binds Esc to, the
    /// window's Esc; from the Chat menu or a rebound shortcut it isn't.
    esc_key: Rc<std::cell::Cell<bool>>,
    /// About's developer details (core, protocol, folders) are shown.
    /// Add Account's sheet, while it is down.
    pub add_sheet: Option<AddSheet>,
    _add_sheet: Option<Subscription>,
    #[cfg(target_os = "macos")]
    material: crate::shell::macos::SidebarMaterial,
    _subscriptions: Vec<Subscription>,
}

impl SettingsView {
    pub fn new(
        settings: Entity<SettingsStore>,
        stores: Stores,
        tab: Tab,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let connection = stores.connection.clone();
        let mut subscriptions = vec![
            cx.observe(&settings, |_, _, cx| cx.notify()),
            cx.observe(&connection, |_, _, cx| cx.notify()),
            // The account in charge of the chats: an Open WebUI account, or
            // a LibreChat one while the Open WebUI account stays parked.
            cx.observe(&stores.accounts, |this: &mut Self, accounts, cx| {
                if accounts.read(cx).is_another(&this.account) {
                    this.account = accounts.read(cx).scope_key();
                    this.forget_account(cx);
                }
                cx.notify()
            }),
            cx.observe(&stores.session, |_, _, cx| cx.notify()),
            cx.observe(&stores.app_settings, |_, _, cx| cx.notify()),
            cx.observe(&stores.interface, |_, _, cx| cx.notify()),
            cx.observe(&stores.hermes_admin, |_, _, cx| cx.notify()),
        ];
        // Opening Settings reads them too, whichever pane it opens on.
        stores.interface.update(cx, |s, cx| s.refresh(cx));
        if let Some(shell) = cx.try_global::<Desktop>().map(|d| d.shell.clone()) {
            subscriptions.push(cx.observe(&shell, |_, _, cx| cx.notify()));
        }
        // A Settings window that goes takes its sheet with it.
        subscriptions.push(cx.on_release(|this: &mut Self, cx: &mut App| {
            if let Some(sheet) = this.add_sheet.take() {
                end_sheet_window(sheet.handle, cx);
            }
            // A chord being recorded is the window's: keys go back to the
            // app once it closes.
            this.settings.update(cx, |s, cx| s.stop_recording(cx));
            if let Some(audio) = this.audio.clone() {
                audio.update(cx, |a, cx| a.stop_preview(cx));
            }
        }));
        if tab == Tab::Hermes {
            hermes_agent::tab_shown(&stores, cx);
        }
        // As showing Connections later does.
        if tab == Tab::Connections {
            stores
                .hermes_admin
                .update(cx, |a, cx| a.refresh_connections(cx));
        }
        let account = stores.accounts.read(cx).scope_key();
        // The system's answers may have changed since (System Settings).
        crate::desktop::refresh_statuses(cx);
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        let search =
            cx.new(|cx| InputState::new(window, cx).placeholder(cx.l10n().desktop_search()));
        // As the sidebar's search does: an interceptor runs before every
        // binding, so it can tell Esc from Stop Generating's other ways in.
        let esc_key = Rc::new(std::cell::Cell::new(false));
        subscriptions.push(cx.intercept_keystrokes({
            let esc_key = esc_key.clone();
            move |ev, _, cx| {
                if ev.keystroke.key == "escape" && !ev.keystroke.modifiers.modified() {
                    esc_key.set(true);
                    // Until this key's dispatch is over.
                    let esc_key = esc_key.clone();
                    cx.defer(move |_| esc_key.set(false));
                }
            }
        }));
        subscriptions.push(cx.subscribe_in(
            &search,
            window,
            |this: &mut Self, _, e: &InputEvent, _, cx| match e {
                InputEvent::Change => cx.notify(),
                // Return opens the first match.
                InputEvent::PressEnter { .. } => this.open_first_hit(cx),
                _ => {}
            },
        ));
        Self {
            settings,
            connection,
            stores,
            direct: None,
            profile: None,
            personalization: None,
            chats: None,
            audio: None,
            hermes_agent: None,
            data_controls: None,
            notifications: None,
            personal_connections: None,
            tailscale: None,
            about_info: None,
            account,
            about_failed: false,
            about_round: 0,
            tab,
            switched: None,
            transition: 0,
            scroll: Default::default(),
            focus,
            search,
            esc_key,
            add_sheet: None,
            _add_sheet: None,
            #[cfg(target_os = "macos")]
            material: Default::default(),
            _subscriptions: subscriptions,
        }
    }

    /// Another account is active: the panes holding the last one's profile,
    /// prompt, memories, chats, voices and data counts start over, and
    /// About asks its server again.
    fn forget_account(&mut self, cx: &mut Context<Self>) {
        if let Some(audio) = self.audio.take() {
            audio.update(cx, |a, cx| a.stop_preview(cx));
        }
        self.profile = None;
        self.personalization = None;
        // The account's connections, history and web search settings.
        self.direct = None;
        self.chats = None;
        self.data_controls = None;
        // The account's webhook destinations and its own tool servers and
        // terminals.
        self.notifications = None;
        self.personal_connections = None;
        self.about_info = None;
        self.about_failed = false;
        self.about_round += 1;
    }

    /// Gives focus back to the window itself (nothing ringed), as it opens.
    pub fn rest_focus(&self, window: &mut Window, cx: &mut Context<Self>) {
        window.focus(&self.focus, cx);
        cx.notify();
    }

    /// What the sidebar lists: the categories shown now, or while the
    /// search field holds text, every page shown now (categories, Profile
    /// and the deep pages) whose name or settings match it.
    pub fn listed(&self, cx: &App) -> Vec<Tab> {
        let visible = Tab::visible(&self.stores, cx);
        let query = self.search.read(cx).value().to_string();
        listed_tabs(&visible, &query, cx.l10n())
    }

    /// A Connections row opening its page: slid in for the pointer, simply
    /// there for the keyboard (keyboard navigation never animates).
    pub fn open_from_row(&mut self, tab: Tab, keyboard: bool, cx: &mut Context<Self>) {
        if keyboard {
            self.show_tab_now(tab, cx);
        } else {
            self.show_tab(tab, cx);
        }
    }

    /// Return in the search field: the first hit opens, as the keyboard
    /// opens anything (no slide).
    pub fn open_first_hit(&mut self, cx: &mut Context<Self>) {
        if let Some(tab) = self.listed(cx).first().copied() {
            self.show_tab_now(tab, cx);
        }
    }

    /// [`Self::show_tab`] from the keyboard (↑/↓, ⌘[, Esc): the page is
    /// simply there, as nothing keyboard-driven animates.
    pub fn show_tab_now(&mut self, tab: Tab, cx: &mut Context<Self>) {
        self.show_tab(tab, cx);
        self.switched = None;
    }

    /// Back from a deep page to the page it was pushed from (its back
    /// control, ⌘[ and Esc); false on a page with nothing behind it.
    pub fn go_back(&mut self, cx: &mut Context<Self>) -> bool {
        match self.tab.parent() {
            Some(parent) => {
                let at = self.scroll.behind(parent);
                self.show_tab(parent, cx);
                self.scroll.handle.set_offset(at);
                true
            }
            None => false,
        }
    }

    /// Esc in the window: empties the search field while it has the
    /// keyboard and holds text, else leaves a deep page (instantly). False
    /// when it did neither, so the key goes on.
    fn escape(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        let in_search =
            gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window);
        if in_search && !self.search.read(cx).value().is_empty() {
            self.clear_search(window, cx);
            true
        } else if self.go_back(cx) {
            self.switched = None;
            true
        } else {
            false
        }
    }

    /// Esc in the search field: empties it (and the list shows every
    /// category again).
    fn clear_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.search
            .update(cx, |s, cx| s.set_value(String::new(), window, cx));
        cx.notify();
    }

    fn go_to(&mut self, tab: Tab) {
        if tab != self.tab {
            self.scroll.open(self.tab, tab);
            self.tab = tab;
        }
    }

    /// Shows `tab`'s pane, fading it in over the one before. Every tab
    /// change comes through here, so a recording never outlives its pane.
    pub fn show_tab(&mut self, tab: Tab, cx: &mut Context<Self>) {
        if tab != self.tab {
            // The API key shown belongs to the Profile pane while it shows.
            if self.tab == Tab::Profile
                && let Some(profile) = self.profile.clone()
            {
                profile.update(cx, |p, _| p.forget_security());
            }
            if self.tab == Tab::Personalization {
                self.stores.memories.update(cx, |m, _| m.left());
            }
            // Recording belongs to the pane it started in, and so does
            // Preview Voice.
            self.settings.update(cx, |s, cx| s.stop_recording(cx));
            if let Some(audio) = self.audio.clone() {
                audio.update(cx, |a, cx| a.stop_preview(cx));
            }
            if tab == Tab::About && std::mem::take(&mut self.about_failed) {
                self.about_info = None;
            }
            self.transition = if tab.parent() == Some(self.tab) {
                1
            } else if self.tab.parent() == Some(tab) {
                -1
            } else {
                0
            };
            self.go_to(tab);
            self.switched = Some(cx.background_executor().now());
            // The account's Interface settings, as the web or the phone
            // may have changed them since: read each time a pane showing
            // them is shown.
            if matches!(tab, Tab::Appearance | Tab::Chats | Tab::Audio) {
                self.stores.interface.update(cx, |s, cx| s.refresh(cx));
            }
            // Direct Connections reads the account's connections again
            // each time it is shown, as mobile's page does.
            if tab == Tab::Direct
                && let Some(p) = &self.direct
            {
                p.update(cx, |p, cx| p.refresh_quietly(cx));
            }
            if tab == Tab::Hermes {
                hermes_agent::tab_shown(&self.stores, cx);
            }
            if tab == Tab::Audio {
                audio::tab_shown(self.audio.as_ref(), cx);
            }
            // Connections lists each Hermes connection: read again as it
            // shows (Direct's are read by their pane as it is made).
            if tab == Tab::Connections {
                self.stores
                    .hermes_admin
                    .update(cx, |a, cx| a.refresh_connections(cx));
                // And each Direct connection, read again as the Direct page
                // reads them (a failed read is tried again here).
                if let Some(p) = &self.direct {
                    p.update(cx, |p, cx| p.refresh_quietly(cx));
                }
            }
            cx.notify();
            // Personal Connections reads them again each time it is shown,
            // as mobile's page does (another device may have changed them).
            if tab == Tab::PersonalConnections
                && let Some(p) = &self.personal_connections
            {
                p.update(cx, |p, cx| p.refresh(cx));
            }
            // A read that failed is tried again when its tab is shown.
            if tab == Tab::Notifications
                && let Some(p) = &self.notifications
            {
                p.update(cx, |p, cx| p.shown(cx));
            }
            // The server's tools may have changed since Chat last showed.
            if tab == Tab::Chats
                && let Some(p) = &self.chats
            {
                p.update(cx, |p, cx| p.shown(cx));
            }
        }
    }

    /// Add Account as a window sheet on Settings (AppKit's `beginSheet:`,
    /// as System Settings › Internet Accounts): the server's address, then
    /// Connect. Sign-in for the new account follows in the setup window.
    pub fn open_add_sheet(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.show_tab(Tab::Accounts, cx);
        if let Some(sheet) = &self.add_sheet {
            // Already down: it keeps the keyboard.
            let handle = sheet.handle;
            cx.defer(move |cx| {
                let _ = handle.update(cx, |_, window, cx| {
                    conduit_components::chrome::activate(window, cx)
                });
            });
            return;
        }
        let stores = self.stores.clone();
        let over = window.bounds();
        let room = (crate::views::sheet::Hang::NATIVE == crate::views::sheet::Hang::Dialog)
            .then(|| crate::views::sheet::dialog_room(over));
        let title = cx.l10n().desktop_add_account();
        let opened = conduit_components::window::open_window_clear_root(
            add_account::window_options(&title, over),
            cx,
            move |window, cx| {
                cx.new(|cx| {
                    let mut sheet = AddAccountSheet::new(stores, window, cx);
                    sheet.room = room;
                    sheet
                })
            },
        );
        let (handle, view) = match opened {
            Ok(v) => v,
            Err(e) => {
                log::error!("could not open Add Account: {e}");
                return;
            }
        };
        // The window manager's close (×, Alt+F4) is Cancel, as Esc.
        let cancel = view.downgrade();
        let _ = handle.update(cx, |_, window, cx| {
            window.on_window_should_close(cx, move |_, cx| {
                let Some(view) = cancel.upgrade() else {
                    return true;
                };
                cx.defer(move |cx| view.update(cx, |s, cx| s.cancel(cx)));
                false
            })
        });
        self._add_sheet = Some(cx.subscribe_in(
            &view,
            window,
            |this, _, event: &ServerFormEvent, window, cx| {
                this.close_add_sheet(window, cx);
                // A Hermes connection or a provider: its editor, once the
                // sheet's window has gone (AppKit hangs one sheet at a time,
                // and a Windows dialog is owned by the window in front).
                match event {
                    ServerFormEvent::AddHermes => {
                        this.show_tab(Tab::Hermes, cx);
                        let stores = this.stores.clone();
                        let settings_window = window.window_handle();
                        crate::views::sheet::once_sheet_window_gone(cx, move |cx| {
                            let _ = settings_window.update(cx, |_, window, cx| {
                                crate::views::hermes_connection::open(&stores, None, window, cx)
                            });
                        });
                        return;
                    }
                    ServerFormEvent::AddDirect => {
                        this.show_tab(Tab::Direct, cx);
                        let pane = this.direct_pane(window, cx);
                        let settings_window = window.window_handle();
                        crate::views::sheet::once_sheet_window_gone(cx, move |cx| {
                            let _ = settings_window.update(cx, |_, window, cx| {
                                pane.update(cx, |p, cx| p.open_editor(None, false, window, cx))
                            });
                        });
                        return;
                    }
                    _ => {}
                }
                if matches!(event, ServerFormEvent::Connected) {
                    // Sign-in for the new account is next, in the setup
                    // window, which comes forward.
                    cx.defer(|cx| {
                        crate::windows::sync(cx);
                        crate::windows::show_front(cx);
                    });
                }
            },
        ));
        self.add_sheet = Some(AddSheet { handle, view });
        #[cfg(target_os = "macos")]
        {
            let parent = crate::shell::macos::ns_window(window);
            let sheet = handle
                .update(cx, |_, w, _| crate::shell::macos::ns_window(w))
                .ok()
                .flatten();
            if let (Some(parent), Some(sheet)) = (parent, sheet) {
                // After this update: AppKit calls back into GPUI as the
                // sheet takes the keyboard.
                cx.foreground_executor()
                    .spawn(async move { crate::shell::macos::begin_sheet(&parent, &sheet) })
                    .detach();
            }
        }
    }

    /// A saved Open WebUI server's sheet: its accounts and addresses.
    pub fn open_server(&mut self, server_id: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.go_to(Tab::Accounts);
        cx.notify();
        // A LibreChat server is known by an account on it.
        if self.stores.accounts.read(cx).is_libre_chat(server_id) {
            librechat_server::open(&self.stores, server_id, window, cx);
        } else {
            server_sheet::open(&self.stores, server_id, window, cx);
        }
    }

    fn close_add_sheet(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self._add_sheet = None;
        if let Some(sheet) = self.add_sheet.take() {
            end_sheet_window(sheet.handle, cx);
        }
        window.focus(&self.focus, cx);
        cx.notify();
    }

    fn profile_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<profile::ProfilePane> {
        let stores = self.stores.clone();
        self.profile
            .get_or_insert_with(|| cx.new(|cx| profile::ProfilePane::new(stores, window, cx)))
            .clone()
    }

    fn personalization_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<personalization::PersonalizationPane> {
        let stores = self.stores.clone();
        self.personalization
            .get_or_insert_with(|| {
                cx.new(|cx| personalization::PersonalizationPane::new(stores, window, cx))
            })
            .clone()
    }

    fn chats_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<chats::ChatsPane> {
        let stores = self.stores.clone();
        self.chats
            .get_or_insert_with(|| cx.new(|cx| chats::ChatsPane::new(stores, window, cx)))
            .clone()
    }

    fn audio_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<audio::AudioPane> {
        let stores = self.stores.clone();
        self.audio
            .get_or_insert_with(|| cx.new(|cx| audio::AudioPane::new(stores, window, cx)))
            .clone()
    }

    fn notifications_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<notifications::NotificationsPane> {
        let stores = self.stores.clone();
        self.notifications
            .get_or_insert_with(|| {
                cx.new(|cx| notifications::NotificationsPane::new(stores, window, cx))
            })
            .clone()
    }

    fn personal_connections_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<connections::PersonalConnectionsPane> {
        let stores = self.stores.clone();
        self.personal_connections
            .get_or_insert_with(|| {
                cx.new(|cx| connections::PersonalConnectionsPane::new(stores, window, cx))
            })
            .clone()
    }

    fn tailscale_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<tailscale::TailscalePane> {
        let stores = self.stores.clone();
        self.tailscale
            .get_or_insert_with(|| cx.new(|cx| tailscale::TailscalePane::new(stores, window, cx)))
            .clone()
    }

    fn data_controls_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<data_controls::DataControlsPane> {
        let stores = self.stores.clone();
        self.data_controls
            .get_or_insert_with(|| {
                cx.new(|cx| data_controls::DataControlsPane::new(stores, window, cx))
            })
            .clone()
    }

    /// A pop-up button's pick ([`SettingsChoice`]), for the pane that drew
    /// it.
    pub fn choose(&mut self, menu: &str, value: &str, window: &mut Window, cx: &mut Context<Self>) {
        match menu {
            "profile-gender" => {
                if let Some(p) = &self.profile {
                    p.update(cx, |p, cx| p.choose_gender(value, cx));
                }
            }
            "default-model" => {
                if let Some(p) = &self.personalization {
                    p.update(cx, |p, cx| p.choose_default_model(value, cx));
                }
            }
            menu if menu.starts_with("direct-") || menu.starts_with("web-search-") => {
                if let Some(p) = &self.direct {
                    p.update(cx, |p, cx| p.choose(menu, value, window, cx));
                }
            }
            hermes::MCP_MENU | hermes::CATALOG_MENU => {
                hermes::choose(&self.stores, menu, value, window, cx)
            }
            menu if menu.starts_with(hermes_fallbacks::MENU_PREFIX) => hermes_fallbacks::choose(
                &self.stores,
                &menu[hermes_fallbacks::MENU_PREFIX.len()..],
                value,
                cx,
            ),
            menu if menu.starts_with(hermes_agent::MENU_PREFIX) => hermes_agent::choose(
                &self.stores,
                &menu[hermes_agent::MENU_PREFIX.len()..],
                value,
                window,
                cx,
            ),
            SERVER_SETTINGS_MENU => self.open_server(value, window, cx),
            chats::NEW_CHAT_FOLDER_MENU => self
                .stores
                .app_settings
                .update(cx, |s, cx| s.set_new_chat_folder(Some(value), cx)),
            menu if menu.starts_with("audio-") => {
                if let Some(p) = &self.audio {
                    p.update(cx, |p, cx| p.choose(menu, value, window, cx));
                }
            }
            other => log::debug!("no pop-up {other}"),
        }
    }

    fn appearance(&self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let a = self.settings.read(cx).prefs.appearance.clone();
        let store = self.settings.clone();
        let edit = |f: AppearanceEdit| -> SelectHandler {
            let store = store.clone();
            Rc::new(move |i, _, cx| {
                let f = f.clone();
                store.update(cx, |s, cx| s.set_appearance(|a| f(a, i), cx));
            })
        };

        // The phone's scheme tiles: a miniature screen per mode.
        let modes = [ThemeMode::System, ThemeMode::Light, ThemeMode::Dark];
        let mode = scheme_tiles(
            &[
                (SchemeTile::System, l10n.system().into()),
                (SchemeTile::Light, l10n.theme_light().into()),
                (SchemeTile::Dark, l10n.theme_dark().into()),
            ],
            modes.iter().position(|m| *m == a.mode).unwrap_or(0),
            Some(edit(Rc::new(move |a, i| a.mode = modes[i]))),
            cx,
        )
        .aria_label(SharedString::from(l10n.desktop_settings_appearance_tab()));

        let palettes: Vec<String> = theme::palettes().ids().map(str::to_string).collect();
        let choices: Vec<PaletteChoice> = palettes
            .iter()
            .map(|id| {
                let v = theme::palettes().get(id).variant(t.dark);
                PaletteChoice {
                    id: id.clone().into(),
                    label: palette_label(id, &l10n).into(),
                    swatches: [
                        v.surfaces.window,
                        v.surfaces.panel,
                        v.colors.sidebar_background,
                        v.colors.primary,
                        v.colors.foreground,
                    ],
                }
            })
            .collect();
        let ids = palettes.clone();
        let picker = palette_picker_with(
            &choices,
            &t.palette_id,
            Some(edit(Rc::new(move |a, i| a.palette = ids[i].clone()))),
            cx,
        );

        let sidebars = [SidebarChoice::Material, SidebarChoice::Surface];
        let sidebar = Segmented::new(
            "sidebar-style",
            l10n.desktop_sidebar(),
            vec![
                Segment::new(l10n.desktop_sidebar_translucent()),
                Segment::new(l10n.desktop_sidebar_solid()),
            ],
            sidebars.iter().position(|s| *s == a.sidebar).unwrap_or(0),
        )
        .on_select(edit(Rc::new(move |a, i| a.sidebar = sidebars[i])));

        let densities = [DensityChoice::Standard, DensityChoice::Comfortable];
        let density = Segmented::new(
            "density",
            l10n.desktop_density(),
            vec![
                Segment::new(l10n.desktop_density_standard()),
                Segment::new(l10n.desktop_density_comfortable()),
            ],
            densities.iter().position(|d| *d == a.density).unwrap_or(0),
        )
        .on_select(edit(Rc::new(move |a, i| a.density = densities[i])));

        let size = a.effective_text_size();
        let text_size = stepper_with(
            "text-size",
            &l10n.desktop_ui_font_size(),
            l10n.desktop_ui_font_size_value(size.round() as i64),
            Some(edit(Rc::new(|a, up| {
                let now = a.effective_text_size();
                let next = if up == 1 { now + 1. } else { now - 1. };
                a.text_size = Some(next.clamp(TEXT_SIZE_MIN, TEXT_SIZE_MAX));
            }))),
            cx,
        );

        let _ = window;

        // Theme, Palette and Layout: each a titled group, its title over
        // the card as every Settings section has it.
        vec![
            settings_section(
                l10n.desktop_appearance_theme(),
                None,
                vec![mode.into_any_element()],
                cx,
            )
            .into_any_element(),
            settings_section(
                l10n.desktop_palette(),
                None,
                vec![div().pt(px(12.)).child(picker).into_any_element()],
                cx,
            )
            .into_any_element(),
            settings_section(
                l10n.desktop_appearance_layout(),
                Some(l10n.desktop_ui_font_size_hint().into()),
                // Off the Mac nothing shows through a translucent sidebar
                // (`DesignPrefs::for_os`): it is always solid, so no choice.
                cfg!(target_os = "macos")
                    .then(|| {
                        settings_row(
                            Some(IconName::PanelLeft),
                            l10n.desktop_sidebar(),
                            None,
                            sidebar,
                            cx,
                        )
                        .into_any_element()
                    })
                    .into_iter()
                    .chain([
                        settings_row(
                            Some(IconName::List),
                            l10n.desktop_density(),
                            None,
                            density,
                            cx,
                        )
                        .into_any_element(),
                        settings_row(
                            Some(IconName::TextCursorInput),
                            l10n.desktop_ui_font_size(),
                            None,
                            text_size,
                            cx,
                        )
                        .into_any_element(),
                    ])
                    .collect(),
                cx,
            )
            .into_any_element(),
        ]
        .into_iter()
        // The Open WebUI account's chat display (bubbles, widescreen, your
        // name, text direction).
        .chain(interface::appearance_section(
            &self.stores.interface,
            &l10n,
            cx,
        ))
        .collect()
    }

    /// The phone's App Language page: the system's language, then each
    /// language the app speaks in its own name, the chosen one checked.
    fn language(&self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let current = self.settings.read(cx).prefs.locale.clone();
        let system_locale = locale::resolve(&locale::system_languages());
        let system_label = l10n.desktop_language_system(locale::native_name(system_locale));
        let mut choices: Vec<(Option<String>, String)> = vec![(None, system_label)];
        choices.extend(
            LOCALES
                .iter()
                .map(|l| (Some(l.to_string()), locale::native_name(l).to_string())),
        );
        let count = choices.len();
        let selected = choices
            .iter()
            .position(|(code, _)| *code == current)
            .unwrap_or(0);
        // One key-view stop, as AppKit's radio groups: the chosen language,
        // whose arrows choose the next or the last.
        let codes: Vec<Option<String>> = choices.iter().map(|(code, _)| code.clone()).collect();
        let choose: SelectHandler = Rc::new(move |i, window, cx| {
            if let Some(code) = codes.get(i) {
                window.dispatch_action(
                    Box::new(SetLocale {
                        locale: code.clone(),
                    }),
                    cx,
                );
            }
        });
        let rows = choices
            .into_iter()
            .enumerate()
            .map(|(i, (code, label))| {
                let on = i == selected;
                div()
                    .id(radio_option_id("language", i, on))
                    .when(on, |d| d.keyboard_control(Ring::Inset(0.), window, cx))
                    .role(gpui_kit::Role::RadioButton)
                    .aria_label(SharedString::from(label.clone()))
                    .aria_toggled(gpui_kit::Toggled::from(on))
                    .aria_position_in_set(i + 1)
                    .aria_size_of_set(count)
                    // The form spec's row (as every Settings row): 44 pt
                    // compact, 12 pt inset.
                    .w_full()
                    .h(px(m.row_height + 16.))
                    .px(px(12.))
                    .flex()
                    .items_center()
                    .cursor_pointer()
                    .hover(|s| s.bg(r.hover))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(m.control))
                            .text_color(r.text)
                            .child(SharedString::from(label)),
                    )
                    .when(on, |d| {
                        d.child(conduit_components::assets::icon(
                            IconName::Check,
                            14.,
                            r.text,
                        ))
                    })
                    .on_click(move |_, window, cx| {
                        window.dispatch_action(
                            Box::new(SetLocale {
                                locale: code.clone(),
                            }),
                            cx,
                        )
                    })
                    .into_any_element()
            })
            .collect();
        vec![
            div()
                .id("language-group")
                .role(Role::RadioGroup)
                .aria_label(SharedString::from(l10n.app_language()))
                .radio_group(selected, count, Some(choose), cx)
                // A radio list with no glyphs: the form's 12 pt rules.
                .child(conduit_components::views::settings::form_section(
                    SharedString::default(),
                    None,
                    rows,
                    cx,
                ))
                .into_any_element(),
        ]
    }

    /// Settings › Keyboard: every shortcut the app has, in the menus'
    /// groups. A rebindable command's chord sits in a field that records a
    /// new one when clicked (System Settings › Keyboard Shortcuts); a fixed
    /// one's is the same keycap, dimmed; Quick Ask's records here as in
    /// General.
    fn keyboard(&self, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let store = self.settings.read(cx);
        let keymap = store.keymap();
        let recording = store.recording;
        let message = store.record_message.clone();
        let desktop = store.prefs.desktop.clone();
        let recording_quick_ask = store.recording_quick_ask;
        let quick_ask_message = store.quick_ask_message.clone();
        let mac = cfg!(target_os = "macos");
        let mut sections = vec![];
        // What the keycaps do, once, under the first group's heading (as
        // System Settings › Keyboard Shortcuts says it): how to change one,
        // and why the dimmed ones can't be. Never a paragraph floating
        // between cards.
        let mut help = Some(SharedString::from(join_sentences(
            &l10n.desktop_shortcut_record_help(),
            &l10n.desktop_shortcut_fixed_note(),
        )));
        for (group, rows_of) in keymap::keyboard_groups() {
            let mut rows = vec![];
            // The note under the group whose row is recording.
            let mut footer: Option<SharedString> = None;
            for row in rows_of {
                match row {
                    KeyRow::Rebindable(action) => {
                        let is_recording = recording == Some(action);
                        if is_recording && let Some(m) = &message {
                            footer = Some(record_message(m, &l10n).into());
                        }
                        rows.push(self.rebindable_row(action, &keymap, is_recording, cx));
                    }
                    KeyRow::Fixed(command) => {
                        let label = fixed_label(command, &l10n);
                        let keys = match command {
                            // One row for the eight: ⌘1–⌘8.
                            keymap::FixedCommand::GoToSection(_) => format!(
                                "{}\u{2013}{}",
                                describe(
                                    &keymap::fixed_stroke(keymap::FixedCommand::GoToSection(1)),
                                    mac
                                ),
                                describe(
                                    &keymap::fixed_stroke(keymap::FixedCommand::GoToSection(
                                        crate::actions::GO_SECTIONS as u8
                                    )),
                                    mac
                                ),
                            ),
                            _ => describe(&keymap::fixed_stroke(command), mac),
                        };
                        rows.push(
                            settings_row(
                                fixed_icon(command),
                                label.clone(),
                                None,
                                fixed_keys(command, keys, label),
                                cx,
                            )
                            .into_any_element(),
                        );
                    }
                    KeyRow::Area(key) => {
                        let label = area_key_label(key, &l10n);
                        let keys = describe(&keymap::area_stroke(key), mac);
                        let field = ShortcutField::new(
                            SharedString::from(format!("area-{key:?}")),
                            keys,
                            label.clone(),
                            SharedString::default(),
                        )
                        .fixed(true);
                        rows.push(
                            settings_row(area_icon(key), label, None, field, cx).into_any_element(),
                        );
                    }
                    KeyRow::QuickAsk => {
                        if recording_quick_ask && let Some(m) = &quick_ask_message {
                            footer = Some(record_message(m, &l10n).into());
                        } else if !desktop.quick_ask {
                            footer = Some(l10n.desktop_keyboard_quick_ask_off().into());
                        }
                        let control = self.quick_ask_shortcut(&desktop, recording_quick_ask, cx);
                        rows.push(
                            settings_row(
                                Some(IconName::Zap),
                                l10n.desktop_quick_ask_title(),
                                None,
                                control,
                                cx,
                            )
                            .into_any_element(),
                        );
                    }
                }
            }
            let title = match group {
                KeyGroup::Chats => l10n.desktop_keyboard_chats(),
                KeyGroup::Messages => l10n.desktop_keyboard_messages(),
                KeyGroup::FindAndView => l10n.desktop_keyboard_find_and_view(),
                KeyGroup::Go => l10n.desktop_menu_go(),
                KeyGroup::Window => l10n.desktop_menu_window(),
                KeyGroup::Notes => l10n.sidebar_notes_tab(),
                KeyGroup::Workspace => l10n.workspace_title(),
                KeyGroup::Calendar => l10n.calendar_title(),
                KeyGroup::ScheduledTasks => l10n.scheduled_tasks_title(),
                KeyGroup::Terminal => l10n.terminal(),
                KeyGroup::HermesRooms => l10n.hermes_rooms_title(),
                KeyGroup::HermesJobs => l10n.hermes_scheduled_agents_title(),
            };
            // Where these keys work, under the areas' own groups.
            let footer = footer.or_else(|| match group {
                KeyGroup::Notes => Some(l10n.desktop_keyboard_notes_footer().into()),
                KeyGroup::Workspace => Some(l10n.desktop_keyboard_workspace_footer().into()),
                KeyGroup::Calendar => Some(l10n.desktop_keyboard_calendar_footer().into()),
                KeyGroup::ScheduledTasks => Some(l10n.desktop_keyboard_tasks_footer().into()),
                // And the way out of it, whose Tab is the shell's.
                KeyGroup::Terminal => {
                    let (next, _) = crate::views::terminal::console::leave_keys();
                    Some(
                        join_sentences(
                            &l10n.desktop_keyboard_terminal_footer(),
                            &l10n.desktop_terminal_leave_hint(&next),
                        )
                        .into(),
                    )
                }
                KeyGroup::HermesRooms => Some(l10n.desktop_keyboard_rooms_footer().into()),
                KeyGroup::HermesJobs => Some(l10n.desktop_keyboard_hermes_jobs_footer().into()),
                _ => None,
            });
            sections.push(
                conduit_components::views::settings::settings_section_noted(
                    title,
                    help.take(),
                    footer,
                    rows,
                    cx,
                )
                .into_any_element(),
            );
        }
        // The terminal's Option key: Meta, or the character it types.
        let meta = desktop.terminal_option_as_meta;
        let settings = self.settings.clone();
        let meta_switch = Switch::new(
            "terminal-option-as-meta",
            l10n.desktop_terminal_option_as_meta(),
            meta,
        )
        .on_click(Rc::new(move |_, _, cx| {
            settings.update(cx, |s, cx| {
                s.set_desktop(|d| d.terminal_option_as_meta = !meta, cx)
            });
        }));
        sections.push(
            settings_section(
                l10n.terminal(),
                Some(l10n.desktop_terminal_option_as_meta_footer().into()),
                vec![
                    settings_row(
                        Some(IconName::Terminal),
                        l10n.desktop_terminal_option_as_meta(),
                        None,
                        meta_switch,
                        cx,
                    )
                    .into_any_element(),
                ],
                cx,
            )
            .into_any_element(),
        );
        let s = self.settings.clone();
        sections.push(
            div()
                .flex()
                .justify_end()
                .child(
                    Button::new("reset-all-shortcuts", l10n.desktop_shortcut_reset_all())
                        .disabled(keymap.overrides.is_empty())
                        .on_click(Rc::new(move |_, _, cx| {
                            s.update(cx, |s, cx| s.reset_all_shortcuts(cx))
                        })),
                )
                .into_any_element(),
        );
        sections
    }

    /// A rebindable command's row: its chord in a recorder field, and a
    /// reset button once it differs from the default.
    fn rebindable_row(
        &self,
        action: ShortcutAction,
        keymap: &keymap::Keymap,
        is_recording: bool,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let mac = cfg!(target_os = "macos");
        let stroke = keymap.stroke(action);
        let overridden = keymap.overrides.contains_key(action.name());
        let label = shortcut_label(action, &l10n);
        let s = self.settings.clone();
        let mut trailing = div().flex().items_center().gap(px(6.));
        if overridden && !is_recording {
            let s = self.settings.clone();
            trailing = trailing.child(
                IconButton::new(
                    SharedString::from(format!("reset-{}", action.name())),
                    IconName::RotateCcw,
                    l10n.desktop_shortcut_reset_to_default(),
                )
                .size(24., 13.)
                .on_click(Rc::new(move |_, _, cx| {
                    s.update(cx, |s, cx| s.reset_shortcut(action, cx))
                })),
            );
        }
        trailing = trailing.child(
            ShortcutField::new(
                SharedString::from(format!("change-{}", action.name())),
                describe(&stroke, mac),
                l10n.desktop_shortcut_change_label(&label),
                l10n.desktop_shortcut_type_shortcut(),
            )
            .recording(is_recording)
            .on_click(Rc::new(move |_, _, cx| {
                s.update(cx, |s, cx| {
                    let next = if s.recording == Some(action) {
                        None
                    } else {
                        Some(action)
                    };
                    s.record_for(next, cx)
                })
            })),
        );
        settings_row(shortcut_icon(action), label, None, trailing, cx).into_any_element()
    }

    /// Quick Ask's chord: a recorder (off while Quick Ask is), and a reset
    /// once it differs from ⇧⌘Space. General and Keyboard both show it.
    fn quick_ask_shortcut(
        &self,
        prefs: &crate::prefs::DesktopPrefs,
        recording: bool,
        cx: &mut Context<Self>,
    ) -> gpui_kit::Div {
        let l10n = cx.l10n().clone();
        let mac = cfg!(target_os = "macos");
        let stroke = prefs.quick_ask_stroke();
        let mut control = div().flex().items_center().gap(px(6.));
        if prefs.quick_ask_shortcut != DEFAULT_QUICK_ASK_SHORTCUT && !recording {
            let settings = self.settings.clone();
            control = control.child(
                IconButton::new(
                    "reset-quick-ask",
                    IconName::RotateCcw,
                    l10n.desktop_shortcut_reset_to_default(),
                )
                .size(24., 13.)
                .on_click(Rc::new(move |_, _, cx| {
                    settings.update(cx, |s, cx| s.reset_quick_ask_shortcut(cx))
                })),
            );
        }
        let settings = self.settings.clone();
        control.child(
            ShortcutField::new(
                "change-quick-ask",
                describe(&stroke, mac),
                l10n.desktop_shortcut_change_label(&l10n.desktop_quick_ask_title()),
                l10n.desktop_shortcut_type_shortcut(),
            )
            .recording(recording)
            .disabled(!prefs.quick_ask)
            .on_click(Rc::new(move |_, _, cx| {
                settings.update(cx, |s, cx| {
                    let next = !s.recording_quick_ask;
                    s.record_quick_ask(next, cx)
                })
            })),
        )
    }

    fn about(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        // The version as System Settings' About shows it: "1.2.0 (345)", or
        // only the version where no build number was stamped in.
        let version = match crate::BUILD {
            Some(build) => format!("{} ({build})", crate::VERSION),
            None => crate::VERSION.to_string(),
        };
        // What only a developer or a bug report needs is in Data ›
        // Diagnostics, beside the report itself.
        if self.about_info.is_none() {
            self.fetch_about(window, cx);
        }
        let mut out = vec![
            about_header(
                &l10n.app_title(),
                &l10n.desktop_about_version_line(&version),
                window.scale_factor(),
                &t,
            )
            .into_any_element(),
        ];
        out.extend(self.about_sections(window, cx));
        out.push(self.updates_section(cx));
        out
    }

    fn fetch_about(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        // One fetch per window; a placeholder stops a second.
        self.about_info = Some(conduit_protocol::AboutInfo::default());
        let round = self.about_round;
        let call = self
            .connection
            .read(cx)
            .rpc()
            .call::<conduit_protocol::methods::SettingsAbout>(&conduit_protocol::NoParams);
        cx.spawn_in(
            window,
            async move |this, cx: &mut gpui_kit::AsyncWindowContext| {
                let result = call.await;
                let _ = this.update(cx, |s: &mut Self, cx| {
                    if s.about_round != round {
                        return;
                    }
                    match result {
                        Ok(info) => s.about_info = Some(info),
                        Err(e) => {
                            log::warn!("settings.about: {e}");
                            s.about_failed = true;
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// About's server rows, What's New and the links, and Support Conduit.
    fn about_sections(&self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let info = self.about_info.clone().unwrap_or_default();
        let mut out = vec![];
        if info.server {
            let value =
                |v: Option<String>| controls::value(v.unwrap_or_else(|| "\u{2014}".into()), cx);
            let mut rows = vec![
                settings_row(
                    Some(IconName::Server),
                    l10n.server_name_label(),
                    None,
                    value(info.server_name.clone().map(|n| privacy::host(&n, cx))),
                    cx,
                )
                .into_any_element(),
                settings_row(
                    Some(IconName::Info),
                    l10n.server_version_label(),
                    None,
                    value(info.server_version.clone()),
                    cx,
                )
                .into_any_element(),
            ];
            if info.latest_version.is_some() {
                rows.push(
                    settings_row(
                        Some(IconName::Info),
                        l10n.latest_version_label(),
                        None,
                        value(info.latest_version.clone()),
                        cx,
                    )
                    .into_any_element(),
                );
            }
            let unavailable = info.server_version.is_none() && info.server_name.is_none();
            out.push(
                settings_section(
                    l10n.server_information(),
                    unavailable.then(|| l10n.server_info_unavailable().into()),
                    rows,
                    cx,
                )
                .into_any_element(),
            );
        }
        fn link(
            id: &'static str,
            icon: IconName,
            title: String,
            subtitle: Option<String>,
            url: String,
            window: &mut Window,
            cx: &mut App,
        ) -> AnyElement {
            conduit_components::views::kit::nav_row(
                id,
                icon,
                title.into(),
                subtitle.map(SharedString::from),
                window,
                cx,
            )
            .on_click(move |_, _, cx| {
                if !url.is_empty() {
                    cx.open_url(&url);
                }
            })
            .into_any_element()
        }
        let whats_new = conduit_components::views::kit::nav_row(
            "about-whats-new",
            IconName::Megaphone,
            l10n.release_notes_title().into(),
            None,
            window,
            cx,
        )
        .on_click(|_, window, cx| crate::views::release_notes::show_latest(window, cx))
        .into_any_element();
        let repository = info.repository_url.clone();
        let licenses = conduit_components::views::kit::nav_row(
            "about-licenses",
            IconName::ScrollText,
            l10n.open_source_licenses().into(),
            None,
            window,
            cx,
        )
        .on_click(move |_, _, cx| open_licenses(&repository, cx))
        .into_any_element();
        let repo = link(
            "about-repository",
            IconName::Github,
            l10n.github_repository(),
            Some("github.com/cogwheel0/conduit".into()),
            info.repository_url.clone(),
            window,
            cx,
        );
        let coffee = link(
            "about-coffee",
            IconName::Coffee,
            l10n.buy_me_a_coffee_title(),
            Some(l10n.buy_me_a_coffee_subtitle()),
            info.buy_me_a_coffee_url.clone(),
            window,
            cx,
        );
        let sponsors = link(
            "about-sponsors",
            IconName::Heart,
            l10n.github_sponsors_title(),
            Some(l10n.github_sponsors_subtitle()),
            info.github_sponsors_url.clone(),
            window,
            cx,
        );
        out.push(
            settings_section(
                SharedString::default(),
                None,
                vec![whats_new, repo, licenses],
                cx,
            )
            .into_any_element(),
        );
        out.push(
            settings_section(
                l10n.support_conduit(),
                Some(l10n.support_conduit_subtitle().into()),
                vec![coffee, sponsors],
                cx,
            )
            .into_any_element(),
        );
        out
    }

    /// About › Updates: the updater's check and "check automatically"
    /// (release builds only). Releases are stable only, so there is no
    /// channel to pick. A newer release the Linux notice found, which the
    /// user installs themselves, turns the check into its download.
    fn updates_section(&self, cx: &mut Context<Self>) -> AnyElement {
        let l10n = cx.l10n().clone();
        let available = crate::updates::available(cx);
        let status = crate::updates::status(cx);
        let (subtitle, download) = software_update(available, status.as_ref(), &l10n);
        let mut rows = vec![];
        // The row names the subject, the button keeps the verb.
        let check = match download {
            Some(page) => Button::new("download-update", l10n.download())
                .on_click(Rc::new(move |_, _, cx| cx.open_url(&page))),
            None => Button::new("check-for-updates", l10n.desktop_check_now())
                .disabled(!crate::updates::can_check(cx))
                .on_click(Rc::new(|_, _, cx| crate::updates::check_for_updates(cx))),
        };
        rows.push(
            settings_row(
                Some(IconName::Download),
                l10n.desktop_software_update(),
                subtitle.map(Into::into),
                check,
                cx,
            )
            .into_any_element(),
        );
        if let Some(on) = crate::updates::automatic_checks(cx) {
            // The updater keeps this one; redraw to show what it now says.
            let view = cx.entity().downgrade();
            let auto = Switch::new(
                "automatic-update-checks",
                l10n.desktop_automatic_update_checks(),
                on,
            )
            .on_click(Rc::new(move |_, _, cx| {
                crate::updates::set_automatic_checks(!on, cx);
                view.update(cx, |_, cx| cx.notify()).ok();
            }));
            rows.push(
                settings_row(
                    Some(IconName::RefreshCw),
                    l10n.desktop_automatic_update_checks(),
                    None,
                    auto,
                    cx,
                )
                .into_any_element(),
            );
        }
        settings_section(l10n.desktop_updates_section(), None, rows, cx).into_any_element()
    }

    fn accounts(&self, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let add = Rc::new(
            move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| v.open_add_sheet(window, cx));
            },
        );
        let more = {
            let stores = self.stores.clone();
            Rc::new(move |id: &str, window: &mut Window, cx: &mut App| {
                // Its server has a sheet of its own.
                let Some((name, server)) = stores.accounts.read(cx).named(id) else {
                    return;
                };
                let l10n = cx.l10n().clone();
                let name = privacy::name(&name, cx);
                let menu = NativeMenu::new()
                    .menu(
                        l10n.desktop_server_settings_ellipsis(),
                        Box::new(SettingsChoice {
                            menu: SERVER_SETTINGS_MENU.into(),
                            value: server,
                        }),
                    )
                    .separator();
                menu.menu(
                    l10n.desktop_sign_out_of(&name),
                    Box::new(RemoveAccount {
                        account_id: id.to_string(),
                    }),
                )
                .show(window.mouse_position(), window, cx);
            })
        };
        let mut sections = accounts_sections(&self.stores, add, more, cx).into_iter();
        let list = sections.next().unwrap_or_else(|| div().into_any_element());
        let footer = self
            .stores
            .accounts
            .read(cx)
            .notice
            .as_ref()
            // Only failures stay here; the rest were toasts.
            .filter(|n| matches!(n, crate::stores::accounts::AccountNotice::Failed { .. }))
            .and_then(|n| crate::views::words::account_notice(&privacy::notice(n, cx), &l10n))
            .map(|(_, text)| SharedString::from(text));
        // The page is titled Accounts: the list needs no second heading.
        let mut out = vec![
            settings_section(SharedString::default(), footer, vec![list], cx).into_any_element(),
        ];
        out.extend(sections);
        // The servers are on Connections now (the redesign lists every
        // connection there); signing out stays here, once.
        out.extend(self.sign_out_section(cx));
        out
    }

    /// Settings › Connections: every connection at a glance, each row
    /// opening its own page or sheet. Open WebUI's servers carry their
    /// state (the only colour here: green connected, red failed); Direct
    /// and Hermes open their pages, where their connections are managed.
    fn connections(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        use conduit_components::views::primitives::{
            CardRow, ConnectionRow, Status, Trailing, group_card,
        };
        let l10n = cx.l10n().clone();
        let visible = Tab::visible(&self.stores, cx);
        let store = self.stores.accounts.read(cx);
        let busy = crate::views::accounts::signing_in_id(store.busy.as_ref()).map(str::to_string);
        let adding = store.adding();
        let health = self.stores.app_settings.read(cx).health.clone();
        // One row per server, in the order its first account is listed.
        let mut servers: Vec<server_lines::ServerLine> = vec![];
        for a in store.accounts() {
            let email = a
                .user
                .as_ref()
                .and_then(|u| u.email.clone())
                .unwrap_or_default();
            let row = match servers.iter_mut().find(|s| s.id == a.server_id) {
                Some(row) => row,
                None => {
                    servers.push(server_lines::ServerLine {
                        id: a.server_id.clone(),
                        opens: a.server_id.clone(),
                        name: a.connection.name.clone(),
                        url: a.connection.url.clone(),
                        email: email.clone(),
                        ..Default::default()
                    });
                    servers.last_mut().expect("just pushed")
                }
            };
            if a.is_active {
                row.url = a.connection.url.clone();
                row.email = email;
                row.active = true;
                row.active_session = a.has_session;
            }
            row.any_session |= a.has_session;
            row.busy |= crate::views::accounts::signing_in(
                &a.id,
                a.is_active,
                a.has_session,
                busy.as_deref(),
                adding,
            );
        }
        let connected = health.as_ref().filter(|h| h.available).map(|h| h.connected);
        let mut owui: Vec<AnyElement> = servers
            .into_iter()
            .map(|line| self.server_row(line, "OI", connected, cx))
            .collect();
        let has_health = visible.contains(&Tab::Connection);
        let has_personal = visible.contains(&Tab::PersonalConnections);
        let add_view = cx.entity().downgrade();
        owui.push(
            CardRow::new(
                "connections-add-account",
                l10n.desktop_add_account_ellipsis(),
            )
            .icon(IconName::Plus)
            .last(!has_health && !has_personal)
            .on_click(Rc::new(move |_, window, cx| {
                let _ = add_view.update(cx, |v, cx| v.open_add_sheet(window, cx));
            }))
            .into_any_element(),
        );
        let go =
            |tab: Tab, cx: &mut Context<Self>| -> conduit_components::views::kit::ClickHandler {
                let view = cx.entity().downgrade();
                Rc::new(move |ev, _, cx| {
                    let keyboard = ev.is_keyboard();
                    let _ = view.update(cx, |v, cx| v.open_from_row(tab, keyboard, cx));
                })
            };
        if has_health {
            let health_row = CardRow::new("connections-health", l10n.connection_health())
                .icon(IconName::Wifi)
                .last(!has_personal)
                .trailing(match connected {
                    Some(true) => {
                        Trailing::Status(Status::Connected, l10n.socket_connected().into())
                    }
                    Some(false) => {
                        Trailing::Status(Status::Failed, l10n.socket_disconnected().into())
                    }
                    None => Trailing::Chevron,
                })
                .on_click(go(Tab::Connection, cx));
            owui.push(health_row.into_any_element());
        }
        if has_personal {
            owui.push(
                CardRow::new("connections-personal", l10n.personal_connections_title())
                    .icon(IconName::Network)
                    .last(true)
                    .trailing(Trailing::Chevron)
                    .on_click(go(Tab::PersonalConnections, cx))
                    .into_any_element(),
            );
        }
        let libre_chat: Vec<AnyElement> =
            server_lines::libre_chat(self.stores.accounts.read(cx), busy.as_deref())
                .into_iter()
                .map(|line| self.server_row(line, "LC", None, cx))
                .collect();
        // Direct: each saved connection, opening its editor, then Add
        // Connection…, then the page with the rest (MCP servers, web
        // search, history). The app knows no live state for these, so they
        // carry none.
        let pane = self.direct_pane(window, cx);
        let saved = pane
            .read(cx)
            .list
            .as_ref()
            .map(|l| l.connections.clone())
            .unwrap_or_default();
        let mut direct: Vec<AnyElement> = saved
            .into_iter()
            .map(|c| {
                let meta = format!(
                    "{} \u{b7} {}",
                    l10n.accounts_kind_direct(),
                    privacy::host(&forms::host_of(&c.base_url), cx)
                );
                let pane = pane.clone();
                let open_web_ui = c.open_web_ui;
                ConnectionRow::new(
                    SharedString::from(format!("connection-direct-{}", c.id)),
                    "D",
                    privacy::name(&c.name, cx),
                )
                .meta(meta)
                .on_click(Rc::new(move |_, window, cx| {
                    let summary = c.clone();
                    pane.update(cx, |p, cx| {
                        p.open_editor(Some(summary), open_web_ui, window, cx)
                    });
                }))
                .into_any_element()
            })
            .collect();
        // A list that couldn't be read says so, with Retry, rather than
        // looking like none saved -- or, beside one read before, like that
        // one is current.
        if pane.read(cx).list_failed {
            let retry_pane = pane.clone();
            direct.push(
                div()
                    .debug_selector(|| "connections-direct-failed".into())
                    .child(
                        // A message, not a setting: no glyph.
                        CardRow::new("connections-direct-failed", l10n.desktop_action_failed())
                            .trailing(Trailing::Control(
                                Button::new("connections-direct-retry", l10n.retry())
                                    .on_click(Rc::new(move |_, _, cx| {
                                        retry_pane.update(cx, |p, cx| p.refresh_quietly(cx))
                                    }))
                                    .into_any_element(),
                            )),
                    )
                    .into_any_element(),
            );
        }
        let add_pane = pane.clone();
        direct.push(
            CardRow::new(
                "connections-add-direct",
                l10n.desktop_add_connection_ellipsis(),
            )
            .icon(IconName::Plus)
            .on_click(Rc::new(move |_, window, cx| {
                add_pane.update(cx, |p, cx| p.open_editor(None, false, window, cx));
            }))
            .into_any_element(),
        );
        direct.push(
            CardRow::new("connections-direct", l10n.desktop_settings_direct_tab())
                .icon(IconName::Zap)
                .trailing(Trailing::Chevron)
                .last(true)
                .on_click(go(Tab::Direct, cx))
                .into_any_element(),
        );
        // Hermes: each saved connection, the one in use marked in words as
        // the Hermes page does (the store knows which is in use, not whether
        // it answers), opening its editor; then Add Connection…, then the
        // Hermes page.
        let hermes_list = self
            .stores
            .hermes_admin
            .read(cx)
            .connections
            .as_ref()
            .map(|c| c.connections.clone())
            .unwrap_or_default();
        let mut hermes: Vec<AnyElement> = hermes_list
            .into_iter()
            .map(|c| {
                let mut row = ConnectionRow::new(
                    SharedString::from(format!("connection-hermes-{}", c.id)),
                    "H",
                    privacy::name(&c.name, cx),
                )
                .meta(hermes::connection_summary_shown(&c, &l10n, cx));
                if self.stores.hermes_admin.read(cx).is_marked(&c.id) {
                    row = row.note(l10n.hermes_active_connection());
                }
                let stores = self.stores.clone();
                let id = c.id.clone();
                row.on_click(Rc::new(move |_, window, cx| {
                    crate::views::hermes_connection::open(&stores, Some(id.clone()), window, cx)
                }))
                .into_any_element()
            })
            .collect();
        // As Direct's: a read that failed is not an empty list.
        if self.stores.hermes_admin.read(cx).connections_failed() {
            let retry = self.stores.hermes_admin.clone();
            hermes.push(
                div()
                    .debug_selector(|| "connections-hermes-failed".into())
                    .child(
                        CardRow::new("connections-hermes-failed", l10n.desktop_action_failed())
                            .trailing(Trailing::Control(
                                Button::new("connections-hermes-retry", l10n.retry())
                                    .on_click(Rc::new(move |_, _, cx| {
                                        retry.update(cx, |a, cx| a.refresh_connections(cx))
                                    }))
                                    .into_any_element(),
                            )),
                    )
                    .into_any_element(),
            );
        }
        let add_stores = self.stores.clone();
        // As the Hermes page's button: not once no more can be saved.
        let can_add = hermes_add_offered(self.stores.hermes_admin.read(cx).connections.as_ref());
        hermes.push(
            CardRow::new(
                "connections-add-hermes",
                l10n.desktop_add_connection_ellipsis(),
            )
            .icon(IconName::Plus)
            .when(!can_add, |row| {
                row.demo(conduit_components::views::primitives::Demo::Disabled)
            })
            .on_click(Rc::new(move |_, window, cx| {
                crate::views::hermes_connection::open(&add_stores, None, window, cx)
            }))
            .into_any_element(),
        );
        hermes.push(
            CardRow::new("connections-hermes", l10n.desktop_hermes_agent())
                .icon(IconName::Bot)
                .trailing(Trailing::Chevron)
                .last(true)
                .on_click(go(Tab::Hermes, cx))
                .into_any_element(),
        );
        [
            (l10n.backend_chooser_open_web_ui_title(), owui),
            (l10n.libre_chat_title(), libre_chat),
            (l10n.desktop_settings_direct_tab(), direct),
            (l10n.desktop_hermes_agent(), hermes),
        ]
        .into_iter()
        // LibreChat's has no way to add one of its own: none, no group.
        .filter(|(_, rows)| !rows.is_empty())
        .map(|(title, rows)| {
            let card = group_card(rows, cx).into_any_element();
            settings_section(title, None, vec![card], cx).into_any_element()
        })
        .collect()
    }

    /// Accounts › Sign Out, as the phone's Settings ends: what [`sign_outs`]
    /// says.
    fn sign_out_section(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l10n = cx.l10n().clone();
        use conduit_components::views::primitives::{CardRow, group_card};
        if self.stores.session.read(cx).backend(cx) == Some(crate::stores::session::Backend::Demo) {
            let stores = self.stores.clone();
            let row = CardRow::new("sign-out-demo", l10n.desktop_sign_out())
                .icon(IconName::LogOut)
                .destructive()
                .last(true)
                .on_click(Rc::new(move |_, _, cx| {
                    crate::views::accounts::leave_demo(&stores, cx)
                }))
                .into_any_element();
            let card = group_card(vec![row], cx).into_any_element();
            let section = settings_section(SharedString::default(), None, vec![card], cx);
            return Some(section.into_any_element());
        }
        let (several, in_charge) = sign_outs(self.stores.accounts.read(cx));
        if !several && in_charge.is_none() {
            return None;
        }
        // Red rows at the end of their card, each asking with its native
        // sheet (INSPIRATION.md: destructive actions as plain red rows).
        let mut rows = vec![];
        if several {
            let view = cx.entity().downgrade();
            rows.push(
                CardRow::new("sign-out-all", l10n.desktop_sign_out_all_ellipsis())
                    .icon(IconName::LogOut)
                    .destructive()
                    .last(in_charge.is_none())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.sign_out_all(window, cx));
                    }))
                    .into_any_element(),
            );
        }
        let one = in_charge.is_some();
        if let Some((id, name)) = in_charge {
            let label = if several {
                l10n.desktop_sign_out_of(&privacy::name(&name, cx))
            } else {
                l10n.desktop_sign_out_ellipsis()
            };
            rows.push(
                CardRow::new("sign-out-active", label)
                    .icon(IconName::LogOut)
                    .destructive()
                    .last(true)
                    .on_click(Rc::new(move |_, window, cx| {
                        let account_id = id.clone();
                        window.dispatch_action(Box::new(RemoveAccount { account_id }), cx);
                    }))
                    .into_any_element(),
            );
        }
        Some(
            settings_section(
                SharedString::default(),
                Some(
                    if !one {
                        sign_out_all_message(&l10n)
                    } else if several {
                        l10n.accounts_sign_out_confirm_message_here()
                    } else {
                        crate::l10n::mac_or_pc(
                            l10n.desktop_sign_out_last_footer(),
                            l10n.desktop_sign_out_last_footer_pc(),
                        )
                    }
                    .into(),
                ),
                vec![group_card(rows, cx).into_any_element()],
                cx,
            )
            .into_any_element(),
        )
    }

    /// Sign Out of All Accounts…: asks, then signs out of each (asking
    /// again when an answer is still being written).
    pub fn sign_out_all(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(leave) = self.stores.accounts.update(cx, |a, _| a.ask_once()) else {
            return;
        };
        let rpc = self.connection.read(cx).rpc();
        let found = kept_only_here(&rpc, None);
        let accounts = self.stores.accounts.clone();
        cx.spawn_in(
            window,
            async move |_, cx: &mut gpui_kit::AsyncWindowContext| {
                let _leave = leave;
                let found = found.await;
                let ask = cx.update(|window, cx| {
                    let l10n = cx.l10n().clone();
                    let spec = SheetSpec::new(
                        l10n.desktop_sign_out_all_title(),
                        sign_out_message(&found, sign_out_all_message(&l10n), &l10n),
                        l10n.accounts_sign_out_all(),
                        l10n.cancel(),
                    )
                    .destructive();
                    present_sheet(window, spec, cx)
                });
                let Ok(ask) = ask else { return };
                if !ask.await || !super::workspace::discards(cx.window_handle(), None, cx).await {
                    return;
                }
                let mut force = false;
                loop {
                    let result = rpc
                        .call::<conduit_protocol::methods::ProfileSignOutAll>(
                            &conduit_protocol::SignOutAll { force },
                        )
                        .await;
                    match result {
                        Ok(r)
                            if r.outcome
                                == conduit_protocol::AccountChangeOutcome::BlockedByActiveReply
                                && !force =>
                        {
                            let again = cx.update(|window, cx| {
                                let l10n = cx.l10n().clone();
                                let removes = sign_out_all_message(&l10n);
                                let spec = leaving_all_sheet(r.leaving.as_ref(), removes, &l10n);
                                present_sheet(window, spec, cx)
                            });
                            let Ok(task) = again else { return };
                            if !task.await {
                                return;
                            }
                            force = true;
                        }
                        Ok(r) => {
                            let left = r.accounts;
                            let _ = cx.update(|_, cx| {
                                accounts.update(cx, |a, cx| a.signed_out_of_all(left, cx))
                            });
                            break;
                        }
                        Err(e) => {
                            log::warn!("profile.signOutAll: {e}");
                            break;
                        }
                    }
                }
                let _ = cx.update(|_, cx| accounts.update(cx, |a, cx| a.refresh(cx)));
            },
        )
        .detach();
    }

    fn direct(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        // The pane draws its own groups at the page's inset, as every
        // other page's groups are, not inside another card.
        vec![self.direct_pane(window, cx).into_any_element()]
    }

    /// Settings › Direct Connections, made once.
    pub fn direct_pane(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<DirectPane> {
        if let Some(pane) = &self.direct {
            return pane.clone();
        }
        let stores = self.stores.clone();
        let pane = cx.new(|cx| DirectPane::new(stores, window, cx));
        // Connections lists its connections: drawn again as they come.
        self._subscriptions
            .push(cx.observe(&pane, |_, _, cx| cx.notify()));
        self.direct = Some(pane.clone());
        pane
    }

    /// Settings › Hermes ([`hermes`]): the switch, the connections, and
    /// the connection in use's status, schedules, catalog and MCP servers.
    fn hermes(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let stores = self.stores.clone();
        let fields = self
            .hermes_agent
            .get_or_insert_with(|| cx.new(|cx| hermes_agent::AgentFields::new(stores, window, cx)))
            .clone();
        hermes::sections(&self.stores, &fields, window, cx)
    }

    fn desktop(&self, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let store = self.settings.read(cx);
        let prefs = store.prefs.desktop.clone();
        let recording = store.recording_quick_ask;
        let message = store.quick_ask_message.clone();
        let shell = cx
            .try_global::<Desktop>()
            .map(|d| d.shell.read(cx))
            .map(|s| {
                let switched = (s.login_shown_on(), s.login_waits());
                (s.hotkey, s.login, s.login_error.clone(), switched)
            })
            .unwrap_or_default();
        let (hotkey, login, login_error, (login_on, login_waits)) = shell;
        let settings = self.settings.clone();
        let toggle = |id: &'static str,
                      label: String,
                      on: bool,
                      edit: fn(&mut crate::prefs::DesktopPrefs, bool)| {
            let settings = settings.clone();
            Switch::new(id, label, on).on_click(Rc::new(move |_, _, cx| {
                settings.update(cx, |s, cx| s.set_desktop(|d| edit(d, !on), cx));
            }))
        };

        // Menu bar and open at login.
        let close = toggle(
            "close-to-menu-bar",
            l10n.desktop_close_to_menu_bar(),
            prefs.close_to_menu_bar,
            |d, on| d.close_to_menu_bar = on,
        )
        .description(l10n.desktop_close_to_menu_bar_description());
        // macOS can't register this copy (it isn't in Applications), or the
        // last change failed: the switch can't work, so it says why
        // instead of flipping back.
        let login_unavailable = login == LoginState::NotFound || login_error.is_some();
        let login_switch = Switch::new("launch-at-login", l10n.desktop_launch_at_login(), login_on)
            .disabled(login_unavailable || login_waits)
            .on_click(Rc::new(move |_, _, cx| {
                crate::desktop::set_launch_at_login(!login_on, cx)
            }));
        let login_hint: SharedString = match (login, &login_error) {
            // A fixed sentence; the reason went to the log when it failed.
            (_, Some(_)) => l10n.desktop_login_item_failed().into(),
            (LoginState::NeedsApproval, _) => l10n.desktop_login_item_needs_approval().into(),
            (LoginState::NotFound, _) => l10n.desktop_login_item_not_found().into(),
            _ => l10n.desktop_launch_at_login_hint().into(),
        };
        let login_switch = login_switch.description(login_hint.clone());
        let login_control = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .when(login == LoginState::NeedsApproval, |d| {
                d.child(
                    Button::new("login-items-settings", l10n.desktop_open_system_settings())
                        .ghost()
                        .on_click(Rc::new(|_, _, _| {
                            crate::desktop::open_login_items_settings()
                        })),
                )
            })
            .child(login_switch);

        // Quick Ask.
        let quick = toggle(
            "quick-ask",
            l10n.desktop_quick_ask_enabled(),
            prefs.quick_ask,
            |d, on| d.quick_ask = on,
        );
        let shortcut_control = self.quick_ask_shortcut(&prefs, recording, cx);
        let shortcut_note: Option<SharedString> = match (&message, hotkey) {
            (Some(m), _) => Some(record_message(m, &l10n).into()),
            (None, HotkeyState::Taken) if prefs.quick_ask => {
                Some(l10n.desktop_quick_ask_shortcut_taken().into())
            }
            (None, HotkeyState::Invalid) if prefs.quick_ask => {
                Some(l10n.desktop_quick_ask_shortcut_unsupported().into())
            }
            (None, HotkeyState::Unavailable) if prefs.quick_ask => {
                Some(l10n.desktop_quick_ask_shortcut_unavailable().into())
            }
            _ => None,
        };

        vec![
            settings_section(
                l10n.desktop_menu_bar_section(),
                None,
                // Windows and Linux have no menu-bar item to close to.
                cfg!(target_os = "macos")
                    .then(|| {
                        settings_row(
                            Some(IconName::AppWindow),
                            l10n.desktop_close_to_menu_bar(),
                            Some(l10n.desktop_close_to_menu_bar_description().into()),
                            close,
                            cx,
                        )
                        .into_any_element()
                    })
                    .into_iter()
                    .chain([if login_unavailable {
                        settings_warning_row(
                            Some(IconName::Monitor),
                            l10n.desktop_launch_at_login(),
                            login_hint,
                            login_control,
                            cx,
                        )
                        .into_any_element()
                    } else {
                        settings_row(
                            Some(IconName::Monitor),
                            l10n.desktop_launch_at_login(),
                            Some(login_hint),
                            login_control,
                            cx,
                        )
                        .into_any_element()
                    }])
                    .collect(),
                cx,
            )
            .into_any_element(),
            settings_section(
                l10n.desktop_quick_ask_title(),
                shortcut_note,
                vec![
                    settings_row(
                        Some(IconName::Zap),
                        l10n.desktop_quick_ask_enabled(),
                        None,
                        quick,
                        cx,
                    )
                    .into_any_element(),
                    settings_row(
                        Some(IconName::Keyboard),
                        l10n.desktop_quick_ask_shortcut(),
                        None,
                        shortcut_control,
                        cx,
                    )
                    .into_any_element(),
                ],
                cx,
            )
            .into_any_element(),
        ]
    }

    /// Data: what the app keeps on this Mac (clear it) and the report a bug
    /// needs (export it). Signing out lives in Accounts, once.
    fn data(&self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let conn = self.connection.read(cx);
        let handshake = conn.handshake.clone();
        let paths = conn.paths().clone();
        let value = |v: String| {
            div()
                .max_w(px(360.))
                .truncate()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(v)
        };
        let path = |p: &std::path::Path| {
            let full = home_relative(p);
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(middle_truncate(&full, 44))
        };
        let can_clear = conn.can_clear();
        let connected = conn.is_connected();
        let exporting = conn.diagnostics == crate::stores::connection::Diagnostics::Exporting;
        let state = diagnostics_state(&conn.diagnostics, cx);
        let export = {
            let connection = self.connection.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                    connection.update(cx, |c, cx| c.export_diagnostics(cx))
                },
            )
        };
        let clear = {
            let connection = self.connection.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                    let l10n = cx.l10n().clone();
                    let spec = SheetSpec::new(
                        l10n.desktop_clear_local_data_confirm_title(),
                        clear_local_data_body(&l10n),
                        l10n.desktop_clear_local_data_confirm(),
                        l10n.cancel(),
                    )
                    .destructive();
                    let ask = present_sheet(window, spec, cx);
                    let connection = connection.clone();
                    cx.spawn(async move |cx| {
                        if ask.await {
                            connection.update(cx, |c, cx| c.clear_local_data(cx));
                        }
                    })
                    .detach();
                },
            )
        };
        // The account's chat data (Advanced): a deep page of its own.
        let controls = Tab::visible(&self.stores, cx)
            .contains(&Tab::DataControls)
            .then(|| {
                let view = cx.entity().downgrade();
                conduit_components::views::kit::nav_row(
                    "data-controls-row",
                    IconName::DatabaseBackup,
                    l10n.chat_data_controls_title().into(),
                    None,
                    window,
                    cx,
                )
                .on_click(move |_, _, cx| {
                    let _ = view.update(cx, |v, cx| v.show_tab(Tab::DataControls, cx));
                })
                .into_any_element()
            });
        // Each row names its subject, its button the verb.
        vec![
            settings_section(
                SharedString::default(),
                None,
                controls
                    .into_iter()
                    .chain([settings_row(
                        Some(IconName::Database),
                        l10n.desktop_local_data(),
                        Some(clear_local_data_hint(&l10n).into()),
                        Button::new("clear-local-data", l10n.desktop_clear_ellipsis())
                            .danger()
                            .disabled(!can_clear)
                            .on_click(clear),
                        cx,
                    )
                    .into_any_element()])
                    .collect(),
                cx,
            )
            .into_any_element(),
            // Everything a bug report needs in one group: the report, and
            // the versions and folders it describes.
            settings_section(
                l10n.desktop_diagnostics(),
                None,
                vec![
                    // The row names what is made; the button, what it does.
                    settings_row(
                        Some(IconName::FileText),
                        l10n.desktop_diagnostic_report(),
                        Some(state.unwrap_or_else(|| export_diagnostics_hint(&l10n).into())),
                        Button::new("export-diagnostics", l10n.desktop_export_ellipsis())
                            .icon(IconName::Download)
                            .disabled(!connected || exporting)
                            .on_click(export),
                        cx,
                    )
                    .into_any_element(),
                    // "Background Service Version  1.4.2 (wire-0123456789ab)": the
                    // protocol in parentheses, as About This Mac shows a build.
                    settings_row(
                        Some(IconName::Layers),
                        l10n.desktop_about_daemon(),
                        None,
                        value(helper_version(
                            handshake.as_ref().map(|h| h.daemon_version.as_str()),
                            conduit_protocol::PROTOCOL_VERSION,
                        )),
                        cx,
                    )
                    .into_any_element(),
                    settings_row(
                        Some(IconName::Folder),
                        l10n.desktop_about_user_data(),
                        None,
                        path(&paths.user_data),
                        cx,
                    )
                    .into_any_element(),
                    settings_row(
                        Some(IconName::ScrollText),
                        l10n.desktop_about_logs(),
                        None,
                        path(&paths.logs),
                        cx,
                    )
                    .into_any_element(),
                ],
                cx,
            )
            .into_any_element(),
        ]
    }
}

/// Opens the open-source notices: the copy this install carries (the Mac's
/// bundle, the Windows install folder, the Linux package's), in the system's
/// plain-text app ([`crate::shell::notices`]); or, for a build that has none
/// (a dev build), the repository's page on how they are made.
fn open_licenses(repository: &str, cx: &mut App) {
    let installed = std::env::current_exe()
        .ok()
        .and_then(|exe| conduit_daemon::paths::packaged_notices(&exe));
    match installed {
        Some(notices) => crate::shell::notices::open(notices, cx),
        None if !repository.is_empty() => {
            cx.open_url(&format!(
                "{repository}/blob/main/desktop/packaging/notices/README.md"
            ));
        }
        None => {}
    }
}

/// The copyright line of the About header: the first sentence of the
/// bundle's `NSHumanReadableCopyright` (packaging/macos/Info.plist), which
/// the standard About panel shows. Legal text, so not translated.
pub const COPYRIGHT: &str = "Copyright © 2026 Tunap Paul.";

/// The app's icon for the About header, at 1x and 2x (64 pt drawn).
const APP_ICON_1X: &[u8] = include_bytes!("../../assets/about/app-icon-128.png");
const APP_ICON_2X: &[u8] = include_bytes!("../../assets/about/app-icon-256.png");

/// The size the About header draws the icon at.
pub const ABOUT_ICON: f32 = 64.;

/// About's header, as a Mac app's About window: the icon, the name, the
/// version and the copyright, centred over the pane's groups.
fn about_header(
    name: &str,
    version: &str,
    scale: f32,
    t: &conduit_components::theme::ConduitTheme,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    use std::sync::{Arc, OnceLock};
    static ICONS: OnceLock<[Arc<gpui_kit::Image>; 2]> = OnceLock::new();
    let icons = ICONS.get_or_init(|| {
        [APP_ICON_1X, APP_ICON_2X].map(|b| {
            Arc::new(gpui_kit::Image::from_bytes(
                gpui_kit::ImageFormat::Png,
                b.to_vec(),
            ))
        })
    });
    // The smaller copy on a 1x display, so it is drawn near its own size.
    let icon = icons[usize::from(scale > 1.5)].clone();
    let r = t.roles;
    let m = t.metrics;
    div()
        .id("about-header")
        .w_full()
        .pt(px(8.))
        .pb(px(4.))
        .flex()
        .flex_col()
        .items_center()
        .gap(px(4.))
        .child(
            gpui_kit::img(gpui_kit::ImageSource::Image(icon))
                .size(px(ABOUT_ICON))
                .mb(px(6.)),
        )
        .child(
            div()
                .id("about-name")
                .role(Role::Heading)
                .text_size(px(m.control + 7.))
                .font_weight(gpui_kit::FontWeight::BOLD)
                .text_color(r.text)
                .child(SharedString::from(name.to_string())),
        )
        .child(
            div()
                .text_size(px(m.control))
                .text_color(r.text_subtle)
                .child(SharedString::from(version.to_string())),
        )
        .child(
            div()
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(SharedString::from(COPYRIGHT)),
        )
}

fn record_message(m: &RecordMessage, l10n: &L10n) -> String {
    let mac = cfg!(target_os = "macos");
    match m {
        RecordMessage::NeedsModifier => l10n.desktop_shortcut_needs_modifier(),
        RecordMessage::Conflict { stroke, other } => {
            l10n.desktop_shortcut_conflict(&describe(stroke, mac), &shortcut_label(*other, l10n))
        }
        RecordMessage::ConflictQuickAsk { stroke } => {
            l10n.desktop_shortcut_conflict(&describe(stroke, mac), &l10n.desktop_quick_ask_title())
        }
        RecordMessage::ConflictFixed { stroke, command } => {
            l10n.desktop_shortcut_conflict(&describe(stroke, mac), &fixed_label(*command, l10n))
        }
    }
}

/// The helper's version with the protocol it speaks as its build:
/// "1.4.2 (wire-0123456789ab)", or "— (wire-0123456789ab)" before the helper
/// has answered.
pub fn helper_version(daemon: Option<&str>, protocol: &str) -> String {
    let daemon = daemon
        .filter(|v| !v.trim().is_empty())
        .unwrap_or("\u{2014}");
    format!("{daemon} ({protocol})")
}

/// `text` cut in the middle to at most `max` characters, keeping the start
/// and more of the end (a path's last folders say most).
pub fn middle_truncate(text: &str, max: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= max || max < 5 {
        return text.to_string();
    }
    let head = (max - 1) * 2 / 5;
    let tail = max - 1 - head;
    let mut out: String = chars[..head].iter().collect();
    out.push('\u{2026}');
    out.extend(&chars[chars.len() - tail..]);
    out
}

fn home_relative(path: &std::path::Path) -> String {
    let home = std::env::var("HOME").unwrap_or_default();
    let p = path.to_string_lossy().to_string();
    match p.strip_prefix(&home) {
        Some(rest) if !home.is_empty() => format!("~{rest}"),
        _ => p,
    }
}

impl Focusable for SettingsView {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for SettingsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        crate::views::forms::follow_placeholder(&self.search, l10n.desktop_search(), window, cx);
        let t = cx.conduit().clone();
        #[cfg(target_os = "macos")]
        self.material.sync(
            window,
            (t.prefs.sidebar == SidebarStyle::Material).then_some(f64::from(SETTINGS_SIDEBAR)),
        );
        // With nothing focused, Tab moves nowhere and actions reach the root
        // only: keep focus somewhere, as the main window does.
        if window.focused(cx).is_none() {
            window.focus(&self.focus, cx);
        }
        let visible = Tab::visible(&self.stores, cx);
        // A pane that went away (signed out, Advanced turned off) gives the
        // window back to General.
        if !visible.contains(&self.tab) {
            self.go_to(Tab::FIRST);
        }
        let query = self.search.read(cx).value().to_string();
        let searching = !query.trim().is_empty();
        let listed = listed_tabs(&visible, &query, &l10n);
        // The category the page belongs to shows selected; while searching,
        // the hit that is the page itself.
        let selected = if searching {
            self.tab
        } else {
            self.tab.category()
        };
        let tabs: Vec<SettingsTab> = listed
            .iter()
            .enumerate()
            .map(|(i, tab)| SettingsTab {
                id: tab.id().into(),
                label: tab.label(&l10n).into(),
                icon: tab.icon(),
                group_start: !searching && i > 0 && listed[i - 1].group() != tab.group(),
            })
            .collect();
        let view = cx.entity().downgrade();
        // The account item leads the categories, as System Settings'
        // account: it opens the account's Profile (the phone's account
        // card), or Accounts when no Open WebUI account is signed in.
        let account = crate::views::sidebar::footer_account(&self.stores, cx);
        let subtitle = if account.email.is_empty() {
            account.server.clone()
        } else {
            account.email.clone()
        };
        let account_page = account_item_page(account.backend, visible.contains(&Tab::Profile));
        let card_view = cx.entity().downgrade();
        let card = conduit_components::views::settings::settings_account_item(
            &account.initials(),
            account.name.clone(),
            subtitle,
            // Selected only while it shows its own page: when it opens
            // Accounts, that category shows the selection instead.
            account_page == Tab::Profile && self.tab == Tab::Profile,
            &t,
        )
        .keyboard_control(
            conduit_components::views::focus::Ring::Inset(0.),
            window,
            cx,
        )
        .on_click(move |_, _, cx| {
            let _ = card_view.update(cx, |v, cx| v.show_tab(account_page, cx));
        });
        // The search field (R3's pill), and its ⓧ while it holds text.
        let search_focused =
            gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window);
        let clear: Option<conduit_components::views::kit::ClickHandler> = searching.then(|| {
            let view = cx.entity().downgrade();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                    let _ = view.update(cx, |v, cx| v.clear_search(window, cx));
                },
            ) as conduit_components::views::kit::ClickHandler
        });
        let field =
            conduit_components::views::kit::bare_input(&self.search, l10n.desktop_search(), 13.)
                .accessibility_id("settings-search-field");
        let search = conduit_components::views::sidebar::search_pill(
            Some(field.into_any_element()),
            search_focused,
            &t,
            &cx.strings().clone(),
            clear,
        );
        let mut frame = SettingsWindow::new(tabs, selected.id(), SETTINGS_SIDEBAR)
            .title(l10n.desktop_settings_title())
            .page_title(self.tab.label(&l10n))
            .scroll(self.scroll.showing(self.tab, window, cx))
            .search(search)
            .account(card)
            .empty(l10n.no_results())
            .window_title(
                (!cfg!(target_os = "macos"))
                    .then(|| SharedString::from(l10n.desktop_settings_title())),
            )
            .window_chrome(window_chrome::of(window, cx))
            .on_select({
                let listed = listed.clone();
                Rc::new(move |i, _, cx| {
                    if let Some(tab) = listed.get(i).copied() {
                        let _ = view.update(cx, |v, cx| v.show_tab(tab, cx));
                    }
                })
            })
            .on_key_select({
                let view = cx.entity().downgrade();
                Rc::new(move |i, _, cx| {
                    if let Some(tab) = listed.get(i).copied() {
                        let _ = view.update(cx, |v, cx| v.show_tab_now(tab, cx));
                    }
                })
            });
        if let Some(parent) = self.tab.parent() {
            let back_view = cx.entity().downgrade();
            frame = frame.back(
                format!("{} {}", l10n.back(), parent.label(&l10n)),
                Rc::new(move |_, _, cx| {
                    let _ = back_view.update(cx, |v, cx| v.go_back(cx));
                }),
            );
        }
        let sections = match self.tab {
            Tab::Appearance => self.appearance(window, cx),
            Tab::Language => self.language(window, cx),
            Tab::Accounts => self.accounts(cx),
            Tab::Direct => self.direct(window, cx),
            Tab::Hermes => self.hermes(window, cx),
            Tab::Keyboard => self.keyboard(cx),
            Tab::Desktop => self.desktop(cx),
            Tab::Data => self.data(window, cx),
            Tab::About => self.about(window, cx),
            Tab::Profile => vec![self.profile_pane(window, cx).into_any_element()],
            Tab::Personalization => {
                vec![self.personalization_pane(window, cx).into_any_element()]
            }
            Tab::Connection => connection::sections(&self.stores, cx),
            Tab::Chats => vec![self.chats_pane(window, cx).into_any_element()],
            Tab::Audio => vec![self.audio_pane(window, cx).into_any_element()],
            Tab::DataControls => vec![self.data_controls_pane(window, cx).into_any_element()],
            Tab::Notifications => vec![self.notifications_pane(window, cx).into_any_element()],
            Tab::PersonalConnections => {
                vec![
                    self.personal_connections_pane(window, cx)
                        .into_any_element(),
                ]
            }
            Tab::Tailscale => vec![self.tailscale_pane(window, cx).into_any_element()],
            Tab::Connections => self.connections(window, cx),
        };
        // A pane replacing another fades in over 100 ms, from the frame the
        // button went down (a plain fade, so Reduce Motion keeps it); the
        // pane the window opens with is simply there.
        let (fade, offset) = pane_motion(
            self.switched,
            self.transition,
            cx.background_executor().now(),
            cx.reduce_motion(),
        );
        if fade < 1. {
            window.request_animation_frame();
        }
        // Each section under an id of its own, so two groups of one title
        // (Keyboard's two "Terminal") give their headings distinct nodes.
        for (i, s) in sections.into_iter().enumerate() {
            frame = frame.section(
                div()
                    .id(("settings-section", i))
                    .w_full()
                    .relative()
                    .left(px(offset))
                    .opacity(fade)
                    .child(s),
            );
        }
        let stores = self.stores.clone();
        // A click on no control focuses the window itself: named, so
        // VoiceOver says where focus went rather than the whole window.
        div()
            .id("settings-root")
            .role(Role::Group)
            .aria_label(SharedString::from(l10n.desktop_settings_title()))
            .key_context("ConduitSettings")
            .track_focus(&self.focus)
            .on_action(move |a: &RemoveAccount, window, cx| {
                remove_account(&stores, &a.account_id, window, cx);
            })
            .on_action(cx.listener(|this, a: &SettingsChoice, window, cx| {
                this.choose(&a.menu, &a.value, window, cx);
            }))
            // ⌘[ (Go › Back) and Esc leave a deep page for its parent; Esc
            // in the search field empties it first.
            .on_action(cx.listener(|this, _: &crate::actions::GoBack, _, cx| {
                if this.go_back(cx) {
                    this.switched = None;
                }
            }))
            // Esc: the app binds it to Stop Generating, which takes the key
            // before any key-down listener (and before a field's own
            // Escape), so it is taken here as that action. In the search
            // field it empties it; on a deep page it goes back; otherwise it
            // goes on as before.
            .capture_action(
                cx.listener(|this, _: &crate::actions::StopGenerating, window, cx| {
                    if this.esc_key.get() && this.escape(window, cx) {
                        cx.stop_propagation();
                    }
                }),
            )
            .capture_action(cx.listener(
                |this, _: &gpui_kit::component::input::Escape, window, cx| {
                    if this.escape(window, cx) {
                        cx.stop_propagation();
                    }
                },
            ))
            // Esc bound to nothing (Stop Generating rebound elsewhere)
            // reaches the window as a plain key.
            .on_key_down(
                cx.listener(|this, ev: &gpui_kit::KeyDownEvent, window, cx| {
                    if ev.keystroke.key == "escape"
                        && !ev.keystroke.modifiers.modified()
                        && this.escape(window, cx)
                    {
                        cx.stop_propagation();
                    }
                }),
            )
            .map(|d| crate::menus::app_commands(d, &self.settings, &self.stores.speech, cx))
            .relative()
            .size_full()
            .child(window_chrome::framed(frame, window))
    }
}

/// The page the account item opens, for the account it shows: Profile
/// only when that is an Open WebUI account (the one Profile reads and
/// edits); Accounts for a LibreChat account in charge of the chats (an Open
/// WebUI account may be parked behind it), Hermes alone or Direct alone.
pub fn account_item_page(
    shown: conduit_components::views::model::Backend,
    profile_shown: bool,
) -> Tab {
    if profile_shown && shown == conduit_components::views::model::Backend::OpenWebUi {
        Tab::Profile
    } else {
        Tab::Accounts
    }
}

/// Whether Connections offers Add Connection… for Hermes: as the Hermes
/// page does, not once the list says no more can be saved.
pub fn hermes_add_offered(list: Option<&conduit_protocol::HermesConnections>) -> bool {
    list.is_none_or(|l| l.can_add)
}

/// What the sidebar lists for `query`: with none, the categories among
/// `visible` in their order; else every page among `visible` whose name,
/// or the name of a setting on it, holds the query (case-insensitive), in
/// the same order.
pub fn listed_tabs(visible: &[Tab], query: &str, l10n: &L10n) -> Vec<Tab> {
    let query = query.trim().to_lowercase();
    if query.is_empty() {
        return visible
            .iter()
            .copied()
            .filter(|t| t.is_category())
            .collect();
    }
    visible
        .iter()
        .copied()
        .filter(|tab| {
            std::iter::once(tab.label(l10n))
                .chain(search_terms(*tab, l10n))
                .any(|term| term.to_lowercase().contains(&query))
        })
        .collect()
}

/// The names of the settings on `tab`'s page that Settings' search finds
/// it by (the labels its rows and headings show).
fn search_terms(tab: Tab, l: &L10n) -> Vec<String> {
    match tab {
        Tab::Desktop => vec![
            l.desktop_menu_bar_section(),
            l.desktop_close_to_menu_bar(),
            l.desktop_launch_at_login(),
            l.desktop_quick_ask_title(),
            l.desktop_quick_ask_enabled(),
            l.desktop_quick_ask_shortcut(),
        ],
        Tab::Accounts => vec![
            l.desktop_add_account_ellipsis(),
            l.desktop_sign_out_ellipsis(),
            l.desktop_sign_out_all_ellipsis(),
        ],
        Tab::Connections => vec![
            l.desktop_servers_section(),
            l.libre_chat_title(),
            l.desktop_add_account_ellipsis(),
            l.desktop_settings_direct_tab(),
            l.desktop_hermes_agent(),
            l.desktop_add_connection_ellipsis(),
            l.connection_health(),
            l.personal_connections_title(),
        ],
        Tab::Profile => vec![
            l.profile_title(),
            l.account_details(),
            l.email_label(),
            l.change_password_title(),
            l.desktop_two_step_title(),
            l.api_key(),
            l.desktop_set_status(),
        ],
        Tab::Notifications => vec![
            l.notifications_enabled_title(),
            l.notification_system_settings_title(),
            l.notification_targets_title(),
            l.notification_channel_title(),
            l.notification_chat_title(),
            l.notification_in_app_banner_title(),
            l.notification_sound_title(),
            l.notification_system_title(),
            l.notification_waiting_title(),
        ],
        Tab::Personalization => vec![
            l.personalization(),
            l.default_model(),
            l.your_system_prompt(),
            l.memory_title(),
            l.manage_memories(),
            l.desktop_user_variables(),
        ],
        Tab::Connection => vec![
            l.transport_mode(),
            l.connection_health(),
            l.socket_latency_label(),
            l.socket_reconnects_label(),
        ],
        Tab::Appearance => vec![
            l.desktop_appearance_theme(),
            l.theme_light(),
            l.theme_dark(),
            l.desktop_palette(),
            l.desktop_sidebar(),
            l.desktop_density(),
            l.desktop_ui_font_size(),
            l.desktop_text_direction(),
        ],
        Tab::Language => vec![l.app_language()],
        Tab::Chats => chats::search_terms(l),
        Tab::Audio => vec![
            l.audio_settings_title(),
            l.voice_call_mode_title(),
            l.desktop_speech_recognition(),
            l.stt_transcription_language(),
            l.stt_settings(),
            l.tts_settings(),
            l.tts_voice(),
            l.tts_playback_speed(),
            l.voice_provider_title(),
            l.voice_barge_in(),
            l.voice_auto_send(),
            l.voice_hold_to_talk(),
            l.voice_provider_connection(),
            l.desktop_silence_duration(),
            l.desktop_speech_engine(),
        ],
        // Every command the page lists, from the key map itself, so a new
        // shortcut is found as soon as it is drawn.
        Tab::Keyboard => keymap::keyboard_groups()
            .into_iter()
            .flat_map(|(_, rows)| rows)
            .map(|row| match row {
                KeyRow::Rebindable(action) => shortcut_label(action, l),
                KeyRow::Fixed(command) => fixed_label(command, l),
                KeyRow::Area(key) => area_key_label(key, l),
                KeyRow::QuickAsk => l.desktop_quick_ask_title(),
            })
            .chain([
                l.desktop_terminal_option_as_meta(),
                l.desktop_shortcut_reset_all(),
            ])
            .collect(),
        Tab::Direct => vec![
            l.direct_mcp_servers_title(),
            l.web_search(),
            l.sync_direct_history(),
            l.desktop_images_per_request(),
            l.direct_context_compaction_title(),
            l.web_search_safe_search_label(),
            l.desktop_web_search_region(),
            l.web_search_engine_label(),
        ],
        Tab::Hermes => vec![
            l.sidebar_hermes_tab(),
            l.hermes_enable_title(),
            l.hermes_connections_section_title(),
            l.hermes_server_status_title(),
            l.hermes_capabilities_title(),
            l.desktop_hermes_capabilities_link(),
            l.hermes_conversations_title(),
            l.hermes_scheduled_agents_title(),
            l.hermes_show_scheduled_runs(),
            l.hermes_group_by_project(),
        ],
        Tab::Tailscale => vec![
            l.tailscale_enable_label(),
            l.tailscale_devices_section_title(),
            l.tailscale_auth_section_title(),
            l.account_status(),
        ],
        Tab::PersonalConnections => vec![l.tool_servers(), l.personal_connections_title()],
        Tab::DataControls => vec![
            l.desktop_shared_chats_section(),
            l.chat_data_controls_backup_section(),
            l.chat_data_controls_manage_section(),
        ],
        Tab::Data => vec![
            l.desktop_local_data(),
            l.desktop_diagnostics(),
            l.desktop_diagnostic_report(),
            l.desktop_about_logs(),
            l.desktop_about_daemon(),
            l.desktop_about_user_data(),
            l.chat_data_controls_title(),
        ],
        Tab::About => vec![
            l.desktop_software_update(),
            l.desktop_automatic_update_checks(),
            l.release_notes_title(),
            l.open_source_licenses(),
            l.support_conduit(),
            l.server_information(),
            l.buy_me_a_coffee_title(),
            l.github_repository(),
            l.github_sponsors_title(),
        ],
    }
}

/// How far a newly chosen pane has faded in at `now` (1 once done, and for
/// the pane the window opened with).
fn pane_fade(switched: Option<std::time::Instant>, now: std::time::Instant) -> f32 {
    let Some(at) = switched else {
        return 1.;
    };
    let t =
        now.saturating_duration_since(at).as_secs_f32() / specs::CROSSFADE.duration.as_secs_f32();
    specs::CROSSFADE.curve.sample(t)
}

/// How far a newly shown page has come at `now`: its opacity, and its
/// sideways offset. A deep page enters 24 pt from the right with the drawer
/// curve (240 ms) and back slides the other way (220 ms); a category beside
/// the last cross-fades in place. Under Reduce Motion only the fade is left.
fn pane_motion(
    switched: Option<std::time::Instant>,
    transition: i8,
    now: std::time::Instant,
    reduce_motion: bool,
) -> (f32, f32) {
    if transition == 0 {
        return (pane_fade(switched, now), 0.);
    }
    let Some(at) = switched else {
        return (1., 0.);
    };
    let spec = if transition > 0 {
        specs::SETTINGS_PUSH
    } else {
        specs::SETTINGS_BACK
    };
    let p = spec
        .curve
        .sample(now.saturating_duration_since(at).as_secs_f32() / spec.duration.as_secs_f32());
    let offset = if reduce_motion {
        0.
    } else {
        f32::from(transition) * PUSH_TRAVEL * (1. - p)
    };
    // The fade is the cross-fade's, so the opacity lands with the move.
    let fade = if reduce_motion {
        pane_fade(switched, now)
    } else {
        p
    };
    (fade, offset)
}

/// How far a pushed page travels as it comes (MOTION.md: 24 pt).
const PUSH_TRAVEL: f32 = 24.;

/// About › Software Update for what the updater says: the row's subtitle,
/// and the page of a newer release when its button downloads it.
fn software_update(
    available: bool,
    status: Option<&crate::updates::Status>,
    l10n: &L10n,
) -> (Option<String>, Option<String>) {
    use crate::updates::Status;
    match (available, status) {
        (false, _) => (Some(l10n.desktop_updates_unavailable()), None),
        (true, Some(Status::Available(found))) => (
            Some(l10n.desktop_update_available(&found.version)),
            Some(found.page.clone()),
        ),
        (true, Some(Status::UpToDate)) => (Some(l10n.desktop_update_up_to_date()), None),
        (true, Some(Status::Failed)) => (Some(l10n.desktop_update_check_failed()), None),
        (true, None) => (None, None),
    }
}

#[cfg(test)]
mod tests {
    use super::{helper_version, middle_truncate, pane_fade, software_update};
    use crate::l10n::L10n;
    use crate::updates::{Found, Status};

    #[test]
    fn about_says_what_the_update_check_came_to() {
        let en = L10n::new("en");
        let found = Found {
            version: "1.3.0".into(),
            page: "https://example.org/releases/tag/desktop-v1.3.0".into(),
        };
        let available = Status::Available(found.clone());
        assert_eq!(
            software_update(false, None, &en),
            (Some("Updates come with the installed app.".into()), None)
        );
        assert_eq!(software_update(true, None, &en), (None, None));
        assert_eq!(
            software_update(true, Some(&available), &en),
            (Some("Conduit 1.3.0 is available.".into()), Some(found.page))
        );
        assert_eq!(
            software_update(true, Some(&Status::UpToDate), &en),
            (Some("Conduit is up to date.".into()), None)
        );
        assert_eq!(
            software_update(true, Some(&Status::Failed), &en),
            (
                Some("Couldn't check for updates. Try again later.".into()),
                None
            )
        );
    }

    #[test]
    fn the_helper_shows_its_protocol_as_a_build() {
        let protocol = "wire-0123456789ab";
        assert_eq!(
            helper_version(Some("1.4.2"), protocol),
            "1.4.2 (wire-0123456789ab)"
        );
        assert_eq!(
            helper_version(None, protocol),
            "\u{2014} (wire-0123456789ab)"
        );
        assert_eq!(
            helper_version(Some(" "), protocol),
            "\u{2014} (wire-0123456789ab)"
        );
    }

    #[test]
    fn a_new_pane_fades_in_within_120_ms_and_the_first_is_there() {
        // MOTION.md: the category crossfade, 120 ms on the out curve.
        let t0 = std::time::Instant::now();
        let at = |ms: u64| pane_fade(Some(t0), t0 + std::time::Duration::from_millis(ms));
        assert_eq!(pane_fade(None, t0), 1.);
        assert_eq!(at(0), 0.);
        assert!(at(17) > 0.3 && at(50) > 0.8, "{} {}", at(17), at(50));
        assert_eq!(at(120), 1.);
    }

    /// The app, its Share extension and its widget carry the same line
    /// (LICENSE's holder).
    #[test]
    fn the_about_copyright_is_the_bundles() {
        for plist in [
            include_str!("../../../../packaging/macos/Info.plist"),
            include_str!("../../../../packaging/macos/share/Info.plist"),
            include_str!("../../../../packaging/macos/widget/Info.plist"),
        ] {
            let key = plist.find("NSHumanReadableCopyright").unwrap();
            let value = &plist[key..];
            let start = value.find("<string>").unwrap() + "<string>".len();
            assert!(
                value[start..].starts_with(super::COPYRIGHT),
                "{}",
                &value[start..start + 40]
            );
        }
    }

    #[test]
    fn footers_join_sentences_as_each_language_does() {
        use super::join_sentences;
        assert_eq!(join_sentences("One.", "Two."), "One. Two.");
        assert_eq!(join_sentences("一。", "二。"), "一。二。");
    }

    #[test]
    fn long_paths_lose_their_middle_not_their_end() {
        let path = "~/Library/Application Support/Example/profiles/run-0042/userdata";
        let short = middle_truncate(path, 44);
        assert_eq!(short.chars().count(), 44);
        assert!(short.starts_with("~/Library/Applica"), "{short}");
        assert!(short.ends_with("profiles/run-0042/userdata"), "{short}");
        assert!(short.contains('\u{2026}'));
        assert_eq!(middle_truncate("~/Logs", 44), "~/Logs");
    }
}

#[cfg(test)]
mod language_tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_components::views::focus::KeyboardAccess;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// The account's Interface settings are read again when Settings opens
    /// and each time a pane showing them is shown: a change made on the
    /// web or the phone shows without opening Chat first.
    #[gpui_kit::test]
    fn the_interface_settings_are_read_when_a_pane_showing_them_is_shown(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
            available: true,
            ..Default::default()
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Language, window, cx)
        });
        vcx.run_until_parked();
        let reads = || daemon.calls::<methods::SettingsInterface>().len();
        assert_eq!(reads(), 1, "not read as Settings opened");
        view.update(vcx, |v, cx| v.show_tab(Tab::Appearance, cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 2, "not read as Appearance showed");
        view.update(vcx, |v, cx| v.show_tab(Tab::Audio, cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 3, "not read as Audio showed");
        view.update(vcx, |v, cx| v.show_tab(Tab::Language, cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 3);
    }

    /// The gateway's settings are read each time Settings › Hermes Agent
    /// comes to be shown (the window opening on it, or a switch to it), not
    /// on every draw; a change still out across a reopen is left alone.
    #[gpui_kit::test]
    fn hermes_agent_settings_are_read_each_time_the_tab_is_shown(cx: &mut TestAppContext) {
        use conduit_protocol::{
            HermesConnections, HermesSettingChange, HermesSettingDto, HermesSettingOutcome,
            HermesSettingValueDto, HermesSettingsDto, methods,
        };
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings_of = |timeout: i64, checkpoints: bool| HermesSettingsDto {
            available: true,
            settings: vec![
                HermesSettingDto {
                    key: "approvals.timeout".into(),
                    value: HermesSettingValueDto {
                        number: Some(timeout),
                        ..Default::default()
                    },
                    choices: vec![],
                },
                HermesSettingDto {
                    key: "checkpoints.enabled".into(),
                    value: HermesSettingValueDto {
                        flag: Some(checkpoints),
                        ..Default::default()
                    },
                    choices: vec![],
                },
            ],
        };
        daemon.returns::<methods::HermesGatewaySettingsGet>(settings_of(300, false));
        let list: HermesConnections = serde_json::from_value(serde_json::json!({
            "enabled": true,
            "activeId": "a",
            "connection": "0a1b2c3d:a",
            "connections": [{"id": "a", "name": "Potting shed",
                "baseUrl": "http://127.0.0.1:20401", "mode": "desktop", "active": true}],
        }))
        .unwrap();
        stores.hermes_admin.update(cx, |a, cx| {
            a.adopt_connections(list, cx);
            a.refresh_agent_settings(cx);
        });
        cx.run_until_parked();
        let reads = || daemon.calls::<methods::HermesGatewaySettingsGet>().len();
        assert_eq!(reads(), 1);

        // A change is out; the gateway's other value changes elsewhere.
        let held = daemon.hold::<methods::HermesGatewaySettingsSet>();
        daemon.returns::<methods::HermesGatewaySettingsSet>(HermesSettingChange {
            outcome: HermesSettingOutcome::Made,
            reason: None,
            setting: None,
        });
        stores.hermes_admin.update(cx, |a, cx| {
            let opened = a.opened();
            let flag = |on| HermesSettingValueDto {
                flag: Some(on),
                ..Default::default()
            };
            a.change_agent_setting(&opened, "checkpoints.enabled", flag(true), flag(false), cx);
        });
        daemon.returns::<methods::HermesGatewaySettingsGet>(settings_of(120, false));

        // Settings opens on Hermes Agent: read once, not on every draw.
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Hermes, window, cx)
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 2, "not read once as the tab was shown");
        let timeout = stores.hermes_admin.read_with(vcx, |a, _| {
            a.agent.field("approvals.timeout").unwrap().value.number
        });
        assert_eq!(timeout, Some(120));
        assert!(
            stores
                .hermes_admin
                .read_with(vcx, |a, _| a.agent.busy("checkpoints.enabled")),
            "the read freed a change still out"
        );

        // Switching away and back reads again.
        view.update(vcx, |v, cx| v.show_tab(Tab::Language, cx));
        view.update(vcx, |v, cx| v.show_tab(Tab::Hermes, cx));
        vcx.run_until_parked();
        assert_eq!(reads(), 3, "not read as the tab was shown again");
        drop(held);
        vcx.run_until_parked();
    }

    #[gpui_kit::test]
    fn leaving_profile_drops_the_api_key_pane(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Profile, window, cx)
        });
        let profile = view.update_in(vcx, |v, window, cx| v.profile_pane(window, cx));
        profile.update_in(vcx, |p, window, cx| {
            let stores = stores.clone();
            p.security =
                Some(cx.new(|cx| {
                    super::account_security::AccountSecurityPane::new(stores, window, cx)
                }));
        });
        view.update(vcx, |v, cx| v.show_tab(Tab::Appearance, cx));
        vcx.run_until_parked();
        assert!(
            profile.read_with(vcx, |p, _| p.security.is_none()),
            "the key outlives the tab"
        );
    }

    /// What was refused is said until its page is left, and is there when the page is
    /// opened after it.
    #[gpui_kit::test]
    fn a_refused_memory_change_is_said_until_the_page_is_left(cx: &mut TestAppContext) {
        use crate::stores::memories::Refused;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Language, window, cx)
        });
        stores
            .memories
            .update(vcx, |m, _| m.failed = Some(Refused::Switch));
        view.update(vcx, |v, cx| v.show_tab(Tab::Personalization, cx));
        assert_eq!(
            stores.memories.read_with(vcx, |m, _| m.failed),
            Some(Refused::Switch)
        );
        view.update(vcx, |v, cx| v.show_tab(Tab::Language, cx));
        assert_eq!(stores.memories.read_with(vcx, |m, _| m.failed), None);
    }

    #[gpui_kit::test]
    fn another_account_starts_the_account_panes_over(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Language, window, cx)
        });
        view.update_in(vcx, |v, window, cx| {
            v.profile_pane(window, cx);
            v.personalization_pane(window, cx);
            v.data_controls_pane(window, cx);
            v.direct_pane(window, cx);
            v.about_info = Some(conduit_protocol::AboutInfo::default());
        });
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.profile.is_none(), "B's Profile shows A's details");
            assert!(v.personalization.is_none() && v.data_controls.is_none());
            assert!(v.about_info.is_none(), "About shows A's server");
            assert!(v.direct.is_none(), "Direct shows A's connections");
        });

        // LibreChat owns the chats, and its account changes while the Open
        // WebUI account stays parked: the panes start over too.
        let libre_chat = |id: &str| {
            let mut l = list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]);
            l.primary = conduit_protocol::PrimaryAccount::LibreChat;
            l.active_libre_chat_account_id = Some(id.into());
            l
        };
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(libre_chat("lc-1"), cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.personalization_pane(window, cx);
            v.profile_pane(window, cx);
        });
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(libre_chat("lc-2"), cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(
                v.personalization.is_none(),
                "the second LibreChat account sees the first one's memories"
            );
            assert!(v.profile.is_none());
        });
    }

    /// Settings › Notifications couldn't read the settings: showing the tab
    /// again reads them again (as the pane opening does), not only a
    /// reconnect.
    #[gpui_kit::test]
    fn a_failed_notification_settings_read_is_tried_again_when_the_tab_shows(
        cx: &mut TestAppContext,
    ) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.on::<methods::NotificationsGet>(|_| {
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::INTERNAL,
                "unreadable",
            ))
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.notifications.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, s, Tab::Notifications, window, cx)
        });
        view.update_in(vcx, |v, window, cx| {
            v.notifications_pane(window, cx);
        });
        vcx.run_until_parked();
        let reads = || daemon.calls::<methods::NotificationsGet>().len();
        let before = reads();
        assert!(stores.notifications.read_with(vcx, |s, _| s.load_failed));
        view.update(vcx, |v, cx| {
            v.show_tab(Tab::Language, cx);
            v.show_tab(Tab::Notifications, cx);
        });
        vcx.run_until_parked();
        assert_eq!(reads(), before + 1, "showing the tab again read nothing");
    }

    /// Focus that went nowhere (its control gone, a blur) comes back to the
    /// window, as in the main window: with none, Tab and the window's
    /// actions reach nothing.
    #[gpui_kit::test]
    fn a_settings_window_with_nothing_focused_takes_focus_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (_view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Language, window, cx)
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| window.blur(cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        assert!(vcx.update(|window, cx| window.focused(cx).is_some()));
    }

    #[gpui_kit::test]
    fn the_languages_are_one_keyboard_stop_whose_arrows_choose(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let chosen: Rc<RefCell<Vec<Option<String>>>> = Rc::default();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(KeyboardAccess { all_controls: true });
            let seen = chosen.clone();
            cx.on_action(move |a: &SetLocale, _| seen.borrow_mut().push(a.locale.clone()));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (_view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Language, window, cx)
        });
        vcx.run_until_parked();
        // The system's language is chosen: its row is the group's one stop,
        // the pane's last, so Shift-Tab from the window reaches it.
        vcx.update(|window, cx| window.focus_prev(cx));
        vcx.run_until_parked();
        vcx.simulate_keystrokes("down");
        vcx.run_until_parked();
        assert_eq!(*chosen.borrow(), vec![Some(LOCALES[0].to_string())]);
    }

    /// In front, Settings takes View › Zoom In and the rest (Appearance shows
    /// the text size change) and Chat › Stop Speaking (Voice's preview), each
    /// only while it would act, as AppKit asks (the app's own handlers too).
    #[gpui_kit::test]
    fn settings_takes_the_zoom_items_and_stop_speaking_only_while_they_act(
        cx: &mut TestAppContext,
    ) {
        use conduit_protocol::{SpeechProgress, SpeechState, SpeechStatus, methods};

        use crate::actions::{ActualSize, StopSpeaking, ZoomIn, ZoomOut};
        use crate::menus::appkit_enables;
        use crate::prefs::TEXT_SIZE_MAX;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            crate::register_actions(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (s, prefs) = (stores.clone(), settings.clone());
        let (_view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(prefs, s, Tab::Appearance, window, cx)
        });
        settings.update(vcx, |s, cx| {
            s.set_appearance(|a| a.text_size = Some(TEXT_SIZE_MAX), cx)
        });
        vcx.run_until_parked();
        assert!(
            !appkit_enables(vcx, &ZoomIn),
            "Zoom In is on at the largest size"
        );
        assert!(appkit_enables(vcx, &ZoomOut), "Zoom Out is off");
        assert!(appkit_enables(vcx, &ActualSize), "Actual Size is off");
        vcx.dispatch_action(ZoomOut);
        vcx.run_until_parked();
        assert_eq!(
            settings.read_with(vcx, |s, _| s.prefs.appearance.text_size),
            Some(TEXT_SIZE_MAX - 1.),
            "⌘− in Settings did not step the text size"
        );

        // A reading started and ended elsewhere (the main window), with
        // Voice's pane closed: followed at once.
        assert!(
            !appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is on with nothing read"
        );
        let state = |status, message: Option<&str>| SpeechState {
            progress: SpeechProgress {
                status,
                reading: 1,
                message_id: message.map(String::from),
                ..Default::default()
            },
            sentences: vec![],
        };
        daemon.returns::<methods::SpeechGet>(state(SpeechStatus::Speaking, Some("answer-1")));
        stores.speech.update(vcx, |s, cx| s.refresh(cx));
        vcx.run_until_parked();
        assert!(
            appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is off while a reading started elsewhere"
        );
        daemon.returns::<methods::SpeechGet>(state(SpeechStatus::Idle, None));
        stores.speech.update(vcx, |s, cx| s.refresh(cx));
        vcx.run_until_parked();
        assert!(
            !appkit_enables(vcx, &StopSpeaking),
            "Stop Speaking is on after the reading ended elsewhere"
        );
    }
}

#[cfg(test)]
mod redesign_tests {
    mod page_scroll;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use gpui_kit::TestAppContext;

    fn l10n() -> L10n {
        L10n::new("en")
    }

    /// The categories, as the redesign groups them (INSPIRATION.md):
    /// Accounts, Connections, Tailscale; General, Notifications, AI and
    /// Memory; Appearance, Language, Chats, Voice, Keyboard; Data, About.
    #[test]
    fn the_sidebar_lists_the_four_groups_and_no_deep_page() {
        let visible = Tab::visible_for(true, false, true);
        let listed = listed_tabs(&visible, "", &l10n());
        assert_eq!(
            listed,
            [
                Tab::Accounts,
                Tab::Connections,
                Tab::Tailscale,
                Tab::Desktop,
                Tab::Notifications,
                Tab::Personalization,
                Tab::Appearance,
                Tab::Language,
                Tab::Chats,
                Tab::Audio,
                Tab::Keyboard,
                Tab::Data,
                Tab::About,
            ]
        );
        let groups: Vec<u8> = listed.iter().map(|t| t.group()).collect();
        assert_eq!(groups, [0, 0, 0, 1, 1, 1, 2, 2, 2, 2, 2, 3, 3]);
    }

    /// Direct, Hermes, Personal Connections and Connection Health are
    /// pushed from Connections; Data Controls from Data. Every one of
    /// today's pages is still reachable, and its link still opens it.
    #[test]
    fn every_page_is_reachable_and_deep_pages_go_back_to_their_parent() {
        for tab in [
            Tab::Direct,
            Tab::Hermes,
            Tab::PersonalConnections,
            Tab::Connection,
        ] {
            assert_eq!(tab.parent(), Some(Tab::Connections), "{tab:?}");
            assert_eq!(tab.category(), Tab::Connections);
        }
        assert_eq!(Tab::DataControls.parent(), Some(Tab::Data));
        assert_eq!(Tab::Profile.parent(), None);
        assert!(!Tab::Profile.is_category(), "the account item opens it");
        for tab in Tab::ALL {
            assert_eq!(Tab::from_id(tab.id()), Some(tab), "{tab:?}'s link");
            assert!(
                tab.is_category() || tab.parent().is_some() || tab == Tab::Profile,
                "{tab:?} can't be reached"
            );
        }
        assert_eq!(Tab::from_id("general"), Some(Tab::Desktop));
    }

    /// Search finds a page by its own name or by a setting on it,
    /// whichever case it is typed in; deep pages are found too.
    #[test]
    fn search_finds_pages_by_the_settings_on_them() {
        let visible = Tab::visible_for(true, false, true);
        let l = l10n();
        assert_eq!(listed_tabs(&visible, "density", &l), [Tab::Appearance]);
        assert_eq!(listed_tabs(&visible, "  KEYBOARD ", &l), [Tab::Keyboard]);
        assert_eq!(
            listed_tabs(&visible, "connection health", &l),
            // Its row on Connections, and its own page.
            [Tab::Connections, Tab::Connection]
        );
        assert!(listed_tabs(&visible, "web search", &l).contains(&Tab::Direct));
        // The Direct page's rows, which a canned window doesn't draw.
        assert!(listed_tabs(&visible, "safe search", &l).contains(&Tab::Direct));
        assert!(listed_tabs(&visible, "send with enter", &l).contains(&Tab::Chats));
        assert!(listed_tabs(&visible, "zzqx", &l).is_empty());
        // A page that isn't shown isn't found.
        let hermes_only = Tab::visible_for(false, true, false);
        assert!(!listed_tabs(&hermes_only, "default model", &l).contains(&Tab::Personalization));
    }

    /// A server's row says only what is known: a sign-in running, the
    /// server in use connected or not, every session on it gone.
    #[test]
    fn a_servers_row_says_only_what_is_known() {
        use super::server_lines::{ServerLine, ServerState, server_status};
        let line = |active: bool, active_session: bool, any_session: bool, busy: bool| ServerLine {
            active,
            active_session,
            any_session,
            busy,
            ..Default::default()
        };
        assert_eq!(
            server_status(&line(true, true, true, true), Some(true)),
            Some(ServerState::SigningIn)
        );
        assert_eq!(
            server_status(&line(true, true, true, false), Some(true)),
            Some(ServerState::Connected)
        );
        assert_eq!(
            server_status(&line(true, true, true, false), Some(false)),
            Some(ServerState::Disconnected)
        );
        assert_eq!(server_status(&line(true, true, true, false), None), None);
        assert_eq!(
            server_status(&line(true, false, false, false), Some(true)),
            Some(ServerState::SignedOut)
        );
        assert_eq!(
            server_status(&line(false, false, true, false), Some(true)),
            None
        );
        assert_eq!(
            server_status(&line(false, false, false, false), Some(true)),
            Some(ServerState::SignedOut)
        );
    }

    fn open(
        tab: Tab,
        cx: &mut TestAppContext,
    ) -> (Entity<SettingsView>, &mut gpui_kit::VisualTestContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, tab, window, cx)
        });
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        (view, vcx)
    }

    /// ⌘[ (Go › Back) and Esc leave a deep page for the page it was pushed
    /// from; on a category's own page they do nothing.
    #[gpui_kit::test]
    fn back_and_escape_leave_a_deep_page_for_its_parent(cx: &mut TestAppContext) {
        bind_as_the_app_does(cx);
        let (view, vcx) = open(Tab::Direct, cx);
        vcx.dispatch_action(crate::actions::GoBack);
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections, "⌘[");
        view.update(vcx, |v, cx| v.show_tab(Tab::Hermes, cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections, "Esc");
        vcx.dispatch_action(crate::actions::GoBack);
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, _| v.tab),
            Tab::Connections,
            "nothing behind it"
        );
    }

    /// Every page draws with the accessibility tree on: no two nodes share
    /// an id (a debug build panics on a duplicate). Keyboard has two groups
    /// titled Terminal, whose headings once did.
    #[gpui_kit::test]
    fn every_page_draws_with_voiceover_on(cx: &mut TestAppContext) {
        let (view, vcx) = open_seeded(cx);
        vcx.update(|window, _| window.simulate_a11y_activation());
        for tab in Tab::ALL {
            view.update(vcx, |v, cx| v.show_tab_now(tab, cx));
            draw_settled(vcx);
            assert_eq!(
                view.read_with(vcx, |v, _| v.tab),
                tab,
                "{tab:?} wasn't drawn"
            );
        }
    }

    /// Draws a few times, letting the canned answers land between.
    fn draw_settled(vcx: &mut gpui_kit::VisualTestContext) {
        for _ in 0..3 {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        }
    }

    /// A Settings window over a canned Open WebUI account with Advanced
    /// on, so every gated page (Profile, Connection Health, Data Controls,
    /// Personal Connections) shows.
    fn open_seeded(
        cx: &mut TestAppContext,
    ) -> (Entity<SettingsView>, &mut gpui_kit::VisualTestContext) {
        use conduit_protocol::{AccountList, AppSettingsDto, methods};
        let daemon = FakeDaemon::new();
        let accounts: AccountList = serde_json::from_value(serde_json::json!({
            "accounts": [{
                "id": "acct-1",
                "serverId": "srv-1",
                "connection": {"id": "srv-1", "name": "Garden", "url": "https://garden.example.test", "isActive": true},
                "user": {"name": "Avery Example", "email": "avery@example.test"},
                "isActive": true,
                "hasSession": true,
            }],
            "activeAccountId": "acct-1",
        }))
        .expect("a synthetic account");
        daemon.returns::<methods::AccountsList>(accounts);
        let app: AppSettingsDto =
            serde_json::from_value(serde_json::json!({"advancedFeaturesEnabled": true}))
                .expect("synthetic app settings");
        daemon.returns::<methods::SettingsGet>(app);
        // A Hermes connection, so the Hermes page draws its settings.
        let hermes: conduit_protocol::HermesConnections = serde_json::from_value(serde_json::json!({
            "enabled": true,
            "activeId": "h1",
            "connections": [{"id": "h1", "name": "Harbour Hermes", "baseUrl": "https://hermes.example.test", "active": true}],
        }))
        .expect("a synthetic list");
        daemon.returns::<methods::HermesConnectionsList>(hermes);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        cx.update(|cx| {
            stores.accounts.update(cx, |a, cx| a.refresh(cx));
            stores.app_settings.update(cx, |a, cx| a.refresh(cx));
        });
        cx.run_until_parked();
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Desktop, window, cx)
        });
        draw_settled(vcx);
        (view, vcx)
    }

    /// Search finds every setting drawn: each row with a glyph on every
    /// page (the labels the user reads) finds its page. A new row whose
    /// label is missing from `search_terms` fails here.
    #[gpui_kit::test]
    fn search_finds_every_setting_drawn(cx: &mut TestAppContext) {
        let (view, vcx) = open_seeded(cx);
        let l = L10n::new("en");
        let visible = view.read_with(vcx, |v, cx| Tab::visible(&v.stores, cx));
        assert!(visible.contains(&Tab::Profile) && visible.contains(&Tab::DataControls));
        let mut missing = vec![];
        for tab in visible.iter().copied() {
            conduit_components::views::kit::record_row_labels(true);
            view.update(vcx, |v, cx| v.show_tab_now(tab, cx));
            draw_settled(vcx);
            let labels = conduit_components::views::kit::take_row_labels();
            conduit_components::views::kit::record_row_labels(false);
            for label in labels {
                if !listed_tabs(&visible, &label, &l).contains(&tab) {
                    missing.push(format!("{tab:?}: {label}"));
                }
            }
        }
        missing.sort();
        missing.dedup();
        assert!(missing.is_empty(), "not found by search: {missing:#?}");
    }

    /// Connections shows every saved connection with what is known of it:
    /// a row per LibreChat server, Direct connection and Hermes connection,
    /// the last two before their group's Add Connection… and the link to its
    /// page.
    #[gpui_kit::test]
    fn connections_lists_every_connection(cx: &mut TestAppContext) {
        use conduit_protocol::{DirectConnectionList, HermesConnections, methods};
        let daemon = FakeDaemon::new();
        let direct: DirectConnectionList = serde_json::from_value(serde_json::json!({
            "connections": [
                {"id": "d1", "name": "Pebble (local)", "kind": "ollama", "baseUrl": "http://127.0.0.1:11434"},
                {"id": "d2", "name": "Harbour Router", "kind": "openai", "baseUrl": "https://router.example.test/v1"},
            ],
        }))
        .expect("a synthetic list");
        daemon.returns::<methods::DirectReload>(direct.clone());
        daemon.returns::<methods::DirectList>(direct);
        let hermes: HermesConnections = serde_json::from_value(serde_json::json!({
            "enabled": true,
            "activeId": "h1",
            "connections": [
                {"id": "h1", "name": "Harbour Hermes", "baseUrl": "https://hermes.example.test", "active": true},
                {"id": "h2", "name": "Orchard Hermes", "baseUrl": "https://orchard.example.test"},
            ],
        }))
        .expect("a synthetic list");
        daemon.returns::<methods::HermesConnectionsList>(hermes);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let mut accounts = crate::stores::accounts::tests::list(vec![]);
        accounts.libre_chat_accounts = vec![
            serde_json::from_value(serde_json::json!({
                "id": "lc1", "baseUrl": "https://quay.example.test", "title": "Quay",
                "isActive": true, "hasSession": true,
            }))
            .expect("a synthetic account"),
        ];
        stores.accounts.update(cx, |a, cx| a.adopt(accounts, cx));
        let shown = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, shown, Tab::Desktop, window, cx)
        });
        view.update(vcx, |v, cx| v.show_tab(Tab::Connections, cx));
        for _ in 0..3 {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        }
        // Keyed by the connection, not its place: focus stays on the same
        // connection when one before it goes.
        for row in [
            "connection-server-https://quay.example.test",
            "connection-direct-d1",
            "connection-direct-d2",
            "connection-hermes-h1",
            "connection-hermes-h2",
        ] {
            assert!(vcx.debug_bounds(row).is_some(), "{row} is not drawn");
        }
        assert!(vcx.debug_bounds("connection-direct-0").is_none());

        // The Hermes connection in use says so, the one just picked at once.
        let active = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|window, _| {
                window.simulate_a11y_activation();
                window.refresh();
            });
            vcx.run_until_parked();
            let tree = vcx.update(|window, _| window.debug_a11y_tree_json());
            let tree: serde_json::Value = serde_json::from_str(&tree.unwrap()).unwrap();
            let note = vcx.update(|_, cx| cx.l10n().hermes_active_connection());
            let nodes = tree["nodes"].as_object().unwrap().values();
            let labels = nodes.filter_map(|n| n["aria"]["label"].as_str());
            let marked = labels.filter(|l| l.ends_with(&format!(", {note}")));
            marked
                .map(|l| l.split(',').next().unwrap_or_default().to_string())
                .collect::<Vec<_>>()
        };
        assert_eq!(active(vcx), ["Harbour Hermes"]);
        let _switch = daemon.hold::<methods::HermesConnectionsActivate>();
        vcx.update(|_, cx| crate::stores::hermes_admin::activate(&stores, "h2", cx));
        assert_eq!(active(vcx), ["Orchard Hermes"]);
    }

    /// The account item opens the page of the account it shows: Profile
    /// for an Open WebUI account; Accounts for a LibreChat account in charge
    /// (even with an Open WebUI account parked, whose Profile it isn't),
    /// Hermes alone or Direct alone.
    #[test]
    fn the_account_item_opens_the_page_of_the_account_it_shows() {
        use conduit_components::views::model::Backend;
        assert_eq!(account_item_page(Backend::OpenWebUi, true), Tab::Profile);
        assert_eq!(account_item_page(Backend::LibreChat, true), Tab::Accounts);
        assert_eq!(account_item_page(Backend::LibreChat, false), Tab::Accounts);
        assert_eq!(account_item_page(Backend::Hermes, false), Tab::Accounts);
        assert_eq!(account_item_page(Backend::Direct, false), Tab::Accounts);
        assert_eq!(account_item_page(Backend::OpenWebUi, false), Tab::Accounts);
    }

    /// The keys as the app binds them: Esc is Stop Generating app-wide
    /// (no context), here also rebound to ⌘..
    fn bind_as_the_app_does(cx: &mut TestAppContext) {
        cx.update(|cx| {
            cx.bind_keys([
                gpui_kit::KeyBinding::new("escape", crate::actions::StopGenerating, None),
                gpui_kit::KeyBinding::new("cmd-.", crate::actions::StopGenerating, None),
            ]);
            cx.on_action(|_: &crate::actions::StopGenerating, _| {});
        });
    }

    /// Stop Generating from the Chat menu or a rebound shortcut is not Esc:
    /// it leaves a deep page where it is.
    #[gpui_kit::test]
    fn stop_generating_that_is_not_esc_does_not_go_back(cx: &mut TestAppContext) {
        bind_as_the_app_does(cx);
        let (view, vcx) = open(Tab::Direct, cx);
        vcx.dispatch_action(crate::actions::StopGenerating);
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, _| v.tab),
            Tab::Direct,
            "the menu's Stop"
        );
        vcx.simulate_keystrokes("cmd-.");
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, _| v.tab),
            Tab::Direct,
            "a rebound Stop"
        );
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections, "Esc");
    }

    /// A search hit opened with Return is simply there: no slide, even for
    /// a deep page (keyboard navigation never animates).
    #[gpui_kit::test]
    fn a_search_hit_opened_with_return_does_not_slide(cx: &mut TestAppContext) {
        let (view, vcx) = open(Tab::Connections, cx);
        view.update_in(vcx, |v, window, cx| {
            v.search.update(cx, |s, cx| {
                s.set_value("web search".to_string(), window, cx)
            });
            v.open_first_hit(cx);
        });
        let (tab, switched) = view.read_with(vcx, |v, _| (v.tab, v.switched));
        assert_eq!(tab, Tab::Direct);
        assert!(switched.is_none(), "it slid in");
    }

    /// Add Connection… for Hermes follows the list's `can_add`, as the
    /// Hermes page's button does.
    #[test]
    fn hermes_add_follows_whether_another_can_be_saved() {
        let list = |can_add: bool| -> conduit_protocol::HermesConnections {
            serde_json::from_value(serde_json::json!({"canAdd": can_add})).expect("a list")
        };
        assert!(!hermes_add_offered(Some(&list(false))));
        assert!(hermes_add_offered(Some(&list(true))));
        assert!(
            hermes_add_offered(None),
            "not read yet: the editor says if it can't"
        );
    }

    /// A Direct list that couldn't be read says so on Connections, with a
    /// way to try again, and is read again when Connections shows again.
    #[gpui_kit::test]
    fn a_failed_direct_read_says_so_and_is_tried_again(cx: &mut TestAppContext) {
        use conduit_protocol::{DirectConnectionList, methods};
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Connections, window, cx)
        });
        for _ in 0..3 {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        }
        assert!(
            vcx.debug_bounds("connections-direct-failed").is_some(),
            "the failed read says nothing"
        );
        let list: DirectConnectionList = serde_json::from_value(serde_json::json!({
            "connections": [{"id": "d1", "name": "Pebble (local)", "kind": "ollama", "baseUrl": "http://127.0.0.1:11434"}],
        }))
        .expect("a synthetic list");
        daemon.returns::<methods::DirectList>(list.clone());
        daemon.returns::<methods::DirectReload>(list);
        view.update(vcx, |v, cx| v.show_tab(Tab::Desktop, cx));
        view.update(vcx, |v, cx| v.show_tab(Tab::Connections, cx));
        for _ in 0..3 {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        }
        assert!(
            vcx.debug_bounds("connection-direct-d1").is_some(),
            "not read again"
        );
        assert!(vcx.debug_bounds("connections-direct-failed").is_none());
    }

    /// A Settings window over `daemon`, opened on `tab`.
    fn open_on<'a>(
        daemon: &FakeDaemon,
        tab: Tab,
        cx: &'a mut TestAppContext,
    ) -> (Entity<SettingsView>, &'a mut gpui_kit::VisualTestContext) {
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let rpc = daemon.rpc();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(rpc, &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, tab, window, cx)
        });
        draw_settled(vcx);
        (view, vcx)
    }

    fn direct_list(ids: &[&str]) -> conduit_protocol::DirectConnectionList {
        let connections: Vec<serde_json::Value> = ids
            .iter()
            .map(|id| serde_json::json!({"id": id, "name": format!("Router {id}"), "kind": "openai", "baseUrl": "https://router.example.test/v1"}))
            .collect();
        serde_json::from_value(serde_json::json!({"connections": connections})).expect("a list")
    }

    fn failure() -> conduit_daemon::protocol::RpcError {
        conduit_daemon::protocol::error("internal", "synthetic failure")
    }

    /// Re-reading the Direct list shows it as soon as it arrives, not once
    /// the slower MCP servers' read is in too.
    #[gpui_kit::test]
    fn a_direct_list_read_again_shows_without_waiting_for_mcp(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let (view, vcx) = open_on(&daemon, Tab::Connections, cx);
        daemon.returns::<methods::DirectList>(direct_list(&["d1"]));
        let _held = daemon.hold::<methods::McpList>();
        view.update(vcx, |v, cx| v.show_tab(Tab::Desktop, cx));
        view.update(vcx, |v, cx| v.show_tab(Tab::Connections, cx));
        draw_settled(vcx);
        assert!(
            vcx.debug_bounds("connection-direct-d1").is_some(),
            "held behind MCP"
        );
    }

    /// Settings opened straight on Connections (a `conduit://` link) reads
    /// the Hermes connections, as choosing Connections does.
    #[gpui_kit::test]
    fn opening_on_connections_reads_the_hermes_connections(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        let before = daemon.calls::<methods::HermesConnectionsList>().len();
        let (_view, _vcx) = open_on(&daemon, Tab::Connections, cx);
        assert!(
            daemon.calls::<methods::HermesConnectionsList>().len() > before,
            "not read on opening"
        );
    }

    /// Another account in charge forgets the last one's connection health,
    /// whether or not Settings is open: Settings opened after the change
    /// shows none until the new server's own answer arrives.
    #[gpui_kit::test]
    fn another_account_forgets_the_last_ones_health(cx: &mut TestAppContext) {
        use crate::stores::connection::ConnectionEvent;
        use conduit_protocol::{AccountsChanged, ConnectionHealth, Event, methods};
        let health = |connected: bool| -> ConnectionHealth {
            serde_json::from_value(serde_json::json!({"available": true, "connected": connected}))
                .expect("health")
        };
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let last = health(true);
        cx.update(|cx| stores.app_settings.update(cx, |s, _| s.health = Some(last)));
        // Settings is closed when another account takes charge.
        daemon.returns::<methods::DataConnection>(health(false));
        let held = daemon.hold::<methods::DataConnection>();
        let changed = ConnectionEvent::Daemon(Box::new(Event::AccountsChanged(AccountsChanged {
            active_account_id: Some("acct-2".into()),
            ..Default::default()
        })));
        cx.update(|cx| {
            stores
                .app_settings
                .update(cx, |s, cx| s.on_connection(&changed, cx))
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let shown = stores.clone();
        let (_view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, shown, Tab::Connections, window, cx)
        });
        draw_settled(vcx);
        assert_eq!(
            vcx.update(|_, cx| stores.app_settings.read(cx).health.clone()),
            None,
            "the last server's health outlived its account"
        );
        held.release();
        draw_settled(vcx);
        assert_eq!(
            vcx.update(|_, cx| stores.app_settings.read(cx).health.clone()),
            Some(health(false)),
            "the new server's own answer"
        );
    }

    /// A Connections row opened from the keyboard is simply there; from the
    /// pointer it slides.
    #[gpui_kit::test]
    fn a_row_opened_from_the_keyboard_does_not_slide(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (view, vcx) = open_on(&daemon, Tab::Connections, cx);
        view.update(vcx, |v, cx| v.open_from_row(Tab::Direct, true, cx));
        assert!(
            view.read_with(vcx, |v, _| v.switched.is_none()),
            "it slid in"
        );
        view.update(vcx, |v, cx| v.show_tab_now(Tab::Connections, cx));
        view.update(vcx, |v, cx| v.open_from_row(Tab::Direct, false, cx));
        assert!(
            view.read_with(vcx, |v, _| v.switched.is_some()),
            "the pointer's slide"
        );
    }

    /// Direct's web search settings are read when Direct is shown, even if
    /// the read Connections started failed.
    #[gpui_kit::test]
    fn direct_reads_web_search_when_shown_after_a_failed_read(cx: &mut TestAppContext) {
        use conduit_protocol::{WebSearchSettings, methods};
        let daemon = FakeDaemon::new();
        let (view, vcx) = open_on(&daemon, Tab::Connections, cx);
        daemon.returns::<methods::WebSearchGet>(WebSearchSettings::default());
        view.update(vcx, |v, cx| v.show_tab(Tab::Direct, cx));
        draw_settled(vcx);
        let pane = view
            .read_with(vcx, |v, _| v.direct.clone())
            .expect("the pane");
        assert!(
            pane.read_with(vcx, |p, _| p.search.is_some()),
            "web search not read"
        );
    }

    /// A failed re-read says so even with a list shown from before, which
    /// stays.
    #[gpui_kit::test]
    fn a_failed_reread_says_so_beside_the_list_shown(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DirectReload>(direct_list(&["d1"]));
        let (view, vcx) = open_on(&daemon, Tab::Connections, cx);
        assert!(vcx.debug_bounds("connection-direct-d1").is_some());
        daemon.once::<methods::DirectList>(Err(failure()));
        view.update(vcx, |v, cx| v.show_tab(Tab::Desktop, cx));
        view.update(vcx, |v, cx| v.show_tab(Tab::Connections, cx));
        draw_settled(vcx);
        assert!(
            vcx.debug_bounds("connection-direct-d1").is_some(),
            "the list went"
        );
        assert!(
            vcx.debug_bounds("connections-direct-failed").is_some(),
            "the failure says nothing"
        );
    }

    /// A Hermes list that couldn't be read says so with Retry, rather than
    /// looking like none saved.
    #[gpui_kit::test]
    fn a_failed_hermes_read_is_not_an_empty_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (_view, vcx) = open_on(&daemon, Tab::Connections, cx);
        assert!(
            vcx.debug_bounds("connections-hermes-failed").is_some(),
            "a failed read looks like none saved"
        );
    }

    /// Esc goes back from a deep page whatever Stop Generating is bound
    /// to (here ⌘. alone, Esc bound to nothing).
    #[gpui_kit::test]
    fn esc_goes_back_when_stop_is_rebound(cx: &mut TestAppContext) {
        cx.update(|cx| {
            cx.bind_keys([gpui_kit::KeyBinding::new(
                "cmd-.",
                crate::actions::StopGenerating,
                None,
            )]);
            cx.on_action(|_: &crate::actions::StopGenerating, _| {});
        });
        let (view, vcx) = open(Tab::Direct, cx);
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections, "Esc");
        view.update(vcx, |v, cx| v.show_tab_now(Tab::Direct, cx));
        vcx.simulate_keystrokes("cmd-.");
        vcx.run_until_parked();
        assert_eq!(
            view.read_with(vcx, |v, _| v.tab),
            Tab::Direct,
            "the rebound Stop"
        );
    }

    /// Skills, toolsets and MCP servers live on the main window's
    /// Capabilities page now: Settings › Hermes points there instead of
    /// listing them.
    #[gpui_kit::test]
    fn hermes_settings_point_to_capabilities(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesConnectionsList>(
            serde_json::from_value(serde_json::json!({
                "enabled": true,
                "activeId": "h1",
                "connections": [{"id": "h1", "name": "Harbour Hermes", "mode": "desktop",
                                 "baseUrl": "http://127.0.0.1:20401", "active": true}],
            }))
            .expect("a synthetic list"),
        );
        daemon.returns::<methods::HermesCatalog>(
            serde_json::from_value(serde_json::json!({
                "skills": [{"name": "tide-tables"}],
                "toolsets": [{"name": "web", "label": "Web Search", "enabled": true, "tools": ["search"]}],
                "commands": [],
            }))
            .expect("a synthetic catalog"),
        );
        daemon.returns::<methods::HermesMcpList>(
            serde_json::from_value(serde_json::json!({
                "available": true,
                "servers": [{"name": "harbour-notes", "description": "https://notes.example.test/mcp", "enabled": true}],
            }))
            .expect("synthetic servers"),
        );
        let (view, vcx) = open_on(&daemon, Tab::Hermes, cx);
        draw_settled(vcx);
        draw_settled(vcx);
        // Not shown here, so not read for here.
        assert!(
            daemon.calls::<methods::HermesCatalog>().is_empty(),
            "Settings still reads the skills and toolsets"
        );
        assert!(
            daemon.calls::<methods::HermesMcpList>().is_empty(),
            "Settings still reads the MCP servers"
        );
        let link = vcx
            .debug_bounds("hermes-capabilities-link")
            .expect("the row that opens Capabilities");
        vcx.simulate_click(link.center(), gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        let stores = view.read_with(vcx, |v, _| v.stores.clone());
        assert_eq!(
            vcx.update(|_, cx| stores.navigation.read(cx).selection().clone()),
            crate::stores::navigation::Selection::Area(
                crate::stores::navigation::AreaItem::HermesCapabilities
            )
        );
    }

    /// A Hermes connection list that can't be read is asked again on
    /// Retry, never on every redraw of Settings › Hermes.
    #[gpui_kit::test]
    fn a_failed_hermes_list_is_not_asked_on_every_redraw(cx: &mut TestAppContext) {
        use conduit_protocol::methods;
        let daemon = FakeDaemon::new();
        daemon.on::<methods::HermesConnectionsList>(|_| Err(failure()));
        let (_view, vcx) = open_on(&daemon, Tab::Hermes, cx);
        draw_settled(vcx);
        let asked = daemon.calls::<methods::HermesConnectionsList>().len();
        draw_settled(vcx);
        draw_settled(vcx);
        assert_eq!(
            daemon.calls::<methods::HermesConnectionsList>().len(),
            asked,
            "asked again on a redraw"
        );
        let retry = vcx
            .debug_bounds("hermes-connections-retry")
            .expect("the failure says so, with Retry");
        vcx.simulate_click(retry.center(), gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesConnectionsList>().len(),
            asked + 1
        );
    }
}

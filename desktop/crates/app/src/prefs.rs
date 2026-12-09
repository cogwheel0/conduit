//! The app's own preferences, as JSON under userData:
//!
//! * `window-state.json`: main-window geometry and layout (sidebar shown,
//!   width);
//! * `desktop-preferences.json`: appearance, the language override, the
//!   user's shortcut overrides and Settings › Desktop (menu bar, open at
//!   login, Quick Ask, answer notifications).
//!
//! The daemon keeps the preferences mobile shares (`settings.getApp` and
//! `settings.setApp`); this stays the app-side store for what only the
//! shell uses. A missing or unreadable
//! file yields defaults; writes go through a temp file and a rename.

use std::collections::BTreeMap;
use std::path::Path;

use conduit_components::theme::{Density, SidebarStyle};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

/// The side pane's width before the user drags its edge.
pub const SIDE_PANE_WIDTH: f32 = 440.;
/// The narrowest it is dragged to.
pub const SIDE_PANE_MIN_WIDTH: f32 = 300.;
/// The sidebar's width range when its edge is dragged (Open WebUI's).
pub const SIDEBAR_MIN_WIDTH: f32 = 220.;
pub const SIDEBAR_MAX_WIDTH: f32 = 480.;
/// How far an arrow key moves the sidebar's edge (Open WebUI's step).
pub const SIDEBAR_WIDTH_STEP: f32 = 10.;
/// What the content beside the sidebar always had at the window's minimum
/// width: 720 less the widest default sidebar (Comfortable's, 276).
pub const SIDEBAR_CONTENT_MIN_WIDTH: f32 = 444.;

/// The sidebar's width as shown in a window `window` wide: the kept width
/// (else the density's `default`) within its range, and no wider than
/// leaves the content its room. The kept width itself is not changed: a
/// wider window shows it again.
pub fn sidebar_width(kept: Option<f32>, default: f32, window: f32) -> f32 {
    kept.unwrap_or(default)
        .clamp(SIDEBAR_MIN_WIDTH, SIDEBAR_MAX_WIDTH)
        .min(sidebar_max_width(window))
}

/// The widest the sidebar may be dragged in a window `window` wide.
pub fn sidebar_max_width(window: f32) -> f32 {
    SIDEBAR_MAX_WIDTH.min((window - SIDEBAR_CONTENT_MIN_WIDTH).max(SIDEBAR_MIN_WIDTH))
}

/// Main-window geometry and layout.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WindowState {
    /// Top-left in screen points; `None` centres the window.
    pub x: Option<f32>,
    pub y: Option<f32>,
    pub width: f32,
    pub height: f32,
    pub maximized: bool,
    pub sidebar_visible: bool,
    /// The side pane beside the chat is open (the Mac only, for now).
    pub side_pane_open: bool,
    /// Its width, in points.
    pub side_pane_width: f32,
    /// The sidebar's width as its edge was last dragged; `None` (a file
    /// from before the edge, or reset): the density's default.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sidebar_width: Option<f32>,
    /// The app fronted the main window last (a session), not the setup
    /// window: what it opens before the daemon answers. `None` in a file
    /// from before the setup window, where a saved frame means it had.
    pub last_main: Option<bool>,
}

impl WindowState {
    /// Whether to open the main window at launch, before the route is known.
    pub fn opens_main(&self) -> bool {
        self.last_main.unwrap_or(self.x.is_some())
    }
}

impl Default for WindowState {
    fn default() -> Self {
        let (width, height) = conduit_components::window::MAIN_WINDOW_SIZE;
        Self {
            x: None,
            y: None,
            width,
            height,
            maximized: false,
            sidebar_visible: true,
            side_pane_open: false,
            side_pane_width: SIDE_PANE_WIDTH,
            sidebar_width: None,
            last_main: None,
        }
    }
}

impl WindowState {
    /// Clamps the size to the window minimum.
    pub fn sanitized(mut self) -> Self {
        let (min_w, min_h) = conduit_components::window::MAIN_WINDOW_MIN;
        let default = Self::default();
        if !self.width.is_finite() {
            self.width = default.width;
        }
        if !self.height.is_finite() {
            self.height = default.height;
        }
        self.width = self.width.max(min_w);
        self.height = self.height.max(min_h);
        if !self.side_pane_width.is_finite() {
            self.side_pane_width = SIDE_PANE_WIDTH;
        }
        self.side_pane_width = self.side_pane_width.max(SIDE_PANE_MIN_WIDTH);
        self.sidebar_width = self
            .sidebar_width
            .filter(|w| w.is_finite())
            .map(|w| w.clamp(SIDEBAR_MIN_WIDTH, SIDEBAR_MAX_WIDTH));
        self.x = self.x.filter(|v| v.is_finite());
        self.y = self.y.filter(|v| v.is_finite());
        self
    }
}

/// Light, dark, or following the system.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ThemeMode {
    #[default]
    System,
    Light,
    Dark,
}

/// The sidebar backdrop setting (`SidebarStyle`, serialized).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SidebarChoice {
    #[default]
    Material,
    Surface,
}

impl From<SidebarChoice> for SidebarStyle {
    fn from(c: SidebarChoice) -> Self {
        match c {
            SidebarChoice::Material => Self::Material,
            SidebarChoice::Surface => Self::Surface,
        }
    }
}

/// Settings › Appearance › Density, as stored.
///
/// The redesign replaced the old pair (Compact 14 / 28, Comfortable
/// 15 / 32) with Standard (15 / 32) and the phone's Comfortable (17 / 44).
/// Both old values read as Standard: an old Comfortable is exactly the
/// new Standard, and nobody lands on the phone's sizes without choosing
/// them. The new Comfortable is stored as `large`, a name no earlier build
/// wrote (an earlier build reads it as its own default). A value this
/// build does not know is the default ([`load`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DensityChoice {
    #[default]
    #[serde(alias = "compact", alias = "comfortable")]
    Standard,
    #[serde(rename = "large")]
    Comfortable,
}

impl From<DensityChoice> for Density {
    fn from(c: DensityChoice) -> Self {
        match c {
            DensityChoice::Standard => Self::Standard,
            DensityChoice::Comfortable => Self::Comfortable,
        }
    }
}

/// Message text size bounds, in points.
pub const TEXT_SIZE_MIN: f32 = 12.;
pub const TEXT_SIZE_MAX: f32 = 20.;

/// Settings › Appearance.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Appearance {
    /// A `palettes.json` id; unknown ids fall back to Conduit's own. The
    /// retired desktop-only `zai` reads as `conduit` (see [`palette_id`]).
    #[serde(deserialize_with = "palette_id")]
    pub palette: String,
    pub mode: ThemeMode,
    pub sidebar: SidebarChoice,
    pub density: DensityChoice,
    /// Message text size; `None` follows the density (15 / 17 pt).
    pub text_size: Option<f32>,
}

/// The palette a new install starts with: Conduit's own monochrome one, as
/// on the phone.
pub const DEFAULT_PALETTE: &str = "conduit";

/// Earlier builds offered a desktop-only palette, `zai`; the desktop now
/// offers exactly the phone's palettes, so a stored `zai` becomes the
/// default and is written back as such on the next save.
fn palette_id<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    let id = String::deserialize(d)?;
    Ok(if id == "zai" {
        DEFAULT_PALETTE.into()
    } else {
        id
    })
}

impl Default for Appearance {
    fn default() -> Self {
        Self {
            palette: DEFAULT_PALETTE.into(),
            mode: ThemeMode::System,
            sidebar: SidebarChoice::Material,
            density: DensityChoice::Standard,
            text_size: None,
        }
    }
}

impl Appearance {
    /// The message text size in effect.
    pub fn effective_text_size(&self) -> f32 {
        self.text_size
            .filter(|s| s.is_finite())
            .map(|s| s.clamp(TEXT_SIZE_MIN, TEXT_SIZE_MAX))
            .unwrap_or_else(|| {
                conduit_components::theme::Metrics::for_density(self.density.into()).body
            })
    }
}

/// The Quick Ask shortcut when the user has not chosen one: ⇧⌘Space.
pub const DEFAULT_QUICK_ASK_SHORTCUT: &str = "mod+shift+ ";

/// Settings › Desktop: how the app lives on the desktop.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DesktopPrefs {
    /// Closing the main window hides it; the app keeps running with a
    /// menu-bar item.
    pub close_to_menu_bar: bool,
    /// The user asked to open at login (`SMAppService.mainApp`). What the
    /// system reports wins on screen; this is the user's last choice.
    pub launch_at_login: bool,
    /// The global Quick Ask shortcut is registered.
    pub quick_ask: bool,
    /// The Quick Ask chord, encoded as the keymap does (`mod+shift+ `).
    pub quick_ask_shortcut: String,
    /// "Notify when an answer finishes".
    pub notify_answers: bool,
    /// "Notify About Channel Messages": someone else posted in a channel
    /// that is not in front of the user (by the channel's own setting).
    pub notify_channels: bool,
    /// The two switches above moved to the core's notification settings
    /// (Settings › Notifications); they are read once more, never written.
    pub notifications_moved: bool,
    /// Settings › Keyboard › "Use Option as Meta Key": in the terminal,
    /// Option sends Escape before the key instead of typing a character.
    pub terminal_option_as_meta: bool,
    /// "Detect Artifacts Automatically" for the chats no Open WebUI account
    /// keeps (Direct, Hermes, LibreChat): an account's chats follow its own
    /// `detectArtifacts`.
    pub detect_artifacts: bool,
}

impl Default for DesktopPrefs {
    fn default() -> Self {
        Self {
            close_to_menu_bar: false,
            launch_at_login: false,
            quick_ask: true,
            quick_ask_shortcut: DEFAULT_QUICK_ASK_SHORTCUT.into(),
            notify_answers: true,
            notify_channels: true,
            notifications_moved: false,
            terminal_option_as_meta: false,
            detect_artifacts: true,
        }
    }
}

impl DesktopPrefs {
    /// The Quick Ask chord; the default when the stored one is unreadable.
    pub fn quick_ask_stroke(&self) -> crate::keymap::KeyStroke {
        crate::keymap::decode(&self.quick_ask_shortcut)
            .map(|s| crate::keymap::for_os(s, crate::keymap::KeyOs::CURRENT))
            .filter(|s| s.has_modifier())
            .or_else(|| crate::keymap::decode(DEFAULT_QUICK_ASK_SHORTCUT))
            .unwrap_or_else(|| crate::keymap::KeyStroke::new(" ").primary().shift())
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Preferences {
    pub appearance: Appearance,
    /// A catalog locale (`de`, `zh_Hant`); `None` follows the system.
    pub locale: Option<String>,
    /// Shortcut overrides by action name (`newChat` → `mod+n`).
    pub shortcuts: BTreeMap<String, String>,
    /// Menu bar, open at login, Quick Ask, notifications.
    pub desktop: DesktopPrefs,
    /// Sites whose pictures (and PDF previews) in answers load without a
    /// click, by host: Always Load Images from … adds one, Settings › Chats
    /// lists and removes them. Lower case, sorted, no repeats. App-wide,
    /// not per account: a site is trusted or not whichever server's model
    /// linked it, as core keeps look-and-feel settings device-wide.
    pub remote_image_hosts: Vec<String>,
}

/// Reads `path`, or the default when it is missing.
///
/// A value this build cannot read (a setting a newer build added a choice
/// to, or a wrong type) costs only that value: it takes its default, and
/// every other setting is kept. A file that does not parse at all gives the
/// defaults. Either way the file is first copied to `<name>.bad`, so the
/// next save never destroys the only copy.
pub fn load<T: DeserializeOwned + Default>(path: &Path) -> T {
    let Ok(bytes) = std::fs::read(path) else {
        return T::default();
    };
    let e = match serde_json::from_slice(&bytes) {
        Ok(value) => return value,
        Err(e) => e,
    };
    log::warn!(
        "{} is partly unreadable ({e}); keeping what reads",
        path.display()
    );
    let backup = path.with_extension("json.bad");
    if let Err(e) = std::fs::write(&backup, &bytes) {
        log::warn!("{}: {e}", backup.display());
    }
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .ok()
        .and_then(|value| serde_json::from_value(salvage::<T>(&[], &value)?).ok())
        .unwrap_or_default()
}

/// The part of `value` (found at `path` in the file) that reads as `T`:
/// the whole of it when it does, else, for an object, each of its entries
/// that does. Every struct here defaults its missing fields, so a value is
/// tried on its own, nested at its path.
fn salvage<T: DeserializeOwned>(
    path: &[&str],
    value: &serde_json::Value,
) -> Option<serde_json::Value> {
    let nested = path.iter().rev().fold(value.clone(), |inner, key| {
        serde_json::Value::Object([(key.to_string(), inner)].into_iter().collect())
    });
    if serde_json::from_value::<T>(nested).is_ok() {
        return Some(value.clone());
    }
    let serde_json::Value::Object(map) = value else {
        return None;
    };
    let kept = map
        .iter()
        .filter_map(|(key, inner)| {
            let mut at = path.to_vec();
            at.push(key);
            salvage::<T>(&at, inner).map(|v| (key.clone(), v))
        })
        .collect();
    Some(serde_json::Value::Object(kept))
}

/// Writes `value` to `path` atomically (temp file, then rename).
pub fn save<T: Serialize>(path: &Path, value: &T) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut json = serde_json::to_vec_pretty(value).map_err(std::io::Error::other)?;
    json.push(b'\n');
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, json)?;
    std::fs::rename(&tmp, path)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A new, empty folder of this test's own, removed when it drops: never
    /// a folder an earlier run (or another process) left behind.
    fn scratch() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("conduit-prefs-")
            .tempdir()
            .expect("a temporary folder")
    }

    #[test]
    fn round_trips_and_defaults() {
        let scratch = scratch();
        let path = scratch.path().join("desktop-preferences.json");
        assert_eq!(load::<Preferences>(&path), Preferences::default());
        let mut prefs = Preferences::default();
        prefs.appearance.palette = "catppuccin".into();
        prefs.appearance.mode = ThemeMode::Dark;
        prefs.appearance.text_size = Some(16.);
        prefs.locale = Some("de".into());
        prefs.shortcuts.insert("newChat".into(), "mod+n".into());
        save(&path, &prefs).unwrap();
        assert_eq!(load::<Preferences>(&path), prefs);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("\"textSize\": 16.0"), "{text}");
    }

    #[test]
    fn desktop_settings_persist_with_their_defaults() {
        let d = DesktopPrefs::default();
        assert!(!d.close_to_menu_bar && !d.launch_at_login);
        assert!(d.quick_ask && d.notify_answers);
        assert_eq!(
            d.quick_ask_stroke(),
            crate::keymap::KeyStroke::new(" ").primary().shift()
        );
        let scratch = scratch();
        let path = scratch.path().join("desktop-preferences.json");
        let mut prefs = Preferences::default();
        prefs.desktop.close_to_menu_bar = true;
        prefs.desktop.notify_answers = false;
        prefs.desktop.quick_ask_shortcut = "mod+alt+k".into();
        save(&path, &prefs).unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(
            text.contains("\"quickAskShortcut\": \"mod+alt+k\""),
            "{text}"
        );
        let back = load::<Preferences>(&path);
        assert_eq!(back, prefs);
        assert_eq!(
            back.desktop.quick_ask_stroke(),
            crate::keymap::KeyStroke::new("k").primary().alt()
        );
        // A file without the newer desktop settings gets their defaults; a bad
        // chord falls back.
        std::fs::write(
            &path,
            br#"{"locale": "de", "desktop": {"quickAskShortcut": "k"}}"#,
        )
        .unwrap();
        let old = load::<Preferences>(&path);
        assert_eq!(old.locale.as_deref(), Some("de"));
        assert!(old.desktop.quick_ask && old.desktop.notify_answers);
        assert_eq!(
            old.desktop.quick_ask_stroke(),
            crate::keymap::KeyStroke::new(" ").primary().shift()
        );
    }

    #[test]
    fn a_saved_beta_updates_switch_is_ignored() {
        // Releases are stable only: an older build's "Receive beta updates"
        // stays in the file until the next save, and nothing reads it.
        let scratch = scratch();
        let path = scratch.path().join("desktop-preferences.json");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(
            &path,
            br#"{"desktop": {"betaUpdates": true, "closeToMenuBar": true}}"#,
        )
        .unwrap();
        let prefs = load::<Preferences>(&path);
        assert!(prefs.desktop.close_to_menu_bar);
        save(&path, &prefs).unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.contains("betaUpdates"), "{text}");
    }

    #[test]
    fn unreadable_files_give_defaults() {
        let scratch = scratch();
        let path = scratch.path().join("window-state.json");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"{not json").unwrap();
        assert_eq!(load::<WindowState>(&path), WindowState::default());
        // Unknown fields and missing ones are fine.
        std::fs::write(&path, br#"{"width": 900, "future": 1}"#).unwrap();
        let s = load::<WindowState>(&path);
        assert_eq!(s.width, 900.);
        assert_eq!(s.height, 860.);
        assert!(s.sidebar_visible);
    }

    #[test]
    fn a_value_this_build_cannot_read_costs_only_that_value() {
        // A newer build's choices and a wrong type, among good settings.
        let scratch = scratch();
        let path = scratch.path().join("desktop-preferences.json");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let text = br#"{
            "appearance": {"palette": "claude", "mode": "sepia", "density": "large"},
            "locale": "de",
            "shortcuts": {"newChat": "mod+n", "search": 7},
            "desktop": {"quickAsk": "yes", "notifyAnswers": false, "launchAtLogin": true}
        }"#;
        std::fs::write(&path, text).unwrap();
        let prefs = load::<Preferences>(&path);
        assert_eq!(prefs.appearance.palette, "claude");
        assert_eq!(prefs.appearance.mode, ThemeMode::System);
        assert_eq!(prefs.appearance.density, DensityChoice::Comfortable);
        assert_eq!(prefs.locale.as_deref(), Some("de"));
        assert_eq!(
            prefs.shortcuts,
            BTreeMap::from([("newChat".to_string(), "mod+n".to_string())])
        );
        // The struct's own default, not the type's.
        assert!(prefs.desktop.quick_ask);
        assert!(!prefs.desktop.notify_answers);
        assert!(prefs.desktop.launch_at_login);
        // The file as it was, kept beside it.
        assert_eq!(
            std::fs::read(path.with_extension("json.bad")).unwrap(),
            text.to_vec()
        );
    }

    #[test]
    fn the_window_to_open_first_is_the_one_fronted_last() {
        // A first run: the setup window.
        assert!(!WindowState::default().opens_main());
        // A file from before the setup window, with a saved frame: main.
        let old: WindowState =
            serde_json::from_str(r#"{"x":10,"y":20,"width":1280,"height":860}"#).unwrap();
        assert!(old.opens_main());
        // Signed out last time, whatever the frame says: setup.
        let out: WindowState = serde_json::from_str(r#"{"x":10,"y":20,"lastMain":false}"#).unwrap();
        assert!(!out.opens_main());
        let back = serde_json::to_string(&out).unwrap();
        assert!(back.contains(r#""lastMain":false"#), "{back}");
    }

    #[test]
    fn window_state_respects_the_minimum() {
        let s = WindowState {
            width: 100.,
            height: f32::NAN,
            x: Some(f32::INFINITY),
            ..Default::default()
        }
        .sanitized();
        assert_eq!((s.width, s.height), (720., 860.));
        assert_eq!(s.x, None);
    }

    /// The sidebar's width: a kept one within 220–480 (clamped there), else
    /// the density's default; a window too narrow for it shows less, so the
    /// content keeps its room, and the kept width is never changed by that.
    #[test]
    fn the_sidebar_width_is_kept_within_its_range_and_leaves_the_content_room() {
        let wide = 1280.;
        // (kept, default, window) → shown
        let table = [
            (None, 260., wide, 260.),
            (None, 276., wide, 276.),
            (Some(300.), 260., wide, 300.),
            (Some(100.), 260., wide, SIDEBAR_MIN_WIDTH),
            (Some(900.), 260., wide, SIDEBAR_MAX_WIDTH),
            // The window's minimum leaves the content what it always had
            // beside the widest default (720 − 276).
            (Some(480.), 260., 720., 276.),
            (None, 276., 720., 276.),
            (Some(400.), 260., 800., 356.),
        ];
        for (kept, default, window, shown) in table {
            assert_eq!(
                sidebar_width(kept, default, window),
                shown,
                "{kept:?} {default} {window}"
            );
        }
        assert_eq!(sidebar_max_width(wide), SIDEBAR_MAX_WIDTH);
        assert_eq!(sidebar_max_width(720.), 276.);
    }

    /// A kept width reads and writes; files from before it (0.2.0, 0.2.1,
    /// 0.2.2) mean the default; one outside the range loads clamped, and one
    /// that is no number at all means the default.
    #[test]
    fn window_state_keeps_the_sidebar_width_and_older_files_mean_the_default() {
        let older: WindowState = serde_json::from_str(
            r#"{"x":10,"y":20,"width":1280,"height":860,"sidebarVisible":true,
                "sidePaneOpen":false,"sidePaneWidth":440,"lastMain":true}"#,
        )
        .unwrap();
        assert_eq!(older.sanitized().sidebar_width, None);
        let kept: WindowState = serde_json::from_str(r#"{"sidebarWidth":320}"#).unwrap();
        assert_eq!(kept.clone().sanitized().sidebar_width, Some(320.));
        let back = serde_json::to_string(&kept).unwrap();
        assert!(back.contains(r#""sidebarWidth":320.0"#), "{back}");
        let edited: WindowState = serde_json::from_str(r#"{"sidebarWidth":2000}"#).unwrap();
        assert_eq!(edited.sanitized().sidebar_width, Some(SIDEBAR_MAX_WIDTH));
        let narrow: WindowState = serde_json::from_str(r#"{"sidebarWidth":10}"#).unwrap();
        assert_eq!(narrow.sanitized().sidebar_width, Some(SIDEBAR_MIN_WIDTH));
        let broken = WindowState {
            sidebar_width: Some(f32::NAN),
            ..Default::default()
        };
        assert_eq!(broken.sanitized().sidebar_width, None);
    }

    #[test]
    fn conduit_is_the_default_and_a_stored_zai_moves_to_it() {
        assert_eq!(Appearance::default().palette, "conduit");
        let old: Appearance = serde_json::from_str(r#"{"palette":"zai","mode":"dark"}"#).unwrap();
        assert_eq!(old.palette, "conduit");
        assert_eq!(old.mode, ThemeMode::Dark);
        let kept: Appearance = serde_json::from_str(r#"{"palette":"claude"}"#).unwrap();
        assert_eq!(kept.palette, "claude");
    }

    /// The redesign's densities: both stored values of the old pair
    /// ("compact", 14 / 28, and "comfortable", 15 / 32) read as the new
    /// default, Standard (15 / 32), so nobody lands on the phone's sizes
    /// without choosing them; the new Comfortable (17 / 44) is stored as
    /// "large"; a value this build does not know is the default, and the
    /// settings beside it are kept.
    #[test]
    fn stored_densities_map_onto_the_redesigns_two() {
        let read = |v: &str| {
            serde_json::from_str::<Appearance>(&format!(r#"{{"density":"{v}"}}"#))
                .unwrap()
                .density
        };
        assert_eq!(read("compact"), DensityChoice::Standard);
        assert_eq!(read("comfortable"), DensityChoice::Standard);
        assert_eq!(read("standard"), DensityChoice::Standard);
        assert_eq!(read("large"), DensityChoice::Comfortable);
        assert_eq!(Appearance::default().density, DensityChoice::Standard);
        assert_eq!(
            serde_json::to_value(DensityChoice::Standard).unwrap(),
            "standard"
        );
        assert_eq!(
            serde_json::to_value(DensityChoice::Comfortable).unwrap(),
            "large"
        );
        let scratch = scratch();
        let path = scratch.path().join("desktop-preferences.json");
        std::fs::write(
            &path,
            br#"{"appearance": {"palette": "claude", "density": "huge"}}"#,
        )
        .unwrap();
        let prefs = load::<Preferences>(&path);
        assert_eq!(prefs.appearance.density, DensityChoice::Standard);
        assert_eq!(prefs.appearance.palette, "claude");
    }

    #[test]
    fn text_size_follows_density_until_set() {
        let mut a = Appearance::default();
        assert_eq!(a.effective_text_size(), 15.);
        a.density = DensityChoice::Comfortable;
        assert_eq!(a.effective_text_size(), 17.);
        a.text_size = Some(40.);
        assert_eq!(a.effective_text_size(), TEXT_SIZE_MAX);
    }
}

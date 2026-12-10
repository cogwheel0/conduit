//! The app's design choices, as switchable preferences.
//!
//! Each enum is one checkpoint the user decides; the gallery renders them as
//! `--variant key=value`. Once a value is locked the losing branch can go,
//! but until then every view reads its choice from [`DesignPrefs`].

use std::fmt;

/// Sidebar backdrop: `sidebar=material|surface`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum SidebarStyle {
    /// An NSVisualEffectView (Sidebar material) behind a transparent sidebar.
    #[default]
    Material,
    /// The palette's opaque `sidebarBackground`.
    Surface,
}

/// What colours selection and focus: `accent=mono|system`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AccentPolicy {
    /// The palette only: monochrome on Conduit's own palette.
    #[default]
    Mono,
    /// The macOS accent colour, for selection and focus only.
    System,
}

/// How user messages look: `user=bubble|plain`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum UserMessageStyle {
    /// Right-aligned bubbles, as on the phone.
    #[default]
    Bubble,
    /// Left-aligned like the reply, under a small "You" label.
    Plain,
}

/// Row height and body size: `density=standard|comfortable`.
///
/// The redesign's two densities (SPEC.md calls the first "Compact"; the
/// app calls it Standard, since the 14 / 28 density that was called
/// Compact is gone). The gallery still reads `density=compact` as
/// Standard.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Density {
    /// 32 pt rows, 15 pt body: sized for a pointer, as the Mac's own apps.
    #[default]
    Standard,
    /// The phone's sizes: 44 pt rows, 17 pt body.
    Comfortable,
}

/// Toolbar contents: `toolbar=pill|model|title`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum ToolbarLayout {
    /// The phone's header: a centred capsule with the chat's title over the
    /// model, which opens the model picker.
    #[default]
    Pill,
    /// The model picker leads the toolbar; the chat title follows, muted.
    Model,
    /// The chat title in the toolbar; the model picker in the composer footer.
    Title,
}

/// One choice per open design question. `Default` is the baseline:
/// material, mono, bubble, standard, pill.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct DesignPrefs {
    pub sidebar: SidebarStyle,
    pub accent: AccentPolicy,
    pub user_message: UserMessageStyle,
    pub density: Density,
    pub toolbar: ToolbarLayout,
}

/// The variant keys, in the order the gallery lists them.
pub const VARIANT_KEYS: &[&str] = &["sidebar", "accent", "user", "density", "toolbar"];

impl DesignPrefs {
    /// These prefs as `mac` or another OS draws them: off the Mac nothing
    /// shows through a material sidebar, so it is the palette's solid one
    /// (whose list ends are painted).
    pub fn for_os(mut self, mac: bool) -> Self {
        if !mac {
            self.sidebar = SidebarStyle::Surface;
        }
        self
    }

    /// Applies one `key=value` pair.
    pub fn set(&mut self, key: &str, value: &str) -> Result<(), String> {
        let bad = || format!("unknown value {value:?} for {key}");
        match key {
            "sidebar" => {
                self.sidebar = match value {
                    "material" => SidebarStyle::Material,
                    "surface" => SidebarStyle::Surface,
                    _ => return Err(bad()),
                }
            }
            "accent" => {
                self.accent = match value {
                    "mono" => AccentPolicy::Mono,
                    "system" => AccentPolicy::System,
                    _ => return Err(bad()),
                }
            }
            "user" => {
                self.user_message = match value {
                    "bubble" => UserMessageStyle::Bubble,
                    "plain" => UserMessageStyle::Plain,
                    _ => return Err(bad()),
                }
            }
            "density" => {
                self.density = match value {
                    "standard" | "compact" => Density::Standard,
                    "comfortable" => Density::Comfortable,
                    _ => return Err(bad()),
                }
            }
            "toolbar" => {
                self.toolbar = match value {
                    "pill" => ToolbarLayout::Pill,
                    "model" => ToolbarLayout::Model,
                    "title" => ToolbarLayout::Title,
                    _ => return Err(bad()),
                }
            }
            _ => return Err(format!("unknown variant key {key:?}")),
        }
        Ok(())
    }

    /// Parses `key=value,key=value`. An empty string is the baseline.
    pub fn parse(spec: &str) -> Result<Self, String> {
        let mut prefs = Self::default();
        for pair in spec.split(',').map(str::trim).filter(|p| !p.is_empty()) {
            let (key, value) = pair
                .split_once('=')
                .ok_or_else(|| format!("expected key=value, got {pair:?}"))?;
            prefs.set(key.trim(), value.trim())?;
        }
        Ok(prefs)
    }

    /// The value of one key, as the gallery spells it.
    pub fn get(&self, key: &str) -> Option<&'static str> {
        Some(match key {
            "sidebar" => match self.sidebar {
                SidebarStyle::Material => "material",
                SidebarStyle::Surface => "surface",
            },
            "accent" => match self.accent {
                AccentPolicy::Mono => "mono",
                AccentPolicy::System => "system",
            },
            "user" => match self.user_message {
                UserMessageStyle::Bubble => "bubble",
                UserMessageStyle::Plain => "plain",
            },
            "density" => match self.density {
                Density::Standard => "standard",
                Density::Comfortable => "comfortable",
            },
            "toolbar" => match self.toolbar {
                ToolbarLayout::Pill => "pill",
                ToolbarLayout::Model => "model",
                ToolbarLayout::Title => "title",
            },
            _ => return None,
        })
    }

    /// The other value of a two-way key (what the gallery varies).
    pub fn alternate(key: &str) -> Option<&'static str> {
        let baseline = Self::default();
        Some(match (key, baseline.get(key)?) {
            ("sidebar", _) => "surface",
            ("accent", _) => "system",
            ("user", _) => "plain",
            ("density", _) => "comfortable",
            ("toolbar", _) => "model",
            _ => return None,
        })
    }

    /// Keys whose value differs from the baseline.
    pub fn changed_keys(&self) -> Vec<&'static str> {
        let base = Self::default();
        VARIANT_KEYS
            .iter()
            .copied()
            .filter(|k| self.get(k) != base.get(k))
            .collect()
    }
}

impl fmt::Display for DesignPrefs {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let parts: Vec<String> = VARIANT_KEYS
            .iter()
            .map(|k| format!("{k}={}", self.get(k).unwrap_or("?")))
            .collect();
        f.write_str(&parts.join(","))
    }
}

/// Sizes that follow [`Density`], in points (SPEC.md §1 Type and §3, as
/// `Standard / Comfortable`). Settings has one density, so the sizes its
/// pages read (`control`, `small`, `caption`, `control_height`) are the
/// same in both.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Metrics {
    /// Sidebar, list, menu and palette rows (32 / 44).
    pub row_height: f32,
    /// Folder rows in the sidebar's tree (32 / 48).
    pub folder_row_height: f32,
    /// Message and composer text (15 / 17).
    pub body: f32,
    /// Message line height, as a multiple of `body` (1.5 / 1.29).
    pub leading: f32,
    /// Sidebar row and destination titles (14 / 17).
    pub row_title: f32,
    /// A row's trailing date or count (12 / 15).
    pub row_meta: f32,
    /// Collapsible section headings in the sidebar (12 / 15, semibold).
    pub section: f32,
    /// A section heading's height (28 / 36).
    pub section_height: f32,
    /// Buttons, form labels, Settings rows (macOS controls are 13 pt).
    pub control: f32,
    /// Secondary lines: dates in Settings, explanations, hints (12).
    pub small: f32,
    /// Micro labels and badges (11).
    pub caption: f32,
    /// Code blocks (13 / 14).
    pub code: f32,
    /// Standard control height: buttons, text fields (28).
    pub control_height: f32,
    /// Default width of the main window's sidebar (280 / 300).
    pub sidebar_width: f32,
    /// A round glass button and its glyph (32 and 16 / 36 and 18).
    pub glass_button: f32,
    pub glass_glyph: f32,
    /// The send disc (28 / 30).
    pub disc: f32,
    /// The header's title over its model line (13 over 11 / 15 over 12).
    pub title: f32,
    pub model_line: f32,
    /// The composer on one line (44 / 54).
    pub composer_height: f32,
    /// The composer capsule's padding around its row (6 / 11): with the
    /// row's 32 pt controls, 44 / 54 tall on one line.
    pub composer_padding: f32,
    /// The user's bubble: its padding above and below the text (8 / 9;
    /// 12 at the sides in both) and the widest its text runs (440 / 480).
    pub bubble_padding_y: f32,
    pub bubble_text_width: f32,
}

impl Metrics {
    pub fn for_density(density: Density) -> Self {
        match density {
            Density::Standard => Self {
                row_height: 32.,
                folder_row_height: 32.,
                body: 15.,
                leading: 1.5,
                row_title: 14.,
                row_meta: 12.,
                section: 12.,
                section_height: 28.,
                control: 13.,
                small: 12.,
                caption: 11.,
                code: 13.,
                control_height: 28.,
                sidebar_width: 280.,
                glass_button: 32.,
                glass_glyph: 16.,
                disc: 28.,
                title: 13.,
                model_line: 11.,
                composer_height: 44.,
                composer_padding: 6.,
                bubble_padding_y: 8.,
                bubble_text_width: 440.,
            },
            Density::Comfortable => Self {
                row_height: 44.,
                folder_row_height: 48.,
                body: 17.,
                leading: 1.29,
                row_title: 17.,
                row_meta: 15.,
                section: 15.,
                section_height: 36.,
                code: 14.,
                sidebar_width: 300.,
                glass_button: 36.,
                glass_glyph: 18.,
                disc: 30.,
                title: 15.,
                model_line: 12.,
                composer_height: 54.,
                composer_padding: 11.,
                bubble_padding_y: 9.,
                bubble_text_width: 480.,
                ..Self::for_density(Density::Standard)
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn baseline_round_trips() {
        let base = DesignPrefs::default();
        assert_eq!(
            base.to_string(),
            "sidebar=material,accent=mono,user=bubble,density=standard,toolbar=pill"
        );
        assert_eq!(DesignPrefs::parse(&base.to_string()).unwrap(), base);
        assert!(base.changed_keys().is_empty());
    }

    #[test]
    fn each_alternate_changes_exactly_one_key() {
        for key in VARIANT_KEYS {
            let alt = DesignPrefs::alternate(key).unwrap();
            let prefs = DesignPrefs::parse(&format!("{key}={alt}")).unwrap();
            assert_eq!(prefs.changed_keys(), vec![*key]);
        }
    }

    #[test]
    fn the_old_compact_spelling_reads_as_standard() {
        assert_eq!(
            DesignPrefs::parse("density=compact").unwrap().density,
            Density::Standard
        );
    }

    #[test]
    fn rejects_unknown_keys_and_values() {
        assert!(DesignPrefs::parse("sidebar=glass").is_err());
        assert!(DesignPrefs::parse("colour=red").is_err());
        assert!(DesignPrefs::parse("sidebar").is_err());
    }
}

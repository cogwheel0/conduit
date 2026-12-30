//! The menu-bar item (`tray-icon`, pinned exactly): Open Conduit, New Chat,
//! Voice Call, Quick Ask, Settings…, Conduit Help, Quit. It shows while "Close to menu bar" is on, and
//! during a voice call, which it shows: the time beside the icon, and the
//! call's state, Show Call and End Call at the top of its menu.
//!
//! The icon is the brand mark (`components/assets/brand/mark.svg`, the hub
//! on the app icons) drawn as a monochrome template image, so macOS tints
//! it for the menu bar's appearance.

use tray_icon::menu::accelerator::Accelerator;
use tray_icon::menu::{Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};

use crate::keymap::KeyStroke;
use tray_icon::{Icon, TrayIcon, TrayIconBuilder};

/// What a menu item asks for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrayCommand {
    Open,
    NewChat,
    /// Left out while the account may not call.
    VoiceCall,
    QuickAsk,
    Settings,
    /// The Help menu's: the app has no menus at the top while this item keeps
    /// it out of the Dock.
    Help,
    Quit,
    /// The call's chat, with its strip open.
    ShowCall,
    EndCall,
}

impl TrayCommand {
    const ALL: [Self; 7] = [
        Self::Open,
        Self::NewChat,
        Self::VoiceCall,
        Self::QuickAsk,
        Self::Settings,
        Self::Help,
        Self::Quit,
    ];

    fn id(self) -> &'static str {
        match self {
            Self::Open => "conduit-open",
            Self::NewChat => "conduit-new-chat",
            Self::VoiceCall => "conduit-voice-call",
            Self::QuickAsk => "conduit-quick-ask",
            Self::Settings => "conduit-settings",
            Self::Help => "conduit-help",
            Self::Quit => "conduit-quit",
            Self::ShowCall => "conduit-show-call",
            Self::EndCall => "conduit-end-call",
        }
    }

    /// The command a menu event names.
    pub fn from_event(event: &MenuEvent) -> Option<Self> {
        Self::ALL
            .into_iter()
            .chain([Self::ShowCall, Self::EndCall])
            .find(|c| event.id == MenuId::new(c.id()))
    }
}

/// The menu's words, localized by the caller.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrayLabels {
    pub open: String,
    pub new_chat: String,
    /// None while the account may not call.
    pub voice_call: Option<String>,
    pub quick_ask: String,
    pub settings: String,
    pub help: String,
    pub quit: String,
    /// The item's tooltip and accessibility title.
    pub tooltip: String,
    /// The chords the menu shows beside New Chat and Quick Ask (they follow
    /// Settings › Keyboard and the Quick Ask shortcut).
    pub new_chat_keys: Option<KeyStroke>,
    pub quick_ask_keys: Option<KeyStroke>,
}

/// A voice call, as the item shows it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrayCall {
    /// "Listening · 1:23", the menu's first line.
    pub status: String,
    /// "1:23", beside the icon.
    pub time: String,
    pub show: String,
    pub end: String,
}

/// The call's lines at the top of the menu.
struct CallItems {
    status: MenuItem,
    show: MenuItem,
    end: MenuItem,
    separator: PredefinedMenuItem,
}

pub struct MenuBarItem {
    tray: TrayIcon,
    menu: Menu,
    items: Vec<(TrayCommand, MenuItem)>,
    call: Option<CallItems>,
}

impl MenuBarItem {
    /// Installs the item (main thread).
    pub fn new(labels: &TrayLabels) -> Result<Self, String> {
        let menu = Menu::new();
        let items: Vec<(TrayCommand, MenuItem)> = TrayCommand::ALL
            .into_iter()
            .map(|c| {
                let item =
                    MenuItem::with_id(c.id(), label(labels, c), true, accelerator(labels, c));
                (c, item)
            })
            .collect();
        for (i, (command, item)) in items.iter().enumerate() {
            // Settings… and Quit each start a group, as the app menu has them.
            if matches!(command, TrayCommand::Settings | TrayCommand::Quit) && i > 0 {
                menu.append(&PredefinedMenuItem::separator())
                    .map_err(|e| e.to_string())?;
            }
            if *command != TrayCommand::VoiceCall || labels.voice_call.is_some() {
                menu.append(item).map_err(|e| e.to_string())?;
            }
        }
        let icon =
            Icon::from_rgba(template_icon(ICON_PX), ICON_PX, ICON_PX).map_err(|e| e.to_string())?;
        let tray = TrayIconBuilder::new()
            .with_id("conduit")
            .with_menu(Box::new(menu.clone()))
            .with_icon_templated(icon)
            .with_tooltip(&labels.tooltip)
            .build()
            .map_err(|e| e.to_string())?;
        Ok(Self {
            tray,
            menu,
            items,
            call: None,
        })
    }

    /// Shows the call `call` (its time beside the icon, its lines at the
    /// top of the menu), or that there is none.
    pub fn set_call(&mut self, call: Option<&TrayCall>) {
        match (call, self.call.as_ref()) {
            (Some(call), Some(items)) => {
                items.status.set_text(&call.status);
                items.show.set_text(&call.show);
                items.end.set_text(&call.end);
                self.tray.set_title(Some(&call.time));
            }
            (Some(call), None) => {
                let items = CallItems {
                    status: MenuItem::with_id("conduit-call-status", &call.status, false, None),
                    show: MenuItem::with_id(TrayCommand::ShowCall.id(), &call.show, true, None),
                    end: MenuItem::with_id(TrayCommand::EndCall.id(), &call.end, true, None),
                    separator: PredefinedMenuItem::separator(),
                };
                let _ = self.menu.insert(&items.status, 0);
                let _ = self.menu.insert(&items.show, 1);
                let _ = self.menu.insert(&items.end, 2);
                let _ = self.menu.insert(&items.separator, 3);
                self.tray.set_title(Some(&call.time));
                self.call = Some(items);
            }
            (None, Some(_)) => {
                if let Some(items) = self.call.take() {
                    let _ = self.menu.remove(&items.status);
                    let _ = self.menu.remove(&items.show);
                    let _ = self.menu.remove(&items.end);
                    let _ = self.menu.remove(&items.separator);
                }
                self.tray.set_title(None::<&str>);
            }
            (None, None) => {}
        }
    }

    /// Whether it shows a call (E2E).
    pub fn shows_call(&self) -> bool {
        self.call.is_some()
    }

    /// New words (the language changed) or chords (a shortcut changed).
    pub fn relabel(&self, labels: &TrayLabels) {
        for (command, item) in &self.items {
            item.set_text(label(labels, *command));
            let _ = item.set_accelerator(accelerator(labels, *command));
        }
        self.offer_voice_call(labels.voice_call.is_some());
        let _ = self.tray.set_tooltip(Some(&labels.tooltip));
    }

    /// Puts Voice Call after New Chat, or takes it out.
    fn offer_voice_call(&self, offered: bool) {
        let at = |command| {
            let (_, item) = self.items.iter().find(|(c, _)| *c == command)?;
            let items = self.menu.items();
            Some((item, items.iter().position(|i| i.id() == item.id())))
        };
        let (Some((call, there)), Some((_, Some(new_chat)))) =
            (at(TrayCommand::VoiceCall), at(TrayCommand::NewChat))
        else {
            return;
        };
        let _ = match (offered, there) {
            (true, None) => self.menu.insert(call, new_chat + 1),
            (false, Some(_)) => self.menu.remove(call),
            _ => Ok(()),
        };
    }

    /// Whether the item is on screen (it has a frame in the menu bar).
    pub fn is_visible(&self) -> bool {
        self.tray.rect().is_some()
    }

    /// The item itself (reference-counted), to open its menu as a click
    /// does (`TrayIcon::show_menu`) outside any GPUI borrow: the menu's
    /// tracking loop holds the main thread (the capture harness).
    pub fn icon(&self) -> TrayIcon {
        self.tray.clone()
    }
}

/// The chord shown beside `command`, as the app's own menus show it: New
/// Chat and Quick Ask follow their shortcuts, Settings… is ⌘, and Quit ⌘Q.
fn accelerator(labels: &TrayLabels, command: TrayCommand) -> Option<Accelerator> {
    let stroke = match command {
        TrayCommand::Open
        | TrayCommand::VoiceCall
        | TrayCommand::Help
        | TrayCommand::ShowCall
        | TrayCommand::EndCall => return None,
        TrayCommand::NewChat => labels.new_chat_keys.clone()?,
        TrayCommand::QuickAsk => labels.quick_ask_keys.clone()?,
        TrayCommand::Settings => KeyStroke::new(",").primary(),
        TrayCommand::Quit => KeyStroke::new("q").primary(),
    };
    accelerator_text(&stroke)?.parse().ok()
}

/// `stroke` in the menu library's syntax (`Shift+Cmd+Space`), or `None`
/// for a key it cannot name.
pub fn accelerator_text(stroke: &KeyStroke) -> Option<String> {
    let key = match stroke.key.as_str() {
        " " | "space" => "Space".to_string(),
        "," => "Comma".to_string(),
        "." => "Period".to_string(),
        ";" => "Semicolon".to_string(),
        "/" => "Slash".to_string(),
        "escape" => "Escape".to_string(),
        "enter" => "Enter".to_string(),
        "backspace" => "Backspace".to_string(),
        "tab" => "Tab".to_string(),
        k if k.len() == 1 && k.chars().all(|c| c.is_ascii_alphanumeric()) => k.to_uppercase(),
        _ => return None,
    };
    let mut parts = vec![];
    if stroke.ctrl {
        parts.push("Control");
    }
    if stroke.alt {
        parts.push("Alt");
    }
    if stroke.shift {
        parts.push("Shift");
    }
    if stroke.primary {
        parts.push("Cmd");
    }
    Some(format!(
        "{}{}{key}",
        parts.join("+"),
        if parts.is_empty() { "" } else { "+" }
    ))
}

fn label(labels: &TrayLabels, command: TrayCommand) -> &str {
    match command {
        TrayCommand::Open => &labels.open,
        TrayCommand::NewChat => &labels.new_chat,
        TrayCommand::VoiceCall => labels.voice_call.as_deref().unwrap_or_default(),
        TrayCommand::QuickAsk => &labels.quick_ask,
        TrayCommand::Settings => &labels.settings,
        TrayCommand::Help => &labels.help,
        TrayCommand::Quit => &labels.quit,
        TrayCommand::ShowCall | TrayCommand::EndCall => "",
    }
}

/// The icon's size in pixels: an 18 pt menu-bar icon at 2×.
pub const ICON_PX: u32 = 36;

/// The space left clear around the mark on each side, in pixels at
/// [`ICON_PX`] (scaled with the size): the hub then stands as tall as the
/// system's own menu-bar symbols (about 13 pt).
const ICON_PADDING_PX: u32 = 4;

/// The mark as RGBA: black, with coverage in alpha (a template image),
/// rasterised from the app's own `mark.svg` inside [`ICON_PADDING_PX`] and
/// centred by its ink (the glyph sits a little high in its box).
pub fn template_icon(size: u32) -> Vec<u8> {
    use conduit_components::assets::{BRAND_MARK, ConduitAssets};
    use gpui_kit::{AssetSource as _, DevicePixels, SvgRenderer, SvgSize, size as px_size};

    let mut rgba = vec![0u8; (size * size * 4) as usize];
    let pad = (ICON_PADDING_PX * size).div_ceil(ICON_PX);
    let inner = size.saturating_sub(2 * pad);
    let Some(svg) = ConduitAssets.load(BRAND_MARK).ok().flatten() else {
        return rgba;
    };
    let renderer = SvgRenderer::new(std::sync::Arc::new(()));
    let side = DevicePixels(inner as i32);
    let Ok(image) = renderer
        .parse_svg(&svg)
        .and_then(|tree| renderer.render_parsed(&tree, SvgSize::ExactSize(px_size(side, side))))
    else {
        return rgba;
    };
    let Some(bgra) = image.as_bytes(0) else {
        return rgba;
    };
    // The ink's bounds in the rendered square, to centre it in the icon.
    let alpha = |x: u32, y: u32| bgra[((y * inner + x) * 4 + 3) as usize];
    let inked_rows: Vec<u32> = (0..inner)
        .filter(|&y| (0..inner).any(|x| alpha(x, y) > 0))
        .collect();
    let inked_cols: Vec<u32> = (0..inner)
        .filter(|&x| (0..inner).any(|y| alpha(x, y) > 0))
        .collect();
    let (Some(&top), Some(&bottom), Some(&left), Some(&right)) = (
        inked_rows.first(),
        inked_rows.last(),
        inked_cols.first(),
        inked_cols.last(),
    ) else {
        return rgba;
    };
    let dx = (size - (right - left + 1)) / 2;
    let dy = (size - (bottom - top + 1)) / 2;
    for y in top..=bottom {
        for x in left..=right {
            let (ox, oy) = (x - left + dx, y - top + dy);
            rgba[((oy * size + ox) * 4 + 3) as usize] = alpha(x, y);
        }
    }
    rgba
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_menu_shows_the_chords_the_app_menus_do() {
        let text = |s: KeyStroke| accelerator_text(&s);
        assert_eq!(
            text(KeyStroke::new("n").primary()).as_deref(),
            Some("Cmd+N")
        );
        assert_eq!(
            text(KeyStroke::new(" ").primary().shift()).as_deref(),
            Some("Shift+Cmd+Space")
        );
        assert_eq!(
            text(KeyStroke::new(",").primary()).as_deref(),
            Some("Cmd+Comma")
        );
        assert_eq!(
            text(KeyStroke::new("s").primary().ctrl()).as_deref(),
            Some("Control+Cmd+S")
        );
        assert_eq!(text(KeyStroke::new("arrowup")), None);
        // Every one the menu uses parses.
        for s in [
            KeyStroke::new("n").primary(),
            KeyStroke::new(" ").primary().shift(),
            KeyStroke::new(",").primary(),
            KeyStroke::new("q").primary(),
        ] {
            let parsed: Result<Accelerator, _> = text(s.clone()).unwrap().parse();
            assert!(parsed.is_ok(), "{s:?}");
        }
    }

    fn alpha(icon: &[u8], size: u32, x: u32, y: u32) -> u8 {
        icon[((y * size + x) * 4 + 3) as usize]
    }

    #[test]
    fn the_icon_is_the_mark_in_black_on_clear_inside_its_padding() {
        for size in [ICON_PX, ICON_PX / 2] {
            let icon = template_icon(size);
            assert_eq!(icon.len(), (size * size * 4) as usize);
            // Only alpha carries the shape: a template image is black.
            assert!(icon.chunks(4).all(|p| p[0] == 0 && p[1] == 0 && p[2] == 0));
            // Nothing is drawn in the padding; the mark fills what is left
            // edge to edge across, and is centred.
            let pad = (ICON_PADDING_PX * size).div_ceil(ICON_PX);
            let inked = |x: u32, y: u32| alpha(&icon, size, x, y) > 0;
            let ink_x: Vec<u32> = (0..size)
                .filter(|&x| (0..size).any(|y| inked(x, y)))
                .collect();
            let ink_y: Vec<u32> = (0..size)
                .filter(|&y| (0..size).any(|x| inked(x, y)))
                .collect();
            assert_eq!(
                (ink_x[0], *ink_x.last().unwrap()),
                (pad, size - 1 - pad),
                "{size}"
            );
            let (top, bottom) = (ink_y[0], *ink_y.last().unwrap());
            assert!(top >= pad && bottom < size - pad, "{size}");
            assert!(top.abs_diff(size - 1 - bottom) <= 1, "{size}");
            // A drawn glyph, not a filled square.
            let share =
                icon.chunks(4).filter(|p| p[3] > 128).count() as f64 / f64::from(size * size);
            assert!((0.15..0.45).contains(&share), "{size}: {share}");
            // The hub's centre is solid; the space between its top and
            // left nodes is clear.
            let mid = size / 2;
            assert!(alpha(&icon, size, mid, mid) > 200, "{size}");
            assert!(alpha(&icon, size, size / 4, size / 4 + 1) < 50, "{size}");
        }
    }
}

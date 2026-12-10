//! A shortcut field, as System Settings › Keyboard Shortcuts draws one: the
//! chord as key-caps; a click (or Space with it focused) starts
//! listening, the field showing "Type Shortcut" in its ring until keys are
//! pressed or Esc cancels.

use gpui_kit::prelude::*;
use gpui_kit::{App, ElementId, Role, SharedString, Window, div, px};

use crate::theme::{ActiveConduitTheme, with_alpha};
use crate::views::focus::{ControlExt as _, Ring, pressed_fill, ring_overlay};
use crate::views::kit::{ClickHandler, on_click_or_noop};

/// The field's width: room for a four-modifier chord.
pub const SHORTCUT_FIELD_WIDTH: f32 = 104.;

/// How much of an editable keycap's fill and edge a fixed one keeps.
pub const FIXED_ALPHA: f32 = 0.5;

#[derive(IntoElement)]
pub struct ShortcutField {
    id: ElementId,
    keys: SharedString,
    label: SharedString,
    placeholder: SharedString,
    recording: bool,
    disabled: bool,
    fixed: bool,
    on_click: Option<ClickHandler>,
}

impl ShortcutField {
    /// `keys` as menus write them (`⌃⌘S`); `label` is what VoiceOver reads
    /// ("Change the shortcut for New Chat"); `placeholder` shows while it
    /// listens.
    pub fn new(
        id: impl Into<ElementId>,
        keys: impl Into<SharedString>,
        label: impl Into<SharedString>,
        placeholder: impl Into<SharedString>,
    ) -> Self {
        Self {
            id: id.into(),
            keys: keys.into(),
            label: label.into(),
            placeholder: placeholder.into(),
            recording: false,
            disabled: false,
            fixed: false,
            on_click: None,
        }
    }
    pub fn recording(mut self, recording: bool) -> Self {
        self.recording = recording;
        self
    }
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    /// A chord that can't be changed (a menu's standard one): the same
    /// keycap, dimmed, with nothing to click, so every shortcut in the list
    /// reads as one kind of thing and the fixed ones as set.
    pub fn fixed(mut self, fixed: bool) -> Self {
        self.fixed = fixed;
        self
    }
    pub fn on_click(mut self, handler: ClickHandler) -> Self {
        self.on_click = Some(handler);
        self
    }
}

/// A chord as the key-caps that draw it, one per key: the Mac's symbols
/// (`⇧⌘O` → `⇧`, `⌘`, `O`), or the PC's `+`-joined names (`Ctrl+Shift+O`
/// → `Ctrl`, `Shift`, `O`; `Ctrl++` → `Ctrl`, `+`). A range (`⌘1–⌘8`)
/// keeps its dash as a cap-less separator, returned as `"–"`.
pub fn chord_caps(keys: &str) -> Vec<String> {
    const MODIFIERS: [char; 5] = ['⌃', '⌥', '⇧', '⌘', '\u{1F310}'];
    let keys = keys.trim();
    if keys.is_empty() {
        return vec![];
    }
    // A range only between two whole chords (`⌘1–⌘8`): a saved `⌘–` is
    // the en-dash key itself.
    if let Some((from, to)) = range(keys) {
        let mut out = chord_caps(from);
        out.push("\u{2013}".into());
        out.extend(chord_caps(to));
        return out;
    }
    // The Mac's symbols lead: each is a cap, and what follows is the key,
    // whatever it is (`⌘+` is Zoom In, the plus key itself).
    if keys.starts_with(MODIFIERS) {
        let mut out: Vec<String> = vec![];
        let mut rest = keys;
        while let Some(c) = rest.chars().next().filter(|c| MODIFIERS.contains(c)) {
            out.push(c.to_string());
            rest = &rest[c.len_utf8()..];
        }
        if !rest.is_empty() {
            out.push(rest.to_string());
        }
        return out;
    }
    // A PC chord names its keys joined by `+`; a trailing `++` is the plus
    // key itself (`Ctrl++`).
    if keys.chars().count() > 1 && keys.contains('+') {
        let (body, plus) = match keys.strip_suffix("++") {
            Some(body) => (body, true),
            None => (keys, false),
        };
        let mut out: Vec<String> = body
            .split('+')
            .filter(|p| !p.is_empty())
            .map(str::to_string)
            .collect();
        if plus {
            out.push("+".into());
        }
        return out;
    }
    vec![keys.to_string()]
}

/// One piece of a drawn chord: a key-cap, or the dash of a range between
/// two chords (`⌘1–⌘8`), which is not a key.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChordToken {
    Cap(String),
    Through,
}

/// `keys` as what draws it: key-caps, and a range's dash.
pub fn chord_tokens(keys: &str) -> Vec<ChordToken> {
    let caps = |k: &str| chord_caps(k).into_iter().map(ChordToken::Cap);
    match range(keys.trim()) {
        Some((from, to)) => caps(from)
            .chain([ChordToken::Through])
            .chain(caps(to))
            .collect(),
        None => caps(keys).collect(),
    }
}

/// The two chords of a range (`⌘1–⌘8`): an en dash with a whole chord on
/// either side; `None` for one chord (a lone `–` is a key).
fn range(keys: &str) -> Option<(&str, &str)> {
    let (from, to) = keys.split_once('\u{2013}')?;
    let whole = |c: &str| !c.trim().is_empty() && c.trim() != "\u{2013}";
    (whole(from) && whole(to) && !to.starts_with('\u{2013}')).then_some((from, to))
}

/// `keys` drawn as key-caps (SPEC "Keycap", 3 apart), a range's dash
/// between its two chords.
fn caps(keys: &str, t: &crate::ConduitTheme) -> gpui_kit::Div {
    div()
        .flex()
        .flex_none()
        .items_center()
        .gap(px(3.))
        .children(chord_tokens(keys).into_iter().map(|token| {
            match token {
                ChordToken::Through => div()
                    .px(px(2.))
                    .text_size(px(11.))
                    .text_color(t.roles.text_subtle)
                    .child("\u{2013}"),
                ChordToken::Cap(cap) => crate::views::primitives::key_cap(cap, t),
            }
        }))
}

impl RenderOnce for ShortcutField {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let radius = f32::from(t.control_radius());
        if self.fixed {
            // UIA and AT-SPI name a label by its value (AccessKit's
            // `label_comes_from_value`), not its label: without it Narrator,
            // NVDA and Orca meet an unnamed text. The Mac's adapter reads
            // the label.
            return div()
                .id(self.id)
                .role(Role::Label)
                .when(!cfg!(target_os = "macos"), |d| {
                    d.aria_value(self.label.clone())
                })
                .aria_label(self.label)
                .aria_description(self.keys.clone())
                .flex_none()
                .flex()
                .items_center()
                .justify_end()
                .opacity(FIXED_ALPHA + 0.25)
                .child(caps(&self.keys, &t));
        }
        // Listening: a field holding "Type Shortcut" in its ring, as
        // AppKit's; otherwise the chord's key-caps, which a click records
        // over (SPEC: shortcuts drawn as key-caps, recorded inline).
        let el = div()
            .id(self.id)
            .role(Role::Button)
            .aria_label(self.label)
            .aria_description(if self.recording {
                self.placeholder.clone()
            } else {
                self.keys.clone()
            })
            .aria_toggled(if self.recording {
                gpui_kit::Toggled::True
            } else {
                gpui_kit::Toggled::False
            })
            .h(px(26.))
            .flex_none()
            .flex()
            .items_center()
            .justify_end()
            .rounded(px(radius))
            .relative()
            .when(self.recording, |d| {
                let bg = crate::views::kit::field_fill(&t);
                d.w(px(SHORTCUT_FIELD_WIDTH))
                    .justify_center()
                    .bg(bg)
                    .border(px(crate::theme::HAIRLINE))
                    .border_color(with_alpha(r.text, 0.55))
                    .child(ring_overlay(Ring::Outset(radius), &t))
                    .text_size(px(12.))
                    .text_color(r.text_subtle)
                    .child(self.placeholder)
            })
            .when(!self.recording && !self.keys.is_empty(), |d| {
                d.px(px(3.)).child(caps(&self.keys, &t))
            })
            // Unbound: an empty field to click and record into, as wide as
            // a recording one, so a missing shortcut stays easy to set.
            .when(!self.recording && self.keys.is_empty(), |d| {
                d.w(px(SHORTCUT_FIELD_WIDTH))
                    .justify_center()
                    .bg(crate::views::kit::field_fill(&t))
                    .border(px(crate::theme::HAIRLINE))
                    .border_color(r.border_strong)
                    .text_size(px(12.))
                    .text_color(r.text_faint)
                    .child("\u{2014}")
            })
            .when(self.disabled, |d| d.opacity(0.45));
        if self.disabled {
            return el;
        }
        el.cursor_pointer()
            .hover(|s| s.bg(r.hover))
            .active(|s| s.bg(pressed_fill(r.hover, &t)))
            .on_click(on_click_or_noop(self.on_click))
            .keyboard_control(Ring::Outset(radius), window, cx)
    }
}

#[cfg(test)]
mod tests {
    use super::{ChordToken, chord_caps, chord_tokens};

    /// A literal en-dash key (a saved `⌘–`) is a key-cap; only a dash
    /// between two whole chords is a range's.
    #[test]
    fn an_en_dash_key_is_a_cap_and_a_range_is_not() {
        let cap = |s: &str| ChordToken::Cap(s.into());
        assert_eq!(
            chord_tokens("\u{2318}\u{2013}"),
            [cap("\u{2318}"), cap("\u{2013}")]
        );
        assert_eq!(
            chord_tokens("\u{2318}1\u{2013}\u{2318}8"),
            [
                cap("\u{2318}"),
                cap("1"),
                ChordToken::Through,
                cap("\u{2318}"),
                cap("8")
            ]
        );
    }

    #[test]
    fn a_chord_is_one_cap_per_key() {
        assert_eq!(
            chord_caps("\u{21E7}\u{2318}O"),
            ["\u{21E7}", "\u{2318}", "O"]
        );
        assert_eq!(
            chord_caps("\u{2303}\u{2318}Space"),
            ["\u{2303}", "\u{2318}", "Space"]
        );
        assert_eq!(chord_caps("Ctrl+Shift+O"), ["Ctrl", "Shift", "O"]);
        assert_eq!(chord_caps("Ctrl++"), ["Ctrl", "+"]);
        assert_eq!(chord_caps("\u{2318},"), ["\u{2318}", ","]);
        assert_eq!(chord_caps("F11"), ["F11"]);
        // The plus key itself, after the Mac's symbols (Zoom In) and in a
        // PC chord; and its neighbour.
        assert_eq!(chord_caps("\u{2318}+"), ["\u{2318}", "+"]);
        assert_eq!(
            chord_caps("\u{21E7}\u{2318}+"),
            ["\u{21E7}", "\u{2318}", "+"]
        );
        assert_eq!(chord_caps("\u{2318}="), ["\u{2318}", "="]);
        assert_eq!(chord_caps("Ctrl+Shift++"), ["Ctrl", "Shift", "+"]);
        assert_eq!(chord_caps(""), Vec::<String>::new());
    }

    #[test]
    fn a_range_keeps_its_dash_between_two_chords() {
        assert_eq!(
            chord_caps("\u{2318}1\u{2013}\u{2318}8"),
            ["\u{2318}", "1", "\u{2013}", "\u{2318}", "8"]
        );
    }
}

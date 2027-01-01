//! A folder's icon that is none of the listed ones: a field for one emoji, which
//! the daemon saves as Open WebUI's own picker does (`FolderUpdate.icon`).

use unicode_segmentation::UnicodeSegmentation as _;

use super::*;

/// The last emoji in `typed`, a flag, a skin tone or a joined sequence whole: the
/// core's `lastEmojiIn`, held to its cases (`folder_emoji.json`).
pub(super) fn last_emoji_in(typed: &str) -> Option<&str> {
    typed.graphemes(true).rev().find(|glyph| is_emoji(glyph))
}

fn is_emoji(glyph: &str) -> bool {
    let flag = |c: char| matches!(c, '\u{1f1e6}'..='\u{1f1ff}');
    let chars: Vec<char> = glyph.chars().collect();
    match chars[..] {
        [a, b] if flag(a) && flag(b) => return true,
        ['0'..='9' | '#' | '*', '\u{20e3}'] | ['0'..='9' | '#' | '*', '\u{fe0f}', '\u{20e3}'] => {
            return true;
        }
        _ => {}
    }
    glyph.split('\u{200d}').enumerate().all(|(i, part)| {
        let mut part = part.chars().peekable();
        part.next().is_some_and(is_pictograph) && {
            part.next_if(|c| matches!(c, '\u{fe0f}' | '\u{1f3fb}'..='\u{1f3ff}'));
            // A region's flag ends with its name in tags.
            part.all(|c| i == 0 && matches!(c, '\u{e0020}'..='\u{e007f}'))
        }
    })
}

/// Whether `c` is an `Extended_Pictographic`: only after one does a joiner join
/// what follows (Unicode's rule GB11), here a `©`.
fn is_pictograph(c: char) -> bool {
    format!("{c}\u{200d}\u{a9}").graphemes(true).count() == 1
}

impl FolderSettingsSheet {
    /// The field holds one emoji: another takes its place, and nothing else is taken.
    pub(super) fn emoji_typed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let value = self.emoji.read(cx).value().to_string();
        if value == self.emoji_held {
            return;
        }
        let new = match self.emoji_held.is_empty() {
            true => value.clone(),
            false => value.replacen(&self.emoji_held, "", 1),
        };
        if let Some(emoji) = last_emoji_in(&new) {
            // One of those listed is chosen there.
            let mut choices = self.settings.iter().flat_map(|s| &s.icon_choices);
            let listed = choices.find(|c| c.emoji == emoji);
            self.edit.icon = Some(listed.map_or(emoji, |c| c.alias.as_str()).to_string());
            self.emoji_held = emoji.to_string();
        } else if value.is_empty() {
            self.edit.icon = None;
            self.emoji_held.clear();
        }
        let held = self.emoji_held.clone();
        self.emoji.update(cx, |s, cx| s.set_value(held, window, cx));
        self.failure = None;
        cx.notify();
    }

    /// Puts the form's icon into the field where it is an emoji that isn't listed,
    /// and empties it else.
    pub(super) fn show_emoji(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let listed = |icon: &str| {
            let mut choices = self.settings.iter().flat_map(|s| &s.icon_choices);
            choices.any(|c| c.alias == icon)
        };
        let icon = self.edit.icon.clone().unwrap_or_default();
        self.emoji_held = match last_emoji_in(&icon) == Some(icon.as_str()) && !listed(&icon) {
            true => icon,
            false => String::new(),
        };
        let held = self.emoji_held.clone();
        self.emoji.update(cx, |s, cx| s.set_value(held, window, cx));
    }

    pub(super) fn emoji_row(&self, l10n: &L10n, window: &Window, cx: &App) -> AnyElement {
        let field = forms::field(
            l10n.folder_icon_other(),
            &self.emoji,
            None,
            None,
            window,
            cx,
        );
        // Only the Mac has such a panel to open.
        let panel = cfg!(target_os = "macos").then(|| {
            let emoji = self.emoji.clone();
            IconButton::new(
                "folder-emoji-panel",
                IconName::FaceSlightlySmilingPlus,
                l10n.desktop_emoji_panel(),
            )
            .on_click(Rc::new(move |_, window, cx| {
                // It types into the field that has the focus.
                emoji.update(cx, |s, cx| s.focus(window, cx));
                window.show_character_palette();
            }))
        });
        div()
            .w_full()
            .flex()
            .items_center()
            .child(div().flex_1().min_w_0().child(field))
            .children(panel.map(|panel| div().flex_none().pr(px(12.)).child(panel)))
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::views::sheet::bench::bench;

    #[test]
    fn the_cores_shared_emoji_cases() {
        let file = crate::shared_cases::file("folder_emoji.json");
        let cases = file["last"].as_array().unwrap();
        assert!(cases.len() > 20, "the cases are gone");
        for case in cases {
            let typed = case["typed"].as_str().unwrap();
            assert_eq!(last_emoji_in(typed), case["emoji"].as_str(), "{typed:?}");
        }
    }

    /// Typed or from the system's panel: the last emoji is the folder's icon, a listed
    /// one by its name, and nothing else is taken. A tile empties the field.
    #[gpui_kit::test]
    fn one_emoji_is_the_folders_icon(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Tides", "icon": "books", "canRename": true,
                "iconChoices": [
                    {"alias": "books", "emoji": "📚"}, {"alias": "rocket", "emoji": "🚀"}
                ]
            }))
            .unwrap(),
        );
        let sheet = vcx
            .update(|window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    FolderSettingsSheet::new(stores, "f1".into(), w, cx)
                })
            })
            .unwrap();
        vcx.run_until_parked();
        for (typed, held, icon) in [
            ("a", "", Some("books")),
            ("🔥", "🔥", Some("🔥")),
            ("🔥x", "🔥", Some("🔥")),
            ("🔥👩‍🚀", "👩‍🚀", Some("👩‍🚀")),
            ("🦊👩‍🚀", "🦊", Some("🦊")),
            ("🚀", "🚀", Some("rocket")),
            ("", "", None),
        ] {
            vcx.update(|window, cx| {
                sheet.update(cx, |s, cx| {
                    s.emoji.update(cx, |e, cx| e.set_value(typed, window, cx));
                    s.emoji_typed(window, cx);
                    assert_eq!(s.emoji.read(cx).value().to_string(), held, "{typed:?}");
                    assert_eq!(s.edit.icon.as_deref(), icon, "{typed:?}");
                })
            });
        }
        vcx.update(|window, cx| {
            sheet.update(cx, |s, cx| {
                s.emoji.update(cx, |e, cx| e.set_value("🔥", window, cx));
                s.emoji_typed(window, cx);
                assert_eq!(s.update_request().icon.as_deref(), Some("🔥"));
                s.set_icon(Some("rocket".into()), window, cx);
                assert!(s.emoji.read(cx).value().is_empty());
                assert_eq!(s.edit.icon.as_deref(), Some("rocket"));
                // A refused change is there again.
                s.edit.icon = Some("🔥".into());
                s.show_emoji(window, cx);
                assert_eq!(s.emoji.read(cx).value().to_string(), "🔥");
            })
        });
    }
}

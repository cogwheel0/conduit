//! The note editor's copy, cut and paste, moved out of editor.rs whole.

use super::*;

impl NoteEditor {
    pub fn copy(&mut self, cx: &mut Context<Self>) {
        let s = self.selection;
        if s.is_empty() {
            return;
        }
        let text = self.doc.text_in(s.start(), s.end());
        let fragment = self.doc.fragment(s.start(), s.end());
        let ops = super::super::doc::blocks_to_ops(&fragment);
        cx.write_to_clipboard(ClipboardItem::new_string_with_json_metadata(
            text,
            serde_json::json!({ CLIPBOARD_KEY: ops }),
        ));
        // Other apps (Mail, Pages, Notes) paste the formatting from HTML.
        add_html_to_pasteboard(&super::super::doc::blocks_to_html(&fragment));
    }

    pub fn cut(&mut self, cx: &mut Context<Self>) {
        self.copy(cx);
        if self.read_only || self.selection.is_empty() {
            return;
        }
        self.checkpoint(EditKind::Other);
        self.delete_selection_raw();
        self.edited(cx);
    }

    /// Paste: a note's own copy keeps its formatting; text from elsewhere
    /// goes in as plain lines. `plain` (Paste and Match Style) always
    /// takes the plain text.
    pub fn paste(&mut self, plain: bool, cx: &mut Context<Self>) {
        if self.read_only {
            return;
        }
        let Some(item) = cx.read_from_clipboard() else {
            return;
        };
        let rich = if plain {
            None
        } else {
            item.entries().iter().find_map(rich_fragment)
        };
        match rich {
            Some(blocks) if !blocks.is_empty() => {
                self.checkpoint(EditKind::Other);
                let at = self.delete_selection_raw();
                let caret = self.doc.insert_fragment(at, &blocks);
                self.selection = Selection::caret(caret);
                self.edited(cx);
            }
            _ => {
                if let Some(text) = item.text() {
                    let pending = self.typing_marks.take();
                    self.checkpoint(EditKind::Other);
                    let at = self.delete_selection_raw();
                    let marks = pending.unwrap_or_else(|| {
                        let mut m = self.doc.blocks[at.block].marks_at(at.offset);
                        m.link = None;
                        m
                    });
                    let caret = self.doc.insert(at, &text, &marks);
                    self.selection = Selection::caret(caret);
                    self.edited(cx);
                }
            }
        }
    }

    // ── Selection and movement ──────────────────────────────────────────
}

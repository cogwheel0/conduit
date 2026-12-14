//! The note editor's Find, moved out of editor.rs whole.

use super::*;

impl NoteEditor {
    /// Searches the note for `query` (ignoring case), the current match
    /// the first at or after the caret.
    pub fn find(&mut self, query: &str, cx: &mut Context<Self>) {
        self.find.query = query.to_string();
        self.refind();
        let caret = self.selection.start();
        self.find.current = self
            .find
            .matches
            .iter()
            .position(|(a, _)| *a >= caret)
            .unwrap_or(0);
        self.show_match(cx);
    }

    pub(super) fn refind(&mut self) {
        let query = self.find.query.to_lowercase();
        self.find.matches.clear();
        if query.is_empty() {
            return;
        }
        for (i, block) in self.doc.blocks.iter().enumerate() {
            let lower = block.text.to_lowercase();
            // Lowercasing can change byte lengths; only text whose offsets
            // line up with the original is searched (nearly all).
            if lower.len() != block.text.len() {
                continue;
            }
            let mut from = 0;
            while let Some(found) = lower[from..].find(&query) {
                let start = from + found;
                let end = start + query.len();
                self.find
                    .matches
                    .push((Pos::new(i, start), Pos::new(i, end)));
                from = end;
            }
        }
        if self.find.current >= self.find.matches.len() {
            self.find.current = 0;
        }
    }

    /// Find Next (⌘G) and Find Previous (⇧⌘G).
    pub fn find_step(&mut self, forward: bool, cx: &mut Context<Self>) {
        let n = self.find.matches.len();
        if n == 0 {
            return;
        }
        self.find.current = if forward {
            (self.find.current + 1) % n
        } else {
            (self.find.current + n - 1) % n
        };
        self.show_match(cx);
    }

    pub(super) fn show_match(&mut self, cx: &mut Context<Self>) {
        if let Some((a, b)) = self.find.matches.get(self.find.current).copied() {
            self.selection = Selection { anchor: a, head: b };
            self.reveal = true;
        }
        cx.emit(EditorEvent::Selected);
        cx.notify();
    }

    pub fn end_find(&mut self, cx: &mut Context<Self>) {
        self.find = Find::default();
        cx.notify();
    }

    // ── Flat text and UTF-16, for IME ───────────────────────────────────
}

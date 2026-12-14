//! The note editor's selection, caret movement and mouse, moved out of editor.rs whole.

use super::*;

impl NoteEditor {
    /// Moves the caret to `pos` (with `extend`, the selection's end).
    pub fn select_to(&mut self, pos: Pos, extend: bool, cx: &mut Context<Self>) {
        let pos = self.doc.clamp(pos);
        let forward = pos >= self.selection.head;
        let pos = self.skip_cards(pos, forward);
        self.selection = if extend {
            Selection {
                anchor: self.selection.anchor,
                head: pos,
            }
        } else {
            Selection::caret(pos)
        };
        self.after_move(cx);
    }

    pub fn select_range(&mut self, anchor: Pos, head: Pos, cx: &mut Context<Self>) {
        self.selection = Selection {
            anchor: self.doc.clamp(anchor),
            head: self.doc.clamp(head),
        };
        self.after_move(cx);
    }

    pub fn select_all(&mut self, cx: &mut Context<Self>) {
        self.selection = Selection {
            anchor: Pos::default(),
            head: self.doc.end(),
        };
        self.after_move(cx);
    }

    pub(super) fn after_move(&mut self, cx: &mut Context<Self>) {
        self.typing_marks = None;
        self.history.last = None;
        self.marked = None;
        self.reveal = true;
        self.wake_caret(cx);
        cx.emit(EditorEvent::Selected);
        cx.notify();
    }

    pub(super) fn horizontal(
        &mut self,
        forward: bool,
        word: bool,
        extend: bool,
        cx: &mut Context<Self>,
    ) {
        let s = self.selection;
        self.goal_x = None;
        if !s.is_empty() && !extend {
            let to = if forward { s.end() } else { s.start() };
            self.select_to(to, false, cx);
            return;
        }
        let to = match (forward, word) {
            (true, false) => self.doc.next_char(s.head),
            (false, false) => self.doc.prev_char(s.head),
            (true, true) => self.doc.next_word(s.head),
            (false, true) => self.doc.prev_word(s.head),
        };
        self.select_to(to, extend, cx);
    }

    /// ↑ or ↓ by visual lines `lines` (negative up), keeping to the goal x.
    pub(super) fn vertical(&mut self, lines: f32, extend: bool, cx: &mut Context<Self>) {
        let s = self.selection;
        if !s.is_empty() && !extend {
            let to = if lines > 0. { s.end() } else { s.start() };
            self.select_to(to, false, cx);
            return;
        }
        let Some((caret, height)) = self.caret_point(s.head) else {
            return;
        };
        let x = *self.goal_x.get_or_insert(caret.x);
        let target = point(x, caret.y + height * (0.5 + lines));
        let to = match self.hit(target, lines > 0.) {
            // Nothing above the first line or below the last: the
            // document's edge, as in any Mac text view.
            Some(pos) if pos.block == s.head.block && self.same_line(pos, s.head) => {
                if lines > 0. {
                    self.doc.end()
                } else {
                    Pos::default()
                }
            }
            Some(pos) => pos,
            None if lines > 0. => self.doc.end(),
            None => Pos::default(),
        };
        let goal = self.goal_x;
        self.select_to(to, extend, cx);
        self.goal_x = goal;
    }

    /// Whether two positions' carets are on one visual line.
    pub(super) fn same_line(&self, a: Pos, b: Pos) -> bool {
        match (self.caret_point(a), self.caret_point(b)) {
            (Some((pa, _)), Some((pb, _))) => (f32::from(pa.y) - f32::from(pb.y)).abs() < 1.,
            _ => false,
        }
    }

    /// The start or end of the visual line the caret is on (⌘← and ⌘→).
    pub(super) fn line_edge(&mut self, end: bool, extend: bool, cx: &mut Context<Self>) {
        let head = self.selection.head;
        let id = self.doc.blocks[head.block].id;
        let caret = self.caret_point(head);
        let to = {
            let layout = self.layout.borrow();
            match (layout.leaves.get(&id), caret) {
                (Some(leaf), Some((caret, height))) => {
                    let bounds = leaf.bounds();
                    let x = if end {
                        bounds.right() + px(10_000.)
                    } else {
                        bounds.left() - px(10_000.)
                    };
                    Pos::new(
                        head.block,
                        leaf.index_for_position(point(x, caret.y + height / 2.)),
                    )
                }
                _ => Pos::new(
                    head.block,
                    if end {
                        self.doc.blocks[head.block].text.len()
                    } else {
                        0
                    },
                ),
            }
        };
        self.goal_x = None;
        self.select_to(to, extend, cx);
    }

    pub(super) fn doc_edge(&mut self, end: bool, extend: bool, cx: &mut Context<Self>) {
        let to = if end { self.doc.end() } else { Pos::default() };
        self.goal_x = None;
        self.select_to(to, extend, cx);
    }

    /// Where `pos`'s caret is drawn (its top, in window coordinates), and
    /// its line height.
    pub fn caret_point(&self, pos: Pos) -> Option<(Point<Pixels>, Pixels)> {
        let block = self.doc.blocks.get(pos.block)?;
        let layout = self.layout.borrow();
        let leaf = layout.leaves.get(&block.id)?;
        Some((leaf.position_for_index(pos.offset), leaf.line_height()))
    }

    /// The position nearest `at` (window coordinates): in the text block
    /// whose lines hold it, else the nearest one (below first, going
    /// `down`).
    pub fn hit(&self, at: Point<Pixels>, down: bool) -> Option<Pos> {
        let layout = self.layout.borrow();
        let mut best: Option<(f32, usize)> = None;
        for (i, block) in self.doc.blocks.iter().enumerate() {
            if block.file_link().is_some() {
                continue;
            }
            let Some(leaf) = layout.leaves.get(&block.id) else {
                continue;
            };
            let b = leaf.bounds();
            let above = at.y < b.top();
            let dy = if above {
                f32::from(b.top() - at.y)
            } else if at.y > b.bottom() {
                f32::from(at.y - b.bottom())
            } else {
                0.
            };
            // A point in the gap between two blocks goes the way the caret
            // moves.
            let bias = if dy > 0. && (down != above) { 0.5 } else { 0. };
            let score = dy + bias;
            if best.is_none_or(|(s, _)| score < s) {
                best = Some((score, i));
            }
        }
        let (_, i) = best?;
        let leaf = layout.leaves.get(&self.doc.blocks[i].id)?;
        Some(Pos::new(i, leaf.index_for_position(at)))
    }

    /// A mouse press at `at`: the caret there (⇧ extends), a double click
    /// selects a word, a triple click the block, ⌘ opens a link. A click
    /// in a checklist item's box checks it.
    pub fn mouse_down(
        &mut self,
        at: Point<Pixels>,
        clicks: usize,
        shift: bool,
        cmd: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        window.focus(&self.focus, cx);
        if let Some(block) = self.checkbox_at(at) {
            self.toggle_checked_in(block..block + 1, cx);
            return;
        }
        let Some(pos) = self.hit(at, true) else {
            return;
        };
        if cmd && let Some((_, url)) = self.doc.link_at(pos) {
            cx.emit(EditorEvent::OpenLink(url));
            return;
        }
        match clicks {
            2 => {
                let (a, b) = self.doc.word_at(pos);
                self.drag = Some(DragUnit::Word);
                self.select_range(a, b, cx);
            }
            n if n >= 3 => {
                let len = self.doc.blocks[pos.block].text.len();
                self.drag = Some(DragUnit::Block);
                self.select_range(Pos::new(pos.block, 0), Pos::new(pos.block, len), cx);
            }
            _ => {
                self.drag = Some(DragUnit::Char);
                self.goal_x = None;
                self.select_to(pos, shift, cx);
            }
        }
    }

    pub fn mouse_drag(&mut self, at: Point<Pixels>, cx: &mut Context<Self>) {
        let Some(unit) = self.drag else {
            return;
        };
        let Some(pos) = self.hit(at, true) else {
            return;
        };
        let anchor = self.selection.anchor;
        let head = match unit {
            DragUnit::Char => pos,
            DragUnit::Word => {
                let (a, b) = self.doc.word_at(pos);
                if pos < anchor { a } else { b }
            }
            DragUnit::Block => {
                if pos < anchor {
                    Pos::new(pos.block, 0)
                } else {
                    Pos::new(pos.block, self.doc.blocks[pos.block].text.len())
                }
            }
        };
        if head != self.selection.head {
            self.selection.head = head;
            self.reveal = true;
            cx.emit(EditorEvent::Selected);
            cx.notify();
        }
    }

    pub fn mouse_up(&mut self) {
        self.drag = None;
    }

    /// The checklist item whose box is at `at`.
    pub(super) fn checkbox_at(&self, at: Point<Pixels>) -> Option<usize> {
        let layout = self.layout.borrow();
        self.doc.blocks.iter().enumerate().find_map(|(i, block)| {
            if !matches!(block.kind, BlockKind::Check(_)) {
                return None;
            }
            let leaf = layout.leaves.get(&block.id)?;
            let b = leaf.bounds();
            let line = leaf.line_height();
            (at.x < b.left()
                && at.x > b.left() - px(28.)
                && at.y >= b.top()
                && at.y <= b.top() + line)
                .then_some(i)
        })
    }

    // ── Find ────────────────────────────────────────────────────────────
}

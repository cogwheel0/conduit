//! Tab and Shift-Tab over the messages.

use super::*;

impl Transcript {
    /// Where focus is (see [`Spot`]); `below` is the composer dock's scope.
    pub fn spot(&self, below: &FocusHandle, window: &Window, cx: &App) -> Spot {
        if below.contains_focused(window, cx) {
            return Spot::Below;
        }
        if self.focus.contains_focused(window, cx)
            && let Some(ix) = self.keys.iter().position(|k| {
                self.rows
                    .get(k)
                    .is_some_and(|row| row.contains_focus(window, cx))
            })
        {
            return Spot::Row(ix);
        }
        Spot::Elsewhere
    }

    /// Whether the messages have the keyboard and no control among them, as after a
    /// click on one.
    pub fn rests_on_messages(&self, window: &Window, cx: &App) -> bool {
        self.focus.is_focused(window)
            || (self.rows.values().filter_map(|row| row.row_focus(cx)))
                .any(|row| row.is_focused(window))
    }

    /// Whether row `ix` was drawn last frame (so its controls were Tab
    /// stops): GPUI's list draws only the rows on screen.
    pub(super) fn on_screen(&self, ix: usize) -> bool {
        self.list.item_is_above_viewport(ix) == Some(false)
            && self.list.item_is_below_viewport(ix) == Some(false)
    }

    /// Whether row `ix` can have a control to stop on (the answer being
    /// written, or the waiting line, has none yet).
    fn has_stops(&self, ix: usize, cx: &App) -> bool {
        let store = self.store.read(cx);
        match store.rows().get(ix) {
            Some(Row::Waiting) | None => false,
            Some(row) => store.item(*row).is_some_and(|i| !i.streaming),
        }
    }

    /// Tab (or Shift-Tab, `back`) from a row or, backward, from the
    /// composer: the focus order of the messages, not only of the rows on
    /// screen. GPUI's order holds only what was drawn, so when a move passed
    /// over rows off screen (the last answer and its suggestions below the
    /// view, as Shift-Tab from the composer meets them) the nearest such row
    /// is scrolled in (its end for Shift-Tab, its start for Tab) and, once
    /// it is drawn, focus lands on its last control (its first for Tab). The
    /// control focused brings itself into view (the window's focus reveal;
    /// focus is let go meanwhile, so nothing reveals the control the move
    /// first reached). Returns false when focus is not somewhere this
    /// handles, or Tab reaches only fields (Full Keyboard Access off): the
    /// caller lets the window's own Tab have it.
    pub fn tab(
        &mut self,
        back: bool,
        below: FocusHandle,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !conduit_components::views::focus::full_keyboard_access(cx) {
            return false;
        }
        let from = self.spot(&below, window, cx);
        if !matches!(from, Spot::Row(_)) && !(back && from == Spot::Below) {
            return false;
        }
        if back {
            window.focus_prev(cx);
        } else {
            window.focus_next(cx);
        }
        let to = self.spot(&below, window, cx);
        let mut over = passed_over(back, from, to, self.keys.len());
        let missed = if back {
            over.rev()
                .find(|ix| !self.on_screen(*ix) && self.has_stops(*ix, cx))
        } else {
            over.find(|ix| !self.on_screen(*ix) && self.has_stops(*ix, cx))
        };
        let Some(target) = missed else {
            return true;
        };
        window.blur(cx);
        self.let_go();
        self.list.set_follow_mode(FollowMode::Normal);
        let above = self.list.item_is_above_viewport(target) != Some(false);
        if back && !above {
            // Its end (where its last controls are) at the bottom.
            self.list.scroll_to_reveal_item(target);
        } else if back {
            // Its end at the bottom of the view, as far as it is known.
            let viewport = f32::from(self.list.viewport_bounds().size.height);
            let height = self
                .list
                .bounds_for_item(target)
                .map_or(0., |b| f32::from(b.size.height));
            self.list.scroll_to(gpui_kit::ListOffset {
                item_ix: target,
                offset_in_item: px((height - viewport + self.bottom_inset()).max(0.)),
            });
        } else {
            // Its start at the top.
            self.list.scroll_to(gpui_kit::ListOffset {
                item_ix: target,
                offset_in_item: px(0.),
            });
        }
        cx.notify();
        // Drawn in the next frame; its stops are in the order the frame
        // after that one starts with.
        cx.on_next_frame(window, move |_, window, cx| {
            cx.on_next_frame(window, move |this, window, cx| {
                this.land(back, target, window, cx);
            });
        });
        true
    }

    /// Focus on row `target`'s first control (`back`: its last), once the
    /// row is drawn: from the row's own scope (in the order before its
    /// controls), forward through them.
    fn land(&mut self, back: bool, target: usize, window: &mut Window, cx: &mut Context<Self>) {
        let Some(root) = self
            .keys
            .get(target)
            .and_then(|k| self.rows.get(k))
            .and_then(|row| row.row_focus(cx))
        else {
            return;
        };
        let in_target = |window: &Window, cx: &App| root.contains_focused(window, cx);
        window.focus(&root, cx);
        window.focus_next(cx);
        if !in_target(window, cx) {
            // Nothing to stop on after all: focus stays on the row.
            window.focus(&root, cx);
            return;
        }
        if back {
            let mut last = window.focused(cx);
            for _ in 0..64 {
                window.focus_next(cx);
                if !in_target(window, cx) {
                    break;
                }
                last = window.focused(cx);
            }
            if let Some(last) = last {
                window.focus(&last, cx);
            }
        }
    }
}

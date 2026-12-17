//! An answer row's hover, shared with the row of the answer it is part of.

use gpui_kit::Context;

use super::AssistantRow;
use crate::stores::chat::{AnswerGroup, RowItem, hover_moves};

impl AssistantRow {
    /// The pointer went over or off this row: a part's hover shows the row
    /// of the answer it is in.
    pub(super) fn hover_group(&mut self, hovered: bool, cx: &mut Context<Self>) {
        if let AnswerGroup::Part { owner } = &self.item.group {
            let part = &self.item.key;
            let _ = self
                .host
                .store
                .update(cx, |s, cx| s.hover_answer(part, owner, hovered, cx));
        }
    }

    /// The row is to show `next`. Under the pointer, its hover moves with
    /// it: off the answer it was part of, on to the one it is part of now.
    pub(super) fn reconcile_hover(&self, next: &RowItem, cx: &mut Context<Self>) {
        if !self.hovered {
            return;
        }
        let moves = hover_moves((&self.item.key, &self.item.group), (&next.key, &next.group));
        if moves.is_empty() {
            return;
        }
        // After this update: the store may be the one telling the row.
        let store = self.host.store.clone();
        cx.defer(move |cx| {
            let _ = store.update(cx, |s, cx| {
                for (part, owner, on) in moves {
                    s.hover_answer(&part, &owner, on, cx);
                }
            });
        });
    }
}

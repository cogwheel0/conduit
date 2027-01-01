//! The line that says a conflict copy was filled while the note was open: the
//! note was changed in two places, and the text not shown is in that copy.

use super::*;

/// The note's conflict copy, as its answers name it.
#[derive(Default)]
pub(super) struct ConflictCopy {
    pub(super) id: Option<String>,
    /// When it was filled last, in the order copies are filled here.
    fill: Option<i64>,
    /// The last fill of any copy.
    newest: Option<i64>,
    /// `newest` as the note opened, or as the line was last dismissed: the line
    /// is about fills after it.
    told: Option<i64>,
    /// It was filled with the very text shown: the page is being written in, and
    /// shows the other one, the note's, once it rests.
    pub(super) holds_shown: bool,
}

impl ConflictCopy {
    /// The text shown is the one stored, as `detail` has it.
    pub(super) fn named(&mut self, detail: &NoteDetail) {
        self.id = detail.conflict_copy_id.clone();
        self.fill = detail.conflict_copy_fill;
        self.newest = detail.conflict_fills;
        self.told = self.told.or(self.newest);
        self.holds_shown = false;
    }

    /// The text shown stays for now, though `detail` may have another: `apart`. A copy
    /// filled with it is told of once that other text shows.
    pub(super) fn named_while_written(&mut self, detail: &NoteDetail, apart: bool) {
        // Deleted again, it holds nothing.
        let holds = apart && detail.conflict_copy_fill > self.fill.max(self.told);
        if self.is_news() && !holds {
            self.named(detail);
        } else {
            self.holds_shown = holds;
        }
    }

    /// The user knows of the copy, or left the note.
    pub(super) fn told(&mut self) {
        self.told = self.newest.or(self.told);
    }

    pub(super) fn shown(&self) -> bool {
        self.is_news() && !self.holds_shown
    }

    fn is_news(&self) -> bool {
        self.fill
            .zip(self.told)
            .is_some_and(|(fill, told)| fill > told)
    }
}

impl NotePane {
    pub(super) fn dismiss_copy(&mut self, cx: &mut Context<Self>) {
        self.copy.told();
        cx.notify();
    }

    pub(super) fn open_copy(&mut self, cx: &mut Context<Self>) {
        self.dismiss_copy(cx);
        if let Some(id) = self.copy.id.clone() {
            self.stores.navigation.update(cx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note(id), cx)
            });
        }
    }
}

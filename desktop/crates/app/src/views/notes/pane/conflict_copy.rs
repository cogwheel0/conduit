//! The line that says a conflict copy came while the note was open: the note was
//! changed in two places, and the text not shown is in that copy.

use super::*;

/// The note's conflict copy, as its answers name it.
#[derive(Default)]
pub(super) struct ConflictCopy {
    /// The note was read: a copy named from then on is a new one.
    opened: bool,
    /// The one named last.
    pub(super) id: Option<String>,
    /// It came while the note was open, and wasn't opened or dismissed yet.
    shown: bool,
    /// Counts the copies named: an answer about an earlier one is old.
    asked: u64,
}

impl NotePane {
    /// The text shown is the one stored, whose answer names `id` as the
    /// latest conflict copy.
    ///
    /// Another id than before is not always a new copy: one made here gets the
    /// server's id once it is there, and with the one filled last deleted, an
    /// older one is named. The one named before tells: it goes by the new id, or
    /// is gone.
    pub(super) fn copy_named(&mut self, id: Option<String>, cx: &mut Context<Self>) {
        if !self.copy.opened {
            self.copy.opened = true;
            self.copy.id = id;
            return;
        }
        if self.copy.id == id {
            return;
        }
        self.copy.asked += 1;
        let (Some(before), Some(named)) = (self.copy.id.clone(), id.clone()) else {
            self.copy.shown = id.is_some();
            self.copy.id = id;
            cx.notify();
            return;
        };
        let asked = self.copy.asked;
        let call = self.rpc.call::<methods::NotesGet>(&NoteOpen {
            id: before,
            page_id: None,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                if this.copy.asked != asked {
                    return;
                }
                match result {
                    Ok(found) => {
                        match found.note {
                            Some(note) if note.summary.id == named => {}
                            Some(_) => this.copy.shown = true,
                            None => this.copy.shown = false,
                        }
                        this.copy.id = Some(named);
                        cx.notify();
                    }
                    // Asked again with the next answer that names it.
                    Err(e) => log::warn!("notes.get (conflict copy): {e}"),
                }
            });
        })
        .detach();
    }

    pub(super) fn copy_shown(&self) -> bool {
        self.copy.shown
    }

    pub(super) fn dismiss_copy(&mut self, cx: &mut Context<Self>) {
        self.copy.shown = false;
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

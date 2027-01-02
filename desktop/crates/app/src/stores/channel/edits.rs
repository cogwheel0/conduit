//! The words of edits that have no field for now: a save was refused while another
//! message was being edited, or the message isn't on show. Each opens again, where
//! it was made, once it can.

use super::*;

/// The words of an edit, and where Edit was pressed.
#[derive(Clone, Debug, PartialEq)]
pub struct WaitingEdit {
    id: String,
    in_thread: bool,
    text: String,
}

impl WaitingEdit {
    pub fn id(&self) -> &str {
        &self.id
    }

    pub fn of(id: String, in_thread: bool, text: String) -> Self {
        Self {
            id,
            in_thread,
            text,
        }
    }
}

#[derive(Default)]
pub(super) struct Edits {
    pub(super) waiting: Vec<WaitingEdit>,
    /// How often each message was saved: a save refused after a later one is
    /// out of date.
    saves: HashMap<String, u64>,
}

/// One save, with what it takes to open its editor again.
pub(super) struct EditSave {
    edit: WaitingEdit,
    number: u64,
}

impl ChannelStore {
    /// A save of `text` as message `id`, in place of what was refused before.
    pub(super) fn saving_edit(&mut self, id: &str, text: String) -> EditSave {
        self.edits.waiting.retain(|e| e.id != id);
        let number = self.edits.saves.entry(id.to_string()).or_default();
        *number += 1;
        EditSave {
            number: *number,
            edit: WaitingEdit {
                id: id.to_string(),
                in_thread: self.editing_in_thread,
                text,
            },
        }
    }

    /// Keeps the words of a refused save. False for one that a later save of the
    /// message has replaced: nothing of it is told.
    pub(super) fn edit_refused(&mut self, save: EditSave, cx: &mut Context<Self>) -> bool {
        let latest = self.edits.saves.get(&save.edit.id) == Some(&save.number);
        if latest {
            self.edits.waiting.push(save.edit);
            self.changed(cx);
        }
        latest
    }

    /// [`Self::edit`], without words where they are the message's own.
    pub fn typed_edit(&self) -> Option<(String, bool, Option<String>)> {
        let (id, in_thread, text) = self.edit()?;
        let is_typed = |text: &String| self.message(&id).is_none_or(|m| m.content != *text);
        let text = text.filter(is_typed);
        Some((id, in_thread, text))
    }

    pub fn waiting_edits(&self) -> Vec<WaitingEdit> {
        self.edits.waiting.clone()
    }

    pub fn put_back_edits(&mut self, edits: Vec<WaitingEdit>, cx: &mut Context<Self>) {
        self.edits.waiting = edits;
        self.changed(cx);
    }

    fn shows(&self, id: &str, in_thread: bool) -> bool {
        let thread = self.thread.as_ref().filter(|_| in_thread);
        self.list.get(id).is_some()
            || thread.is_some_and(|t| t.list.get(id).is_some() || t.parent.get(id).is_some())
    }

    /// The words refused for message `id`, for an editor that opens on it.
    pub(super) fn take_waiting(&mut self, id: &str) -> Option<String> {
        let at = self.edits.waiting.iter().position(|e| e.id == id)?;
        Some(self.edits.waiting.remove(at).text)
    }

    /// An edit keeps its words as another is `begun`, and out of sight also as none is.
    pub(super) fn set_edit_aside(&mut self, begun: bool) {
        let Some((id, in_thread, text)) = self.edit() else {
            return;
        };
        let typed = |text: &String| self.message(&id).is_none_or(|m| m.content != *text);
        if let Some(text) = text.filter(typed)
            && (begun || !self.shows(&id, in_thread))
        {
            // Before what was refused of the same message, which is older.
            let waiting = &mut self.edits.waiting;
            let at = waiting.iter().position(|e| e.id == id);
            let edit = WaitingEdit {
                id,
                in_thread,
                text,
            };
            waiting.insert(at.unwrap_or(waiting.len()), edit);
        }
    }

    /// Opens the first waiting edit whose message is on show, unless one is being
    /// edited there.
    pub(super) fn open_waiting_edit(&mut self) {
        if (self.editing.as_ref()).is_some_and(|id| self.shows(id, self.editing_in_thread)) {
            return;
        }
        let edits = &self.edits.waiting;
        let Some(at) = edits.iter().position(|e| self.shows(&e.id, e.in_thread)) else {
            return;
        };
        let next = self.edits.waiting.remove(at);
        self.set_edit_aside(true);
        self.editing = Some(next.id);
        self.editing_in_thread = next.in_thread;
        self.edit_draft = Some(next.text);
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::super::tests::{details, message, open, page};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Edit on a second message keeps what was typed in the first one's field: it opens
    /// again once the second is done with. Cancel keeps nothing.
    #[gpui_kit::test]
    fn a_second_edit_keeps_the_words_of_the_first(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.returns::<methods::ChannelsMessages>(page(
            vec![message("m2", 20, "moss"), message("m1", 10, "kelp")],
            false,
        ));
        let (store, _) = open(&daemon, cx);
        let edit = |s: &ChannelStore| s.edit().map(|(id, _, text)| (id, text));
        let typed = Some(("m1".to_string(), Some("kelp, all of it".to_string())));
        store.update(cx, |s, cx| {
            s.start_editing(Some("m1".into()), false, cx);
            s.edits("m1", "kelp, all of it".into());
            s.start_editing(Some("m2".into()), false, cx);
            assert_eq!(edit(s), Some(("m2".into(), None)));
            s.start_editing(Some("m1".into()), false, cx);
            assert_eq!(edit(s), typed, "Edit on the first again");

            s.start_editing(Some("m2".into()), false, cx);
            s.start_editing(None, false, cx);
            s.open_waiting_edit();
            assert_eq!(edit(s), typed, "the second cancelled");
            s.start_editing(None, false, cx);
            s.open_waiting_edit();
            assert_eq!(edit(s), None, "the first cancelled");
        });
    }
}

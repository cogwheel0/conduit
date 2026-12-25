//! A text that came from outside (a Shortcut, a link, a handoff) covers the
//! draft that was in the box: it has the box for itself, and the draft, with
//! its files, is back once that text is sent or emptied. The daemon stores
//! both ([`DraftSave::covered`]); the files are kept here, while the app runs.

use super::*;

pub(super) struct Outside {
    /// The draft it is over.
    key: Option<DraftKey>,
    /// The text as it came in; None once the app was restarted since.
    put: Option<String>,
    /// The draft under it, and what that message would use.
    draft: String,
    used: OneShot,
    /// It is in the box; not once it was sent, nor before it is read back.
    shown: bool,
    /// It came while the draft was still being read.
    before_read: bool,
}

impl ComposerStore {
    fn outside_at(&self) -> Option<usize> {
        self.outside.iter().position(|o| o.key == self.draft)
    }

    /// Whether a text from outside is over the draft open now.
    pub fn covers_draft(&self) -> bool {
        self.outside_at().is_some()
    }

    /// The draft under what is kept for `key`.
    pub(super) fn covered_by(&self, key: &DraftKey) -> Option<String> {
        self.outside
            .iter()
            .find(|o| o.key.as_ref() == Some(key) && !o.draft.is_empty())
            .map(|o| o.draft.clone())
    }

    /// `text` came from outside, over `shown` and its `mentions`. An earlier
    /// text from outside that nobody touched gives way; one edited since is a
    /// draft too, and is kept with the one under it.
    pub fn cover_draft(
        &mut self,
        shown: &str,
        mentions: Vec<ComposerMentionDto>,
        text: &str,
        cx: &mut Context<Self>,
    ) {
        let last = self.outside_at().map(|at| self.outside.remove(at));
        let (draft, used) = match last {
            Some(last) if last.shown && last.put.as_deref() == Some(shown) => {
                self.discard_message(cx);
                (last.draft, last.used)
            }
            Some(last) => {
                let used = self.set_aside(cx).with_mentions(mentions);
                OneShot::merge(&last.draft, last.used, shown, used)
            }
            None => (
                shown.to_string(),
                self.set_aside(cx).with_mentions(mentions),
            ),
        };
        self.outside.push(Outside {
            key: self.draft.clone(),
            put: Some(text.to_string()),
            draft,
            used,
            shown: true,
            before_read: self.draft_reading(),
        });
        if let Some(key) = self.draft.clone()
            && !self.draft_reading()
            && !self.draft_unknown
        {
            self._draft = None;
            self.save_now(&key, text);
            self.draft_saved = text.to_string();
        }
    }

    /// Whether the draft under a text from outside is to be back: the box was
    /// emptied, or, once the text was `sent`, the message left it. One sent
    /// from New Chat makes a chat of its own: its draft waits for New Chat.
    pub fn uncovers(&self, sent: bool, text: &str) -> bool {
        let Some(at) = self.outside_at() else {
            return false;
        };
        let in_new_chat = self.draft.as_ref().is_some_and(|k| k.chat_id.is_none());
        !self.draft_reading()
            && text.is_empty()
            && self.attachments.is_empty()
            && self.context.is_empty()
            && self.knowledge.is_empty()
            && if sent {
                !self.outside[at].shown && !in_new_chat
            } else {
                self.outside[at].shown
            }
    }

    /// The text from outside is gone: the draft under it, its files put back.
    pub fn uncover_draft(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Option<(String, Vec<ComposerMentionDto>)> {
        let mut under = self.outside.remove(self.outside_at()?);
        let mentions = std::mem::take(&mut under.used.mentions);
        self.put_draft(under.used, cx);
        Some((under.draft, mentions))
    }

    /// Whether the box holds the text from outside, or the message with it
    /// has gone.
    pub fn outside_shown(&mut self, shown: bool) {
        if let Some(at) = self.outside_at() {
            self.outside[at].shown = shown;
        }
    }

    /// The stored draft was read. Its text, for the box; None when a text
    /// from outside came first, which the draft now goes under.
    pub(super) fn draft_read(&mut self, read: Draft, cx: &mut Context<Self>) -> Option<String> {
        let covered = read.covered.unwrap_or_default();
        let at = self.outside_at();
        if let Some(at) = at
            && self.outside[at].before_read
        {
            let over = self.outside.remove(at);
            let (below, _) =
                OneShot::merge(&covered, self.text_only(), &read.text, self.text_only());
            let (draft, used) =
                OneShot::merge(&below, self.text_only(), &over.draft, over.used.clone());
            self.outside.push(Outside {
                draft,
                used,
                before_read: false,
                ..over
            });
            return None;
        }
        match at {
            // Sent since, or emptied: the draft is alone again.
            Some(at) if covered.is_empty() => {
                let under = self.outside.remove(at);
                self.put_draft(under.used, cx);
            }
            Some(at) if self.outside[at].draft == covered => self.outside[at].shown = false,
            _ if covered.is_empty() => {}
            _ => {
                self.outside.retain(|o| o.key != self.draft);
                self.outside.push(Outside {
                    key: self.draft.clone(),
                    put: None,
                    draft: covered,
                    used: self.text_only(),
                    shown: false,
                    before_read: false,
                });
            }
        }
        Some(read.text)
    }

    /// The stored draft can't be read: it is left alone.
    pub(super) fn draft_unread(&mut self) {
        self.draft_unknown = true;
        if let Some(at) = self.outside_at() {
            self.outside[at].before_read = false;
        }
    }

    /// Another draft is shown. A temporary chat keeps none, and what came
    /// over a draft that was never read is not kept, as typed words aren't.
    pub(super) fn leave_outside(&mut self) {
        self.outside.retain(|o| o.key.is_some() && !o.before_read);
    }

    pub(super) fn rekey_outside(&mut self, from: &str, to: &str) {
        for key in self.outside.iter_mut().filter_map(|o| o.key.as_mut()) {
            if key.chat_id.as_deref() == Some(from) {
                key.chat_id = Some(to.to_string());
            }
        }
    }
}

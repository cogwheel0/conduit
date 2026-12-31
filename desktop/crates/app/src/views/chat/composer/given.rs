//! What the field is given besides typing, and for which composition.

use super::*;

/// Text given to the field ([`ChatComposer::give_text`]).
#[derive(Clone, Debug)]
pub(crate) enum Given {
    /// At the caret.
    AtCaret(String),
    /// An MCP item's text, at the caret, while the field has room for it.
    Content(String),
    /// A saved recording's words, after what the field holds.
    Dictated(String),
    /// Files picked.
    Files(Vec<std::path::PathBuf>),
    /// A refused message, before what the field holds, and its way here from
    /// other drafts.
    Refused(
        String,
        Box<crate::stores::composer::OneShot>,
        Option<crate::stores::composer::WayHome>,
    ),
}

impl ChatComposer {
    /// Text the app gives the field, at the caret: the one way in besides
    /// typing (Ask Conduit, a prefill, a handoff's prompt), with MCP Content's
    /// Insert. While the chat's draft is read it waits, in order, and goes
    /// in after the draft once the read has ended.
    pub fn give_text(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if text.is_empty() {
            return;
        }
        let ticket = self.composer.read(cx).ticket();
        self.give_for(ticket, Given::AtCaret(text.to_string()), window, cx);
    }

    /// Gives `ticket`'s composition what was asked for in it: once its draft is
    /// read, and once it is back when something from outside has the box. Any
    /// other has moved on, and gets nothing.
    pub(crate) fn give_for(
        &mut self,
        ticket: CompositionTicket,
        given: Given,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.composer.read(cx).keeps(ticket) {
            self.waiting.push((ticket, given));
            self.give_waiting(window, cx);
        }
    }

    /// Whether the field has room for an MCP item's `text`.
    pub(super) fn takes_content(&self, text: &str, cx: &App) -> bool {
        let caret = self.input.read(cx).cursor();
        crate::views::chat::composer_panels::insertion::fits(&self.text(cx), caret..caret, text)
    }

    fn put_given(&mut self, given: Given, window: &mut Window, cx: &mut Context<Self>) {
        match given {
            Given::AtCaret(text) => self.insert_at_caret(&text, window, cx),
            // The draft read meanwhile can leave no room.
            Given::Content(text) if self.takes_content(&text, cx) => {
                self.insert_at_caret(&text, window, cx)
            }
            Given::Content(_) => self
                .composer
                .update(cx, |_, cx| cx.emit(ComposerEvent::ContentTooLarge)),
            Given::Dictated(text) => {
                let current = self.text(cx);
                self.set_text(&join_dictated(&current, &text), window, cx);
                self.focus_input(window, cx);
            }
            Given::Files(paths) => self.composer.update(cx, |c, cx| c.add_paths(&paths, cx)),
            Given::Refused(text, used, way) => {
                let mentions = used.mentions.clone();
                self.composer.update(cx, |c, cx| c.put_refused(*used, cx));
                self.restore_with(&text, &mentions, window, cx);
                if let Some(way) = way {
                    let text = self.text(cx);
                    self.composer.update(cx, |c, cx| c.box_has(way, &text, cx));
                }
            }
        }
    }

    /// What was given for the composition shown, now that its draft is read.
    pub(super) fn give_waiting(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let store = self.composer.read(cx);
        if store.draft_reading() {
            return;
        }
        let ticket = store.ticket();
        let (now, later): (Vec<_>, Vec<_>) = std::mem::take(&mut self.waiting)
            .into_iter()
            .partition(|(given_for, _)| *given_for == ticket);
        self.waiting = later;
        for (_, given) in now {
            self.put_given(given, window, cx);
        }
    }
}

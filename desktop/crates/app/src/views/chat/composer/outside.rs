//! What comes from outside (a Shortcut, a link, shared files, a handoff) in
//! the message box ([`ComposerStore::begin_outside`]).

use super::*;

impl ChatComposer {
    /// `text` comes in from outside, in the new chat shown: the draft there is
    /// put aside whole ([`ComposerStore::begin_outside`]), and the prompt form,
    /// panel, menu and dictation that were its go. An earlier one still in the
    /// box stays before it; the one that came last is there once, while nobody
    /// changed the words. True when nobody changed what the box holds from
    /// outside.
    pub fn start_outside(
        &mut self,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        self.form = None;
        self.prompt_request += 1;
        self.panel = None;
        self.menu = None;
        // Dictation ends with no base left: its later words write nothing.
        let base = self.dictation_base.take();
        self.cancel_dictation(window, cx);
        if let Some(base) = base {
            self.set_text(&base, window, cx);
        }
        let (was, mentions) = (self.text(cx), self.mentions(cx));
        let as_it_came = self.composer.read(cx).outside_ends(true, &was);
        let same = self.composer.read(cx).outside_said_last(text, &was);
        let alone = self
            .composer
            .update(cx, |c, cx| c.begin_outside(&was, mentions.clone(), cx));
        if alone || !same {
            self.set_text(text, window, cx);
        }
        if !alone && !same {
            self.restore_with(&was, &mentions, window, cx);
        }
        let words = self.text(cx);
        self.composer
            .update(cx, |c, _| c.outside_said(text, &words));
        cx.notify();
        alone || as_it_came
    }

    /// Says that nothing is left of what came from outside, unless a prompt
    /// or dictation is about to fill the box.
    pub(crate) fn outside_emptied(&mut self, cx: &mut Context<Self>) {
        let ends = self.composer.read(cx).outside_ends(false, &self.text(cx));
        if ends && !self.filling(cx) {
            cx.emit(ChatComposerEvent::OutsideEmptied);
        }
    }

    /// A prompt or dictation is about to put words in the box.
    pub(crate) fn filling(&self, cx: &App) -> bool {
        let rendering = self.rendering.as_ref();
        self.form.is_some()
            || rendering.is_some_and(|(request, ..)| *request == self.prompt_request)
            || self.dictating(cx)
    }
}

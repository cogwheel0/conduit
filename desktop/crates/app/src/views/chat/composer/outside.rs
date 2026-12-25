//! The box and a text from outside over its draft
//! ([`ComposerStore::cover_draft`]).

use super::*;

impl ChatComposer {
    /// Content from outside lands in the new chat shown: `text` alone is in
    /// the message box, and the draft that was there, with its files, waits
    /// under it. The last composition's prompt form, panel and menu go, and a
    /// prompt still being rendered for it and its dictation land nowhere.
    pub fn start_fresh(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.form = None;
        self.prompt_request += 1;
        self.panel = None;
        self.menu = None;
        // Dictation for the last composition ends: with no base left, its
        // later words and its cancel write nothing.
        let base = self.dictation_base.take();
        self.cancel_dictation(window, cx);
        if let Some(base) = base {
            self.set_text(&base, window, cx);
        }
        self.cover(text, window, cx);
        cx.notify();
    }

    pub(super) fn cover(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        let (shown, mentions) = (self.text(cx), self.mentions(cx));
        self.composer
            .update(cx, |c, cx| c.cover_draft(&shown, mentions, text, cx));
        self.set_text(text, window, cx);
    }

    /// `text`, which came from outside, was not sent: it is to be back over the
    /// draft, not in it, also where the draft was back already.
    pub(super) fn cover_again(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if self.composer.read(cx).covers_draft() {
            self.composer.update(cx, |c, _| c.outside_shown(true));
            return;
        }
        self.cover(text, window, cx);
        self.input.update(cx, |s, cx| s.set_value("", window, cx));
    }

    /// The message taken from the box goes out. Whoever sends it takes what
    /// it uses as it hears of it, before the draft under it is back.
    pub(super) fn send_out(
        &mut self,
        message: ChatComposerEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.emit(message);
        cx.defer_in(window, |c, window, cx| c.uncover(true, window, cx));
        cx.notify();
    }

    /// Brings back the draft under a text from outside that was `sent`, or
    /// that was emptied by hand.
    pub(super) fn uncover(&mut self, sent: bool, window: &mut Window, cx: &mut Context<Self>) {
        // A `/` prompt chosen for the box empties it while it is filled in.
        let rendering = self
            .rendering
            .as_ref()
            .is_some_and(|(request, ..)| *request == self.prompt_request);
        let filling = self.form.is_some() || rendering || self.dictating(cx);
        let text = self.text(cx);
        if filling || !self.composer.read(cx).uncovers(sent, &text) {
            return;
        }
        let under = self.composer.update(cx, |c, cx| c.uncover_draft(cx));
        if let Some((text, mentions)) = under {
            self.restore_with(&text, &mentions, window, cx);
        }
    }
}

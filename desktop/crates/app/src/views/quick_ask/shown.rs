//! The panel comes on screen and goes.

use super::*;

impl QuickAskView {
    /// The keyboard as the panel comes on screen: in the message box, unless a form that
    /// was left open over it has it, or a card that waits there.
    pub fn focus_shown(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let in_a_form = self.composer.read(cx).form_has_keyboard(window, cx);
        if !in_a_form && !self.card_has_keyboard(window, cx) {
            self.focus_composer(window, cx);
        }
    }

    /// The panel comes on screen, or goes: going, it leaves its chat, which
    /// is read up to now; coming back, its chat is shown again. A list
    /// left open goes with it: the message box has the keyboard as it comes back.
    pub fn set_shown(&mut self, shown: bool, cx: &mut Context<Self>) {
        if !shown {
            self.leave_chat(cx);
            self.composer.update(cx, |c, cx| c.close_lists(cx));
        } else if !self.shown
            && let Some(id) = self.chat_id(cx)
        {
            self.stores
                .chat_list
                .update(cx, |c, cx| c.mark_read(&id, cx));
        }
        self.shown = shown;
        self.report_shown(cx);
    }
}

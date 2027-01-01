//! Dictation held to talk: the microphone, or its key, goes down and is let go
//! ([`crate::hold`]).

use conduit_protocol::CallHoldEnd;

use super::*;
use crate::hold::{self, By, Talks};

impl ChatComposer {
    /// The Dictate shortcut: held where Hold to Talk is on and the key is known to
    /// be down, else the microphone's own press. Its repeats are none.
    pub fn dictate_key(&mut self, key: Option<u16>, window: &mut Window, cx: &mut Context<Self>) {
        if hold::is_held(cx) {
            return;
        }
        match key.filter(|_| hold::is_on(cx)) {
            Some(key) => self.press_to_dictate(By::Key(key), window, cx),
            None => self.toggle_dictation(window, cx),
        }
    }

    /// The microphone goes down.
    pub fn press_to_dictate(&mut self, by: By, window: &mut Window, cx: &mut Context<Self>) {
        let Some(store) = self.dictation.clone().filter(|_| !hold::is_held(cx)) else {
            return;
        };
        let began = !store.read(cx).is_active();
        if began {
            self.toggle_dictation(window, cx);
            if !store.read(cx).is_active() {
                // Nothing may be dictated here now.
                return;
            }
            store.update(cx, |s, _| s.set_through_pauses(true));
            let text = cx.l10n().voice_hold_release();
            self.say_while_dictating(text, window, cx);
        }
        let composer = cx.weak_entity();
        hold::begin(by, Talks::Dictation { composer, began }, window, cx);
        cx.notify();
    }

    /// The microphone is let go, which means `end`.
    pub fn let_go(
        &mut self,
        end: CallHoldEnd,
        began: bool,
        taken_away: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(store) = self.dictation.clone() else {
            return;
        };
        store.update(cx, |s, _| s.set_through_pauses(false));
        cx.notify();
        if !store.read(cx).is_active() {
            return;
        }
        match end {
            // What the press found under way, it stops, as the button does.
            CallHoldEnd::Tap | CallHoldEnd::Send if !began => self.toggle_dictation(window, cx),
            // It goes on until the next press.
            CallHoldEnd::Tap => {
                let text = cx.l10n().desktop_listening();
                self.say_while_dictating(text, window, cx);
            }
            CallHoldEnd::Send => self.stop_dictation(window, cx),
            CallHoldEnd::Undo | CallHoldEnd::Discard if !began => {}
            // Its words stay in the box, and don't go out by themselves.
            CallHoldEnd::Undo | CallHoldEnd::Discard if taken_away => {
                self.dictation_taken = true;
                self.stop_dictation(window, cx);
            }
            CallHoldEnd::Undo | CallHoldEnd::Discard => self.cancel_dictation(window, cx),
            CallHoldEnd::Unknown => self.stop_dictation(window, cx),
        }
    }

    pub fn is_dictating(&self, cx: &App) -> bool {
        (self.dictation.as_ref()).is_some_and(|d| d.read(cx).is_active())
    }

    /// The empty box says `text` meanwhile.
    fn say_while_dictating(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        self.input
            .update(cx, |s, cx| s.set_placeholder(text, window, cx));
    }
}

//! Dictation held to talk: the microphone, or its key, goes down and is let go
//! ([`crate::hold`]).

use conduit_protocol::CallHoldEnd;

use super::*;
use crate::hold::{self, By, Press, Talks};
use crate::stores::dictation::Phase;

impl ChatComposer {
    /// The Dictate shortcut, or its menu item: held where Hold to Talk is on and the key
    /// goes down now, else the microphone's own press. Its repeats are none.
    pub fn dictate_key(&mut self, press: Press, window: &mut Window, cx: &mut Context<Self>) {
        if hold::is_held(cx) {
            return;
        }
        match press {
            Press::Down(by) if hold::is_on(cx) => self.press_to_dictate(by, window, cx),
            Press::Repeat(_) => {}
            _ => self.toggle_dictation(window, cx),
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
            let text = cx.l10n().voice_hold_release();
            self.say_while_dictating(text, window, cx);
        }
        store.update(cx, |s, _| s.set_through_pauses(true));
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
        let (active, phase) = {
            let store = store.read(cx);
            (store.is_active(), store.phase.clone())
        };
        if !active {
            return;
        }
        // All was said, and its words are on their way: they come.
        if phase == Phase::Transcribing && (taken_away || end == CallHoldEnd::Send) {
            self.dictation_taken |= taken_away;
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
            // Before the microphone was open.
            CallHoldEnd::Send if phase == Phase::Starting => {
                self.cancel_dictation(window, cx);
                store.update(cx, |s, cx| s.say_nothing_heard(cx));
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

    /// The window is closed, or hides for that, with the microphone held or not: nothing
    /// listens without one. What was said comes into the box, and isn't sent.
    pub fn window_gone(&mut self, cx: &mut Context<Self>) {
        let store = self.dictation.clone().filter(|d| d.read(cx).is_active());
        if let Some(store) = store {
            self.dictation_taken = true;
            store.update(cx, |s, cx| {
                s.set_through_pauses(false);
                if s.is_listening() {
                    s.stop(cx);
                }
            });
        }
    }

    /// The box can't be written once its window is closed: the last words of a dictation
    /// go into its stored draft then, where the next window finds them.
    pub(super) fn hears_without_window(
        store: &Entity<DictationStore>,
        cx: &mut Context<Self>,
    ) -> Subscription {
        cx.subscribe(store, |this, _, e: &DictationEvent, cx| {
            // One that is being updated can't be asked, but is there.
            if cx.windows().contains(&this.window_handle) {
                return;
            }
            let text = match (e, &this.dictation_base) {
                (DictationEvent::Text { text, .. }, Some(base)) => join_dictated(base, text),
                (DictationEvent::Ended { restore: true }, Some(base)) => base.clone(),
                _ => return,
            };
            (this.composer).update(cx, |c, cx| c.save_typed(&text, cx));
            this.unseen = Some(text);
        })
    }

    /// The empty box says `text` meanwhile.
    fn say_while_dictating(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        self.input
            .update(cx, |s, cx| s.set_placeholder(text, window, cx));
    }
}

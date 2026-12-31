//! Where a chat was left, for when it is shown again in the same window: the lines that
//! were read, by what they say, or the question that stood on top. A chat left at its end,
//! or going along with an answer, has none, and is shown at its end.
//!
//! The first copy of the chat can be an older one, and an answer gets its text a moment
//! after its row. The page looks for the lines until it has them ([`super::held_words`]),
//! or somebody goes elsewhere.

use super::*;

/// How long the lines are looked for once the chat has all it had.
const LOOKS_FOR: std::time::Duration = std::time::Duration::from_secs(2);
/// And while the chat may still get what it had: the copy shown can be an older one.
const WAITS_FOR: std::time::Duration = std::time::Duration::from_secs(10);

#[derive(Clone)]
pub struct Place {
    what: Read,
    /// The chat's last message then. A copy without it is an older one.
    last: String,
}

#[derive(Clone)]
enum Read {
    Lines(held_words::Held),
    /// The question on top of the page.
    Question(String),
}

pub(super) struct Coming {
    place: Place,
    /// Since when the chat is shown again.
    begun: Option<std::time::Instant>,
    /// Since when the chat has all it had, and the lines are looked for.
    whole: Option<std::time::Instant>,
    /// The page went to their message, to look there.
    looks: bool,
}

impl Coming {
    /// Somebody reads what is there by now.
    fn is_late(&self, now: std::time::Instant) -> bool {
        (self.begun).is_some_and(|begun| now.duration_since(begun) > WAITS_FOR)
    }
}

impl Transcript {
    /// Where the page is, by messages: a row can go by an older id. None at the chat's end.
    pub fn place(&self, cx: &App) -> Option<Place> {
        let now = cx.background_executor().now();
        if let Some(coming) = self.coming.as_ref().filter(|coming| !coming.is_late(now)) {
            return Some(coming.place.clone());
        }
        let store = self.store.read(cx);
        let message = |key: &str| {
            let rows = store.rows().iter();
            let row = rows.zip(&self.keys).find(|(_, is)| *is == key)?.0;
            store.message_of(*row)
        };
        // An answer that is waited for has no id yet.
        let last = (store.rows().iter().rev()).find_map(|row| store.message_of(*row))?;
        if self.holds_turn() {
            let question = message(self.pinned_question()?)?;
            let what = Read::Question(question);
            return Some(Place { what, last });
        }
        if !self.is_away_from_end() {
            return None;
        }
        let mut lines = self.held.borrow().read()?;
        lines.row = message(&lines.row)?;
        let what = Read::Lines(lines);
        Some(Place { what, last })
    }

    #[cfg(test)]
    pub fn is_coming_back(&self) -> bool {
        self.coming.is_some()
    }

    /// The chat is shown again: the page goes to `place`.
    pub fn come_back(&mut self, place: Place) {
        self.coming = Some(Coming {
            place,
            begun: None,
            whole: None,
            looks: false,
        });
    }

    /// Somebody goes elsewhere: nothing takes the page back.
    pub(super) fn goes_elsewhere(&mut self) {
        self.has_come();
        self.held.borrow_mut().forget_lost();
    }

    /// The lines are there, or won't be.
    fn has_come(&mut self) {
        self.coming = None;
        self.held.borrow_mut().stop_looking();
    }

    /// The rows are others: the page goes to the message the place is in, if that is there.
    pub(super) fn comes_back(&mut self, cx: &mut Context<Self>) {
        let Some(coming) = &mut self.coming else {
            return;
        };
        let store = self.store.read(cx);
        let row_of = |id: &str| {
            let mut rows = store.rows().iter();
            rows.position(|row| store.message_of(*row).as_deref() == Some(id))
        };
        // As stored: the answer being written is told before the rest is read.
        let is_whole = (store.messages().iter()).any(|m| m.id == coming.place.last);
        let now = cx.background_executor().now();
        coming.begun.get_or_insert(now);
        if is_whole {
            coming.whole.get_or_insert(now);
        }
        if coming.is_late(now) {
            return self.has_come();
        }
        match coming.place.what.clone() {
            Read::Question(id) => {
                let Some(ix) = row_of(&id) else {
                    return self.gives_up(is_whole);
                };
                let key = self.keys[ix].clone();
                self.has_come();
                self.pin_again(key, cx);
            }
            Read::Lines(mut lines) => {
                let Some(ix) = row_of(&lines.row) else {
                    return self.gives_up(is_whole);
                };
                coming.looks = true;
                lines.row = self.keys[ix].clone();
                let offset = (self.top_inset - lines.row_top).max(0.);
                self.held.borrow_mut().look_for(lines);
                self.list.set_follow_mode(FollowMode::Tail);
                self.list.scroll_to(gpui_kit::ListOffset {
                    item_ix: ix,
                    offset_in_item: px(offset),
                });
                self.make_room(cx);
            }
        }
    }

    /// The message is gone, or older than what a chat is opened with.
    fn gives_up(&mut self, is_whole: bool) {
        if is_whole {
            self.has_come();
        }
    }

    /// Before each layout: whether the lines were found, or it was long enough.
    pub(super) fn step_coming(&mut self, window: &mut Window, cx: &App) {
        let Some(coming) = &self.coming else {
            return;
        };
        let now = cx.background_executor().now();
        let long = (coming.whole).is_some_and(|whole| now.duration_since(whole) > LOOKS_FOR);
        let is_there = coming.looks && (long || !self.held.borrow().looks());
        if is_there || coming.is_late(now) {
            self.has_come();
            return;
        }
        // Its message may still come.
        if !coming.looks {
            return;
        }
        window.request_animation_frame();
    }
}

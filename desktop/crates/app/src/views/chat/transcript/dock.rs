//! What stands over the page's end: the message box, and what docks on it by itself (a
//! notice, an approval, the queue, a task list).
//!
//! Only the box moves the page, as somebody types into it. What comes or goes by itself
//! lies over the page: it makes the chat scroll further, so that nothing stays hidden,
//! and the next words of an answer go on above it. A notice, gone in seconds, they don't
//! wait for.

use std::cell::Cell;
use std::rc::Rc;

use super::*;

/// What the pane measures of it, in points.
#[derive(Clone, Default)]
pub struct Dock {
    /// All of it.
    pub all: Rc<Cell<f32>>,
    /// The message box; none where nothing else docks.
    pub message_box: Rc<Cell<Option<f32>>>,
    pub notices: Rc<Cell<f32>>,
}

/// The room under the chat's end that the page was laid out with.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Room {
    /// Its height. More than the dock's while the page would fall without it.
    pub height: f32,
    /// How much of it came by itself since the page last went to the end.
    pub over: f32,
    /// The dock and its box, as they were then.
    all: f32,
    message_box: f32,
}

impl Transcript {
    /// Before each layout: takes the dock as it is now. The page stays, but for what the
    /// message box grew.
    pub(super) fn step_dock(&mut self) {
        let all = self.dock.all.get();
        let message_box = self.dock.message_box.get().unwrap_or(all);
        let was = std::mem::replace(&mut self.room.all, all);
        let by_box = message_box - std::mem::replace(&mut self.room.message_box, message_box);
        if was == 0. {
            self.room.height = all;
            return;
        }
        self.room.height += by_box;
        self.at_real_end();
        let by_itself = all - was - by_box;
        if by_itself.abs() > 0.5 {
            // An answer that just ended still goes to its end, below.
            if self.list.is_following_tail() && self.rest.is_none() {
                self.keep_place();
            }
            self.room.over = (self.room.over + by_itself).clamp(0., (all - message_box).max(0.));
        }
        if self.room.height <= all || self.has_room {
            self.room.height = all;
        } else if let Some(end) = self.reachable_end() {
            // As much as the page reaches into it.
            let into = self.room.height - (end - self.scroll_offset()).max(0.);
            self.room.height = into.max(all);
        }
    }

    /// Where the list itself follows, it stands at the very end: nothing is over that.
    fn at_real_end(&mut self) {
        if self.list.is_following_tail() {
            self.room.over = 0.;
        }
    }

    /// The answer goes on: above all that docks, but for a notice.
    pub(super) fn end_above_dock(&mut self) {
        self.at_real_end();
        self.room.over = self.room.over.min(self.dock.notices.get());
    }

    /// The chat's end as far as the page goes by itself.
    pub(super) fn followed_end(&self) -> Option<f32> {
        Some((self.reachable_end()? - self.room.over).max(0.))
    }

    /// The page is at the end it follows, and follows it on.
    pub(super) fn follow_from_end(&mut self) {
        if self.room.over > 0.5 || self.room.height > self.room.all + 0.5 {
            self.keep_place();
        } else {
            self.list.scroll_to_end();
        }
    }
}

//! A newer copy of the chat can have fewer words: a filter on the server takes something
//! out after the last word, or an answer is changed on another device. Under what is read
//! there is less than a page then, and it would fall. It stays, and the page goes past the
//! chat's end until somebody scrolls. The room for that is the one under a pinned question
//! ([`super::turn_pin`]).

use gpui_kit::Task;

use super::*;

/// How long the newer copy can take to be laid out: its text is parsed beside the page.
const LAID_OUT_WITHIN: std::time::Duration = std::time::Duration::from_secs(1);

/// How much of the chat's end stays on the page at least: a line.
const LEAST: f32 = 24.;

pub(super) struct KeptRoom {
    /// The newer copy may not be laid out yet.
    awaits: bool,
    /// How far down the page is.
    at: f32,
    _timer: Task<()>,
}

impl Transcript {
    /// Before the rows of a newer copy are laid out. Not where the message read is gone:
    /// then the page ends with the chat.
    pub(super) fn keep_room(&mut self, cx: &mut Context<Self>) {
        if self.turn_pin.is_some() {
            return;
        }
        if self.follows_end() || !self.has_row_read() {
            return self.drop_kept_room();
        }
        self.make_room(cx);
    }

    /// The page may go past the chat's end, for as long as its rows are laid out at least.
    pub(super) fn make_room(&mut self, cx: &mut Context<Self>) {
        let _timer = cx.spawn(async move |this, cx| {
            cx.background_executor().timer(LAID_OUT_WITHIN).await;
            let _ = this.update(cx, |t, cx| {
                if let Some(kept) = &mut t.kept_room {
                    kept.awaits = false;
                    cx.notify();
                }
            });
        });
        self.kept_room = Some(KeptRoom {
            awaits: true,
            at: self.scroll_offset(),
            _timer,
        });
        self.set_room(true);
    }

    /// Before each layout: the room goes once the page doesn't reach into it, or there would
    /// be nothing else on it.
    pub(super) fn step_kept_room(&mut self) {
        if self.turn_pin.is_some() {
            // It is the question's now, once that is there.
            if !self.awaits_question() {
                self.kept_room = None;
            }
            return;
        }
        let (at, end, follows) = (
            self.scroll_offset(),
            self.reachable_end(),
            self.follows_end(),
        );
        let page = self.page() - self.top_inset - self.bottom_inset();
        let Some(kept) = &mut self.kept_room else {
            return;
        };
        kept.at = at;
        if self.coming.is_some() {
            // Its text is still to come.
            return;
        }
        let into = end.map(|end| at - end);
        // All of the chat fits the page: that shows it.
        let fits = end.is_some_and(|end| end <= 0.5);
        let is_empty = into.is_some_and(|into| into > page - LEAST);
        let is_out = into.is_some_and(|into| into <= 0.5);
        let awaits = kept.awaits;
        if is_empty && !fits && !follows && self.brings_row_read() {
            return;
        }
        if follows || fits || is_empty || !awaits && is_out {
            self.drop_kept_room();
        }
    }

    /// So little is left of the message read that it ends above the page: that is brought in,
    /// for the nearest of its lines to take the place of those read.
    fn brings_row_read(&mut self) -> bool {
        let row = self.held.borrow_mut().row_to_bring();
        let ix = row.and_then(|row| self.keys.iter().position(|key| *key == row));
        let Some(ix) = ix else {
            return false;
        };
        self.list.scroll_to_reveal_item(ix);
        self.rests_here();
        true
    }

    pub(super) fn drop_kept_room(&mut self) {
        if self.kept_room.take().is_some() {
            let place = self.list.logical_scroll_top();
            let follows = self.list.is_following_tail();
            self.set_room(false);
            if follows {
                self.list.scroll_to_end();
            } else {
                self.list.scroll_to(place);
            }
        }
    }

    /// Somebody scrolled: no further down than the page was, or the chat goes.
    pub(super) fn scrolled_in_kept_room(&mut self) {
        let (at, end) = (self.scroll_offset(), self.reachable_end());
        let (Some(kept), Some(end)) = (&self.kept_room, end) else {
            return;
        };
        if at < end || at > kept.at {
            if at > end {
                self.list.scroll_by(px(kept.at.max(end) - at));
            }
            if self.scroll_offset() <= end + 0.5 {
                self.drop_kept_room();
            }
        }
    }
}

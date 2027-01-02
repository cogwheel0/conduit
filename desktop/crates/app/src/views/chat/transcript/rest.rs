//! Once the last word of an answer is out, nothing on the page moves by itself. The view
//! follows the answer to its end, and then keeps its place: what comes after (its
//! suggestions, a copy from the server, a picture) only adds below. The next turn is
//! followed from there. Only the buttons under a question come into view: the answer waits
//! for one of them.

use super::*;

/// Where the view is once an answer has ended.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Rest {
    /// The answer has ended: its last words are still let out, or not laid out yet.
    Awaited { laid_out: bool },
    /// Kept: the row at the top of the view, how far it is scrolled, and how far down
    /// the view's room went.
    At {
        key: String,
        offset: Pixels,
        room: f32,
    },
}

impl Transcript {
    /// The newest answer just ended. Eased from here on, the view goes as far as the
    /// answer: the list's own following would take its suggestions along.
    pub(super) fn rest_soon(&mut self, cx: &mut Context<Self>) {
        if self.follows_end() {
            self.ease_to_end(cx);
            self.rest = Some(Rest::Awaited { laid_out: false });
        }
    }

    /// The chat may be longer by itself: the page stays where its end was, and goes with
    /// the next answer asked for here. Where nothing came, that still is its end, and the
    /// list follows it again.
    pub(super) fn stay_at_old_end(&mut self) {
        if self.chase.is_none() && self.list.is_following_tail() {
            self.list.pause_following_tail();
            self.parked = true;
        }
    }

    /// Something more comes under an answer that had ended: the view stays.
    pub(super) fn rest_now(&mut self) {
        if self.rest.is_none() && self.list.is_following_tail() {
            self.keep_place();
        }
    }

    /// How much of the chat's end is no part of what the view follows: the newest
    /// answer's suggestions. The buttons under its question are.
    pub(super) fn below_answer(&self, cx: &App) -> f32 {
        self.under_answer(false, cx)
    }

    /// How high the buttons under the newest answer are (`asks`), or its suggestions.
    fn under_answer(&self, asks: bool, cx: &App) -> f32 {
        let newest = self.keys.last().and_then(|key| self.rows.get(key));
        (newest.filter(|row| row.asks(cx) == asks))
            .map_or(0., |row| f32::from(row.suggestions_height(cx)))
    }

    /// Whether the buttons of a question have just come below the view, which had the
    /// answer's end in it.
    fn buttons_came_below(&mut self, cx: &App) -> bool {
        let buttons = self.under_answer(true, cx);
        // Measured again, the chat's end is known in the next frame.
        let Some(end) = self.followed_end() else {
            return false;
        };
        let came = buttons > 0.5 && self.buttons <= 0.5;
        self.buttons = buttons;
        let at = self.scroll_offset();
        came && end > at + 0.5 && end - buttons <= at + 1.
    }

    /// The view is at the answer's end, and stays there.
    pub(super) fn settle_at_answers_end(&mut self, cx: &App) {
        let end = self.followed_end().unwrap_or_default() - self.below_answer(cx);
        let by = end.max(0.) - self.scroll_offset();
        self.list.set_follow_mode(FollowMode::Normal);
        if by.abs() > 0.5 {
            self.list.scroll_by(px(by));
        }
        self.keep_place();
    }

    fn room(&self) -> f32 {
        let all = self.dock.all.get();
        let message_box = self.dock.message_box.get().unwrap_or(all);
        f32::from(self.list.viewport_bounds().size.height) - message_box
    }

    pub(super) fn keep_place(&mut self) {
        let top = self.list.logical_scroll_top();
        self.rest = self.keys.get(top.item_ix).map(|key| Rest::At {
            key: key.clone(),
            offset: top.offset_in_item,
            room: self.room(),
        });
        self.list.set_follow_mode(FollowMode::Normal);
    }

    /// The view was moved while it rests: from here on that is its place.
    pub(super) fn rests_here(&mut self) {
        if matches!(self.rest, Some(Rest::At { .. })) {
            self.keep_place();
        }
    }

    /// The view may move again. Nothing does yet, and once it is at the chat's end, that
    /// is followed.
    pub(super) fn end_rest(&mut self) {
        if matches!(self.rest.take(), Some(Rest::At { .. })) {
            let place = self.list.logical_scroll_top();
            self.list.set_follow_mode(FollowMode::Tail);
            self.list.scroll_to(place);
        }
    }

    /// Before each layout: rests once the last words are laid out, and then keeps the
    /// view where it is, whatever its rows were measured as since. What was above the
    /// message box stays above it as that grows, or the window gets lower.
    pub(super) fn step_rest(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.went_with_words() {
            self.rests_here();
        }
        let buttons_came = self.buttons_came_below(cx);
        match self.rest.clone() {
            None => {}
            Some(Rest::At { .. }) if buttons_came => {
                self.rest = Some(Rest::Awaited { laid_out: true });
                self.parked = true;
                self.ease_to_end(cx);
                window.request_animation_frame();
            }
            Some(Rest::Awaited { .. }) if !self.follows_end() => self.rest = None,
            Some(Rest::Awaited { laid_out }) => {
                let newest = self.keys.last().and_then(|key| self.rows.get(key));
                if !newest.is_some_and(|row| row.text_out(cx)) {
                    // Words being let out draw their own frames.
                    return;
                }
                if !laid_out {
                    self.rest = Some(Rest::Awaited { laid_out: true });
                    window.request_animation_frame();
                } else if self.chase.is_none() {
                    self.settle_at_answers_end(cx);
                }
            }
            Some(Rest::At { key, offset, room }) => {
                let Some(item_ix) = self.keys.iter().position(|k| *k == key) else {
                    self.end_rest();
                    return;
                };
                let place = gpui_kit::ListOffset {
                    item_ix,
                    offset_in_item: offset,
                };
                let is = self.list.logical_scroll_top();
                if (is.item_ix, is.offset_in_item) != (item_ix, offset) {
                    self.list.scroll_to(place);
                }
                let less = room - self.room();
                if less.abs() > 0.5 {
                    self.taken_by_hand();
                    self.list.scroll_by(px(less));
                    self.keep_place();
                }
            }
        }
    }
}

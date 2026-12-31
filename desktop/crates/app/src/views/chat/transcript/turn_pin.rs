//! A sent message goes to the top of the page and stays there while its answer grows
//! below it, as on the phones. The rules are the core's (`turn_pin.json`).
//!
//! * The list is laid out from the question's row, so nothing below can move it. Under
//!   the last row is one of room, higher than any page and out of reach: a scroll goes
//!   no further than [`furthest`].
//! * An answer longer than the page runs on below it. It is not followed: that would
//!   move the text under one's eyes with every line.
//! * Once the person scrolls, the question is let go of. The room goes when it is out
//!   of view, so that nothing on the page falls.

use super::*;
use conduit_protocol::QueuePhase;

/// How long the question takes to the top (the phones' 220 ms).
const RESPONSE: f32 = 0.22;
/// How often the question's row is waited for before the page follows the end instead.
const TRIES: u8 = 12;
/// How high the room is.
const ROOM: f32 = 20_000.;

pub(super) fn room() -> AnyElement {
    div().h(px(ROOM)).into_any_element()
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum At {
    /// Its row has not been laid out yet.
    Awaited(u8),
    /// On its way to the top.
    Moving(Chase, std::time::Instant),
    Top,
    /// The person scrolled: only the room is left of it.
    LetGo,
}

#[derive(Debug)]
pub(super) struct TurnPin {
    /// The question's row.
    key: String,
    /// The questions that were there before.
    before: HashSet<String>,
    /// There is nothing to move from: a chat's first message.
    at_once: bool,
    at: At,
    /// How far down in the chat it was at the last layout: scrolled past, its row has
    /// no place any more.
    top: Option<f32>,
}

/// How far a page scrolls with a question pinned: to the chat's `end`, or until the
/// question is at the top.
fn furthest(question: f32, end: f32) -> f32 {
    question.max(end)
}

/// Whether Jump to Latest shows with `below` of the chat under the page, being shown
/// or not. Not while the page moves by itself.
pub(super) fn shows_jump(showing: bool, moving: bool, below: f32) -> bool {
    !moving && below > if showing { 12. } else { 48. }
}

/// Whether a message of the queue is pinned as it goes: not where that takes somebody
/// away from what they read.
fn pins_queued(at_end: bool, holds_pin: bool) -> bool {
    at_end || holds_pin
}

impl Transcript {
    /// A message was sent from this window: its question goes to the top. `at_once`
    /// for a chat's first.
    pub fn pin_sent(&mut self, at_once: bool, cx: &mut Context<Self>) {
        self.sync(cx);
        let questions = self.questions(cx);
        match questions.split_last() {
            Some((sent, before)) if sent == "pending" => {
                self.pin(sent.clone(), before.iter().cloned().collect(), at_once, cx);
            }
            // It went nowhere, or is there already under its own id.
            _ => self.scroll_to_end(cx),
        }
    }

    fn pin(&mut self, key: String, before: HashSet<String>, at_once: bool, cx: &mut Context<Self>) {
        self.goes_elsewhere();
        self.let_go();
        // From far up, only the last page is gone through.
        let far =
            (self.reachable_end()).is_some_and(|end| end - self.scroll_offset() > self.page());
        self.list.set_follow_mode(FollowMode::Normal);
        // Near it, the room under the question before stays, or that would fall.
        if far && !at_once {
            self.set_room(false);
            self.list.scroll_to_end();
        }
        self.turn_pin = Some(TurnPin {
            key,
            before,
            at_once,
            at: At::Awaited(0),
            top: None,
        });
        cx.notify();
    }

    /// The question on top of the page, or on its way there.
    pub(super) fn pinned_question(&self) -> Option<&String> {
        self.turn_pin.as_ref().map(|pin| &pin.key)
    }

    /// As if question `id` had just been sent.
    #[cfg(test)]
    pub fn pin_question(&mut self, id: &str, cx: &mut Context<Self>) {
        self.pin_again(id.to_string(), cx);
    }

    /// The chat is shown again with its question `key` on top.
    pub(super) fn pin_again(&mut self, key: String, cx: &mut Context<Self>) {
        let ix = self.keys.iter().position(|is| *is == key).unwrap_or(0);
        let before = self.questions(cx).into_iter().filter(|is| *is != key);
        let before = before.collect();
        self.list.set_follow_mode(FollowMode::Normal);
        // With less than a page below it, the list would stop at the chat's end.
        self.set_room(true);
        // Laid out from there, it is known where it stands.
        self.list.scroll_to(gpui_kit::ListOffset {
            item_ix: ix,
            offset_in_item: px(0.),
        });
        self.turn_pin = Some(TurnPin {
            key,
            before,
            at_once: true,
            at: At::Awaited(0),
            top: None,
        });
        cx.notify();
    }

    /// The keys of the questions shown, in order.
    fn questions(&self, cx: &App) -> Vec<String> {
        let store = self.store.read(cx);
        let rows = store.rows().iter().zip(&self.keys);
        let asks = |row: &Row| match row {
            Row::Stored(i) => store.messages()[*i].role == "user",
            row => *row == Row::Pending,
        };
        rows.filter(|(row, _)| asks(row))
            .map(|(_, key)| key.clone())
            .collect()
    }

    pub(super) fn page(&self) -> f32 {
        f32::from(self.list.viewport_bounds().size.height)
    }

    /// Whether a message of the queue is on its way.
    pub(super) fn queue_goes(&self, store: &ChatStore) -> bool {
        self.queue_sends
            || store.queue.phase == QueuePhase::Admitting
            || store.queue.drafts.iter().any(|draft| draft.frozen)
    }

    /// The rows changed. The question goes by another id once it is stored; gone
    /// altogether, the page rests at the chat's end. One that comes out of the queue is
    /// pinned. Says whether a new one is another device's.
    pub(super) fn turn_pin_follows(&mut self, was_at_end: bool, cx: &mut Context<Self>) -> bool {
        let queue = &self.store.read(cx).queue;
        let frozen = |frozen: bool| {
            let drafts = queue
                .drafts
                .iter()
                .filter(move |draft| draft.frozen == frozen);
            drafts.map(|draft| draft.id.clone())
        };
        // One that is back in the queue didn't go.
        self.queue_sends &= !frozen(false).any(|id| self.queue_frozen.contains(&id));
        self.queue_frozen = frozen(true).collect();
        self.queue_sends |= queue.phase == QueuePhase::Admitting || !self.queue_frozen.is_empty();
        self.queue_sends &= !queue.admission_failed;
        let questions = self.questions(cx);
        let newest = questions.last();
        if let Some(pin) = &mut self.turn_pin
            && !self.keys.contains(&pin.key)
        {
            match newest.filter(|key| !pin.before.contains(*key)) {
                Some(key) => pin.key = key.clone(),
                None if matches!(pin.at, At::LetGo) => self.drop_turn_pin(),
                None => {
                    self.drop_turn_pin();
                    self.scroll_to_end(cx);
                }
            }
        }
        let known = std::mem::replace(&mut self.newest_question, newest.cloned());
        let new = newest.is_some_and(|key| key != "pending") && known.as_ref() != newest;
        // An answer deleted or a branch left can show an older question last.
        let came = |known: &String| known != "pending" && questions.contains(known);
        let came = new && known.as_ref().is_some_and(came);
        // Hermes's own queue says it of the turn.
        let began = (self.store.read(cx).live.as_ref()).is_some_and(|live| live.queued_here);
        if !new || !(self.queue_sends || began) {
            return came && self.turn_pin.is_none();
        }
        self.queue_sends = false;
        if let Some(question) = newest {
            self.along.asks(question.clone());
        }
        let holds = (self.turn_pin.as_ref()).is_some_and(|pin| !matches!(pin.at, At::LetGo));
        if came && self.pins_queued && pins_queued(was_at_end, holds) {
            let (key, before) = questions.split_last().expect("the newest");
            self.pin(key.clone(), before.iter().cloned().collect(), false, cx);
        }
        false
    }

    /// Something else moves the page now. The room stays while it is in view.
    pub(super) fn let_go_of_turn(&mut self) {
        if let Some(pin) = &mut self.turn_pin {
            match pin.at {
                At::Awaited(_) => self.drop_turn_pin(),
                _ => pin.at = At::LetGo,
            }
        }
    }

    /// Whether the pin holds the page, or takes it there: nothing else moves it then.
    pub(crate) fn holds_turn(&self) -> bool {
        (self.turn_pin.as_ref()).is_some_and(|pin| pin.at != At::LetGo)
    }

    /// The question isn't laid out yet: nothing says that the page gets to it.
    pub(super) fn awaits_question(&self) -> bool {
        (self.turn_pin.as_ref()).is_some_and(|pin| matches!(pin.at, At::Awaited(_)))
    }

    pub(super) fn turn_moves(&self) -> bool {
        (self.turn_pin.as_ref())
            .is_some_and(|pin| matches!(pin.at, At::Awaited(_) | At::Moving(..)))
    }

    /// How much of the list's height is room.
    pub(super) fn measured_room(&self) -> f32 {
        let laid_out = self.has_room && self.list.bounds_for_item(self.keys.len()).is_some();
        if laid_out { ROOM } else { 0. }
    }

    /// The row of room comes or goes. Under all others, it moves none.
    pub(super) fn set_room(&mut self, on: bool) {
        if std::mem::replace(&mut self.has_room, on) != on {
            let end = self.keys.len();
            self.list
                .splice(end..end + usize::from(!on), usize::from(on));
        }
    }

    pub(super) fn drop_turn_pin(&mut self) {
        self.turn_pin = None;
        self.set_room(self.kept_room.is_some());
    }

    /// How far down in the chat the pinned question's row starts, as last laid out.
    fn question_top(&self) -> Option<f32> {
        let pin = self.turn_pin.as_ref()?;
        let ix = self.keys.iter().position(|key| *key == pin.key)?;
        let row = self.list.bounds_for_item(ix)?;
        Some(self.scroll_offset() + f32::from(row.top() - self.list.viewport_bounds().top()))
    }

    /// Before each layout: takes the question on its way, or keeps it at the top.
    pub(super) fn step_turn_pin(&mut self, window: &mut Window, cx: &App) {
        let top = self.question_top();
        let (at, end, now) = (
            self.scroll_offset(),
            self.reachable_end(),
            cx.background_executor().now(),
        );
        let Some(pin) = &mut self.turn_pin else {
            return;
        };
        pin.top = top.or(pin.top);
        let snaps = pin.at_once || cx.reduce_motion();
        match (&mut pin.at, top) {
            (At::Awaited(_), Some(_)) if snaps => pin.at = At::Top,
            (At::Awaited(_), Some(_)) => pin.at = At::Moving(Chase::new(at, RESPONSE), now),
            (At::Awaited(tries), None) => {
                *tries += 1;
                if *tries > TRIES {
                    // The end is the chat's, not that of a room kept under it.
                    self.kept_room = None;
                    self.drop_turn_pin();
                    self.list.set_follow_mode(FollowMode::Tail);
                } else {
                    window.request_animation_frame();
                }
                return;
            }
            _ => {}
        }
        if let (At::Moving(chase, last), Some(top)) = (&mut pin.at, top) {
            if snaps {
                pin.at = At::Top;
            } else {
                let dt = now.saturating_duration_since(*last).as_secs_f32();
                // Rows measured on the way move the list by themselves.
                if (chase.position - at).abs() > 1. {
                    chase.position = at;
                }
                let next = chase.step(top, dt);
                *last = now;
                window.request_animation_frame();
                if chase.settled(top) {
                    pin.at = At::Top;
                } else {
                    self.set_room(true);
                    self.list.scroll_by(px(next - at));
                    return;
                }
            }
        }
        let at_now = pin.at;
        let key = pin.key.clone();
        self.set_room(true);
        match at_now {
            At::Top => {
                let Some(item_ix) = self.keys.iter().position(|k| *k == key) else {
                    return;
                };
                let place = gpui_kit::ListOffset {
                    item_ix,
                    offset_in_item: px(0.),
                };
                let is = self.list.logical_scroll_top();
                if (is.item_ix, is.offset_in_item) != (place.item_ix, place.offset_in_item) {
                    self.list.scroll_to(place);
                }
            }
            // The chat reaches past the page by now: its room is out of view.
            At::LetGo if end.is_some_and(|end| at < end - 2.) => self.end_turn_pin(),
            // Its row waits to be measured: on from there.
            At::Moving(..) => window.request_animation_frame(),
            _ => {}
        }
    }

    /// The room goes, and nothing moves. Back at the chat's end, that is followed.
    fn end_turn_pin(&mut self) {
        self.drop_turn_pin();
        let place = self.list.logical_scroll_top();
        self.list.set_follow_mode(FollowMode::Tail);
        self.list.scroll_to(place);
    }

    /// The person scrolled, as far as they get.
    pub(super) fn scrolled_with_turn_pin(&mut self) {
        let top = self.turn_pin.as_ref().and_then(|pin| pin.top);
        let (Some(top), Some(end)) = (top, self.reachable_end()) else {
            return;
        };
        let (at, most) = (self.scroll_offset(), furthest(top, end));
        if at > most {
            self.list.scroll_by(px(most - at));
        }
        if end > top && at >= end - 1. {
            self.drop_turn_pin();
            self.list.set_follow_mode(FollowMode::Tail);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shared_cases::cases_at;

    const FILE: &str = "transcript/turn_pin.json";

    #[test]
    fn the_rules_are_the_cores() {
        for case in cases_at(FILE, "furthest") {
            let is = case.take(&["question", "end", "furthest"]);
            let at = |key: &str| is[key].as_f64().unwrap() as f32;
            let most = furthest(at("question"), at("end"));
            assert_eq!(most, at("furthest"), "{}", case.name);
        }
        for case in cases_at(FILE, "jump") {
            let is = case.take(&["showing", "moving", "below", "shows"]);
            let below = is["below"].as_f64().unwrap() as f32;
            let shows = shows_jump(is["showing"] == true, is["moving"] == true, below);
            assert_eq!(shows, is["shows"] == true, "{}", case.name);
        }
        for case in cases_at(FILE, "queued") {
            let is = case.take(&["atEnd", "holdsPin", "pins"]);
            let pins = pins_queued(is["atEnd"] == true, is["holdsPin"] == true);
            assert_eq!(pins, is["pins"] == true, "{}", case.name);
        }
    }
}

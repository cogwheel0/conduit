//! What one reads stays where it is: the first words on the page are where they were in
//! the last frame, but for what somebody scrolled. A row is held by its top alone, so
//! anything that came above the words inside it, or a row above them that is higher than
//! the list knew, would push them away. They are found again by what they say, as in the
//! phones' `held_line.dart`: a newer copy of a message can have them in other places.
//!
//! What comes on the page itself, below its first words, grows down from its place.
//!
//! In a page of another width the lines break anew, and one that is drawn in pieces, with
//! code or a picture in it, says something else then. The words are found in the running
//! text of their row, which stays as it is.

use std::cell::RefCell;
use std::rc::Rc;

use gpui_kit::{
    AnyElement, App, Bounds, Element, ElementId, GlobalElementId, InspectorElementId, IntoElement,
    LayoutId, ListOffset, Pixels, TextPlace, Window, point, px, size, watch_text,
};

use super::*;

/// One of them may be the very text that changes.
const KEPT: usize = 3;
/// Moves smaller than this are not seen.
const SEEN: f32 = 0.5;

/// How much of the running text is kept to find the words in it, and how much is enough
/// where some of that is another.
const RUNNING: [usize; 2] = [120, 30];

/// A text of a row, by what it says, and how far below the row's top it begins.
type Words = (u64, f32);

/// The first words on the page, as last laid out.
#[derive(Clone, Debug, Default, PartialEq)]
struct Held {
    row: String,
    /// Where the row begins, below the page's top.
    row_top: f32,
    /// The row reaches past the page's top.
    is_cut: bool,
    words: Vec<Words>,
    /// The row's text from the first of them on, without its spaces.
    running: String,
    /// Where the line stands that this begins in.
    runs_from: f32,
}

/// Where the list was after the last layout.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Laid {
    offset: f32,
    inset: f32,
    top: ListOffset,
    width: f32,
}

/// What moved the page since the last layout.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
enum Taken {
    /// Nobody, or something unknown: then its place is another.
    #[default]
    NotByHand,
    /// It was scrolled, by as much as the list's offset says.
    ByHand,
}

#[derive(Default)]
pub(super) struct HeldWords {
    last: Option<Held>,
    now: Option<Held>,
    laid: Option<Laid>,
    taken: Taken,
    /// How far down the page went since. None: its first words are not held.
    scrolled: Option<f32>,
    /// The row held is gone: another may have its words.
    any_row: bool,
    /// Nothing is written, and the page stands at the chat's end.
    at_end: bool,
    /// It was held there, away from the end.
    left_end: bool,
    /// The row placed last in this frame. One before it begins another pass: the page was
    /// moved, and its rows are placed once more.
    placed: Option<usize>,
    /// It was moved to the words held.
    asked: bool,
    moved: bool,
}

pub(super) type Shared = Rc<RefCell<HeldWords>>;

/// The texts of a row from `from` on, those that begin there first. One that the page's
/// top cuts comes second: what stands under it may be drawn taller.
fn first_words(texts: &[Words], from: f32, to: f32) -> Vec<Words> {
    let mut texts: Vec<_> = texts.iter().copied().filter(|(_, top)| *top < to).collect();
    texts.sort_by(|a, b| a.1.total_cmp(&b.1));
    let at = texts.partition_point(|(_, top)| *top < from);
    let cut = at.checked_sub(1).map(|at| texts[at]);
    let mut words: Vec<_> = texts[at..].iter().copied().take(KEPT).collect();
    if let Some(cut) = cut {
        words.insert(words.len().min(1), cut);
    }
    words
}

/// How far `words` went down in their row, which holds `texts` now. None where none of
/// them are left. The same words can be there twice: those around them tell which.
fn went(words: &[Words], texts: &[Words]) -> Option<f32> {
    // Where each of them is now, from the top: a row can have hundreds that say the same.
    let places: Vec<(f32, Vec<f32>)> = (words.iter())
        .map(|(says, top)| {
            let now = texts.iter().filter(|(is, _)| is == says);
            let mut now: Vec<f32> = now.map(|(_, now)| *now).collect();
            now.sort_by(f32::total_cmp);
            (*top, now)
        })
        .collect();
    let agreeing = |by: f32| {
        let there = |(top, now): &&(f32, Vec<f32>)| {
            let at = now.partition_point(|now| now - top - by <= -1.);
            now.get(at).is_some_and(|now| now - top - by < 1.)
        };
        places.iter().filter(there).count()
    };
    places.iter().find_map(|(top, now)| {
        let moves = now.iter().map(|now| now - top);
        let moves = moves.map(|by| (agreeing(by), by));
        let best = moves.min_by(|a, b| {
            let more = b.0.cmp(&a.0);
            more.then(a.1.abs().total_cmp(&b.1.abs()))
        });
        best.map(|(_, by)| by)
    })
}

/// The text of a row from its `first` text on, without spaces.
fn running(texts: &[TextPlace], first: usize) -> String {
    let texts = texts[first..].iter().flat_map(|text| text.text.chars());
    let letters = texts.filter(|c| !c.is_whitespace());
    letters.take(RUNNING[0]).collect()
}

/// Where the line stands in which `running` begins now, the nearest to `top` where it is
/// there more than once.
fn runs_on(running: &str, texts: &[TextPlace], tops: &[Words], top: f32) -> Option<f32> {
    let mut all = String::new();
    let mut begins = vec![];
    for (text, (_, top)) in texts.iter().zip(tops) {
        begins.push((all.len(), *top));
        all.extend(text.text.chars().filter(|c| !c.is_whitespace()));
    }
    RUNNING.iter().find_map(|letters| {
        let end = running
            .char_indices()
            .nth(*letters)
            .map_or(running.len(), |(at, _)| at);
        let text = &running[..end];
        let found = (!text.is_empty()).then(|| all.match_indices(text))?;
        let tops =
            found.map(|(at, _)| begins[begins.partition_point(|(from, _)| *from <= at) - 1].1);
        tops.min_by(|a, b| (a - top).abs().total_cmp(&(b - top).abs()))
    })
}

/// How far the words held went down.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Pushed {
    by: f32,
    /// That much of it in their own row. None where they are gone.
    inside: Option<f32>,
}

impl HeldWords {
    /// Nobody scrolled: the word looked for stays the same, or each width would take the
    /// line it is in then, and the page would wander.
    fn keep_running(&mut self, width: f32, inside: f32) {
        if self.scrolled_in(width).is_none_or(|by| by.abs() > SEEN) {
            return;
        }
        if let (Some(now), Some(last)) = (&mut self.now, &self.last)
            && now.row == last.row
        {
            now.running.clone_from(&last.running);
            now.runs_from = last.runs_from + inside;
        }
    }

    /// Whether the lines broke anew in a page `width` wide.
    fn is_resized(&self, width: f32) -> bool {
        self.laid
            .is_some_and(|laid| (laid.width - width).abs() > SEEN)
    }

    /// How far the page was scrolled, if its words are held in a page of `width`. One at
    /// the chat's end goes with that, but for a page that gets another width.
    fn scrolled_in(&self, width: f32) -> Option<f32> {
        (self.scrolled).or((self.at_end && self.is_resized(width)).then_some(0.))
    }

    /// How far row `key` pushed the words held down, laid out at `row_top` with `texts`.
    fn pushed(
        &self,
        key: &str,
        row_top: f32,
        width: f32,
        places: &[TextPlace],
        texts: &[Words],
    ) -> Option<Pushed> {
        let last = (self.last.as_ref()).filter(|last| self.any_row || last.row == key)?;
        let row = row_top - (last.row_top - self.scrolled_in(width)?);
        let by_text = || {
            let top = last.runs_from;
            Some(runs_on(&last.running, places, texts, top)? - top)
        };
        let inside = if self.is_resized(width) {
            by_text().or_else(|| went(&last.words, texts))
        } else {
            went(&last.words, texts).or_else(by_text)
        };
        let Some(inside) = inside else {
            return (!self.any_row).then_some(Pushed {
                by: row,
                inside: None,
            });
        };
        // What comes on the page above them, in their own row, pushes them down. The time
        // over a question doesn't: the page made room for it.
        let grows_down = !last.is_cut && (row + inside).abs() > SEEN;
        let by = if grows_down { row } else { row + inside };
        Some(Pushed {
            by,
            inside: Some(inside),
        })
    }

    /// Row `ix` is placed on the page. In a pass that somebody else asked for, as Find does
    /// to show a match, the page is where they want it.
    fn places(&mut self, ix: usize) {
        if self.placed.replace(ix).is_some_and(|last| last >= ix) {
            self.now = None;
            if !self.asked {
                (self.scrolled, self.at_end) = (None, false);
            }
        }
    }

    /// The rows are others than at `before`. Where the list went for that counts as no
    /// scroll; where it was sent before, it still is.
    fn rebase(&mut self, before: (f32, ListOffset), list: &ListState) {
        if let Some(laid) = &mut self.laid {
            laid.offset += offset(list) - before.0;
            if laid.top == before.1 {
                laid.top = list.logical_scroll_top();
            }
        }
    }
}

fn offset(list: &ListState) -> f32 {
    -f32::from(list.scroll_px_offset_for_scrollbar().y)
}

impl Transcript {
    /// Somebody scrolls: the words go with it.
    pub(super) fn taken_by_hand(&self) {
        self.held.borrow_mut().taken = Taken::ByHand;
    }

    /// Runs `change`, which gives the list other rows and may set its place anew.
    pub(super) fn changing_rows<T>(&mut self, change: impl FnOnce(&mut Self) -> T) -> T {
        let before = (offset(&self.list), self.list.logical_scroll_top());
        let done = change(self);
        self.held.borrow_mut().rebase(before, &self.list);
        done
    }

    /// Before each layout. Where the page follows the chat's end, or a sent question
    /// stands on top, that holds it.
    pub(super) fn step_held_words(&mut self, cx: &App) {
        let mut held = self.held.borrow_mut();
        // It goes with the next answer asked for here.
        self.parked |= std::mem::take(&mut held.left_end);
        held.at_end = self.list.is_following_tail()
            && self.chase.is_none()
            && !self.holds_turn()
            && !self.store.read(cx).is_streaming();
        let taken = std::mem::take(&mut held.taken);
        let now = Laid {
            offset: offset(&self.list),
            inset: self.top_inset,
            top: self.list.logical_scroll_top(),
            width: held.laid.map_or(0., |laid| laid.width),
        };
        let free = !self.follows_end() && !self.holds_turn();
        held.scrolled = held.laid.filter(|_| free).and_then(|laid| match taken {
            Taken::ByHand => Some(now.offset - laid.offset - (now.inset - laid.inset)),
            _ if now.top == laid.top => Some(laid.inset - now.inset),
            _ => None,
        });
        held.last = held.now.take();
        held.any_row = (held.last.as_ref()).is_some_and(|last| !self.keys.contains(&last.row));
        held.asked = false;
        held.placed = None;
    }

    /// Whether the last frame moved the page to the words held.
    pub(super) fn went_with_words(&self) -> bool {
        std::mem::take(&mut self.held.borrow_mut().moved)
    }

    pub(super) fn held_row(&mut self, ix: usize, cx: &mut App) -> AnyElement {
        HeldRow {
            child: self.render_row(ix, cx),
            ix,
            key: self.keys.get(ix).cloned().unwrap_or_default(),
            held: self.held.clone(),
            insets: (self.top_inset, self.bottom_inset()),
        }
        .into_any_element()
    }

    /// Called once the list is laid out.
    pub(super) fn laid_out(held: &Shared, list: &ListState, inset: f32) {
        let width = f32::from(list.viewport_bounds().size.width);
        held.borrow_mut().laid = Some(Laid {
            offset: offset(list),
            inset,
            top: list.logical_scroll_top(),
            width,
        });
    }
}

/// A row of the chat's list. The first on the page tells which words are read, and the
/// one that has those of the last frame moves the page to them.
struct HeldRow {
    child: AnyElement,
    ix: usize,
    key: String,
    held: Shared,
    /// What floats over the page's top and bottom.
    insets: (f32, f32),
}

impl IntoElement for HeldRow {
    type Element = Self;

    fn into_element(self) -> Self {
        self
    }
}

impl Element for HeldRow {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, ()) {
        (self.child.request_layout(window, cx), ())
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut (),
        window: &mut Window,
        cx: &mut App,
    ) {
        let page = window.content_mask().bounds;
        let top = page.top() + px(self.insets.0);
        let bottom = page.bottom() - px(self.insets.1);
        let width = f32::from(page.size.width);
        let looks = {
            let mut held = self.held.borrow_mut();
            let on_page = bounds.bottom() > top && bounds.top() < bottom;
            if on_page {
                held.places(self.ix);
            }
            // A row without words, as a picture alone, that the page's top cuts: what is read
            // is below it.
            let no_words = |now: &Held| now.is_cut && now.words.is_empty();
            let first = on_page && held.now.as_ref().is_none_or(no_words);
            let has = |last: &Held| held.any_row || last.row == self.key;
            let holds = held.scrolled_in(width).is_some();
            (first, holds && held.last.as_ref().is_some_and(has))
        };
        if looks == (false, false) {
            self.child.prepaint(window, cx);
            return;
        }
        let (_, places) = watch_text(|| self.child.prepaint(window, cx));
        let texts: Vec<Words> = (places.iter())
            .map(|text| (text.says, f32::from(text.bounds.top() - bounds.top())))
            .collect();
        let row_top = f32::from(bounds.top() - page.top());
        let mut held = self.held.borrow_mut();
        if looks.0 {
            let from = f32::from(top - bounds.top());
            let mut words = first_words(&texts, from, f32::from(bottom - bounds.top()));
            // As the time above a question that is only a picture: off the page already.
            let is_seen = |(says, at): &Words| {
                *at >= from
                    || (places.iter().zip(&texts))
                        .any(|(place, text)| text == &(*says, *at) && place.bounds.bottom() > top)
            };
            if !words.iter().any(is_seen) {
                words.clear();
            }
            let first = words
                .first()
                .and_then(|first| texts.iter().position(|text| text == first));
            if held.now.is_none() || !words.is_empty() {
                held.now = Some(Held {
                    row: self.key.clone(),
                    row_top,
                    is_cut: from > 0.,
                    running: first.map_or_else(String::new, |first| running(&places, first)),
                    runs_from: words.first().map_or(0., |(_, top)| *top),
                    words,
                });
            }
        }
        if !looks.1 || bottom <= top {
            return;
        }
        let Some(Pushed { by, inside }) = held.pushed(&self.key, row_top, width, &places, &texts)
        else {
            return;
        };
        if let Some(inside) = inside {
            held.keep_running(width, inside);
        }
        if by.abs() <= SEEN {
            return;
        }
        // Something in this row is to come into view, which a match can take a few frames for:
        // the window keeps one such place.
        if let Some(place) = window.take_autoscroll() {
            window.request_autoscroll(place);
            (held.scrolled, held.at_end) = (None, false);
            return;
        }
        if held.asked {
            // The chat ends before that: where the page rests is still its place, for
            // when there is more of the chat again.
            held.moved = false;
            return;
        }
        held.asked = true;
        held.left_end = held.scrolled.is_none();
        held.moved = true;
        // The list places its rows again in this frame, so that this is in view: past
        // one of the page's edges by what they went, it moves the page by just that.
        let at = if by > 0. { bottom } else { top };
        window.request_autoscroll(Bounds::new(
            point(page.left(), at + px(by)),
            size(px(1.), px(0.)),
        ));
    }

    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        _: Bounds<Pixels>,
        _: &mut (),
        _: &mut (),
        window: &mut Window,
        cx: &mut App,
    ) {
        self.child.paint(window, cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(words: &[u64]) -> Vec<Words> {
        (words.iter().enumerate())
            .map(|(n, says)| (*says, n as f32 * 60.))
            .collect()
    }

    /// The words that begin on the page come first, and then the one its top cuts.
    #[test]
    fn the_first_words_are_those_that_begin_on_the_page() {
        let texts = row(&[1, 2, 3, 4, 5, 6]);
        let says = |from: f32, to: f32| -> Vec<u64> {
            let words = first_words(&texts, from, to);
            words.into_iter().map(|(says, _)| says).collect()
        };
        assert_eq!(says(0., 900.), [1, 2, 3]);
        assert_eq!(says(70., 900.), [3, 2, 4, 5]);
        assert_eq!(says(70., 100.), [2]);
        assert_eq!(says(400., 900.), [6]);
        assert!(first_words(&[], 0., 900.).is_empty());
    }

    /// Lines that broke anew: the one that has the first letters now is it.
    #[test]
    fn a_line_is_found_in_the_running_text() {
        let lay = |lines: &[&str]| -> (Vec<TextPlace>, Vec<Words>) {
            let places = lines.iter().map(|line| TextPlace {
                says: 0,
                text: line.to_string().into(),
                bounds: Default::default(),
            });
            let tops = (0..lines.len()).map(|n| (0, n as f32 * 20.));
            (places.collect(), tops.collect())
        };
        let (wide, _) = lay(&[
            "The tide comes in",
            "at six, and `goes`",
            "out at noon, says",
            "the pier's log.",
        ]);
        let read = running(&wide, 2);
        assert_eq!(read, "outatnoon,saysthepier'slog.");
        for (lines, top) in [
            (
                vec![
                    "The tide",
                    "comes in at",
                    "six, and `goes` out",
                    "at noon, says the",
                    "pier's log.",
                ],
                Some(40.),
            ),
            (
                vec!["The tide comes in at six, and `goes` out at noon, says the pier's log."],
                Some(0.),
            ),
            (vec!["Another text."], None),
        ] {
            let (places, tops) = lay(&lines);
            assert_eq!(runs_on(&read, &places, &tops, 40.), top, "{lines:?}");
        }
        assert_eq!(runs_on("", &wide, &[], 0.), None);
    }

    #[test]
    fn words_are_found_by_what_they_say() {
        let read = first_words(&row(&[1, 2, 3, 4, 5, 6]), 120., 900.);
        for (case, now, by) in [
            ("nothing new", vec![1, 2, 3, 4, 5, 6], Some(0.)),
            ("a line above", vec![9, 1, 2, 3, 4, 5, 6], Some(60.)),
            ("a line less", vec![2, 3, 4, 5, 6], Some(-60.)),
            (
                "the first one says something else",
                vec![9, 1, 2, 8, 4, 5],
                Some(60.),
            ),
            ("none is left", vec![7, 8, 9], None),
            // They are there twice.
            ("above, too", vec![3, 1, 9, 2, 3, 4, 5], Some(120.)),
        ] {
            assert_eq!(went(&read, &row(&now)), by, "{case}");
        }
        // A picture that grows below the first line pushes most of them: it isn't followed.
        let read = first_words(&row(&[1, 2, 3, 4]), 0., 900.);
        assert_eq!(went(&read, &row(&[1, 8, 9, 2, 3, 4])), Some(0.));
    }
}

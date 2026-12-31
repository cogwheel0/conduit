//! What Find in Chat marks behind an element that stands in an answer's text: a
//! note's title, a citation, a PDF's chip, a formula. The text view paints a fill
//! behind words alone, and scrolls to words alone. An element has its place in the
//! source, which says where its text is: with a match there it stands on that one's
//! fill, whole, and Find scrolls to it. A picture, a card and a diagram are framed in
//! it. A code block marks the letters itself: its text is what it shows.

use std::cell::RefCell;
use std::collections::HashMap;
use std::ops::Range;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::time::{Duration, Instant};

use conduit_components::views::code_marks::{CodeMarks, Place};
use conduit_components::views::markdown::{Fill, FillOf};
use gpui_kit::base::text::{MarkdownNode, RangeHighlight, RenderedText};
use gpui_kit::{App, Bounds, EntityId, Global, Pixels, Window, px};

/// How long an element is waited for: its row is drawn, and its chunk, by then.
const SHOWS_WITHIN: Duration = Duration::from_secs(1);

/// What stays free above an element that is taller than the view.
const ABOVE: Pixels = px(12.);

/// A match to scroll to.
struct ToShow {
    range: Range<usize>,
    asked: Instant,
    /// What of the list's view is under the header, and under the composer.
    covered: (Pixels, Pixels),
}

/// The matches in one text. They are painted as long as Find holds this.
pub struct Found {
    text: RenderedText,
    marks: Vec<RangeHighlight>,
    to_show: RefCell<Option<ToShow>>,
    /// Where its element is in this frame.
    place: Place,
}

impl Found {
    /// Scrolls to `range`, if an element stands for it, as `asked` at that moment, in a
    /// view of which that much is `covered` above and below.
    pub fn show(
        self: &Rc<Self>,
        range: Range<usize>,
        asked: Instant,
        covered: (Pixels, Pixels),
        cx: &mut App,
    ) {
        *self.to_show.borrow_mut() = Some(ToShow {
            range,
            asked,
            covered,
        });
        cx.default_global::<AllFound>().shown = Rc::downgrade(self);
    }

    /// The person moves the view now.
    pub fn let_go(&self) {
        self.to_show.take();
    }

    /// When the match was asked for that is not scrolled to yet.
    pub fn still_to_show(&self) -> Option<Instant> {
        self.to_show.borrow().as_ref().map(|to_show| to_show.asked)
    }

    fn shows(&self, element: &Range<usize>, now: Instant) -> bool {
        (self.to_show.borrow().as_ref()).is_some_and(|to_show| {
            element.contains(&to_show.range.start)
                && now.duration_since(to_show.asked) < SHOWS_WITHIN
        })
    }
}

#[derive(Default)]
struct AllFound {
    /// By the state that holds the text.
    texts: HashMap<EntityId, Weak<Found>>,
    /// The one that was scrolled to last.
    shown: Weak<Found>,
}

impl Global for AllFound {}

/// `marks` are the matches in `text`, which `state` renders. [`tidy`] once all texts
/// are through.
pub fn keep(
    state: EntityId,
    text: RenderedText,
    marks: Vec<RangeHighlight>,
    cx: &mut App,
) -> Rc<Found> {
    let found = Rc::new(Found {
        text,
        marks,
        to_show: RefCell::default(),
        place: Rc::default(),
    });
    let all = &mut cx.default_global::<AllFound>().texts;
    all.insert(state, Rc::downgrade(&found));
    found
}

/// Forgets the texts whose matches Find has let go of.
pub fn tidy(cx: &mut App) {
    let all = &mut cx.default_global::<AllFound>().texts;
    all.retain(|_, found| found.strong_count() > 0);
}

/// How many texts are remembered.
#[cfg(test)]
pub fn kept(cx: &App) -> usize {
    cx.try_global::<AllFound>().map_or(0, |all| all.texts.len())
}

/// Whether a match in `state`'s text is marked.
pub fn is_marked(state: EntityId, cx: &App) -> bool {
    let all = cx.try_global::<AllFound>();
    all.and_then(|all| all.texts.get(&state))
        .is_some_and(|found| found.strong_count() > 0)
}

/// The matches in the text of a block, `node` in `state`'s text.
pub fn in_block(state: EntityId, node: &MarkdownNode, cx: &App) -> CodeMarks {
    let found = (cx.try_global::<AllFound>()).and_then(|all| all.texts.get(&state)?.upgrade());
    let at = |found: &Found| found.text.range_for_source(node.source_range()?);
    let Some((found, at)) = found.and_then(|found| at(&found).map(|at| (found, at))) else {
        return CodeMarks::default();
    };
    // One can begin before the code or end behind it.
    let inside = |range: Range<usize>| {
        let range = range.start.max(at.start)..range.end.min(at.end);
        (range.start < range.end).then(|| range.start - at.start..range.end - at.start)
    };
    let fills = (found.marks.iter())
        .filter_map(|mark| Some((inside(mark.range())?, mark.background())))
        .collect();
    let shows = found.shows(&at, cx.background_executor().now());
    let shown = found
        .to_show
        .borrow()
        .as_ref()
        .map(|to_show| to_show.range.clone());
    CodeMarks {
        fills,
        show: (shown.filter(|_| shows).and_then(inside)).map(|range| (range, found.place.clone())),
    }
}

/// The fill of an element that stands for `part` of a block's text: that of the current
/// match, if it holds more than one.
pub fn fill_in(marks: &CodeMarks, part: Range<usize>) -> Option<Fill> {
    let here = (marks.fills.iter()).filter(|(at, _)| at.start < part.end && part.start < at.end);
    let color = here
        .map(|(_, color)| *color)
        .max_by(|one, other| one.a.total_cmp(&other.a))?;
    let shown = marks.show.as_ref();
    let place = shown.filter(|(at, _)| at.start < part.end && part.start < at.end);
    Some(Fill {
        color,
        place: place.map(|(_, place)| place.clone()),
    })
}

/// [`fill_in`] for each of a block's `parts`. A match can touch several, and can begin at
/// the line break before one: the first of them is scrolled to.
pub fn fills_in(
    mut marks: CodeMarks,
    parts: impl IntoIterator<Item = Range<usize>>,
) -> Vec<Option<Fill>> {
    let fill = |part| {
        let fill = fill_in(&marks, part);
        if fill.as_ref().is_some_and(|fill| fill.place.is_some()) {
            marks.show = None;
        }
        fill
    };
    parts.into_iter().map(fill).collect()
}

/// The fill of an element in `state`'s text: that of the current match, if it holds
/// more than one.
pub fn fill_of(state: EntityId) -> FillOf {
    Arc::new(move |node, cx| {
        let found = cx.try_global::<AllFound>()?.texts.get(&state)?.upgrade()?;
        let at = found.text.range_for_source(node.source_range()?)?;
        let here = found.marks.iter().filter(|mark| {
            let range = mark.range();
            range.start < at.end && at.start < range.end
        });
        let color = here
            .map(RangeHighlight::background)
            .max_by(|one, other| one.a.total_cmp(&other.a))?;
        let shows = found.shows(&at, cx.background_executor().now());
        Some(Fill {
            color,
            place: shows.then(|| found.place.clone()),
        })
    })
}

/// An answer is laid out: its list scrolls to the element that Find shows, if that
/// is in it. After the words, so it counts more than the words beside it, to which
/// the text view scrolls.
pub fn scroll_to_shown(_: Vec<Bounds<Pixels>>, window: &mut Window, cx: &mut App) {
    let all = cx.try_global::<AllFound>();
    let Some(found) = all.and_then(|all| all.shown.upgrade()) else {
        return;
    };
    let Some(place) = found.place.take() else {
        return;
    };
    let Some((above, below)) = found.to_show.borrow().as_ref().map(|s| s.covered) else {
        return;
    };
    let view = window.content_mask().bounds;
    let (top, bottom) = (view.top() + above, view.bottom() - below);
    let mut target = place;
    if place.size.height >= bottom - top {
        // Never in view whole, so the list would go to its two ends by turns.
        target.origin.y -= ABOVE;
        target.size.height = (bottom - top - px(1.)).max(px(1.));
    }
    window.request_autoscroll(target);
    if place.top() >= top - px(0.5) && target.bottom() <= bottom + px(0.5) {
        // Once: from now on the person scrolls.
        found.to_show.take();
    } else {
        window.request_animation_frame();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Of several pictures in one block only those with a match have its fill, and only
    /// the one with the current match is scrolled to.
    #[test]
    fn a_part_has_the_fill_of_the_matches_in_it() {
        let soft = gpui_kit::black().opacity(0.1);
        let strong = gpui_kit::black().opacity(0.3);
        let marks = CodeMarks {
            fills: vec![(5..8, soft), (9..11, strong), (20..22, soft)],
            show: Some((9..11, Place::default())),
        };
        let of = |part| fill_in(&marks, part).map(|fill| (fill.color, fill.place.is_some()));
        assert_eq!(of(0..5), None);
        assert_eq!(of(5..12), Some((strong, true)));
        assert_eq!(of(11..20), None);
        assert_eq!(of(20..30), Some((soft, false)));
    }

    /// The current match begins at the line break before the second picture and reaches into
    /// the third: the second is scrolled to.
    #[test]
    fn the_first_part_that_a_match_touches_is_shown() {
        let strong = gpui_kit::black().opacity(0.3);
        let marks = CodeMarks {
            fills: vec![(5..14, strong)],
            show: Some((5..14, Place::default())),
        };
        let fills = fills_in(marks, [0..5, 6..11, 12..20, 21..25]);
        let shown: Vec<_> = (fills.iter())
            .map(|fill| fill.as_ref().map(|fill| fill.place.is_some()))
            .collect();
        assert_eq!(shown, [None, Some(true), Some(false), None]);
    }
}

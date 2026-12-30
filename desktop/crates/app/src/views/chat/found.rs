//! What Find in Chat marks behind an element that stands in an answer's text: a
//! note's title, a citation, a PDF's chip, a formula. The text view paints a fill
//! behind words alone, and scrolls to words alone. An element has its place in the
//! source, which says where its text is: with a match there it stands on that one's
//! fill, whole, and Find scrolls to it.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ops::Range;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::time::{Duration, Instant};

use conduit_components::views::markdown::{Fill, FillOf};
use gpui_kit::base::text::{RangeHighlight, RenderedText};
use gpui_kit::{App, Bounds, EntityId, Global, Pixels, Window, px};

/// How long an element is waited for: its row is drawn, and its chunk, by then.
const SHOWS_WITHIN: Duration = Duration::from_secs(1);

/// The matches in one text. They are painted as long as Find holds this.
pub struct Found {
    text: RenderedText,
    marks: Vec<RangeHighlight>,
    /// The match to scroll to, and when that was asked.
    to_show: RefCell<Option<(Range<usize>, Instant)>>,
    /// Where its element is in this frame.
    place: Rc<Cell<Option<Bounds<Pixels>>>>,
}

impl Found {
    /// Scrolls to `range`, if an element stands for it.
    pub fn show(&self, range: Range<usize>, now: Instant) {
        *self.to_show.borrow_mut() = Some((range, now));
    }

    fn shows(&self, element: &Range<usize>, now: Instant) -> bool {
        (self.to_show.borrow().as_ref()).is_some_and(|(range, asked)| {
            element.contains(&range.start) && now.duration_since(*asked) < SHOWS_WITHIN
        })
    }
}

/// By the state that holds the text.
#[derive(Default)]
struct AllFound(HashMap<EntityId, Weak<Found>>);

impl Global for AllFound {}

/// `marks` are the matches in `text`, which `state` renders.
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
    let all = &mut cx.default_global::<AllFound>().0;
    all.retain(|_, found| found.strong_count() > 0);
    all.insert(state, Rc::downgrade(&found));
    found
}

/// Whether a match in `state`'s text is marked.
pub fn is_marked(state: EntityId, cx: &App) -> bool {
    let all = cx.try_global::<AllFound>();
    all.and_then(|all| all.0.get(&state))
        .is_some_and(|found| found.strong_count() > 0)
}

/// The fill of an element in `state`'s text: that of the current match, if it holds
/// more than one.
pub fn fill_of(state: EntityId) -> FillOf {
    Arc::new(move |node, cx| {
        let found = cx.try_global::<AllFound>()?.0.get(&state)?.upgrade()?;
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
    let Some(all) = cx.try_global::<AllFound>() else {
        return;
    };
    for found in all.0.values().filter_map(Weak::upgrade) {
        let Some(place) = found.place.take() else {
            continue;
        };
        window.request_autoscroll(place);
        let seen = window.content_mask().bounds.dilate(px(0.5));
        if place.top() >= seen.top() && place.bottom() <= seen.bottom() {
            // Once: from now on the person scrolls.
            found.to_show.take();
        } else {
            window.request_animation_frame();
        }
    }
}

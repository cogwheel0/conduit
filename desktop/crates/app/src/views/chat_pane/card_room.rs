//! How high a card that asks something may be over the message box (a request's, and Open
//! WebUI's own question), or over a page that is no chat: what it asks begins under the
//! header and its buttons stay in sight, however long that is.

use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Entity, Pixels, Window, px};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::shell::header;

use super::ChatPane;
use crate::views::approvals::ApprovalsView;

/// Kept free between the header and the card.
const ABOVE: f32 = 8.;
/// A card's buttons and a few lines of what it asks. Where less is left, what
/// docks over the card goes under the header first.
const LEAST: f32 = 140.;
/// Under a card that floats over the window.
pub const FLOATS_AT: f32 = 20.;

/// The most height of a card that floats over the window, where no chat docks it.
pub fn floating(window: &Window, cx: &App) -> Pixels {
    let header = header::height_for(&cx.conduit().metrics);
    within(f32::from(window.viewport_size().height) - header - ABOVE - FLOATS_AT)
}

/// A card's most height where it has `free` with the gap under it.
fn within(free: f32) -> Pixels {
    px((free - ApprovalsView::DOCK_GAP).max(LEAST))
}

/// Heights as the last frame drew them, in points.
#[derive(Clone, Default)]
pub(super) struct CardRoom {
    pane: Rc<Cell<f32>>,
    dock: Rc<Cell<f32>>,
    request: Rc<Cell<f32>>,
    question: Rc<Cell<f32>>,
}

#[derive(Clone, Copy)]
pub(super) enum Part {
    Pane,
    /// All that stands at the pane's bottom, the cards with it.
    Dock,
    /// A card with the gap under it; nothing high while none waits.
    Request,
    Question,
}

impl CardRoom {
    /// Laid over `part`, measures it. A new height draws the pane once more.
    pub fn probe(&self, part: Part, pane: &Entity<ChatPane>) -> AnyElement {
        let height = match part {
            Part::Pane => &self.pane,
            Part::Dock => &self.dock,
            Part::Request => &self.request,
            Part::Question => &self.question,
        }
        .clone();
        let pane = pane.downgrade();
        gpui_kit::canvas(
            move |bounds, _, cx: &mut App| {
                let now = f32::from(bounds.size.height);
                if (height.replace(now) - now).abs() > 0.5 {
                    cx.defer(move |cx| {
                        let _ = pane.update(cx, |_, cx| cx.notify());
                    });
                }
            },
            |_, _, _, _| {},
        )
        .absolute()
        .top_0()
        .left_0()
        .size_full()
        .into_any_element()
    }

    /// A card's most height under a header that ends at `header`: where both
    /// wait, half the room each. None before the pane was drawn.
    pub fn most(&self, header: f32) -> Option<Pixels> {
        let pane = self.pane.get();
        (pane > 0.).then(|| {
            let (request, question) = (self.request.get(), self.question.get());
            let free = pane - header - ABOVE - (self.dock.get() - request - question);
            let cards = if request.min(question) > 0. { 2. } else { 1. };
            within(free / cards)
        })
    }

    #[cfg(test)]
    pub fn cards(&self) -> (f32, f32) {
        (self.request.get(), self.question.get())
    }
}

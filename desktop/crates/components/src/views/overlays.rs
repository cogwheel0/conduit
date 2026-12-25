//! Where a window's floating overlays (a tooltip, a drag image, a popover)
//! were laid out this frame. Two things leave their place out:
//!
//! * a mask that fades a list's edges (the sidebar's on the translucent
//!   material): an overlay is drawn in the same layer as the list, so the
//!   mask would fade it too;
//! * a native view (a web page in an answer), which lies above all of them.
//!
//! An overlay notes its card with [`overlay_marker`] or [`card_marker`] while
//! it is laid out; who leaves it out reads [`overlays`], or takes what was
//! noted with [`take_overlays`], when it paints. GPUI lays out every overlay (tooltips, the active drag) before
//! it paints anything, so a frame's overlays are known by then.

use std::collections::HashMap;

use gpui_kit::prelude::*;
use gpui_kit::{App, Bounds, Div, Global, Pixels, Point, Window, WindowId, canvas, div, px};

use crate::theme::ConduitTheme;

/// More than any frame draws; a window nobody reads stops growing here.
const MOST: usize = 16;

#[derive(Default)]
struct OverlayRects(HashMap<WindowId, Vec<Overlay>>);

/// An overlay's card, in window points.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Overlay {
    pub bounds: Bounds<Pixels>,
    /// Its corners' radius.
    pub radius: Pixels,
    /// A click beside it closes it, so it takes those over a native view too.
    pub popover: bool,
}

impl Global for OverlayRects {}

/// An element over an overlay's card (absolute, filling it) that notes
/// where the card is.
pub fn overlay_marker() -> impl IntoElement {
    marker(px(0.), px(0.), false)
}

/// [`overlay_marker`] for a card with a border and corners of `radius`.
pub fn card_marker(radius: Pixels) -> impl IntoElement {
    marker(radius, px(1.), false)
}

/// [`card_marker`] for one that a click beside it closes.
pub fn popover_marker(radius: Pixels) -> impl IntoElement {
    marker(radius, px(1.), true)
}

/// A popover's `card` with corners of `radius`, its lower left corner at `at`
/// (from the left, and up from the bottom of what it is in). The marker is
/// beside the card, as one that scrolls would take it along.
pub fn popover_above(at: Point<Pixels>, radius: Pixels, card: impl IntoElement) -> Div {
    div()
        .absolute()
        .left(at.x)
        .bottom(at.y)
        .child(card)
        .child(marker(radius, px(0.), true))
}

/// `border`: how far the card reaches past what is inside it.
fn marker(radius: Pixels, border: Pixels, popover: bool) -> impl IntoElement {
    canvas(
        move |bounds, window, cx| {
            let bounds = bounds.dilate(border);
            let card = Overlay {
                bounds,
                radius,
                popover,
            };
            note_overlay(card, window, cx);
        },
        |_, _, _, _| {},
    )
    .absolute()
    .top_0()
    .left_0()
    .size_full()
}

/// Notes `overlay`, while it is laid out.
pub fn note_overlay(overlay: Overlay, window: &Window, cx: &mut App) {
    let id = window.window_handle().window_id();
    let noted = cx.default_global::<OverlayRects>().0.entry(id).or_default();
    if noted.len() < MOST {
        noted.push(overlay);
    }
}

/// The overlays noted in `window` since they were last taken.
pub fn overlays(window: &Window, cx: &App) -> Vec<Overlay> {
    let id = window.window_handle().window_id();
    cx.try_global::<OverlayRects>()
        .and_then(|noted| noted.0.get(&id).cloned())
        .unwrap_or_default()
}

/// The overlays noted in `window` since the last call (window points).
pub fn take_overlays(window: &Window, cx: &mut App) -> Vec<Bounds<Pixels>> {
    let id = window.window_handle().window_id();
    cx.default_global::<OverlayRects>()
        .0
        .remove(&id)
        .unwrap_or_default()
        .into_iter()
        .map(|overlay| overlay.bounds)
        .collect()
}

/// Small text on an overlay (the palette's and the model picker's 11 pt
/// labels and meta).
pub fn overlay_caption(t: &ConduitTheme) -> gpui_kit::Hsla {
    // Secondary, not tertiary: small text needs 4.5:1 on the page, and
    // the tertiary tone reaches only about 3.6–3.8 in the light palettes.
    t.roles.text_subtle
}

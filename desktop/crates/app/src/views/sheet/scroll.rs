//! The scroll of the sheet's body, kept by the sheet's window.

use gpui_kit::{App, Bounds, Pixels, ScrollHandle, Window, point, px};

use super::{PADDING, current_window};

/// The sheet window's keyed state that holds its body's scroll.
const SCROLL_KEY: &str = "sheet-scroll-handle";

/// A scroll of the sheet's body asked for from outside a render.
#[derive(Clone, Copy, Debug)]
enum Scroll {
    /// To this fraction of its body.
    To(f32),
    /// To this part of its body, as last laid out.
    Show(Bounds<Pixels>),
}

#[derive(Clone, Copy, Debug, Default)]
struct ScrollRequest(Option<Scroll>);

impl gpui_kit::Global for ScrollRequest {}

/// Scrolls the sheet down now to `fraction` of its body (0 the top, 1 the
/// end), as a person would to reach what is below the fold: made on the
/// sheet's next render (its scroll is the window's, which only a render
/// can reach).
pub fn scroll_to(fraction: f32, cx: &mut App) {
    let Some(handle) = current_window(cx) else {
        return;
    };
    cx.set_global(ScrollRequest(Some(Scroll::To(fraction))));
    let _ = handle.update(cx, |_, window, _| window.refresh());
}

/// Brings `part` of the sheet's body into view, as it was just laid out: as far
/// as it fits, and its top before its end. For the paint of what it holds.
pub fn reveal(part: Bounds<Pixels>, window: &mut Window, cx: &mut App) {
    cx.set_global(ScrollRequest(Some(Scroll::Show(part))));
    window.refresh();
}

/// The body's scroll, with what was asked for from outside a render done.
pub(super) fn handle(window: &mut Window, cx: &mut App) -> ScrollHandle {
    let scroll = window
        .use_keyed_state(SCROLL_KEY, cx, |_, _| ScrollHandle::new())
        .read(cx)
        .clone();
    if let Some(request) = cx.try_global::<ScrollRequest>().and_then(|r| r.0) {
        let max = scroll.max_offset().y;
        let y = match request {
            Scroll::To(fraction) => -max * fraction,
            Scroll::Show(part) => {
                let seen = scroll.bounds();
                let above = part.top() - seen.top();
                let below = part.bottom() + px(PADDING / 2.) - seen.bottom();
                let down = below.max(px(0.)).min(above);
                (scroll.offset().y - down).clamp(-max, px(0.))
            }
        };
        scroll.set_offset(point(px(0.), y));
        cx.set_global(ScrollRequest(None));
    }
    scroll
}

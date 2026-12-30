//! The marks in a code block's text, as Find in Chat has them: their fills behind the
//! letters, and the one that is brought into view.

use std::cell::Cell;
use std::ops::Range;
use std::rc::Rc;

use gpui_kit::{
    Bounds, HighlightStyle, Hsla, Pixels, ScrollHandle, TextLayout, Window, point, px, size,
};

/// Where an element is laid out, for who asked.
pub type Place = Rc<Cell<Option<Bounds<Pixels>>>>;

/// What is marked in a block's code, in bytes of it.
#[derive(Clone, Default)]
pub struct CodeMarks {
    /// In the code's order, none over another.
    pub fills: Vec<(Range<usize>, Hsla)>,
    /// The mark to bring into view: a folded block opens for it and moves sideways
    /// as far as it needs. Its place is for the list the block stands in.
    pub show: Option<(Range<usize>, Place)>,
}

type Styles = Vec<(Range<usize>, HighlightStyle)>;

/// `styles` on the `fills`, whose letters are in the text's `ink`: the colours of code
/// read on its panel, and few of them on a mark. The others are taken as they are, in
/// one pass: working them out again for each step of Find would cost a long block a
/// frame.
pub(super) fn marked(styles: Styles, fills: &[(Range<usize>, Hsla)], ink: Hsla) -> Styles {
    let Some((last, _)) = fills.last() else {
        return styles;
    };
    let mut out = Styles::with_capacity(styles.len() + 2 * fills.len());
    let mut next = 0;
    let mut at = 0;
    let end = (last.end..last.end, HighlightStyle::default());
    for (range, style) in styles.into_iter().chain([end]) {
        // What no style covers can be marked, too.
        let plain = HighlightStyle::default();
        cut(at..range.start, plain, fills, ink, &mut next, &mut out);
        let rest = range.start.max(at)..range.end;
        cut(rest, style, fills, ink, &mut next, &mut out);
        at = at.max(range.end);
    }
    out
}

/// Adds `range` in `style`, cut where the fills from the `next` one on begin and end.
fn cut(
    range: Range<usize>,
    style: HighlightStyle,
    fills: &[(Range<usize>, Hsla)],
    ink: Hsla,
    next: &mut usize,
    out: &mut Styles,
) {
    let styled = style != HighlightStyle::default();
    let mut at = range.start;
    while at < range.end
        && let Some((fill, color)) = fills.get(*next)
        && fill.start < range.end
    {
        if fill.end <= at {
            *next += 1;
            continue;
        }
        if at < fill.start && styled {
            out.push((at..fill.start, style));
        }
        let to = range.end.min(fill.end);
        let on_fill = HighlightStyle {
            background_color: Some(*color),
            color: Some(ink),
            ..style
        };
        out.push((at.max(fill.start)..to, on_fill));
        at = to;
    }
    if at < range.end && styled {
        out.push((at..range.end, style));
    }
}

/// Moves the code sideways as far as `range` needs to be in view, `pad` clear of the
/// edges. Where its first line is.
pub(super) fn show(
    range: &Range<usize>,
    layout: &TextLayout,
    scroll: &ScrollHandle,
    pad: f32,
    window: &mut Window,
) -> Option<Bounds<Pixels>> {
    let start = layout.position_for_index(range.start)?;
    let end = layout.position_for_index(range.end);
    let end = end
        .filter(|end| end.y == start.y)
        .map_or(start.x, |end| end.x);
    let view = scroll.bounds();
    let (left, right) = (view.left() + px(pad), view.right() - px(pad));
    let by = if start.x < left {
        left - start.x
    } else {
        // Of one that is wider than the view, its start.
        (right - end).min(px(0.)).max(left - start.x)
    };
    let at = scroll.offset();
    let to = (at.x + by).clamp(-scroll.max_offset().x, px(0.));
    if to != at.x {
        scroll.set_offset(point(to, at.y));
        window.request_animation_frame();
    }
    let size = size((end - start.x).max(px(1.)), layout.line_height());
    Some(Bounds::new(start, size))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A mark changes the letters in it alone, over the ends of styles and where there
    /// is none. Their weight stays.
    #[test]
    fn marks_keep_the_other_colours() {
        let color = |h: f32| HighlightStyle {
            color: Some(gpui_kit::hsla(h, 1., 0.5, 1.)),
            font_weight: Some(gpui_kit::FontWeight::BOLD),
            ..Default::default()
        };
        let (soft, strong) = (
            gpui_kit::hsla(0., 0., 0., 0.1),
            gpui_kit::hsla(0., 0., 0., 0.3),
        );
        let ink = gpui_kit::white();
        let on = |style: HighlightStyle, fill| HighlightStyle {
            background_color: Some(fill),
            color: Some(ink),
            ..style
        };
        let (key, name, plain) = (color(0.1), color(0.6), HighlightStyle::default());
        let styles = vec![(0..3, key), (4..11, name), (11..14, key)];
        let with = |fills: &[(Range<usize>, Hsla)]| marked(styles.clone(), fills, ink);
        assert_eq!(with(&[]), styles);
        assert_eq!(
            with(&[(2..6, soft), (7..8, strong), (13..20, soft)]),
            [
                (0..2, key),
                (2..3, on(key, soft)),
                (3..4, on(plain, soft)),
                (4..6, on(name, soft)),
                (6..7, name),
                (7..8, on(name, strong)),
                (8..11, name),
                (11..13, key),
                (13..14, on(key, soft)),
                (14..20, on(plain, soft)),
            ]
        );
        // Without a language there are no styles.
        assert_eq!(
            marked(vec![], &[(5..9, soft)], ink),
            [(5..9, on(plain, soft))]
        );
    }
}

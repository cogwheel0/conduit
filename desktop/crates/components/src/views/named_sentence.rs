//! A sentence with a name in it, in a place that can be narrow.

use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, SharedString, canvas, div, px, size};

/// The lines a [`named_sentence`] takes, and its place is high.
pub const LINES: usize = 2;

/// `before`, `name` and `after` as one text, wrapped to its place's width. A
/// name too long for [`LINES`] lines is cut there, so that the sentence around
/// it is read to its end. The place keeps its height, however many it takes.
pub fn named_sentence(before: String, name: String, after: String, line_height: f32) -> AnyElement {
    canvas(
        move |bounds, window, cx| {
            let style = window.text_style();
            let font_size = style.font_size.to_pixels(window.rem_size());
            let width = bounds.size.width;
            let sentence = |name: &str| format!("{before}{name}{after}");
            let name = fitted(&name, |name| {
                let text = sentence(name);
                let run = style.to_run(text.len());
                window
                    .text_system()
                    .shape_text(text.into(), font_size, &[run], Some(width), None)
                    .is_ok_and(|lines| {
                        let taken: usize =
                            lines.iter().map(|l| l.wrap_boundaries().len() + 1).sum();
                        taken <= LINES
                    })
            });
            let mut text = div()
                .w(width)
                .line_height(px(line_height))
                .child(
                    div()
                        .debug_selector(|| "named-sentence".into())
                        .child(SharedString::from(sentence(&name))),
                )
                .into_any_element();
            text.prepaint_as_root(
                bounds.origin,
                size(width, bounds.size.height).into(),
                window,
                cx,
            );
            text
        },
        |_, mut text, window, cx| text.paint(window, cx),
    )
    .w_full()
    .h(px(line_height * LINES as f32))
    .into_any_element()
}

/// The longest beginning of `name` that `fits`, with an ellipsis when it is
/// not all of it.
fn fitted(name: &str, fits: impl Fn(&str) -> bool) -> String {
    if fits(name) {
        return name.to_string();
    }
    let chars: Vec<char> = name.chars().collect();
    let cut = |len: usize| {
        let start: String = chars[..len].iter().collect();
        format!("{}…", start.trim_end())
    };
    let (mut fitting, mut too_long) = (0, chars.len());
    while too_long - fitting > 1 {
        let middle = (fitting + too_long) / 2;
        if fits(&cut(middle)) {
            fitting = middle;
        } else {
            too_long = middle;
        }
    }
    cut(fitting)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_cut_only_as_far_as_needed() {
        let within = |max: usize| move |name: &str| name.chars().count() <= max;
        assert_eq!(fitted("Kestrel 8B", within(10)), "Kestrel 8B");
        assert_eq!(fitted("Kestrel 8B", within(9)), "Kestrel…");
        assert_eq!(fitted("Kestrel 8B", within(5)), "Kest…");
        assert_eq!(fitted("Kestrel 8B", within(0)), "…");
    }
}

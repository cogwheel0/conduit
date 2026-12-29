//! A note's title in the text itself: `> [!NOTE]` in a list item or in another
//! quote. The core lifts one out only at the top level of an answer, as a card
//! ([`super::blocks::alert_style`]); here its words stay the quote's, and the
//! marker is drawn as the title. The quote's own look is one for the whole text.

use gpui_kit::base::text::{
    InlineElement, InlineRenderContext, MarkdownNode, MarkdownParseContext, MarkdownPlugin,
    markdown_ast as mdast,
};
use gpui_kit::prelude::*;
use gpui_kit::{App, ElementId, FontWeight, Role, SharedString, Window, div, px};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::icon;

use super::blocks::alert_style;
use crate::l10n::ActiveL10n as _;

const KINDS: [&str; 5] = ["note", "tip", "important", "warning", "caution"];

#[derive(Clone)]
struct Title {
    kind: &'static str,
    /// Where it stands in the text.
    at: usize,
}

pub struct NoteTitlePlugin;

impl MarkdownPlugin for NoteTitlePlugin {
    fn name(&self) -> &str {
        "conduit-note-title"
    }

    fn parse(&self, node: &mdast::Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Text(text) = node else {
            return None;
        };
        let kind = kind_of(&text.value)?;
        let position = node.position()?;
        let (start, end) = (position.start.offset, position.end.offset);
        if !opens_a_quote(cx.source(), start, end) {
            return None;
        }
        let at = cx.offset() + start;
        // Copied as it was written.
        Some(MarkdownNode::new("conduit-note-title", Title { kind, at }).text(text.value.clone()))
    }

    fn render_inline(
        &self,
        node: &MarkdownNode,
        context: &InlineRenderContext,
        _: &mut Window,
        cx: &mut App,
    ) -> Option<InlineElement> {
        let title = node.data::<Title>()?;
        let (label, glyph, color) = alert_style(title.kind, cx.l10n(), cx.conduit());
        let line = context.line_height();
        // As high as a line of the text, so nothing moves as the marker comes.
        Some(InlineElement::new(
            div()
                .id(ElementId::NamedInteger(
                    "note-title".into(),
                    title.at as u64,
                ))
                .role(Role::Note)
                .aria_label(SharedString::from(label.clone()))
                .h(line)
                .line_height(line)
                .flex()
                .items_center()
                .gap(px(6.))
                .text_color(color)
                .font_weight(FontWeight::SEMIBOLD)
                .child(icon(glyph, 16., color))
                .child(SharedString::from(label)),
        ))
    }
}

fn kind_of(text: &str) -> Option<&'static str> {
    let name = text.trim().strip_prefix("[!")?.strip_suffix(']')?;
    KINDS
        .into_iter()
        .find(|kind| kind.eq_ignore_ascii_case(name))
}

/// Whether the text from `start` to `end` is all that stands on the first line of
/// a quote in `source`.
fn opens_a_quote(source: &str, start: usize, end: usize) -> bool {
    let (Some(before), Some(after)) = (source.get(..start), source.get(end..)) else {
        return false;
    };
    let from = before.rfind('\n').map_or(0, |at| at + 1);
    let lead = &before[from..];
    let rest = after.split('\n').next().unwrap_or_default().trim();
    // The text of an escaped marker (`\[!NOTE\]`) begins behind its backslash.
    let lead = lead.strip_suffix('\\').unwrap_or(lead);
    let Some(quote) = lead.rfind('>') else {
        return false;
    };
    if !lead[quote + 1..].trim().is_empty() || !is_lead(lead) || !(rest.is_empty() || rest == "\\")
    {
        return false;
    }
    // The line above goes on in the same quote.
    let above = before[..from].trim_end_matches('\n').rsplit('\n').next();
    let above = above.filter(|_| from > 0 && !before[..from].ends_with("\n\n"));
    !above.is_some_and(|line| {
        line.as_bytes().get(quote) == Some(&b'>') && line.get(..quote).is_some_and(is_lead)
    })
}

/// Only what quotes and list items put before a line's words.
fn is_lead(text: &str) -> bool {
    text.chars()
        .all(|c| matches!(c, ' ' | '\t' | '>' | '-' | '+' | '*' | '.' | ')') || c.is_ascii_digit())
}

#[cfg(test)]
mod tests {
    use gpui_kit::component::text::TextViewState;
    use gpui_kit::{Context, Entity, IntoElement, Render, TestAppContext, VisualTestContext};

    use super::*;

    struct Page(Entity<TextViewState>);

    impl Render for Page {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            let text = super::super::markdown::chat_text(&self.0, "a1".into());
            div()
                .flex()
                .flex_col()
                .child(div().w(px(480.)).child(text))
                .child(div().debug_selector(|| "row-below".into()).size(px(10.)))
        }
    }

    fn page(cx: &mut TestAppContext) -> (Entity<TextViewState>, &mut VisualTestContext) {
        cx.update(crate::views::test_globals);
        let state = cx.new(|cx| TextViewState::markdown("", cx).selectable(true));
        let shown = state.clone();
        let (_, vcx) = cx.add_window_view(|_, _| Page(shown));
        (state, vcx)
    }

    /// The titles drawn for `text`, as the core hands it over: with a hard break
    /// where a paragraph's line ends.
    #[gpui_kit::test]
    fn a_marker_that_opens_a_nested_quote_is_its_title(cx: &mut TestAppContext) {
        let (state, vcx) = page(cx);
        let mut drawn = |text: &str| -> Vec<String> {
            state.update(vcx, |s, cx| s.set_text(text, cx));
            vcx.run_until_parked();
            crate::views::test_nodes(vcx)
                .into_iter()
                .filter(|(role, _)| role == "Note")
                .map(|(_, label)| label)
                .collect()
        };
        for (text, titles) in [
            ("- Count:\n  > [!NOTE]  \n  > Body", vec!["Note"]),
            ("- Count:\n  > [!Tip]", vec!["Tip"]),
            (
                "1. a\n\n   > \\[!IMPORTANT\\]  \n   > Body",
                vec!["Important"],
            ),
            (
                "1. a\n   ```sh\n   b\n   ```\n   > [!WARNING]  \n   > Body",
                vec!["Warning"],
            ),
            ("- > [!CAUTION]  \n  > Body", vec!["Caution"]),
            ("> Quote\n>\n> > [!NOTE]  \n> > Body", vec!["Note"]),
            (
                "- > [!NOTE]  \n  > a\n\n  > [!TIP]  \n  > b",
                vec!["Note", "Tip"],
            ),
            // No marker of a note's.
            ("- a\n  > Quote  \n  > [!NOTE]  \n  > More", vec![]),
            ("- a\n  > [!NOTE] More", vec![]),
            ("- a\n  > [!DANGER]  \n  > Body", vec![]),
            ("- [!NOTE]  \n  Body", vec![]),
            ("- a\n  > `[!NOTE]`", vec![]),
        ] {
            assert_eq!(drawn(text), titles, "{text}");
        }
    }

    /// The marker turns into the title in its place, with its text and without.
    #[gpui_kit::test]
    fn a_title_takes_the_room_of_its_line(cx: &mut TestAppContext) {
        let (state, vcx) = page(cx);
        let mut below = |text: &str| {
            state.update(vcx, |s, cx| s.set_text(text, cx));
            vcx.run_until_parked();
            vcx.debug_bounds("row-below").expect("a row").origin.y
        };
        let line = below("- a\n  > [!NOTE");
        assert_eq!(below("- a\n  > [!NOTE]"), line);
        assert_eq!(
            below("- a\n  > [!NOTE]  \n  > Body"),
            below("- a\n  > Plain  \n  > Body")
        );
    }
}

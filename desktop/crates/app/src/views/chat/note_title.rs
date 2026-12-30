//! A note's title in the text itself: `> [!NOTE]` in a list item or in another
//! quote. The core lifts one out only at the top level of an answer, as a card
//! ([`super::blocks::alert_style`]); here its words stay the quote's, and the
//! marker is the title, drawn and read out. The quote's own look is one for the
//! whole text.
//!
//! The parser gives an inline plugin the text alone, not what it stands in. So
//! [`NoteQuotePlugin`] sees each quote first, and [`NoteTitlePlugin`] the text it
//! found: a quote's first paragraph is read right after the quote, on one thread.

use std::cell::Cell;

use gpui_kit::base::text::{
    InlineElement, InlineRenderContext, MarkdownNode, MarkdownParseContext, MarkdownPlugin,
    markdown_ast as mdast,
};
use gpui_kit::component::text::{TextView, TextViewState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, ElementId, Entity, FontWeight, Hsla, Pixels, Role, SharedString, Window, div, px,
};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::markdown::{FillOf, filled};

use super::blocks::alert_style;
use crate::l10n::{ActiveL10n as _, L10n};

const KINDS: [&str; 5] = ["note", "tip", "important", "warning", "caution"];

#[derive(Clone)]
struct Title {
    kind: &'static str,
    /// Where it stands in the text.
    at: usize,
}

thread_local! {
    /// Where in the whole text the marker begins that opens the quote being read.
    static OPENS: Cell<Option<usize>> = const { Cell::new(None) };
}

/// Changes with the app's language, in which a title is read.
pub fn revision(l10n: &L10n) -> u64 {
    (l10n.locale().bytes()).fold(0, |all, byte| all << 8 | u64::from(byte))
}

/// Finds the quotes that a marker opens. It draws nothing.
pub struct NoteQuotePlugin;

impl MarkdownPlugin for NoteQuotePlugin {
    fn is_block(&self) -> bool {
        true
    }

    fn name(&self) -> &str {
        "conduit-note-quote"
    }

    fn parse(&self, node: &mdast::Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        // The quote's first paragraph comes next, and its marker then.
        if !matches!(node, mdast::Node::Paragraph(_)) {
            OPENS.set(marker_of(node).map(|start| cx.offset() + start));
        }
        None
    }
}

/// Where the marker begins that is all of the first line of the quote `node`.
fn marker_of(node: &mdast::Node) -> Option<usize> {
    let mdast::Node::Blockquote(quote) = node else {
        return None;
    };
    let mdast::Node::Paragraph(first) = quote.children.first()? else {
        return None;
    };
    let mdast::Node::Text(text) = first.children.first()? else {
        return None;
    };
    kind_of(&text.value)?;
    let alone = matches!(first.children.get(1), None | Some(mdast::Node::Break(_)));
    let position = text.position.as_ref().filter(|_| alone)?;
    Some(position.start.offset)
}

pub struct NoteTitlePlugin {
    /// The app's language ([`revision`]).
    pub locale: &'static str,
    pub fill: FillOf,
}

impl MarkdownPlugin for NoteTitlePlugin {
    fn name(&self) -> &str {
        "conduit-note-title"
    }

    fn parse(&self, node: &mdast::Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Text(text) = node else {
            return None;
        };
        let kind = kind_of(&text.value)?;
        let at = cx.offset() + node.position()?.start.offset;
        if OPENS.take() != Some(at) {
            return None;
        }
        // The title is all there is of the marker: read out, found and copied too.
        let label = label(kind, &L10n::new(self.locale));
        Some(MarkdownNode::new("conduit-note-title", Title { kind, at }).text(label))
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
        let fill = (self.fill)(node, cx);
        let words = words_color(fill.is_some(), color, cx);
        let line = context.line_height();
        // As high as a line of the text, so nothing moves as the marker comes.
        Some(InlineElement::new(filled(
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
                .text_color(words)
                .font_weight(FontWeight::SEMIBOLD)
                .child(icon(glyph, 16., color))
                .child(SharedString::from(label)),
            fill,
        )))
    }
}

/// The state's key for the title of an answer's `n`th card. Its text is the title,
/// so Find in Chat finds, marks and shows it as any other.
pub fn card_key(n: usize) -> String {
    format!("{CARD}{n}")
}

/// Whether `key` is a card's title: no part of what the model wrote.
pub fn is_card(key: &str) -> bool {
    key.starts_with(CARD)
}

const CARD: &str = "alert-title";

/// A title is in its kind's `color`, but for one that Find marks: few of those read
/// on its fill.
fn words_color(marked: bool, color: Hsla, cx: &App) -> Hsla {
    if marked {
        cx.conduit().roles.text
    } else {
        color
    }
}

/// The first line of a note's card.
pub fn card_line(
    title: &Entity<TextViewState>,
    glyph: IconName,
    color: Hsla,
    size: Pixels,
    cx: &App,
) -> impl IntoElement + use<> {
    let words = words_color(super::found::is_marked(title.entity_id(), cx), color, cx);
    div()
        .flex()
        .items_center()
        .gap(px(6.))
        .child(icon(glyph, 16., color))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .text_size(size)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(words)
                .child(TextView::new(title)),
        )
}

/// What a note of `kind` is called.
pub fn label(kind: &str, l10n: &L10n) -> String {
    match kind {
        "tip" => l10n.alert_tip(),
        "important" => l10n.alert_important(),
        "warning" => l10n.alert_warning(),
        "caution" => l10n.alert_caution(),
        _ => l10n.alert_note(),
    }
}

fn kind_of(text: &str) -> Option<&'static str> {
    let name = text.trim().strip_prefix("[!")?.strip_suffix(']')?;
    KINDS
        .into_iter()
        .find(|kind| kind.eq_ignore_ascii_case(name))
}

#[cfg(test)]
mod tests {
    use gpui_kit::{Context, IntoElement, Render, TestAppContext, VisualTestContext};

    use super::*;

    struct Page(Entity<TextViewState>);

    impl Render for Page {
        fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let text = super::super::markdown::chat_text(&self.0, "a1".into(), cx.l10n());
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
            // Each item's quote is one of its own.
            ("- > First  \n- > [!NOTE]", vec!["Note"]),
            ("> First\n\n- > [!NOTE]", vec!["Note"]),
            // No marker of a note's.
            ("- > Words  \n  > [!NOTE]", vec![]),
            ("- > Words  \n   > [!NOTE]", vec![]),
            ("- > Words\n  >\n  > [!NOTE]", vec![]),
            ("- a\n  > [!NOTE] **More**", vec![]),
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

    /// The marker has one name for VoiceOver, the title in the app's language, and
    /// is that in the text that an answer is read out by.
    #[gpui_kit::test]
    fn a_title_is_read_as_the_title_alone(cx: &mut TestAppContext) {
        let (state, vcx) = page(cx);
        state.update(vcx, |s, cx| s.set_text("- a\n  > [!NOTE]  \n  > Body", cx));
        for locale in ["en", "de"] {
            let title = L10n::new(locale).alert_note();
            vcx.update(|window, cx| {
                cx.set_global(L10n::new(locale));
                window.refresh();
            });
            vcx.run_until_parked();
            let nodes = crate::views::test_nodes(vcx);
            assert!(nodes.contains(&("Note".into(), title.clone())), "{nodes:?}");
            assert!(
                !nodes.iter().any(|(_, name)| name.contains("[!")),
                "{nodes:?}"
            );
            let read = state.read_with(vcx, |s, _| s.rendered_text().as_str().to_string());
            assert!(read.contains(&title) && !read.contains("[!"), "{read}");
        }
    }
}

//! A long answer's settled chunks, laid out only near what the transcript
//! shows.
//!
//! The transcript's list lays out every row on screen in full each frame,
//! and an answer is one row: while a long answer streams, every frame laid
//! out all of it (a 32K answer is thirty-odd TextViews, most of a frame)
//! although only its last screenful shows. [`super::markdown::stable_chunks`]
//! already keeps the answer's earlier chunks unchanged; a [`LazyChunk`]
//! holds such a chunk, when it sits well outside the transcript, as an
//! empty box of the height it last laid out at, so a frame lays out what
//! is near the view and the chunk still being written.
//!
//! What is drawn does not change:
//!
//! * a chunk is held only at the width and with the type it was measured
//!   at, from a layout of the text it has now (its parse landed);
//! * the decision uses where the chunk was last frame, with a margin; a
//!   held chunk that turns out to be in view this frame (the transcript
//!   jumped) is laid out and drawn in its room there and then;
//! * a held chunk whose column changed width is measured again next frame
//!   (and drawn at once if it is in view).
//!
//! A chunk is held only while nothing depends on its live layout. Its
//! height belongs to the text and the transcript width it was measured at:
//! another text (an answer's other version, an edit) or another width is
//! laid out again before it can be held. And the row holds none whose
//! height can change on its own (pictures, PDF cards and diagrams load
//! later), none with focus, none while the answer has a selection (being
//! made or made: a held chunk drops out of it, and Copy would miss its
//! text), none Find in Chat is revealing, and none with a link or a code
//! block's buttons while Full Keyboard Access is on (Tab reaches them only
//! when laid out). And none while assistive technology is connected: a held
//! chunk's links and buttons would leave the accessibility tree, where
//! VoiceOver reaches them anywhere in an answer on screen.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gpui_kit::base::text::RenderedText;

use gpui_kit::{
    AnyElement, App, AvailableSpace, Bounds, Element, ElementId, GlobalElementId,
    InspectorElementId, IntoElement, LayoutId, Pixels, Style, TextStyle, Window, px, relative,
    size,
};

/// How far outside the transcript a chunk is still laid out as usual: half
/// a view, so scrolling (and the answer's growth) reaches chunks already
/// laid out.
fn margin(view: Bounds<Pixels>) -> Pixels {
    (view.size.height * 0.5).max(px(300.))
}

/// What a chunk's layout depends on besides its text and width.
#[derive(Clone, PartialEq)]
struct Typography {
    style: TextStyle,
    rem: Pixels,
    scale: f32,
}

impl Typography {
    fn of(window: &Window) -> Self {
        Self {
            style: window.text_style(),
            rem: window.rem_size(),
            scale: window.scale_factor(),
        }
    }
}

#[derive(Clone)]
struct Measured {
    width: Pixels,
    height: Pixels,
    typography: Typography,
    /// The width of the area the chunk was laid out in (the transcript's),
    /// as its layout saw it: a pass that only measures rows never reaches
    /// [`ChunkPlace::held`]'s own width check.
    area: Pixels,
    /// The parse the layout drew, as the text state's snapshot of it
    /// (equal only for the same view and the same parse): the same text
    /// parsed again (with the chat's plugins, say) can be another height.
    /// Dropped with the measurement.
    parse: RenderedText,
}

#[derive(Default)]
struct PlaceState {
    /// The chunk's size from its last layout of settled text.
    measured: Option<Measured>,
    /// Where it was last laid out or held, and the transcript's area then.
    seen: Option<(Bounds<Pixels>, Bounds<Pixels>)>,
}

/// What a chunk's text says about holding it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TextFacts {
    /// [`changes_height_later`].
    pub media: bool,
    /// [`has_keyboard_stops`].
    pub stops: bool,
}

/// What a row remembers of one chunk between frames.
#[derive(Default)]
pub struct ChunkPlace {
    state: RefCell<PlaceState>,
    /// The text the facts (and the measured height) belong to, by hash.
    text: Cell<Option<(u64, TextFacts)>>,
}

fn hash_of(markdown: &str) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    markdown.hash(&mut hasher);
    hasher.finish()
}

impl ChunkPlace {
    /// The facts of the chunk's text, worked out once per text. Another
    /// text (another version of the answer, an edit) also drops the height
    /// measured for the last one: it is laid out again before it is held.
    pub fn text_facts(&self, markdown: &str) -> TextFacts {
        let hash = hash_of(markdown);
        if let Some((known, facts)) = self.text.get()
            && known == hash
        {
            return facts;
        }
        // One parse for both.
        let code = code_blocks(markdown);
        let facts = TextFacts {
            media: media_text(markdown) || code.diagram,
            stops: link_text(markdown) || code.any,
        };
        if self.text.get().is_some() {
            self.state.borrow_mut().measured = None;
        }
        self.text.set(Some((hash, facts)));
        facts
    }

    /// The height to hold the chunk at this frame, if it may be held: it
    /// was measured with this typography, in an area of this width, and
    /// was far from the view.
    fn held_height(
        &self,
        typography: &Typography,
        area: Pixels,
        parse: &RenderedText,
    ) -> Option<Pixels> {
        let state = self.state.borrow();
        let measured = state.measured.as_ref()?;
        if measured.typography != *typography || measured.area != area || measured.parse != *parse {
            return None;
        }
        let (bounds, view) = state.seen?;
        let m = margin(view);
        let far = bounds.bottom() < view.top() - m || bounds.top() > view.bottom() + m;
        far.then_some(measured.height)
    }

    fn laid_out(
        &self,
        bounds: Bounds<Pixels>,
        view: Bounds<Pixels>,
        settled: Option<(Typography, Pixels, RenderedText)>,
    ) {
        let mut state = self.state.borrow_mut();
        state.seen = Some((bounds, view));
        state.measured = settled.map(|(typography, area, parse)| Measured {
            width: bounds.size.width,
            height: bounds.size.height,
            typography,
            area,
            parse,
        });
    }

    /// Records where a held chunk is; `false` when its width is no longer
    /// the one it was measured at (the measurement is dropped).
    fn held(&self, bounds: Bounds<Pixels>, view: Bounds<Pixels>) -> bool {
        let mut state = self.state.borrow_mut();
        state.seen = Some((bounds, view));
        let fits = state
            .measured
            .as_ref()
            .is_some_and(|m| m.width == bounds.size.width);
        if !fits {
            state.measured = None;
        }
        fits
    }
}

/// One settled chunk of an answer: laid out as `child`, or held at its
/// last height while it is far from the view (see the module docs).
pub struct LazyChunk {
    place: Rc<ChunkPlace>,
    /// The row allows holding it (nothing in it changes height on its own,
    /// no focus, selection or reveal in it).
    may_hold: bool,
    /// The committed parse of its text, once that parse has landed: only
    /// then is this layout's height kept, for that parse.
    settled: Option<RenderedText>,
    /// Makes the chunk's element, only when it is laid out.
    build: Option<Box<dyn FnOnce() -> AnyElement>>,
}

impl LazyChunk {
    /// The chunk at `place`, made by `build` when it is laid out.
    pub fn new(place: Rc<ChunkPlace>, build: impl FnOnce() -> AnyElement + 'static) -> Self {
        Self {
            place,
            may_hold: false,
            settled: None,
            build: Some(Box::new(build)),
        }
    }

    /// Whether the chunk may be held, and whether its text's parse has
    /// landed (only then is its height kept for holding).
    pub fn holdable(mut self, may_hold: bool, settled: Option<RenderedText>) -> Self {
        self.may_hold = may_hold && settled.is_some();
        self.settled = settled;
        self
    }
}

/// The chunk as this frame lays it out.
pub struct ChunkLayout {
    child: Option<AnyElement>,
    typography: Typography,
    /// The width of the area this layout ran in ([`Measured::area`]).
    area: Pixels,
}

impl IntoElement for LazyChunk {
    type Element = Self;

    fn into_element(self) -> Self::Element {
        self
    }
}

impl Element for LazyChunk {
    type RequestLayoutState = ChunkLayout;
    type PrepaintState = Option<AnyElement>;

    /// None, so the chunk's own element ids (and their state) are the ones
    /// it has without this wrapper.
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
    ) -> (LayoutId, Self::RequestLayoutState) {
        let typography = Typography::of(window);
        // A page wider than the column lays nothing out anew.
        let widest = px(super::column_width(cx) + 2. * super::transcript::ROW_MARGIN);
        let area = window.content_mask().bounds.size.width.min(widest);
        // With assistive technology connected every chunk is laid out, so
        // its links and buttons stay in the accessibility tree as before.
        if self.may_hold
            && !window.is_a11y_active()
            && let Some(parse) = &self.settled
            && let Some(height) = self.place.held_height(&typography, area, parse)
        {
            // Held: its room, as the chunk filled it.
            let mut style = Style::default();
            style.size.width = relative(1.).into();
            style.size.height = height.into();
            style.flex_shrink = 0.;
            return (
                window.request_layout(style, None, cx),
                ChunkLayout {
                    child: None,
                    typography,
                    area,
                },
            );
        }
        let mut child = (self.build.take().expect("laid out once"))();
        let layout_id = child.request_layout(window, cx);
        (
            layout_id,
            ChunkLayout {
                child: Some(child),
                typography,
                area,
            },
        )
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        layout: &mut Self::RequestLayoutState,
        window: &mut Window,
        cx: &mut App,
    ) -> Self::PrepaintState {
        let view = window.content_mask().bounds;
        if let Some(mut child) = layout.child.take() {
            child.prepaint(window, cx);
            self.place.laid_out(
                bounds,
                view,
                self.settled
                    .take()
                    .map(|parse| (layout.typography.clone(), layout.area, parse)),
            );
            return Some(child);
        }
        let fits = self.place.held(bounds, view);
        if !fits {
            // The column changed width: measured again next frame.
            window.request_animation_frame();
        }
        if !bounds.intersects(&view) {
            return None;
        }
        // In view after all (the transcript jumped further than the
        // margin): laid out in its room now.
        let mut child = (self.build.take()?)();
        child.layout_as_root(
            size(
                AvailableSpace::Definite(bounds.size.width),
                AvailableSpace::MinContent,
            ),
            window,
            cx,
        );
        child.prepaint_at(bounds.origin, window, cx);
        Some(child)
    }

    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        _: Bounds<Pixels>,
        _: &mut Self::RequestLayoutState,
        child: &mut Self::PrepaintState,
        window: &mut Window,
        cx: &mut App,
    ) {
        if let Some(child) = child {
            child.paint(window, cx);
        }
    }
}

/// Whether a chunk's markdown may hold content whose height changes after
/// it is laid out: pictures (remote or `data:`, decoded off the main
/// thread), PDF cards (their first page renders later) and diagrams
/// (drawn by the renderer web view). Such a chunk is never held.
pub fn changes_height_later(markdown: &str) -> bool {
    media_text(markdown) || code_blocks(markdown).diagram
}

/// Whether a chunk's markdown draws something Tab stops at under Full
/// Keyboard Access: a link (inline, reference or bare) or a code block
/// (its Copy and Preview buttons).
pub fn has_keyboard_stops(markdown: &str) -> bool {
    link_text(markdown) || code_blocks(markdown).any
}

/// Pictures and PDF links, by their text.
fn media_text(markdown: &str) -> bool {
    // HTML tag names are case-insensitive: `<IMG …>` is a picture too.
    let lower = markdown.to_ascii_lowercase();
    markdown.contains("![") || lower.contains("<img") || lower.contains(".pdf")
}

/// Links (inline, reference or bare), by their text.
fn link_text(markdown: &str) -> bool {
    markdown.contains("](")
        || markdown.contains("]:")
        || markdown.contains("://")
        || markdown.contains("www.")
        || markdown.contains('<')
}

/// The code blocks of a chunk, as the text view parses it: in quotes and
/// list items too, fenced or indented.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct CodeBlocks {
    any: bool,
    /// A fenced block in a diagram's language (drawn as a diagram).
    diagram: bool,
}

/// [`CodeBlocks`] of `markdown`, by the parser the text view itself uses
/// (one rule for every container, as the renderer applies its code block
/// plugins). One that cannot be parsed counts as holding both.
fn code_blocks(markdown: &str) -> CodeBlocks {
    use gpui_kit::base::text::MarkdownExtensions;
    use gpui_kit::base::text::editor_host::{BlockNode, parse_markdown};

    fn walk(nodes: &[BlockNode], found: &mut CodeBlocks) {
        for node in nodes {
            match node {
                BlockNode::CodeBlock(code) => {
                    found.any = true;
                    found.diagram |= code
                        .lang()
                        .is_some_and(|lang| super::diagrams::diagram_kind(lang.trim()).is_some());
                }
                BlockNode::Root { children, .. }
                | BlockNode::Blockquote { children, .. }
                | BlockNode::List { children, .. }
                | BlockNode::ListItem { children, .. } => walk(children, found),
                _ => {}
            }
        }
    }

    match parse_markdown(markdown, std::sync::Arc::new(MarkdownExtensions::default())) {
        Ok(blocks) => {
            let mut found = CodeBlocks::default();
            walk(&blocks, &mut found);
            found
        }
        Err(_) => CodeBlocks {
            any: true,
            diagram: true,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui_kit::AppContext as _;

    #[test]
    fn media_and_diagrams_keep_a_chunk_laid_out() {
        assert!(!changes_height_later(
            "Plain **text**, `code` and $x^2$.\n\n```rust\nfn f() {}\n```"
        ));
        assert!(changes_height_later(
            "See ![a tide chart](https://example.org/t.png)."
        ));
        assert!(changes_height_later(
            "![x](data:image/png;base64,iVBORw0KGgo=)"
        ));
        assert!(changes_height_later(
            "The [timetable](https://example.org/Tides.PDF)."
        ));
        assert!(changes_height_later("```mermaid\ngraph TD; A-->B\n```"));
        assert!(changes_height_later("Intro\n\n  ~~~ chart\n{}\n~~~"));
        // A diagram inside a quote or a list item is still a diagram.
        assert!(changes_height_later(
            "> The flow:\n>\n> ```mermaid\n> graph TD; A-->B\n> ```"
        ));
        assert!(changes_height_later(
            "- Step one\n- ```mermaid\n  graph TD; A-->B\n  ```"
        ));
        assert!(!changes_height_later("> ```rust\n> fn f() {}\n> ```"));
        // In a list item's continuation, under a multi-digit marker or in a
        // nested list, quoted there.
        assert!(changes_height_later(
            "10. Step\n\n    > ```mermaid\n    > graph TD; A-->B\n    > ```"
        ));
        assert!(changes_height_later(
            "- Outer\n  - Inner\n\n    > ```mermaid\n    > graph TD; A-->B\n    > ```"
        ));
        // After a list marker and a tab.
        assert!(changes_height_later(
            "-\t```mermaid\n\tgraph TD; A-->B\n\t```"
        ));
        // A fence written inside quoted indented code is code, not a diagram.
        assert!(!changes_height_later(
            "> Like this:\n>\n>     ```mermaid\n>     graph TD; A-->B\n>     ```"
        ));
        assert!(changes_height_later(
            "A chart: <IMG src=\"https://example.org/t.png\">"
        ));
    }

    fn typography() -> Typography {
        Typography {
            style: TextStyle::default(),
            rem: px(16.),
            scale: 2.,
        }
    }

    /// A chunk far below a view of the transcript, and that view.
    fn far_below() -> (Bounds<Pixels>, Bounds<Pixels>) {
        let chunk = Bounds {
            origin: gpui_kit::point(px(0.), px(5000.)),
            size: size(px(700.), px(120.)),
        };
        let view = Bounds {
            origin: gpui_kit::point(px(0.), px(0.)),
            size: size(px(700.), px(800.)),
        };
        (chunk, view)
    }

    /// A text state of `text` and the snapshot of its committed parse.
    fn parsed(
        text: &str,
        cx: &mut gpui_kit::TestAppContext,
    ) -> (
        gpui_kit::Entity<gpui_kit::component::text::TextViewState>,
        RenderedText,
    ) {
        let state = cx.new(|cx| gpui_kit::component::text::TextViewState::markdown(text, cx));
        cx.run_until_parked();
        let parse = cx.read(|cx| state.read(cx).rendered_text());
        (state, parse)
    }

    #[gpui_kit::test]
    fn another_text_width_or_parse_is_laid_out_again_before_it_is_held(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        cx.update(gpui_kit::init);
        let place = ChunkPlace::default();
        let t = typography();
        let (chunk, view) = far_below();
        let first = "The first version of this paragraph.";
        // The same length: only the text tells them apart.
        let other = "Another version of this paragraph!!!";
        assert_eq!(first.len(), other.len());
        let (state, parse) = parsed(first, cx);
        place.text_facts(first);
        place.laid_out(chunk, view, Some((t.clone(), px(700.), parse.clone())));
        assert_eq!(place.held_height(&t, px(700.), &parse), Some(px(120.)));
        // The transcript is another width: laid out again.
        assert_eq!(place.held_height(&t, px(640.), &parse), None);
        // The same text parsed again (another committed parse of the same
        // view): laid out again.
        state.update(cx, |s, cx| s.set_text(other, cx));
        cx.run_until_parked();
        state.update(cx, |s, cx| s.set_text(first, cx));
        cx.run_until_parked();
        let again = cx.read(|cx| state.read(cx).rendered_text());
        assert_eq!(again.source(), first);
        assert!(again != parse, "a new parse is another snapshot");
        assert_eq!(place.held_height(&t, px(700.), &again), None);
        // Nor does another view's parse of the same text count.
        let (_, elsewhere) = parsed(first, cx);
        assert_eq!(place.held_height(&t, px(700.), &elsewhere), None);
        // The same text keeps its height; another text drops it.
        place.text_facts(first);
        assert_eq!(place.held_height(&t, px(700.), &parse), Some(px(120.)));
        place.text_facts(other);
        assert_eq!(place.held_height(&t, px(700.), &parse), None);
    }

    #[gpui_kit::test]
    fn a_chunk_whose_parse_has_not_landed_is_never_held(cx: &mut gpui_kit::TestAppContext) {
        cx.update(gpui_kit::init);
        let place = Rc::new(ChunkPlace::default());
        let chunk = LazyChunk::new(place.clone(), || gpui_kit::div().into_any_element())
            .holdable(true, None);
        assert!(!chunk.may_hold, "no parse to measure for: never held");
        // Nor do its layouts leave a height to hold it at later, for any
        // parse.
        let (bounds, view) = far_below();
        place.laid_out(bounds, view, None);
        let (_, parse) = parsed("A paragraph.", cx);
        assert_eq!(place.held_height(&typography(), px(700.), &parse), None);
    }

    #[test]
    fn the_facts_follow_the_text_not_its_length() {
        let place = ChunkPlace::default();
        let picture = "![tide](https://example.org/t.png)";
        let plain = "x".repeat(picture.len());
        assert!(!place.text_facts(&plain).media);
        assert!(place.text_facts(picture).media);
        assert!(!place.text_facts(&plain).media);
    }

    #[test]
    fn links_and_code_blocks_are_where_tab_stops() {
        assert!(!has_keyboard_stops("Plain **text**, `code` and $x^2$."));
        assert!(has_keyboard_stops(
            "The [timetable](https://example.org/t)."
        ));
        assert!(has_keyboard_stops("See https://example.org for more."));
        assert!(has_keyboard_stops(
            "The table at www.example.org/tides.pdf."
        ));
        assert!(has_keyboard_stops("```rust\nfn f() {}\n```"));
        assert!(has_keyboard_stops("Intro\n\n~~~\nplain\n~~~"));
        // Indented code inside a quote (its Copy button).
        assert!(has_keyboard_stops("> Try this:\n>\n>     let x = 1;"));
        assert!(has_keyboard_stops("> > Nested:\n> >\n> >     let x = 1;"));
        // In a list item's continuation, and after a list marker and a tab.
        assert!(has_keyboard_stops(
            "10. Step\n\n    > ```rust\n    > fn f() {}\n    > ```"
        ));
        assert!(has_keyboard_stops("-\t```rust\n\tfn f() {}\n\t```"));
        assert!(!has_keyboard_stops("> A quote, **bold**.\n> More of it."));
    }
}

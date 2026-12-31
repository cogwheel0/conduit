//! Markdown for message text blocks: GPUI Kit's TextView plus Conduit's
//! plugins.
//!
//! * inline `$…$` and display `$$…$$` math through RaTeX (TextView parses math
//!   but ships no renderer). The daemon escapes prose `$` as `\$`, so
//!   only real math reaches these plugins;
//! * fenced code as a [`CodeBlock`]: language label, Copy, and Preview for
//!   html/mermaid/chart, highlighted by tree-sitter;
//! * `[n](conduit-cite:n)` links as inline citation pills.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

use gpui_kit::base::text::{
    InlineElement, InlineRenderContext, MarkdownNode, MarkdownParseContext, MarkdownPlugin,
    markdown_ast as mdast,
};
use gpui_kit::component::ActiveTheme as _;
use gpui_kit::component::highlighter::{LanguageRegistry, SyntaxHighlighter};
use gpui_kit::component::text::{TextView, TextViewState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, BorderStyle, Bounds, ClipboardItem, Div, Edges, ElementId, Entity, FontWeight,
    HighlightStyle, Hsla, Image, ImageFormat, ObjectFit, Pixels, RenderImage, Rgba, Role,
    SharedString, StyledText, SvgRenderer, Window, canvas, div, img, px, quad, relative,
    transparent_black,
};

use ratex_parser::macro_expander::{FnMacroHandler, MacroDefinition};

use crate::assets::{IconName, icon};
use crate::strings::ActiveStrings as _;
use crate::theme::{ActiveConduitTheme, mono_font, with_alpha};
use crate::views::code_marks::{self, CodeMarks, Place};
use crate::views::focus::{ControlExt as _, Ring};
use crate::views::kit::ClickHandler;

/// The URL scheme the daemon writes for citation markers.
pub const CITE_SCHEME: &str = "conduit-cite:";

/// A TextView over `state` with every Conduit plugin.
pub fn text_view(state: &Entity<TextViewState>) -> TextView {
    TextView::new(state)
        .plugin(InlineMath::default())
        .plugin(BlockMath::default())
        .plugin(CodeBlockPlugin::default())
        .plugin(CitationPlugin)
}

/// Opens a Preview of a code block: `(language, code, window, cx)`. A plain
/// function, because markdown plugins must be `Send + Sync`.
pub type PreviewFn = fn(&str, &str, &mut Window, &mut App);

/// Languages whose blocks get a Preview button (rendered in a sandboxed
/// webview window in v1).
pub fn previewable(lang: &str) -> bool {
    matches!(
        lang.to_ascii_lowercase().as_str(),
        "html" | "svg" | "mermaid" | "chart" | "vega-lite"
    )
}

/// What is behind an element that stands in the text for a node.
#[derive(Clone)]
pub struct Fill {
    pub color: Hsla,
    /// Takes where the element is laid out.
    pub place: Option<Place>,
}

/// The fill for a node's element, if it has one: the text view paints its own behind
/// words alone.
///
/// A node that nothing is drawn for has none: the text view draws its words then, in
/// one piece as wide as the line, and can't be told a fill for them.
pub type FillOf = Arc<dyn Fn(&MarkdownNode, &App) -> Option<Fill> + Send + Sync>;

/// `element`, as it stands in a line, on its `fill`. It takes the same room with
/// one as without.
pub fn filled(element: impl IntoElement, fill: Option<Fill>) -> AnyElement {
    let Some(color) = fill.as_ref().map(|fill| fill.color) else {
        return element.into_any_element();
    };
    let ground = div().flex().flex_none().rounded(px(3.)).bg(color);
    placed(ground.child(element), fill)
}

/// [`filled`] for an element that has the fill's colour as a ground of its own.
pub fn placed(element: impl IntoElement, fill: Option<Fill>) -> AnyElement {
    let Some(Fill { color, place }) = fill else {
        return element.into_any_element();
    };
    // Not a block, through which the margins of `element` would fall together.
    div()
        .on_children_prepainted(move |bounds, _, _| {
            if let Some(place) = &place {
                place.set(bounds.first().copied());
            }
        })
        .flex()
        .flex_none()
        .debug_selector(move || format!("fill-{:.2}", color.a))
        .child(element)
        .into_any_element()
}

/// How wide [`framed`]'s frame is.
const FRAME: Pixels = px(3.);

/// Where a `line` inside the frame around `bounds` goes; none in one too small for it.
fn inside_frame(bounds: Bounds<Pixels>, line: Pixels) -> Option<Bounds<Pixels>> {
    let room = bounds.size.width.min(bounds.size.height);
    (room >= (FRAME + line) * 2.).then(|| bounds.inset(FRAME))
}

/// `element` in `holder`, framed in its `fill`'s colour: a picture, or a card, covers
/// what is behind it. It takes the same room with a frame as without.
pub fn framed(
    holder: Div,
    element: impl IntoElement,
    fill: Option<Fill>,
    radius: Pixels,
) -> AnyElement {
    let Some(Fill { color, place }) = fill else {
        return holder.child(element).into_any_element();
    };
    let at = Place::default();
    let frame = canvas(|_, _, _| {}, {
        let at = at.clone();
        // Behind words a colour is easier to see than as a line.
        let color = color.alpha((color.a * 2.).min(1.));
        move |_, _, window, cx| {
            let Some(bounds) = at.get() else {
                return;
            };
            // Inside it a line of the page's colour, for a picture as dark, or as light,
            // as the frame. There it alone tells the current match, the stronger colour.
            let ground = cx.theme().background;
            let line = if color.a > 0.5 { px(2.) } else { px(1.) };
            let outer = (bounds, radius, FRAME, color);
            let inner = inside_frame(bounds, line)
                .map(|inner| (inner, (radius - FRAME).max(px(0.)), line, ground));
            for (bounds, radius, width, color) in [Some(outer), inner].into_iter().flatten() {
                window.paint_quad(quad(
                    bounds,
                    radius,
                    transparent_black(),
                    Edges::all(width),
                    color,
                    BorderStyle::Solid,
                ));
            }
        }
    });
    holder
        .relative()
        .on_children_prepainted(move |bounds, _, _| {
            at.set(bounds.first().copied());
            if let Some(place) = &place {
                place.set(at.get());
            }
        })
        .debug_selector(move || format!("fill-{:.2}", color.a))
        .child(element)
        .child(frame.absolute().size_full())
        .into_any_element()
}

// ── Math ─────────────────────────────────────────────────────────────────

#[derive(Clone)]
struct Math {
    latex: String,
}

type MathKey = (String, u32, u32, u32);
type MathImage = (Arc<RenderImage>, f32, f32, f32);

fn math_cache() -> &'static Mutex<HashMap<MathKey, Option<MathImage>>> {
    static CACHE: OnceLock<Mutex<HashMap<MathKey, Option<MathImage>>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

/// Blank pixels RaTeX leaves around a formula.
const MATH_PAD: f32 = 8.;

/// Renders (cached) `latex`: image, width, height and baseline from the top.
fn render_math(
    latex: &str,
    font_size: f32,
    scale: f32,
    color: Hsla,
    images: SvgRenderer,
) -> Option<MathImage> {
    let c: Rgba = color.into();
    let rgb = ((c.r * 255.) as u32) << 16 | ((c.g * 255.) as u32) << 8 | (c.b * 255.) as u32;
    let key = (
        latex.to_string(),
        (font_size * 10.) as u32,
        (scale * 10.) as u32,
        rgb,
    );
    if let Some(hit) = math_cache().lock().ok()?.get(&key) {
        return hit.clone();
    }
    let rendered = draw_math(latex, font_size, scale, c, images);
    if let Ok(mut cache) = math_cache().lock() {
        bounded_insert(&mut cache, key, rendered.clone());
    }
    rendered
}

/// `latex` in `color`, but for what names a color of its own.
fn draw_math(
    latex: &str,
    font_size: f32,
    scale: f32,
    color: Rgba,
    images: SvgRenderer,
) -> Option<MathImage> {
    let mut options = ratex_layout::LayoutOptions::default();
    (options.color.r, options.color.g, options.color.b) = (color.r, color.g, color.b);
    let math = ratex_layout::layout(&parse_math(latex)?, &options);
    let mut page = ratex_render::RenderOptions {
        font_size,
        padding: MATH_PAD,
        device_pixel_ratio: scale,
        ..Default::default()
    };
    page.background_color.a = 0.;
    let png = ratex_render::render_to_png(&ratex_layout::to_display_list(&math), &page).ok()?;
    let image = Image::from_bytes(ImageFormat::Png, png)
        .to_image_data(images)
        .ok()?;
    let size = image.size(0);
    Some((
        image,
        size.width.0 as f32 / scale,
        size.height.0 as f32 / scale,
        // The blank above, and the formula's height above its baseline.
        MATH_PAD + math.height as f32 * font_size,
    ))
}

fn parse_math(latex: &str) -> Option<Vec<ratex_parser::ParseNode>> {
    if !latex.contains(PROVIDE) {
        return ratex_parser::parse(latex).ok();
    }
    let mut parser = ratex_parser::Parser::new(without_math_delimiters(latex));
    let provide = MacroDefinition::Function(PROVIDE_COMMAND);
    parser.gullet.set_macro(PROVIDE.into(), provide);
    parser.parse().ok()
}

/// `latex` without `$` or `$$` around it, which `ratex_parser::parse` takes off
/// and the parser itself doesn't.
fn without_math_delimiters(latex: &str) -> &str {
    let latex = latex.trim();
    ["$$", "$"]
        .iter()
        .find_map(|d| latex.strip_prefix(d)?.strip_suffix(d))
        .map_or(latex, str::trim)
}

const PROVIDE: &str = r"\providecommand";

/// RaTeX's own: it defines the name, taken or not.
static DEFINE: std::sync::LazyLock<Option<FnMacroHandler>> =
    std::sync::LazyLock::new(
        || match ratex_parser::Parser::new("").gullet.get_macro(PROVIDE) {
            Some(MacroDefinition::Function(define)) => Some(*define),
            _ => None,
        },
    );

/// [`DEFINE`], but for a name that is taken, which it leaves alone, as in TeX
/// and KaTeX.
const PROVIDE_COMMAND: FnMacroHandler = |gullet| {
    // A macro's tokens are in the order of a stack, the first one last.
    let Some(name) = gullet.consume_arg(None)?.tokens.pop() else {
        return Err(ratex_parser::ParseError::msg("a name was expected"));
    };
    if !gullet.is_defined(&name.text) {
        let Some(define) = *DEFINE else {
            return Err(ratex_parser::ParseError::msg("nothing defines it"));
        };
        gullet.push_token(name);
        return define(gullet);
    }
    gullet.consume_spaces();
    while gullet.future().text == "[" {
        gullet.pop_token();
        gullet.consume_arg(Some(&["]"]))?;
        gullet.consume_spaces();
    }
    gullet.consume_arg(None)?;
    Ok(vec![])
};

/// Formulas kept rendered. A streamed formula passes through many partial
/// strings, so the cache starts over once it holds this many.
const MATH_CACHE_MAX: usize = 256;

fn bounded_insert<K: std::hash::Hash + Eq, V>(cache: &mut HashMap<K, V>, key: K, value: V) {
    if cache.len() >= MATH_CACHE_MAX {
        cache.clear();
    }
    cache.insert(key, value);
}

/// `$…$`, through RaTeX.
#[derive(Default)]
pub struct InlineMath {
    pub fill: Option<FillOf>,
}

impl MarkdownPlugin for InlineMath {
    fn name(&self) -> &str {
        "conduit-inline-math"
    }

    fn parse(&self, node: &mdast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::InlineMath(m) = node else {
            return None;
        };
        Some(
            MarkdownNode::new(
                "conduit-inline-math",
                Math {
                    latex: m.value.clone(),
                },
            )
            .text(format!("${}$", m.value))
            .accessibility_label(format!("math: {}", m.value)),
        )
    }

    fn render_inline(
        &self,
        node: &MarkdownNode,
        context: &InlineRenderContext,
        window: &mut Window,
        cx: &mut App,
    ) -> Option<InlineElement> {
        let math = node.data::<Math>()?;
        let size = f32::from(context.font_size());
        let color = cx.theme().foreground;
        let fill = self.fill.as_ref().and_then(|fill| fill(node, cx));
        let (image, w, h, baseline) = render_math(
            &math.latex,
            size,
            window.scale_factor(),
            color,
            cx.svg_renderer(),
        )?;
        let baseline = px(baseline - MATH_PAD);
        // The fill is that of a word in its line, and more where the formula is higher
        // or deeper. It reaches out of the formula's box, which keeps its room.
        let ground = fill.as_ref().map(|fill| {
            let (text, line) = (window.text_system(), context.line_height());
            let font = text.resolve_font(&context.text_style().font());
            let size = context.font_size();
            // A font tells its descent below zero, which `baseline_offset` overlooks.
            let (ascent, descent) = (text.ascent(font, size), text.descent(font, size).abs());
            let above = baseline - ((line - ascent - descent) / 2. + ascent);
            let top = above.min(px(0.));
            let bottom = (above + line).max(px(h - 2. * MATH_PAD));
            let ground = div().absolute().left_0().right_0().top(top).h(bottom - top);
            ground.rounded(px(3.)).bg(fill.color)
        });
        // Pull in the raster padding so neighbouring words keep their gap.
        let formula = img(image)
            .w(px(w))
            .h(px(h))
            .mx(px(-MATH_PAD + 1.))
            .my(px(-MATH_PAD));
        let formula = match ground {
            Some(ground) => {
                let on_ground = div().relative().flex().flex_none();
                placed(on_ground.child(ground).child(formula), fill)
            }
            None => formula.into_any_element(),
        };
        Some(InlineElement::new(formula).with_baseline(baseline))
    }
}

#[derive(Clone)]
struct DisplayMath {
    latex: String,
    /// Where it starts in the text.
    at: usize,
}

/// `$$…$$`, through RaTeX.
#[derive(Default)]
pub struct BlockMath {
    pub fill: Option<FillOf>,
}

impl MarkdownPlugin for BlockMath {
    fn is_block(&self) -> bool {
        true
    }

    fn name(&self) -> &str {
        "conduit-block-math"
    }

    fn parse(&self, node: &mdast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Math(m) = node else {
            return None;
        };
        Some(
            MarkdownNode::new(
                "conduit-block-math",
                DisplayMath {
                    latex: m.value.clone(),
                    at: node.position().map_or(0, |p| p.start.offset),
                },
            )
            .text(m.value.clone())
            .accessibility_label(format!("math: {}", m.value)),
        )
    }

    fn render(&self, node: &MarkdownNode, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let DisplayMath { latex, at: start } =
            node.data::<DisplayMath>().cloned().unwrap_or(DisplayMath {
                latex: String::new(),
                at: 0,
            });
        let color = cx.theme().foreground;
        let size = cx.conduit().metrics.body * 1.3;
        let images = cx.svg_renderer();
        let fill = self.fill.as_ref().and_then(|fill| fill(node, cx));
        let ground = fill.as_ref().map(|fill| fill.color);
        let math = render_math(&latex, size, window.scale_factor(), color, images);
        // Behind the formula as it is drawn, not the blank pixels around it: one wider than the
        // page is drawn smaller, in the middle of its box. Painted there, so that it takes the
        // same room with a fill as without.
        let at = Place::default();
        let drawn = math.as_ref().map(|(image, w, ..)| (image.size(0), px(*w)));
        let behind = drawn.zip(ground).map(|((image, width), color)| {
            let at = at.clone();
            let paint = move |_, _, window: &mut Window, _: &mut App| {
                if let Some(bounds) = at.get() {
                    let drawn = ObjectFit::Contain.get_bounds(bounds, image);
                    let formula = drawn.inset(px(MATH_PAD) * (drawn.size.width / width));
                    window.paint_quad(gpui_kit::fill(formula, color).corner_radii(px(3.)));
                }
            };
            canvas(|_, _, _| {}, paint).absolute().size_full()
        });
        let body = match math {
            Some((image, w, h, _)) => img(image).w(px(w)).h(px(h)).into_any_element(),
            None => div()
                .font_family(mono_font())
                .when_some(ground, |d, color| d.rounded(px(3.)).bg(color))
                .child(SharedString::from(latex.clone()))
                .into_any_element(),
        };
        div()
            .when_some(fill, |d, Fill { color, place }| {
                d.debug_selector(move || format!("fill-{:.2}", color.a))
                    .on_children_prepainted(move |bounds, _, _| {
                        at.set(bounds.last().copied());
                        if let Some(place) = &place {
                            place.set(at.get());
                        }
                    })
            })
            .id(ElementId::NamedInteger("math".into(), start as u64))
            .role(Role::Math)
            .aria_label(format!("math: {latex}"))
            .w_full()
            .relative()
            .flex()
            .justify_center()
            .py(px(2.))
            .children(behind)
            .child(body)
    }
}

// ── Code blocks ──────────────────────────────────────────────────────────

#[derive(Clone)]
struct CodeData {
    lang: Option<String>,
    code: String,
    at: usize,
}

/// Fenced code as a [`CodeBlock`]; previewable languages get Preview when
/// `on_preview` is set.
#[derive(Default)]
pub struct CodeBlockPlugin {
    pub on_preview: Option<PreviewFn>,
}

impl MarkdownPlugin for CodeBlockPlugin {
    fn is_block(&self) -> bool {
        true
    }

    fn name(&self) -> &str {
        "conduit-code-block"
    }

    fn parse(&self, node: &mdast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Code(c) = node else {
            return None;
        };
        Some(
            MarkdownNode::new(
                "conduit-code-block",
                CodeData {
                    lang: c.lang.clone(),
                    code: c.value.clone(),
                    // Where it starts: it stays put as code streams into it.
                    at: node.position().map_or(0, |p| p.start.offset),
                },
            )
            .text(c.value.clone()),
        )
    }

    fn render(&self, node: &MarkdownNode, _: &mut Window, _: &mut App) -> impl IntoElement {
        let data = node.data::<CodeData>().cloned().unwrap_or(CodeData {
            lang: None,
            code: String::new(),
            at: 0,
        });
        let block = CodeBlock::new(data.code.clone())
            .lang(data.lang.clone())
            .fold_key(format!("md-{}", data.at));
        match (self.on_preview, data.lang) {
            (Some(open), Some(lang)) if previewable(&lang) => {
                let code = data.code;
                block.on_preview(std::rc::Rc::new(move |_, window, cx| {
                    open(&lang, &code, window, cx)
                }))
            }
            _ => block,
        }
    }
}

type Highlights = Vec<(std::ops::Range<usize>, HighlightStyle)>;
type HighlightKey = (String, u64);

/// Highlighted code kept: a block streaming into an open fence is a new
/// text every frame, so the cache is emptied when it outgrows this.
const HIGHLIGHT_CACHE_MAX: usize = 512;

thread_local! {
    /// One highlighter per grammar, kept for the next block: making one
    /// compiles the language's tree-sitter queries (several milliseconds,
    /// every frame while code streams into an open fence), while parsing a
    /// block with it again takes microseconds. `update` without an edit
    /// parses the new text from scratch, so a reused highlighter styles
    /// exactly as a new one does. Keyed by the grammar a fence names
    /// ([`grammar`]), so it holds at most one per grammar the app has,
    /// whatever labels the messages write.
    static HIGHLIGHTERS: std::cell::RefCell<HashMap<SharedString, SyntaxHighlighter>> =
        Default::default();
}

/// The grammar a fence's label names, by its registered name (`sh` and
/// `bash` are one); none for a label no grammar parses, which is drawn
/// plain, as a highlighter made for it would draw it.
fn grammar(lang: &str) -> Option<SharedString> {
    LanguageRegistry::singleton()
        .language(lang)
        .filter(|config| config.has_grammar())
        .map(|config| config.name)
}

/// Runs `f` with the kept highlighter for `lang`'s grammar, made the first
/// time; none when `lang` names no grammar.
fn with_highlighter<R>(lang: &str, f: impl FnOnce(&mut SyntaxHighlighter) -> R) -> Option<R> {
    let name = grammar(lang)?;
    HIGHLIGHTERS.with(|h| {
        let mut h = h.borrow_mut();
        let highlighter = h
            .entry(name.clone())
            .or_insert_with(|| SyntaxHighlighter::new(&name));
        Some(f(highlighter))
    })
}

fn highlights(lang: &str, code: &str, cx: &App) -> Highlights {
    use std::hash::{Hash, Hasher};
    thread_local! {
        static CACHE: std::cell::RefCell<HashMap<HighlightKey, Highlights>> = Default::default();
    }
    let theme = cx.theme().highlight_theme.clone();
    let look = cx.conduit();
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    code.hash(&mut hasher);
    // The colours follow the panel's, on the page and in a bubble.
    for fill in [look.code_fill(false), look.code_fill(true)] {
        [fill.h, fill.s, fill.l].map(f32::to_bits).hash(&mut hasher);
    }
    let key = (lang.to_string(), hasher.finish());
    if let Some(hit) = CACHE.with(|c| c.borrow().get(&key).cloned()) {
        return hit;
    }
    let rope = gpui_kit::component::Rope::from_str(code);
    let mut styles = with_highlighter(lang, |highlighter| {
        highlighter.update(None, &rope, None);
        highlighter.styles(&(0..code.len()), theme.as_ref())
    })
    .unwrap_or_default();
    // A handful of colours, over and over.
    let mut known: Vec<(Hsla, Hsla)> = vec![];
    for color in styles.iter_mut().filter_map(|(_, s)| s.color.as_mut()) {
        let from = *color;
        *color = match known.iter().find(|(known, _)| *known == from) {
            Some((_, reads)) => *reads,
            None => {
                known.push((from, look.code_color(from)));
                known[known.len() - 1].1
            }
        };
    }
    CACHE.with(|c| {
        let mut c = c.borrow_mut();
        if c.len() >= HIGHLIGHT_CACHE_MAX {
            c.clear();
        }
        c.insert(key, styles.clone())
    });
    styles
}

/// A warmed tree-sitter highlighter constructed off the UI thread and ready to
/// install into the main thread's [`HIGHLIGHTERS`] cache.
pub struct PreloadedGrammar {
    name: SharedString,
    highlighter: SyntaxHighlighter,
}

/// Compiles and warms `lang`'s tree-sitter highlighter on the calling thread so
/// callers can move the 35–60 ms setup onto a background worker and then pass
/// the result to [`install_preloaded_grammar`] on the UI thread.
pub fn prepare_grammar(lang: &str) -> Option<PreloadedGrammar> {
    let name = grammar(lang)?;
    let mut highlighter = SyntaxHighlighter::new(&name);
    highlighter.update(None, &gpui_kit::component::Rope::from_str("x"), None);
    Some(PreloadedGrammar { name, highlighter })
}

/// Installs a [`PreloadedGrammar`] into this thread's [`HIGHLIGHTERS`] cache
/// unless an entry for that grammar is already present.
pub fn install_preloaded_grammar(preloaded: PreloadedGrammar) {
    HIGHLIGHTERS.with(|h| {
        h.borrow_mut()
            .entry(preloaded.name)
            .or_insert(preloaded.highlighter);
    });
}

/// Warms tree-sitter for `langs`, so the first code block of each doesn't
/// hitch the main thread (35–60 ms each). The highlighters are kept for the
/// blocks to come.
pub fn preload_grammars(langs: &[&str]) {
    for lang in langs {
        if let Some(preloaded) = prepare_grammar(lang) {
            install_preloaded_grammar(preloaded);
        }
    }
}

/// A fence's language as people write it ("Python", "HTML", "C++"),
/// as the phone heads a code block; an unknown one with a capital.
pub fn language_name(lang: &str) -> String {
    let known = match lang.to_ascii_lowercase().as_str() {
        "py" | "python" => "Python",
        "html" | "htm" => "HTML",
        "css" => "CSS",
        "js" | "javascript" => "JavaScript",
        "jsx" => "JSX",
        "ts" | "typescript" => "TypeScript",
        "tsx" => "TSX",
        "json" => "JSON",
        "yaml" | "yml" => "YAML",
        "toml" => "TOML",
        "xml" => "XML",
        "sql" => "SQL",
        "sh" | "bash" => "Bash",
        "zsh" => "Zsh",
        "shell" | "console" => "Shell",
        "rs" | "rust" => "Rust",
        "go" | "golang" => "Go",
        "c" => "C",
        "cpp" | "c++" | "cc" => "C++",
        "cs" | "csharp" | "c#" => "C#",
        "java" => "Java",
        "kt" | "kotlin" => "Kotlin",
        "swift" => "Swift",
        "dart" => "Dart",
        "rb" | "ruby" => "Ruby",
        "php" => "PHP",
        "md" | "markdown" => "Markdown",
        "mermaid" => "Mermaid",
        "latex" | "tex" => "LaTeX",
        "text" | "txt" | "plaintext" => "Text",
        _ => "",
    };
    if !known.is_empty() {
        return known.to_string();
    }
    let mut chars = lang.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

/// Whether a code block shows Preview: a previewable language, and
/// something to open it.
fn shows_preview(lang: Option<&str>, has_handler: bool) -> bool {
    has_handler && lang.is_some_and(previewable)
}

/// A code block's Run, in its header: its label, and what a press does
/// (none while it runs: shown, not pressable).
pub struct RunButton {
    pub label: SharedString,
    pub on_click: Option<ClickHandler>,
}

/// A fenced code block: header with the language and Copy (plus Preview for
/// previewable languages, when it has a handler), then the highlighted code.
#[derive(IntoElement)]
pub struct CodeBlock {
    code: SharedString,
    lang: Option<String>,
    on_preview: Option<ClickHandler>,
    run: Option<RunButton>,
    /// Drawn under the code, inside the block (a run's output).
    footer: Option<AnyElement>,
    /// Starts folded to its header (Always Collapse Code Blocks).
    collapsed: bool,
    /// Stands in the user's bubble.
    in_bubble: bool,
    /// What the reader's fold choice is kept under: the block in its
    /// message, which stays the same as streamed code grows.
    fold_key: Option<SharedString>,
    marks: CodeMarks,
}

impl CodeBlock {
    pub fn new(code: impl Into<SharedString>) -> Self {
        Self {
            code: code.into(),
            lang: None,
            on_preview: None,
            run: None,
            footer: None,
            collapsed: false,
            in_bubble: false,
            fold_key: None,
            marks: CodeMarks::default(),
        }
    }
    /// Run in the header (a Python block whose chat's server runs code).
    pub fn run(mut self, run: RunButton) -> Self {
        self.run = Some(run);
        self
    }
    /// Something drawn under the code, inside the block.
    pub fn footer(mut self, footer: impl IntoElement) -> Self {
        self.footer = Some(footer.into_any_element());
        self
    }
    /// Keeps the fold choice under `key` (the block in its message) rather
    /// than under the code, which a streamed block grows.
    pub fn fold_key(mut self, key: impl Into<SharedString>) -> Self {
        self.fold_key = Some(key.into());
        self
    }
    /// Folded to its header until opened (its own chevron opens and folds
    /// it); otherwise open until folded.
    pub fn collapsed(mut self, collapsed: bool) -> Self {
        self.collapsed = collapsed;
        self
    }
    pub fn marks(mut self, marks: CodeMarks) -> Self {
        self.marks = marks;
        self
    }
    pub fn in_bubble(mut self, in_bubble: bool) -> Self {
        self.in_bubble = in_bubble;
        self
    }
    pub fn lang(mut self, lang: Option<String>) -> Self {
        self.lang = lang.filter(|l| !l.is_empty());
        self
    }
    pub fn on_preview(mut self, handler: ClickHandler) -> Self {
        self.on_preview = Some(handler);
        self
    }
}

impl RenderOnce for CodeBlock {
    fn render(self, window: &mut Window, cx: &mut App) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let lang = self.lang.clone().unwrap_or_else(|| "text".into());
        let code = self.code.clone();
        let header_fg = r.text_subtle;
        let preview = shows_preview(self.lang.as_deref(), self.on_preview.is_some());
        // Keyed by the block's place in its message where it has one, so a
        // block that grows as it streams keeps its sideways scroll and its
        // fold; by its language and length only where it has none.
        let id = match &self.fold_key {
            Some(key) => format!("code-{key}"),
            None => format!("code-{}-{}", lang, self.code.len()),
        };
        let hover = r.hover;
        let pressed = crate::views::focus::pressed_fill(r.hover, &t);
        // SPEC's Code Card head: an action is its label alone (11/500 in the
        // secondary tone); Copy is a 24 icon button with a 14 glyph, named
        // in its tooltip.
        let header_button = move |id: String, label: SharedString, ic: IconName, shown: bool| {
            div()
                .id(ElementId::Name(id.into()))
                .role(Role::Button)
                .aria_label(label.clone())
                .h(px(CODE_HEAD_BUTTON))
                .when(shown, |d| d.px(px(6.)))
                .when(!shown, |d| d.w(px(CODE_HEAD_BUTTON)).justify_center())
                .flex()
                .items_center()
                .rounded(px(5.))
                .cursor_pointer()
                .hover(move |s| s.bg(hover))
                .active(move |s| s.bg(pressed))
                .text_size(px(CODE_HEAD_TEXT))
                .font_weight(FontWeight::MEDIUM)
                .text_color(header_fg)
                // An icon alone names itself in a tooltip.
                .when(!shown, |d| {
                    d.child(icon(ic, 14., header_fg)).tip(label.clone(), None)
                })
                .when(shown, |d| d.child(label))
        };
        let on_preview = self.on_preview.clone();
        let strings = cx.strings().clone();
        // What the reader chose for this block, if anything: it stays
        // across redraws, and the default follows the setting until then.
        let fold_id = match &self.fold_key {
            Some(key) => format!("code-fold-{key}"),
            None => format!("{id}-open"),
        };
        let chosen =
            window.use_keyed_state(ElementId::Name(fold_id.into()), cx, |_, _| None::<bool>);
        let mut open = chosen.read(cx).unwrap_or(!self.collapsed);
        if !open && self.marks.show.is_some() {
            // As its chevron opens it: to stay.
            chosen.update(cx, |chosen, _| *chosen = Some(true));
            open = true;
        }
        // A folded block shows no code: nothing to highlight.
        let styles = if open {
            self.lang
                .as_deref()
                .map(|l| highlights(l, &self.code, cx))
                .unwrap_or_default()
        } else {
            Default::default()
        };
        let fold = {
            let label = if open {
                strings.collapse.clone()
            } else {
                strings.expand.clone()
            };
            let fold_id = ElementId::Name(format!("{id}-fold").into());
            // Not in the drawn card at rest (`v3-chat-light` has Copy
            // alone): shown while the pointer is on the block, while Tab
            // has it, and on a folded block, which it opens.
            let reached =
                crate::views::focus::control_focus_handle(&fold_id, window, cx).is_focused(window);
            let at_rest = open && !reached;
            div()
                .id(fold_id)
                .role(Role::Button)
                .aria_label(label.clone())
                .aria_expanded(open)
                .when(at_rest, |d| {
                    d.opacity(0.).group_hover(CODE_GROUP, |s| s.opacity(1.))
                })
                .size(px(CODE_HEAD_BUTTON))
                .flex()
                .items_center()
                .justify_center()
                .rounded(px(5.))
                .cursor_pointer()
                .hover(move |s| s.bg(hover))
                .active(move |s| s.bg(pressed))
                .tip(label, None)
                .child(icon(
                    if open {
                        IconName::ChevronDown
                    } else {
                        IconName::ChevronRight
                    },
                    14.,
                    header_fg,
                ))
                .on_click(move |_, _, cx| {
                    chosen.update(cx, |c, cx| {
                        *c = Some(!open);
                        cx.notify();
                    });
                })
                .keyboard_control(Ring::Outset(5.), window, cx)
        };
        div()
            .id(ElementId::Name(id.clone().into()))
            .role(Role::Group)
            .aria_label(crate::strings::fill(
                &strings.code_block,
                &[("name", &language_name(&lang))],
            ))
            .group(CODE_GROUP)
            .debug_selector(|| "code-card".into())
            .w_full()
            .my(px(4.))
            .flex()
            .flex_col()
            // SPEC's Code Card: the code-card fill, radius 10, no border.
            .rounded(px(t.radii().code))
            .bg(t.code_fill(self.in_bubble))
            .overflow_hidden()
            .child(
                div()
                    .pt(px(6.))
                    .pr(px(6.))
                    .pl(px(12.))
                    .when(!open, |d| d.pb(px(6.)))
                    .flex()
                    .items_center()
                    .gap(px(2.))
                    // The language as the fence wrote it, as the phone heads
                    // a block (VoiceOver hears its name on the group).
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(px(CODE_HEAD_TEXT))
                            .text_color(r.text_faint)
                            .child(SharedString::from(lang.clone())),
                    )
                    .when_some(self.run, |d, run| {
                        let button =
                            header_button(format!("{id}-run"), run.label, IconName::Play, true);
                        d.child(match run.on_click {
                            Some(h) => button
                                .on_click(move |ev, w, cx| h(ev, w, cx))
                                .keyboard_control(Ring::Outset(5.), window, cx)
                                .into_any_element(),
                            // Running: says so, and takes no press.
                            None => button.cursor_default().opacity(0.6).into_any_element(),
                        })
                    })
                    .when(preview, |d| {
                        d.child(
                            header_button(
                                format!("{id}-preview"),
                                strings.preview.clone(),
                                IconName::Eye,
                                true,
                            )
                            .on_click(move |ev, w, cx| {
                                if let Some(h) = &on_preview {
                                    h(ev, w, cx)
                                }
                            })
                            .keyboard_control(
                                Ring::Outset(5.),
                                window,
                                cx,
                            ),
                        )
                    })
                    .child(fold)
                    .child(
                        header_button(
                            format!("{id}-copy"),
                            strings.copy.clone(),
                            IconName::Copy,
                            false,
                        )
                        .on_click(move |_, _, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(code.to_string()));
                            // Heard as the phone says it; nothing changes on
                            // screen to look at.
                            let said = cx.strings().code_copied.clone();
                            crate::announce::announce(said, crate::announce::Priority::Medium, cx);
                        })
                        .keyboard_control(Ring::Outset(5.), window, cx),
                    ),
            )
            .when(open, |d| {
                // Long lines scroll sideways inside the card (SPEC), never
                // wrap; a vertical wheel goes on to the transcript. Wider
                // than the card, the body is a scroll view the keyboard
                // reaches after the head's buttons: ← → a step, Home and End
                // to the ends.
                let scroll = window
                    .use_keyed_state(
                        ElementId::Name(format!("{id}-scroll").into()),
                        cx,
                        |_, _| gpui_kit::ScrollHandle::new(),
                    )
                    .read(cx)
                    .clone();
                let wide = scroll.max_offset().x > px(0.5);
                let keys = scroll.clone();
                let text = code_text(
                    &self.code,
                    &code_marks::marked(styles, &self.marks.fills, r.text),
                );
                let (layout, show, view) = (text.layout().clone(), self.marks.show, scroll.clone());
                let name =
                    crate::strings::fill(&strings.code_block, &[("name", &language_name(&lang))]);
                d.child(
                    div()
                        .id(ElementId::Name(format!("{id}-body").into()))
                        .debug_selector(|| "code-card-body".into())
                        .track_scroll(&scroll)
                        .overflow_x_scroll()
                        .restrict_scroll_to_axis()
                        .when(wide, |d| {
                            d.role(Role::ScrollView)
                                .aria_label(SharedString::from(name))
                                .on_key_down(move |e: &gpui_kit::KeyDownEvent, window, cx| {
                                    if e.keystroke.modifiers.modified() {
                                        return;
                                    }
                                    let max = f32::from(keys.max_offset().x);
                                    let at = f32::from(keys.offset().x);
                                    if let Some(next) = code_scroll_step(&e.keystroke.key, at, max)
                                    {
                                        keys.set_offset(gpui_kit::point(px(next), px(0.)));
                                        window.refresh();
                                        cx.stop_propagation();
                                    }
                                })
                                .keyboard_control(
                                    Ring::Inset(f32::from(t.card_radius())),
                                    window,
                                    cx,
                                )
                        })
                        .pt(px(2.))
                        .px(px(CODE_PAD))
                        .pb(px(CODE_PAD))
                        .font_family(mono_font())
                        .text_size(px(t.metrics.code))
                        .line_height(relative(CODE_LEADING))
                        .text_color(r.text)
                        .whitespace_nowrap()
                        // A row, so the text takes its own width: the
                        // longest line sets how far the card scrolls.
                        .flex()
                        .child(
                            div()
                                .on_children_prepainted(move |_, window, _| {
                                    if let Some((range, place)) = &show {
                                        place.set(code_marks::show(
                                            range, &layout, &view, CODE_PAD, window,
                                        ));
                                    }
                                })
                                .debug_selector(|| "code-card-text".into())
                                .flex_none()
                                .child(text),
                        ),
                )
            })
            // Folded, the block is its header alone, its output too (as
            // Open WebUI's hides it).
            .when_some(self.footer.filter(|_| open), |d, footer| {
                d.child(
                    div()
                        .border_t_1()
                        .border_color(with_alpha(r.border, 0.8))
                        .child(footer),
                )
            })
    }
}

/// The code as one text whose lines never wrap (the card scrolls them):
/// an empty last line still takes a line's height.
pub fn code_text(code: &str, styles: &[(std::ops::Range<usize>, HighlightStyle)]) -> StyledText {
    let mut content = code.to_string();
    if content.is_empty() || content.ends_with('\n') {
        content.push(' ');
    }
    let highlights: Highlights = styles
        .iter()
        .filter(|(r, _)| r.start < r.end && r.end <= code.len())
        .cloned()
        .collect();
    StyledText::new(SharedString::from(content)).with_highlights(highlights)
}

/// How far ← and → move a wide code block sideways.
pub const CODE_SCROLL_STEP: f32 = 40.;

/// Where a key moves a code block's sideways scroll from `at` (0 at the
/// start, down to −`max` at the end), or `None` for a key it leaves alone.
pub fn code_scroll_step(key: &str, at: f32, max: f32) -> Option<f32> {
    match key {
        "left" => Some((at + CODE_SCROLL_STEP).min(0.)),
        "right" => Some((at - CODE_SCROLL_STEP).max(-max)),
        "home" => Some(0.),
        "end" => Some(-max),
        _ => None,
    }
}

/// The code card's group (its fold button shows on hover).
const CODE_GROUP: &str = "conduit-code-card";
/// The card head's buttons and its text (SPEC: Copy 24; language and
/// action labels 11).
const CODE_HEAD_BUTTON: f32 = 24.;
const CODE_HEAD_TEXT: f32 = 11.;
/// The room around the code.
const CODE_PAD: f32 = 12.;
/// Code's line height (SPEC: 1.45).
const CODE_LEADING: f32 = 1.45;

/// A line this long may wrap in the column; shorter ones never do.
const WRAP_RISK: usize = 60;

/// How a code block's text is laid out (byte ranges into the code).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CodeSegment {
    /// Consecutive short lines, drawn as one text.
    Lines(std::ops::Range<usize>),
    /// A line long enough to wrap: its leading indentation, then the rest.
    Long {
        indent: std::ops::Range<usize>,
        rest: std::ops::Range<usize>,
    },
}

/// Splits `code` into [`CodeSegment`]s.
pub fn code_segments(code: &str) -> Vec<CodeSegment> {
    let mut out = vec![];
    let mut run: Option<std::ops::Range<usize>> = None;
    let mut start = 0;
    for line in code.split_inclusive('\n') {
        let body = line.trim_end_matches(['\n', '\r']);
        let body_end = start + body.len();
        if body.chars().count() < WRAP_RISK {
            run = Some(match run {
                Some(r) => r.start..body_end,
                None => start..body_end,
            });
        } else {
            out.extend(run.take().map(CodeSegment::Lines));
            let indent = body.len() - body.trim_start_matches([' ', '\t']).len();
            out.push(CodeSegment::Long {
                indent: start..start + indent,
                rest: start + indent..body_end,
            });
        }
        start += line.len();
    }
    out.extend(run.map(CodeSegment::Lines));
    out
}

/// The code as text elements: runs of short lines as one text (cheap), and
/// each line long enough to wrap as a row of its own whose leading
/// indentation is a fixed spacer, so its wrapped part hangs at the line's
/// indent instead of starting back at the left edge.
pub fn code_lines(
    code: &str,
    styles: &[(std::ops::Range<usize>, HighlightStyle)],
) -> Vec<gpui_kit::AnyElement> {
    let text = |r: std::ops::Range<usize>| {
        let highlights: Highlights = styles
            .iter()
            .filter(|(h, _)| h.start < r.end && h.end > r.start)
            .map(|(h, style)| {
                (
                    h.start.max(r.start) - r.start..h.end.min(r.end) - r.start,
                    *style,
                )
            })
            .collect();
        // An empty line (alone, or ending a run) still takes a line's
        // height.
        let mut content = code[r].to_string();
        if content.is_empty() || content.ends_with('\n') {
            content.push(' ');
        }
        StyledText::new(SharedString::from(content)).with_highlights(highlights)
    };
    code_segments(code)
        .into_iter()
        .map(|segment| match segment {
            CodeSegment::Lines(r) => div().child(text(r)).into_any_element(),
            CodeSegment::Long { indent, rest } => div()
                .flex()
                .when(!indent.is_empty(), |d| {
                    d.child(div().flex_none().child(text(indent)))
                })
                .child(div().flex_1().min_w_0().child(text(rest)))
                .into_any_element(),
        })
        .collect()
}

// ── Citations ────────────────────────────────────────────────────────────

#[derive(Clone)]
struct Cite {
    n: String,
}

struct CitationPlugin;

impl MarkdownPlugin for CitationPlugin {
    fn name(&self) -> &str {
        "conduit-citation"
    }

    fn parse(&self, node: &mdast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Link(link) = node else {
            return None;
        };
        let n = link.url.strip_prefix(CITE_SCHEME)?.to_string();
        Some(
            MarkdownNode::new("conduit-citation", Cite { n: n.clone() })
                .text(format!("[{n}]"))
                .accessibility_label(format!("source {n}")),
        )
    }

    fn render_inline(
        &self,
        node: &MarkdownNode,
        context: &InlineRenderContext,
        _: &mut Window,
        cx: &mut App,
    ) -> Option<InlineElement> {
        let cite = node.data::<Cite>()?;
        let t = cx.conduit();
        let r = t.roles;
        let size = (f32::from(context.font_size()) * 0.72).round();
        let h = size + 6.;
        let pill = div()
            .h(px(h))
            .min_w(px(h))
            .px(px(4.))
            .mx(px(1.))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(h / 2.))
            .bg(with_alpha(r.text, if t.dark { 0.14 } else { 0.08 }))
            .text_size(px(size))
            .font_weight(FontWeight::MEDIUM)
            .text_color(r.text_subtle)
            .child(SharedString::from(cite.n.clone()));
        // Sit the pill on the text baseline, a little raised.
        Some(InlineElement::new(pill).with_baseline(px(h - 3.)))
    }
}

#[cfg(test)]
mod code_tests {
    use super::{CodeSegment, SyntaxHighlighter, code_segments, with_highlighter};
    use gpui_kit::component::Rope;
    use gpui_kit::component::highlighter::HighlightTheme;

    #[test]
    fn a_kept_highlighter_styles_each_block_as_a_new_one_does() {
        let theme = HighlightTheme::default_light();
        // A block streaming in, then others (shorter, unrelated, broken).
        let full = "fn orbit(period: f64) -> f64 {\n    // degrees a day\n    360.0 / period\n}\n";
        let mut texts: Vec<String> = (1..=full.len())
            .step_by(7)
            .map(|n| full[..n].to_string())
            .collect();
        texts.extend([
            "let x = \"tide\";".into(),
            "}{ unbalanced (".into(),
            full.into(),
            String::new(),
        ]);
        for lang in ["rust", "python"] {
            for code in &texts {
                let rope = Rope::from_str(code);
                let kept = with_highlighter(lang, |h| {
                    h.update(None, &rope, None);
                    h.styles(&(0..code.len()), theme.as_ref())
                })
                .expect("a grammar");
                let mut fresh = SyntaxHighlighter::new(lang);
                fresh.update(None, &rope, None);
                assert_eq!(
                    kept,
                    fresh.styles(&(0..code.len()), theme.as_ref()),
                    "{lang}: {code:?}"
                );
            }
        }
    }

    #[test]
    fn labels_from_messages_never_add_highlighters() {
        let kept = || super::HIGHLIGHTERS.with(|h| h.borrow().len());
        let _ = with_highlighter("bash", |_| ());
        let at_first = kept();
        assert!(at_first >= 1, "bash has a grammar here");
        // Another spelling of a grammar shares its highlighter.
        let _ = with_highlighter("sh", |_| ());
        assert_eq!(kept(), at_first);
        // Labels that name no grammar keep nothing, however many.
        for n in 0..200 {
            let _ = with_highlighter(&format!("not-a-language-{n}"), |_| ());
        }
        assert_eq!(kept(), at_first);
    }

    #[test]
    fn long_code_lines_get_their_own_row_with_the_indent_apart() {
        let long = format!("    return {}", "x".repeat(70));
        let code = format!("def f():\n\n{long}\nend");
        let segments = code_segments(&code);
        assert_eq!(segments.len(), 3, "{segments:?}");
        assert_eq!(segments[0], CodeSegment::Lines(0..9));
        let at = 10;
        assert_eq!(
            segments[1],
            CodeSegment::Long {
                indent: at..at + 4,
                rest: at + 4..at + long.len()
            }
        );
        assert_eq!(&code[at + 4..at + 10], "return");
        let tail = at + long.len() + 1;
        assert_eq!(segments[2], CodeSegment::Lines(tail..tail + 3));
        assert_eq!(code_segments("a\nb"), vec![CodeSegment::Lines(0..3)]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_shows_only_with_something_to_open() {
        assert!(!shows_preview(Some("html"), false));
        assert!(shows_preview(Some("html"), true));
        assert!(!shows_preview(Some("rust"), true));
        assert!(!shows_preview(None, true));
    }

    /// The formula's pixels that show, as straight RGBA.
    fn pixels(latex: &str, color: Hsla) -> Vec<[u8; 4]> {
        let images = SvgRenderer::new(Arc::new(()));
        let (image, ..) = render_math(latex, 40., 1., color, images).expect(latex);
        let bgra = image.as_bytes(0).expect(latex).as_chunks::<4>().0;
        bgra.iter()
            .filter(|p| p[3] > 200)
            .map(|p| [p[2], p[1], p[0], p[3]])
            .collect()
    }

    #[test]
    fn a_formula_keeps_the_colors_it_names() {
        let ink = gpui_kit::gpui::white();
        let near = |p: &[u8; 4], rgb: [u8; 3]| (0..3).all(|i| p[i].abs_diff(rgb[i]) < 24);
        let shows = |latex: &str, rgb: [u8; 3]| pixels(latex, ink).iter().any(|p| near(p, rgb));
        let mut plain = vec![r"\frac{a}{\sqrt{b}}", r"\left(\sum_a^b x\right)"];
        // Drawn in a font of the system, which a Linux machine may lack.
        if cfg!(target_os = "macos") {
            plain.push(r"\text{中}");
        }
        for latex in plain {
            let drawn = pixels(latex, ink);
            assert!(!drawn.is_empty(), "{latex}");
            assert!(drawn.iter().all(|p| near(p, [255; 3])), "{latex}");
        }
        assert!(shows(r"\color{red}{\text{DANGER}}", [255, 0, 0]));
        assert!(shows(r"\textcolor{orange}{x}", [255, 165, 0]));
        assert!(shows(r"\textcolor{#1fab54}{x}", [31, 171, 84]));
        assert!(shows(r"\textcolor{red}{x}y", [255; 3]));
        assert!(shows(r"\colorbox{yellow}{x}", [255, 255, 0]));
        // As written, on a dark page too.
        assert!(shows(r"\color{black}{x}", [0; 3]));
    }

    /// The phones' engine draws the same cases.
    #[test]
    fn providecommand_leaves_a_name_that_is_taken() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../packages/conduit_core/test/fixtures/transcript/provide_command.json"
        );
        let file: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let ink = gpui_kit::gpui::white();
        for case in file["cases"].as_array().unwrap() {
            let at = |key: &str| case[key].as_str().unwrap();
            // RaTeX knows no argument with a value of its own, with \newcommand
            // neither: it draws the brackets.
            if at("name") == "a free name with an argument of its own" {
                continue;
            }
            assert_eq!(
                pixels(at("formula"), ink),
                pixels(at("same"), ink),
                "{}",
                at("name")
            );
        }
        // What only this engine's own handling can get wrong: `\newcommand` made
        // another name for it, and a formula in its delimiters.
        for (formula, same) in [
            (
                r"\let\newcommand\providecommand\providecommand{\foo}{r}\foo",
                "r",
            ),
            (r"$\providecommand{\R}{r}\R$", r"\R"),
            (r"$$ \providecommand{\R}{r}\R $$", r"\R"),
        ] {
            assert_eq!(pixels(formula, ink), pixels(same, ink), "{formula}");
        }
        // Cut off while it is still being written.
        for latex in [
            PROVIDE,
            r"\providecommand{\R}[",
            r"\providecommand{\R}[1",
            r"\providecommand{\R}{",
            r"\frac{\providecommand{\R}[}{2}",
        ] {
            assert!(parse_math(latex).is_none(), "{latex}");
        }
    }

    #[test]
    fn a_formula_that_names_an_address_or_never_ends_is_not_drawn() {
        for latex in [
            r"\includegraphics{https://a.test/a.png}",
            r"\style{background:url(https://a.test)}{x}",
            r"\color{url(https://a.test)}{x}",
            r"\unknown{x}",
            r"\newcommand{\a}{\a\a}\a",
            r"\def\b#1{\b{#1#1}}\b{x}",
            r"\newenvironment{e}{\begin{e}}{\end{e}}\begin{e}x\end{e}",
        ] {
            let images = SvgRenderer::new(Arc::new(()));
            let drawn = render_math(latex, 40., 1., gpui_kit::gpui::white(), images);
            assert!(drawn.is_none(), "{latex}");
        }
    }

    #[test]
    fn the_math_cache_stays_bounded() {
        let mut cache = HashMap::new();
        for n in 0..MATH_CACHE_MAX * 3 {
            bounded_insert(&mut cache, n, ());
            assert!(cache.len() <= MATH_CACHE_MAX);
        }
        assert!(cache.contains_key(&(MATH_CACHE_MAX * 3 - 1)));
    }

    #[test]
    fn the_line_inside_a_frame_is_left_out_where_it_has_no_room() {
        use gpui_kit::{point, size};
        for (width, height, line, inner) in [
            (40., 20., 2., Some((34., 14.))),
            (10., 10., 2., Some((4., 4.))),
            (9., 40., 2., None),
            (40., 9., 2., None),
            (9., 9., 1., Some((3., 3.))),
            (4., 4., 1., None),
        ] {
            let bounds = Bounds::new(point(px(5.), px(7.)), size(px(width), px(height)));
            let inner = inner.map(|(width, height)| {
                Bounds::new(point(px(8.), px(10.)), size(px(width), px(height)))
            });
            assert_eq!(inside_frame(bounds, px(line)), inner, "{width} x {height}");
        }
    }
}

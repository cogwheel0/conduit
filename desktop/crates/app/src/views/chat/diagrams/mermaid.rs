//! Mermaid diagrams, laid out by the core (`diagrams.render`) with the engine
//! and in the colours the phones draw with, and shown here from its scene.
//!
//! A scene becomes SVG markup once ([`Laid`]). The transcript paints it to a
//! picture ([`drawn`]), and Preview and the side pane put the same markup in
//! their page ([`document`]). The markup is the app's own: of the diagram's
//! source it holds only words, escaped, so what [`crate::stores::media`] says
//! of SVGs from outside does not apply.

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::fmt::Write as _;
use std::rc::Rc;
use std::time::{Duration, Instant};

use conduit_components::ActiveConduitTheme as _;
use conduit_daemon::protocol::codes;
use conduit_protocol::{
    DiagramOpDto, DiagramOpKind, DiagramQuery, DiagramSceneDto, DiagramTextAlign, methods,
};
use gpui_kit::{App, AppContext as _, DevicePixels, Size, SvgSize, Window, size};

use super::{CACHE, DiagramKind, Drawn, Key, hash_of};
use crate::l10n::ActiveL10n as _;
use crate::stores::rpc::Rpc;
use crate::views::chat::preview::{self, PreviewKind, PreviewTheme};

/// A diagram as SVG markup.
pub struct Laid {
    /// What stands inside the `<svg>` element.
    body: String,
    /// What it is drawn on, as an attribute's colour: one it brings itself.
    ground: Option<String>,
    width: f32,
    height: f32,
}

/// How a diagram stands with the core.
#[derive(Clone)]
enum Scene {
    Asked,
    Laid(Rc<Laid>),
    /// The core will not draw it: not Mermaid it can read, too large, too slow.
    Refused,
    /// It could not be asked: its code shows until there is an answer, also
    /// while it is asked again, which is once it is `due` and on screen.
    Unanswered {
        due: bool,
    },
}

/// How many scenes are kept: a picture drawn from one stays longer, in the
/// pictures' own cache.
const KEPT: usize = 64;
/// How many refusals are kept, apart from the scenes, so their turnover never
/// asks for one again while it is on screen.
const KEPT_REFUSALS: usize = 512;
/// How long a diagram that could not be asked for waits to be asked again.
const ASK_AGAIN: Duration = Duration::from_secs(5);

/// A diagram's source, by its hash, and whether it is drawn for the dark.
type SceneKey = (u64, bool);

#[derive(Default)]
struct Scenes {
    all: HashMap<SceneKey, Scene>,
    laid: VecDeque<SceneKey>,
    refused: VecDeque<SceneKey>,
}

impl Scenes {
    fn put(&mut self, key: SceneKey, scene: Scene) {
        let (order, cap) = match scene {
            Scene::Laid(_) => (&mut self.laid, KEPT),
            Scene::Refused => (&mut self.refused, KEPT_REFUSALS),
            Scene::Asked | Scene::Unanswered { .. } => {
                self.all.insert(key, scene);
                return;
            }
        };
        order.push_back(key);
        while order.len() > cap {
            if let Some(old) = order.pop_front() {
                self.all.remove(&old);
            }
        }
        self.all.insert(key, scene);
    }
}

thread_local! {
    static SCENES: RefCell<Scenes> = RefCell::new(Scenes::default());
}

/// Whom a window without the app's state asks (the benchmark's).
pub struct DiagramDaemon(pub Rpc);

impl gpui_kit::Global for DiagramDaemon {}

/// `code`'s scene, asked of the core the first time and where it is due again.
fn scene(code: &str, dark: bool, cx: &mut App) -> Scene {
    let key = (hash_of(code), dark);
    let known = SCENES.with(|s| s.borrow().all.get(&key).cloned());
    if let Some(known) = known.filter(|s| !matches!(s, Scene::Unanswered { due: true })) {
        return known;
    }
    let app = cx
        .try_global::<crate::AppState>()
        .map(|s| s.stores.connection.read(cx).rpc());
    let Some(rpc) = app.or_else(|| cx.try_global::<DiagramDaemon>().map(|d| d.0.clone())) else {
        return Scene::Unanswered { due: true };
    };
    ask(key, code, rpc, cx)
}

/// Asks the core for `code`, and says what it shows meanwhile.
fn ask(key: SceneKey, code: &str, rpc: Rpc, cx: &mut App) -> Scene {
    let answer = rpc.call::<methods::DiagramsRender>(&DiagramQuery {
        code: code.to_string(),
        dark: key.1,
    });
    let meanwhile = SCENES.with(|s| {
        let mut s = s.borrow_mut();
        let scene = match s.all.get(&key) {
            Some(Scene::Unanswered { .. }) => Scene::Unanswered { due: false },
            _ => Scene::Asked,
        };
        s.put(key, scene.clone());
        scene
    });
    cx.spawn(async move |cx| {
        let scene = match answer.await {
            Ok(scene) => match Laid::from_scene(&scene, key.1) {
                Some(laid) => Scene::Laid(Rc::new(laid)),
                None => Scene::Refused,
            },
            Err(e) if [codes::INVALID_PARAMS, codes::TIMEOUT].contains(&e.code.as_str()) => {
                Scene::Refused
            }
            Err(e) => {
                log::warn!("diagram: not laid out: {}", e.code);
                Scene::Unanswered { due: false }
            }
        };
        let again = matches!(scene, Scene::Unanswered { .. });
        cx.update(|cx| {
            SCENES.with(|s| s.borrow_mut().put(key, scene));
            cx.refresh_windows();
        });
        if again {
            cx.background_executor().timer(ASK_AGAIN).await;
            cx.update(|cx| {
                SCENES.with(|s| s.borrow_mut().put(key, Scene::Unanswered { due: true }));
                cx.refresh_windows();
            });
        }
    })
    .detach();
    meanwhile
}

/// `code`'s picture for this window: laid out by the core and painted the
/// first time.
pub(super) fn drawn(code: &str, window: &mut Window, cx: &mut App) -> Drawn {
    let dark = cx.conduit().dark;
    let scale = window.scale_factor().max(1.);
    let key = Key {
        kind: DiagramKind::Mermaid,
        code: hash_of(code),
        theme: u64::from(dark),
        scale: (scale * 100.) as u32,
    };
    if let Some(hit) = CACHE.with(|c| c.borrow_mut().touch(&key, Instant::now())) {
        return hit;
    }
    let laid = match scene(code, dark, cx) {
        Scene::Asked => return Drawn::Pending,
        Scene::Unanswered { .. } => return Drawn::Failed,
        Scene::Refused => {
            CACHE.with(|c| c.borrow_mut().put(key, Drawn::Failed, Instant::now()));
            return Drawn::Failed;
        }
        Scene::Laid(laid) => laid,
    };
    CACHE.with(|c| {
        c.borrow_mut()
            .put(key.clone(), Drawn::Pending, Instant::now())
    });
    let (width, height) = (laid.width, laid.height);
    let markup = laid.picture();
    let renderer = cx.svg_renderer();
    let painted = cx.background_spawn(async move {
        let svg = renderer.parse_svg(markup.as_bytes()).ok()?;
        let pixels = SvgSize::ExactSize(pixels(width, height, scale));
        renderer.render_parsed(&svg, pixels).ok()
    });
    cx.spawn(async move |cx| {
        let value = match painted.await {
            Some(image) => Drawn::Ready {
                image,
                width,
                height,
                at: Instant::now(),
            },
            None => Drawn::Failed,
        };
        cx.update(|cx| {
            CACHE.with(|c| c.borrow_mut().put(key, value, Instant::now()));
            cx.refresh_windows();
        });
    })
    .detach();
    Drawn::Pending
}

/// The most pixels a picture has on a side, and in all (64 MB).
const MAX_PIXELS_SIDE: f32 = 8192.;
const MAX_PIXELS: f32 = 16_000_000.;
/// And across: more than the column it is fitted into has. One of far more would
/// lose its thin lines there.
const MAX_PIXELS_ACROSS: f32 = 2400.;

/// The size of a picture in pixels: at the window's `scale`, or fewer pixels a
/// point for a diagram too large for that.
fn pixels(width: f32, height: f32, scale: f32) -> Size<DevicePixels> {
    let density = scale
        .min(MAX_PIXELS_ACROSS / width)
        .min(MAX_PIXELS_SIDE / height)
        .min((MAX_PIXELS / (width * height)).sqrt());
    let side = |points: f32| DevicePixels((points * density).floor().max(1.) as i32);
    size(side(width), side(height))
}

// ── In a page ───────────────────────────────────────────────────────────

/// How far `code` is, for a page of `kind`: a page built at another stage is
/// built again ([`document`]). A page that stands asks again here.
pub fn stage(kind: PreviewKind, code: &str, dark: bool, cx: &mut App) -> u8 {
    if kind != PreviewKind::Mermaid {
        return 0;
    }
    let key = (hash_of(code), dark);
    if SCENES.with(|s| {
        let s = s.borrow();
        matches!(s.all.get(&key), Some(Scene::Unanswered { due: true }))
    }) {
        scene(code, dark, cx);
    }
    SCENES.with(|s| match s.borrow().all.get(&key) {
        None => 1,
        Some(Scene::Asked) => 2,
        Some(Scene::Laid(_)) => 3,
        Some(Scene::Refused | Scene::Unanswered { .. }) => 4,
    })
}

/// Whether [`document`] is `code`'s own page by now, its code among that, and
/// not an empty one: a page saved for the browser stays as it is.
pub fn settled(kind: PreviewKind, code: &str, dark: bool, cx: &mut App) -> bool {
    !matches!(stage(kind, code, dark, cx), 1 | 2)
}

/// The page that previews `code` as `kind`, under `rule` where it is somebody
/// else's ([`preview::preview_document`]): a diagram as the core laid it out, or
/// its code with a sentence, or nothing while the core is at it.
pub fn document(
    kind: PreviewKind,
    code: &str,
    rule: &str,
    theme: &PreviewTheme,
    cx: &mut App,
) -> String {
    if kind != PreviewKind::Mermaid {
        return preview::preview_document(kind, code, rule, theme);
    }
    match scene(code, theme.dark, cx) {
        Scene::Asked => preview::diagram_document("", theme),
        Scene::Laid(laid) => preview::diagram_document(&laid.in_page(), theme),
        Scene::Refused | Scene::Unanswered { .. } => {
            let said = cx.l10n().desktop_diagram_failed();
            let body = format!("<div><p>{}</p><pre>{}</pre></div>", text(&said), text(code));
            preview::diagram_document(&body, theme)
        }
    }
}

/// Runs `then` once the core has answered for `code`, for a page that can't be
/// changed after it is shown (the browser's).
#[cfg(not(target_os = "macos"))]
pub fn once_known(
    kind: PreviewKind,
    code: &str,
    dark: bool,
    then: impl FnOnce(&mut App) + 'static,
    cx: &mut App,
) {
    if kind != PreviewKind::Mermaid || !matches!(scene(code, dark, cx), Scene::Asked) {
        return then(cx);
    }
    let code = code.to_string();
    cx.spawn(async move |cx| {
        while !cx.update(|cx| settled(PreviewKind::Mermaid, &code, dark, cx)) {
            cx.background_executor()
                .timer(Duration::from_millis(50))
                .await;
        }
        cx.update(then);
    })
    .detach();
}

// ── The markup ──────────────────────────────────────────────────────────

impl Laid {
    fn from_scene(scene: &DiagramSceneDto, dark: bool) -> Option<Self> {
        let (width, height) = (scene.width as f32, scene.height as f32);
        if !(width.is_finite() && height.is_finite() && width > 0. && height > 0.) {
            return None;
        }
        // Mermaid's light theme is on white, its dark one on nothing: neither is
        // the diagram's own, which stands on the card or the page then.
        let ground = scene
            .background
            .map(|argb| argb as u32)
            .filter(|argb| argb >> 24 > 0 && (dark || *argb != 0xffff_ffff))
            .map(|argb| format!("#{:06x}", argb & 0xff_ffff));
        let mut body = String::new();
        for (n, op) in scene.ops.iter().enumerate() {
            draw(op, n, &mut body);
        }
        Some(Self {
            body,
            ground,
            width,
            height,
        })
    }

    /// As a picture of its own size.
    fn picture(&self) -> String {
        let Self {
            body,
            ground,
            width,
            height,
        } = self;
        let ground = match ground {
            Some(ground) => {
                format!("<rect width=\"{width}\" height=\"{height}\" fill=\"{ground}\"/>")
            }
            None => String::new(),
        };
        format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{width}\" height=\"{height}\" \
             viewBox=\"0 0 {width} {height}\">{ground}{body}</svg>"
        )
    }

    /// In a page: as wide as it is, or as the page, which its ground fills.
    fn in_page(&self) -> String {
        let Self {
            body,
            ground,
            width,
            height,
        } = self;
        let ground = match ground {
            Some(ground) => format!("<style>html,body{{background:{ground}}}</style>"),
            None => String::new(),
        };
        format!(
            "{ground}<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {width} {height}\" \
             style=\"width:100%;max-width:{width}px;height:auto\">{body}</svg>"
        )
    }
}

/// One thing of the scene, the `n`th, as markup.
fn draw(op: &DiagramOpDto, n: usize, out: &mut String) {
    let (x, y) = (op.x.unwrap_or(0.), op.y.unwrap_or(0.));
    let (w, h) = (op.width.unwrap_or(0.), op.height.unwrap_or(0.));
    let shape = match op.kind {
        DiagramOpKind::Rect => {
            let rx = op.rx.unwrap_or(0.);
            let ry = op.ry.unwrap_or(rx);
            format!(
                "<rect x=\"{x}\" y=\"{y}\" width=\"{w}\" height=\"{h}\" rx=\"{rx}\" ry=\"{ry}\""
            )
        }
        DiagramOpKind::Ellipse => format!(
            "<ellipse cx=\"{}\" cy=\"{}\" rx=\"{}\" ry=\"{}\"",
            x + w / 2.,
            y + h / 2.,
            w / 2.,
            h / 2.
        ),
        DiagramOpKind::Path => {
            let path = op.path.as_deref().unwrap_or_default();
            let known = |c: char| "MLCQZ .-".contains(c) || c.is_ascii_digit();
            if path.is_empty() || !path.chars().all(known) {
                return;
            }
            format!("<path d=\"{path}\"")
        }
        DiagramOpKind::Text => return words(op, out),
        // From a newer core: not drawn.
        DiagramOpKind::Unknown => return,
    };
    let fill = fill(op, n, out);
    let stroke = match op.stroke {
        Some(color) => solid(color, "stroke", "stroke-opacity"),
        None => "stroke=\"none\"".into(),
    };
    let _ = write!(out, "{shape} {fill} {stroke}");
    if op.stroke.is_some() {
        let _ = write!(
            out,
            " stroke-width=\"{}\"",
            op.stroke_width.unwrap_or(1.).max(0.)
        );
        let dash = op.dash.as_deref().unwrap_or_default();
        if dash.iter().all(|d| *d >= 0.) && dash.iter().any(|d| *d > 0.) {
            let dash: Vec<String> = dash.iter().map(f64::to_string).collect();
            let _ = write!(out, " stroke-dasharray=\"{}\"", dash.join(" "));
        }
    }
    out.push_str("/>");
}

/// What fills `op`, the `n`th, as attributes: its colour, or the gradient over
/// it, which is written to `out` first.
fn fill(op: &DiagramOpDto, n: usize, out: &mut String) -> String {
    if let Some(g) = op.gradient.as_ref().filter(|g| g.colors.len() >= 2) {
        let _ = write!(
            out,
            "<linearGradient id=\"fill{n}\" gradientUnits=\"userSpaceOnUse\" \
             x1=\"{}\" y1=\"{}\" x2=\"{}\" y2=\"{}\">",
            g.x1, g.y1, g.x2, g.y2
        );
        let last = (g.colors.len() - 1) as f64;
        for (at, color) in g.colors.iter().enumerate() {
            let _ = write!(
                out,
                "<stop offset=\"{}\" {}/>",
                at as f64 / last,
                solid(*color, "stop-color", "stop-opacity")
            );
        }
        out.push_str("</linearGradient>");
        return format!("fill=\"url(#fill{n})\"");
    }
    match op.fill {
        Some(color) => solid(color, "fill", "fill-opacity"),
        None => "fill=\"none\"".into(),
    }
}

/// `0xAARRGGBB` as two attributes.
fn solid(argb: i64, color: &str, opacity: &str) -> String {
    let argb = argb as u32;
    format!(
        "{color}=\"#{:06x}\" {opacity}=\"{:.3}\"",
        argb & 0xff_ffff,
        f64::from(argb >> 24) / 255.
    )
}

/// A label's lines, centred in the height of its box. In Helvetica, or the
/// face made to its measure (Arial, Liberation Sans): the core gives a label
/// the room its letters need there.
fn words(op: &DiagramOpDto, out: &mut String) {
    let (Some(said), Some(fill)) = (op.text.as_deref(), op.fill) else {
        return;
    };
    let (x, y) = (op.x.unwrap_or(0.), op.y.unwrap_or(0.));
    let (w, h) = (op.width.unwrap_or(0.), op.height.unwrap_or(0.));
    let size = op.font_size.unwrap_or(14.);
    let (anchor, at) = match op.align {
        Some(DiagramTextAlign::Left) => ("start", x),
        Some(DiagramTextAlign::Right) => ("end", x + w),
        _ => ("middle", x + w / 2.),
    };
    let _ = write!(
        out,
        "<g font-family=\"Helvetica, Arial, 'Liberation Sans', sans-serif\" font-size=\"{size}\" \
         font-weight=\"{}\" text-anchor=\"{anchor}\" {}",
        op.font_weight.unwrap_or(400),
        solid(fill, "fill", "fill-opacity")
    );
    if op.italic {
        out.push_str(" font-style=\"italic\"");
    }
    if op.underline {
        out.push_str(" text-decoration=\"underline\"");
    }
    if let Some(degrees) = op.rotation.filter(|d| *d != 0.) {
        let _ = write!(
            out,
            " transform=\"rotate({degrees} {} {})\"",
            x + w / 2.,
            y + h / 2.
        );
    }
    out.push('>');
    let lines: Vec<&str> = said.split('\n').collect();
    let line_height = size * 1.2;
    // From a line's middle down to where its letters stand.
    let baseline = size * 0.35;
    let first = y + (h - line_height * (lines.len() - 1) as f64) / 2. + baseline;
    for (n, line) in lines.iter().enumerate() {
        let _ = write!(
            out,
            "<text x=\"{at}\" y=\"{}\" xml:space=\"preserve\">{}</text>",
            first + line_height * n as f64,
            text(line)
        );
    }
    out.push_str("</g>");
}

/// `said` as text in markup; a character XML can't hold is left out.
fn text(said: &str) -> String {
    let mut out = String::with_capacity(said.len());
    for c in said.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\n' | '\t' => out.push(c),
            '\u{fffe}' | '\u{ffff}' => {}
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

#[cfg(test)]
mod tests;

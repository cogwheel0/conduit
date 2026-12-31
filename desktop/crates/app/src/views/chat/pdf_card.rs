//! A link to a PDF in an answer, as a card with its first page, as the
//! phone's `PdfInlineView` shows it.
//!
//! * **Which links:** those whose path (not query) ends in `.pdf`, core's
//!   `isPdfLink` rule; the card is titled by core's `pdfTitle` rule: the
//!   link's text without a leading 📄, else the file's name, else "PDF
//!   Document".
//! * **The preview:** the top of the first page, drawn by Quartz off the
//!   main thread (`stores::media`, never a web view), and the page count.
//!   A file on the account's server loads through the daemon's
//!   authenticated `/files`; a PDF on another site follows the pictures'
//!   rule: Load Preview loads that one, Always Load Previews from <site>
//!   every one from it (the same list as Always Load Images).
//! * **A click** opens the PDF as a link to it opens
//!   ([`crate::views::channels::link::clicked`]).

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::views::markdown::{Fill, FillOf, placed};
use gpui_kit::base::text::{
    InlineElement, InlineRenderContext, MarkdownNode, MarkdownParseContext, MarkdownPlugin,
    markdown_ast as mdast,
};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ElementId, FontWeight, ImageSource, MouseButton, MouseDownEvent, ObjectFit,
    Role, SharedString, Window, div, img, px,
};

use super::remote_image::ImageAction;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::media::{
    self, LinkTarget, MediaError, PdfPreview, PdfSource, ServerOrigin, classify, pdf_state,
};
use crate::views::channels::link;

/// The card's widest (the phone's 560) and its preview's height.
const CARD_MAX: f32 = 560.;
const PREVIEW_HEIGHT: f32 = 180.;

/// Whether `href` points at a PDF: its path, not its query, ends in
/// `.pdf` (core's `isPdfLink`).
pub fn is_pdf_link(href: &str) -> bool {
    let href = href.trim();
    if href.is_empty() || href.starts_with(conduit_components::views::markdown::CITE_SCHEME) {
        return false;
    }
    let path = match url::Url::parse(href) {
        Ok(url) => url.path().to_string(),
        Err(_) => href
            .split(['?', '#'])
            .next()
            .unwrap_or_default()
            .to_string(),
    };
    crate::stores::media::percent_decode(&path)
        .to_lowercase()
        .ends_with(".pdf")
}

/// A server file (`/api/v1/files/{id}/content`, whose path never ends in
/// `.pdf`) that its link names as a PDF: `[harbour-guide.pdf](/api/…)`.
pub fn is_named_pdf_file(label: &str, href: &str) -> bool {
    let path = match url::Url::parse(href.trim()) {
        Ok(u) => u.path().to_string(),
        Err(_) => href
            .trim()
            .split(['?', '#'])
            .next()
            .unwrap_or_default()
            .to_string(),
    };
    // Below the path a server may be under (`/webui`); [`classify`] then says
    // whether it is the account's.
    let route = path.rfind("/api/v1/files/").map(|at| &path[at..]);
    label.trim().to_lowercase().ends_with(".pdf")
        && route.and_then(crate::stores::media::file_id).is_some()
}

/// The card's title (core's `pdfTitle`): the link's text without a
/// leading 📄 when it says more than the address, else the file's name,
/// else `fallback`.
pub fn pdf_title(label: &str, url: &str, fallback: &str) -> String {
    let label = label.trim_start();
    let label = label.strip_prefix('\u{1F4C4}').unwrap_or(label).trim();
    if !label.is_empty() && label != url.trim() {
        return label.to_string();
    }
    let path = match url::Url::parse(url.trim()) {
        Ok(u) => u.path().to_string(),
        Err(_) => url
            .trim()
            .split(['?', '#'])
            .next()
            .unwrap_or_default()
            .to_string(),
    };
    path.split('/')
        .rfind(|s| !s.is_empty())
        .map(|s| crate::stores::media::percent_decode(s).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback.to_string())
}

#[derive(Clone, Debug)]
struct PdfLink {
    url: String,
    label: String,
}

/// `[text](….pdf)` as a card.
pub struct PdfLinkPlugin {
    /// Whether the words are Open WebUI's: only then a link in them can name
    /// a file of the account's server.
    pub server: bool,
    pub fill: FillOf,
}

impl MarkdownPlugin for PdfLinkPlugin {
    fn name(&self) -> &str {
        "conduit-chat-pdf"
    }

    fn parse(&self, node: &mdast::Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let mdast::Node::Link(link) = node else {
            return None;
        };
        let label = pdf_label(node, self.server)?;
        let _ = cx;
        Some(
            MarkdownNode::new(
                "conduit-chat-pdf",
                PdfLink {
                    url: link.url.trim().to_string(),
                    label: label.clone(),
                },
            )
            .text(label.clone())
            .accessibility_label(label),
        )
    }

    fn render_inline(
        &self,
        node: &MarkdownNode,
        _: &InlineRenderContext,
        window: &mut Window,
        cx: &mut App,
    ) -> Option<InlineElement> {
        let link = node.data::<PdfLink>()?.clone();
        // In a sentence, a chip that opens it (a card on its own line is
        // `remote_image::MediaBlockPlugin`'s); a link with nothing to load
        // stays text.
        let _ = window;
        let fill = (self.fill)(node, cx);
        let chip = pdf_chip(&link.url, &link.label, self.server, fill.as_ref(), cx)?;
        Some(InlineElement::new(placed(chip, fill)))
    }
}

/// What a link to a PDF says, without its markup; none for another node, and for a
/// link that nothing can open: its words stay the text's own, which wrap. The text
/// view would draw them in one piece, made smaller until it fits the line. A
/// formula, which can't be drawn there, is its bare TeX, as on the phone, but no
/// part of the file's name: `[guide.pdf $x$](…)` names a PDF.
pub(crate) fn pdf_label(node: &mdast::Node, server: bool) -> Option<String> {
    let mdast::Node::Link(link) = node else {
        return None;
    };
    let is_pdf = is_pdf_link(&link.url) || is_named_pdf_file(&node_text(node, false), &link.url);
    (is_pdf && may_open(&link.url, server)).then(|| node_text(node, true))
}

/// [`opens_of`], as far as it is known before anything is drawn: a path is for the
/// account's server, in the words of `server` alone.
fn may_open(url: &str, server: bool) -> bool {
    let url = url.trim();
    if url.starts_with('/') && !url.starts_with("//") {
        return server;
    }
    let target = classify(url, None);
    !matches!(target, LinkTarget::Inline | LinkTarget::Unsupported)
}

/// A node's text, its markup dropped, with its `formulas` or without.
fn node_text(node: &mdast::Node, formulas: bool) -> String {
    match node {
        // Its lines are one in a name.
        mdast::Node::Text(t) => t.value.replace("\r\n", " ").replace(['\r', '\n'], " "),
        mdast::Node::InlineCode(c) => c.value.clone(),
        mdast::Node::InlineMath(m) if formulas => m.value.clone(),
        mdast::Node::Break(_) => " ".into(),
        other => other
            .children()
            .map(|c| c.iter().map(|n| node_text(n, formulas)).collect())
            .unwrap_or_default(),
    }
}

/// How a card opens its PDF: as a click on the link would.
#[derive(Clone)]
struct Opens {
    url: String,
    server: bool,
}

impl Opens {
    fn open(&self, cx: &mut App) {
        link::clicked(&self.url, self.server, cx);
    }
}

/// The server a link in these words can name a file of.
fn origin(server: bool, cx: &App) -> Option<ServerOrigin> {
    ServerOrigin::active(cx).filter(|_| server)
}

/// How `url` opens; `None` when it can't.
fn opens_of(url: &str, server: bool, cx: &App) -> Option<Opens> {
    let url = match classify(url, origin(server, cx).as_ref()) {
        LinkTarget::ServerFile(_) => url.to_string(),
        LinkTarget::Server(u) | LinkTarget::Remote { url: u, .. } => u,
        LinkTarget::Inline | LinkTarget::Unsupported => return None,
    };
    Some(Opens { url, server })
}

/// A PDF link inside a sentence: a chip with its icon and title that opens
/// it, as a link would. Nothing is fetched for it; `None` for a link with
/// nothing to open. With a match in it, it has that one's `fill` as its own ground.
pub fn pdf_chip(
    url: &str,
    label: &str,
    server: bool,
    fill: Option<&Fill>,
    cx: &mut App,
) -> Option<AnyElement> {
    let t = cx.conduit().clone();
    let l10n = cx.l10n().clone();
    let r = t.roles;
    let title = pdf_title(label, url, &l10n.desktop_pdf_document());
    let opens = opens_of(url, server, cx)?;
    let key = {
        use std::hash::{Hash, Hasher};
        let mut h = std::collections::hash_map::DefaultHasher::new();
        url.hash(&mut h);
        format!("{:x}", h.finish())
    };
    Some(
        div()
            .id(ElementId::Name(format!("pdf-chip-{key}").into()))
            .role(Role::Link)
            .aria_label(SharedString::from(l10n.desktop_open_pdf(&title)))
            .mx(px(1.))
            .px(px(5.))
            .h(px(t.metrics.body + 6.))
            .flex()
            .items_center()
            .gap(px(4.))
            .rounded(px(5.))
            .map(|d| match fill {
                Some(fill) => d.bg(fill.color),
                None => d
                    .bg(conduit_components::theme::with_alpha(
                        r.text,
                        if t.dark { 0.12 } else { 0.06 },
                    ))
                    .hover(|s| s.bg(r.hover)),
            })
            .cursor_pointer()
            .child(icon(
                IconName::FileText,
                13.,
                if fill.is_some() {
                    r.text
                } else {
                    r.text_subtle
                },
            ))
            .child(
                div()
                    .max_w(px(260.))
                    .truncate()
                    .text_color(r.text)
                    .child(SharedString::from(title)),
            )
            .on_click(move |_, _, cx| {
                cx.stop_propagation();
                opens.open(cx)
            })
            .into_any_element(),
    )
}

/// The card for a PDF link; `None` for one with nothing to load (another
/// scheme, or a relative path with no server to resolve it against).
pub fn pdf_card(
    url: &str,
    label: &str,
    server: bool,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let t = cx.conduit().clone();
    let l10n = cx.l10n().clone();
    let title = pdf_title(label, url, &l10n.desktop_pdf_document());
    let key = {
        use std::hash::{Hash, Hasher};
        let mut h = std::collections::hash_map::DefaultHasher::new();
        url.hash(&mut h);
        format!("{:x}", h.finish())
    };
    let scale = window.scale_factor().max(1.);
    let (w, h) = (
        (CARD_MAX * scale).round() as u32,
        (PREVIEW_HEIGHT * scale).round() as u32,
    );
    let opens = opens_of(url, server, cx)?;
    // What it shows, and the site to ask about first.
    let (preview, remote): (Preview, Option<(String, String)>) =
        match classify(url, origin(server, cx).as_ref()) {
            LinkTarget::ServerFile(file) => {
                let source = PdfSource::File(file);
                (
                    Preview::of(pdf_state(&source, w, h, window, cx), source),
                    None,
                )
            }
            LinkTarget::Server(u) => {
                let source = PdfSource::Url(u);
                (
                    Preview::of(pdf_state(&source, w, h, window, cx), source),
                    None,
                )
            }
            LinkTarget::Remote { url, host } => {
                if media::may_load(&url, &host, cx) {
                    let source = PdfSource::Url(url);
                    (
                        Preview::of(pdf_state(&source, w, h, window, cx), source),
                        None,
                    )
                } else {
                    (Preview::NotLoaded, Some((url, host)))
                }
            }
            LinkTarget::Inline | LinkTarget::Unsupported => return None,
        };
    Some(card(
        &key,
        &title,
        preview,
        opens,
        remote,
        (w, h),
        &l10n,
        &t,
    ))
}

/// What a card's preview area shows.
enum Preview {
    NotLoaded,
    Loading,
    Ready(PdfPreview),
    /// Why, and the source to try again.
    Failed(MediaError, Option<PdfSource>),
}

impl Preview {
    fn of(state: Option<Result<PdfPreview, MediaError>>, source: PdfSource) -> Self {
        match state {
            None => Self::Loading,
            Some(Ok(p)) => Self::Ready(p),
            Some(Err(e)) => Self::Failed(e, Some(source)),
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn card(
    key: &str,
    title: &str,
    preview: Preview,
    opens: Opens,
    remote: Option<(String, String)>,
    size: (u32, u32),
    l10n: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let r = t.roles;
    let m = t.metrics;
    let id = |part: &str| ElementId::Name(format!("pdf-card-{key}{part}").into());
    let pages = match &preview {
        Preview::Ready(p) => Some(p.pages),
        _ => None,
    };
    let spoken = match (&preview, &remote) {
        (Preview::NotLoaded, Some((_, host))) => l10n.desktop_pdf_not_loaded(title, host),
        _ => title.to_string(),
    };
    let area = div()
        .id(id("-preview"))
        .w_full()
        .h(px(PREVIEW_HEIGHT))
        .flex()
        .items_center()
        .justify_center()
        .overflow_hidden()
        .rounded_t(super::remote_image::inside_card(t))
        .bg(if matches!(preview, Preview::Ready(_)) {
            gpui_kit::white()
        } else {
            r.content
        });
    let area = match preview {
        Preview::Ready(p) => area
            .items_start()
            .child(
                img(ImageSource::Render(p.page))
                    .w_full()
                    .h(px(PREVIEW_HEIGHT))
                    .object_fit(ObjectFit::Cover)
                    .rounded_t(super::remote_image::inside_card(t)),
            )
            .into_any_element(),
        Preview::Loading => area
            .child(super::blocks::spinner(id("-spinner"), 16., r.text_subtle))
            .into_any_element(),
        Preview::NotLoaded => {
            let (url, host) = remote.clone().unwrap_or_default();
            let menu_url = url.clone();
            let menu_host = host.clone();
            let menu_text = (
                l10n.desktop_load_preview(),
                l10n.desktop_always_load_previews_from(&host),
            );
            area.flex_col()
                .gap(px(8.))
                .child(icon(IconName::FileText, 28., r.text_subtle))
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l10n.desktop_pdf_from(&host))),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(4.))
                        .child(
                            Button::new(id("-load"), l10n.desktop_load_preview()).on_click(
                                Rc::new(move |_, _, cx| {
                                    cx.stop_propagation();
                                    media::load_once(&url, cx);
                                }),
                            ),
                        )
                        .child(
                            IconButton::new(
                                id("-options"),
                                IconName::ChevronDown,
                                l10n.desktop_preview_options(),
                            )
                            .size(24., 14.)
                            .round()
                            .on_click(Rc::new(move |e, window, cx| {
                                cx.stop_propagation();
                                NativeMenu::new()
                                    .menu(
                                        menu_text.0.clone(),
                                        Box::new(ImageAction::Load(menu_url.clone())),
                                    )
                                    .separator()
                                    .menu(
                                        menu_text.1.clone(),
                                        Box::new(ImageAction::AllowHost(menu_host.clone())),
                                    )
                                    .show(e.position(), window, cx);
                            })),
                        ),
                )
                .into_any_element()
        }
        Preview::Failed(error, source) => {
            let why = match error {
                MediaError::TooLarge => l10n.desktop_pdf_too_large(),
                _ => l10n.desktop_pdf_preview_failed(),
            };
            let (w, h) = size;
            area.flex_col()
                .gap(px(8.))
                .child(icon(IconName::FileText, 28., r.text_subtle))
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(why)),
                )
                .when_some(source, |d, source| {
                    d.child(
                        Button::new(id("-retry"), l10n.desktop_try_again()).on_click(Rc::new(
                            move |_, window, cx| {
                                cx.stop_propagation();
                                media::retry_pdf(&source, w, h, cx);
                                window.refresh();
                            },
                        )),
                    )
                })
                .into_any_element()
        }
    };
    let open_label = match pages {
        Some(n) => format!(
            "{}, {}",
            l10n.desktop_open_pdf(title),
            l10n.desktop_pdf_pages(n as i64)
        ),
        None => l10n.desktop_open_pdf(title),
    };
    let bar = div()
        .id(id("-open"))
        .role(Role::Button)
        .aria_label(SharedString::from(open_label))
        .h(px(44.))
        .px(px(12.))
        .flex()
        .items_center()
        .gap(px(8.))
        .border_t_1()
        .border_color(r.border)
        .child(icon(IconName::FileText, 16., r.text_subtle).flex_none())
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .items_baseline()
                .gap(px(6.))
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(px(m.control))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text)
                        .child(SharedString::from(title.to_string())),
                )
                .when_some(pages, |d, n| {
                    d.child(
                        div()
                            .flex_none()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(l10n.desktop_pdf_pages(n as i64))),
                    )
                }),
        )
        .child(icon(IconName::ArrowUpRight, 15., r.text_subtle).flex_none());
    let click = opens.clone();
    let context_opens = opens;
    let open_text = l10n.desktop_open_pdf_menu();
    let allow = remote.map(|(_, host)| (l10n.desktop_always_load_previews_from(&host), host));
    div()
        .id(id(""))
        .role(Role::Group)
        .aria_label(SharedString::from(spoken))
        .my(px(4.))
        .w_full()
        .max_w(px(CARD_MAX))
        .flex()
        .flex_col()
        .rounded(t.card_radius())
        .border_1()
        .border_color(r.border)
        .bg(conduit_components::views::kit::raised_fill(t))
        .overflow_hidden()
        .cursor_pointer()
        .hover(|s| s.border_color(r.text_faint))
        .child(area)
        .child(bar)
        .on_click(move |_, _, cx| click.open(cx))
        .on_mouse_down(MouseButton::Right, move |e: &MouseDownEvent, window, cx| {
            let opens = context_opens.clone();
            let mut menu = NativeMenu::new();
            let url = opens.url.clone();
            menu = menu.menu(
                open_text.clone(),
                if opens.server {
                    Box::new(ImageAction::OpenLinked(url))
                } else {
                    Box::new(ImageAction::OpenUrl(url))
                },
            );
            if let Some((text, host)) = allow.clone() {
                menu = menu
                    .separator()
                    .menu(text, Box::new(ImageAction::AllowHost(host)));
            }
            menu.show(e.position, window, cx);
            cx.stop_propagation();
        })
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a card and a chip are called, for VoiceOver too, is all the link says;
    /// a formula in it doesn't hide that it names a PDF.
    #[test]
    fn a_links_text_keeps_its_formulas_and_words_apart() {
        const FILE: &str = "/api/v1/files/f-9/content";
        let label = |markdown: &str, server: bool| {
            let mut options = markdown::ParseOptions::gfm();
            options.constructs.math_text = true;
            let root = markdown::to_mdast(markdown, &options).unwrap();
            pdf_label(&root.children().unwrap()[0].children().unwrap()[0], server)
        };
        for (markdown, said) in [
            (
                "[Guide $\\alpha$  \nto the tides](https://docs.example.org/guide.pdf)".into(),
                Some(r"Guide \alpha to the tides"),
            ),
            (
                "[Guide\nto the tides](https://docs.example.org/guide.pdf)".into(),
                Some("Guide to the tides"),
            ),
            (
                "[Guide\r\nto the tides](https://docs.example.org/guide.pdf)".into(),
                Some("Guide to the tides"),
            ),
            (
                "[Guide\rto the tides](https://docs.example.org/guide.pdf)".into(),
                Some("Guide to the tides"),
            ),
            (format!("[guide.pdf $x$]({FILE})"), Some("guide.pdf x")),
            (format!("[$x$ **guide.pdf**]({FILE})"), Some("x guide.pdf")),
            (format!("[Guide $x$]({FILE})"), None),
        ] {
            assert_eq!(label(&markdown, true).as_deref(), said, "{markdown}");
        }
        // Nothing opens these: they stay words.
        assert_eq!(label(&format!("[guide.pdf]({FILE})"), false), None);
        for url in [
            "guides/lamps.pdf",
            "//docs.example.org/guide.pdf",
            "file:///guide.pdf",
        ] {
            assert_eq!(label(&format!("[Guide]({url})"), true), None, "{url}");
        }
    }

    /// A `%` before a character of several bytes (untrusted markdown) is
    /// kept as written, never sliced through.
    #[test]
    fn a_percent_before_a_wide_character_is_kept() {
        assert!(is_pdf_link("/%€-guide.pdf"));
        assert!(is_pdf_link("report%中.pdf"));
        assert_eq!(pdf_title("", "report%中.pdf", "PDF"), "report%中.pdf");
    }

    #[test]
    fn pdf_links_end_in_pdf_by_their_path() {
        assert!(is_pdf_link("https://docs.example.org/tide-tables.pdf"));
        assert!(is_pdf_link(
            "https://docs.example.org/Tide%20Tables.PDF?download=1"
        ));
        assert!(is_pdf_link("/api/v1/files/f-1/content/notes.pdf"));
        assert!(!is_pdf_link("https://docs.example.org/view?file=a.pdf"));
        assert!(!is_pdf_link("https://docs.example.org/a.pdf.html"));
        assert!(!is_pdf_link("conduit-cite:1"));
        assert!(!is_pdf_link(""));
        // A server file the link names as a PDF.
        assert!(is_named_pdf_file(
            "harbour-guide.pdf",
            "/api/v1/files/f-9/content"
        ));
        assert!(is_named_pdf_file(
            "harbour-guide.pdf",
            "https://owui.example.test/webui/api/v1/files/f-9/content"
        ));
        assert!(!is_named_pdf_file(
            "Harbour guide",
            "/api/v1/files/f-9/content"
        ));
        assert!(!is_named_pdf_file(
            "guide.pdf",
            "https://docs.example.org/view"
        ));
    }

    #[test]
    fn cards_are_titled_by_the_link_then_the_file() {
        let u = "https://docs.example.org/files/harbour%20guide.pdf";
        assert_eq!(
            pdf_title("\u{1F4C4} Harbour Guide", u, "PDF Document"),
            "Harbour Guide"
        );
        assert_eq!(pdf_title(u, u, "PDF Document"), "harbour guide.pdf");
        assert_eq!(pdf_title("", u, "PDF Document"), "harbour guide.pdf");
        assert_eq!(
            pdf_title("", "https://docs.example.org/", "PDF Document"),
            "PDF Document"
        );
    }
}

//! Preview for html, svg, mermaid and chart code blocks: a `gpui-webview`
//! (WKWebView) window that cannot reach the network.
//!
//! * The page is built here ([`preview_document`]) and loaded as a string
//!   into a non-persistent (incognito) store.
//! * Its Content-Security-Policy allows inline scripts and styles and
//!   `data:`/`blob:` images and fonts, and nothing else: no fetches, no
//!   remote scripts, frames, forms or base URLs.
//! * Model-written HTML runs inside an `<iframe sandbox="allow-scripts"
//!   srcdoc>`: an opaque origin with no same-origin access, top
//!   navigation, popups or forms, which inherits the page's policy.
//! * Mermaid and Chart.js are bundled (`assets/preview`, and the repo's
//!   `assets/chartjs.min.js`), never loaded from a CDN.
//! * Every navigation away from the document is refused, and so are new
//!   windows.
//! * The web view is held to no host at all ([`super::held_page`]); in the
//!   browser (Open in Browser) only the policy and the script hold.
//!
//! The window's toolbar names what it previews and, under that, the chat it
//! came from (a window subtitle), and offers Copy Code, Save… (the block as
//! a file: `.html`, `.mmd` or `.json`) and Open in Browser (the same
//! sandboxed page, written to a temporary file).

use gpui_kit::{App, AppContext as _, Window};

use super::held_page::NETWORK_SCRIPT;

/// mermaid 12.2.0, pinned by its SHA-256 in `assets/preview/README.md`.
/// The inline diagram renderer ([`super::diagram`]) uses this copy too.
/// Statics, not consts: a const's 5.5 MB literal is copied into each
/// codegen unit that uses it, and the binary carried it twice.
pub(crate) static MERMAID_JS: &str = include_str!("../../../assets/preview/mermaid.min.js");
/// Chart.js 4.5.0, the copy the mobile app ships.
pub(crate) static CHART_JS: &str = include_str!("../../../../../../assets/chartjs.min.js");

/// The policy every preview page carries.
pub const CSP: &str = "default-src 'none'; script-src 'unsafe-inline'; \
    style-src 'unsafe-inline'; img-src data: blob:; font-src data:; \
    media-src data: blob:; frame-src 'self' about:; child-src 'self' about:; \
    connect-src 'none'; form-action 'none'; base-uri about:";

/// What a code block previews as.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreviewKind {
    Html,
    Mermaid,
    Chart,
}

pub fn preview_kind(lang: &str) -> Option<PreviewKind> {
    match lang.to_ascii_lowercase().as_str() {
        "html" | "htm" | "svg" | "xml" => Some(PreviewKind::Html),
        "mermaid" | "mmd" => Some(PreviewKind::Mermaid),
        "chart" | "chartjs" | "chart.js" => Some(PreviewKind::Chart),
        _ => None,
    }
}

/// Escapes text for an HTML attribute or element body.
pub fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 16);
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(c),
        }
    }
    out
}

/// A script's text, safe inside `<script>`: only `</script` (any case)
/// ends the element, so only that is escaped. Escaping every `</` would
/// break regex literals such as `/^</` in the bundles.
fn script_safe(s: &str) -> String {
    let lower = s.to_ascii_lowercase();
    let mut out = String::with_capacity(s.len());
    let mut last = 0;
    for (at, _) in lower.match_indices("</script") {
        out.push_str(&s[last..at]);
        out.push_str("<\\/");
        last = at + 2;
    }
    out.push_str(&s[last..]);
    out
}

/// The window's colours, for the page: the app's content frame, its text,
/// and the greys a diagram is drawn in. Opaque `#RRGGBB`.
#[derive(Clone, Debug, PartialEq)]
pub struct PreviewTheme {
    pub dark: bool,
    pub background: String,
    pub text: String,
    /// Lines, borders and arrows.
    pub line: String,
    /// Node fills.
    pub fill: String,
    pub fill_alt: String,
}

impl PreviewTheme {
    /// From the active theme, so a preview matches the window it came from.
    pub fn from_theme(t: &conduit_components::theme::ConduitTheme) -> Self {
        use conduit_components::theme::{composite, mix};
        let r = t.roles;
        let hex = |c: gpui_kit::Hsla| {
            let mut h = conduit_components::theme::palette::to_hex(composite(c, r.content));
            h.truncate(7);
            h
        };
        Self {
            dark: t.dark,
            background: hex(r.content),
            text: hex(r.text),
            line: hex(r.text_subtle),
            fill: hex(mix(r.content, r.text, if t.dark { 0.12 } else { 0.05 })),
            fill_alt: hex(mix(r.content, r.text, if t.dark { 0.2 } else { 0.1 })),
        }
    }

    /// Plain black-on-white or white-on-black (tests and fallbacks).
    pub fn plain(dark: bool) -> Self {
        let s = |v: &str| v.to_string();
        if dark {
            Self {
                dark,
                background: s("#000000"),
                text: s("#ececec"),
                line: s("#9595a6"),
                fill: s("#1c1c1c"),
                fill_alt: s("#2f2f2f"),
            }
        } else {
            Self {
                dark,
                background: s("#ffffff"),
                text: s("#000000"),
                line: s("#6a6a7c"),
                fill: s("#f2f2f2"),
                fill_alt: s("#e6e6e6"),
            }
        }
    }

    fn scheme(&self) -> &'static str {
        if self.dark { "dark" } else { "light" }
    }
}

fn page(theme: &PreviewTheme, head: &str, body: &str) -> String {
    let (bg, fg, scheme) = (&theme.background, &theme.text, theme.scheme());
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\">\
         <meta http-equiv=\"Content-Security-Policy\" content=\"{CSP}\">\
         <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\
         <meta name=\"color-scheme\" content=\"{scheme}\">\
         <style>html,body{{margin:0;height:100%;background:{bg};color:{fg};\
         color-scheme:{scheme};font-family:-apple-system,BlinkMacSystemFont,sans-serif}}\
         iframe{{border:0;width:100%;height:100%;display:block;background:{bg}}}\
         .wrap{{padding:20px;box-sizing:border-box;min-height:100%;display:flex;\
         align-items:center;justify-content:center}}\
         .error{{color:#d33;white-space:pre-wrap;font:13px ui-monospace,monospace}}</style>\
         <script>{NETWORK_SCRIPT}</script>{head}</head><body>{body}</body></html>"
    )
}

/// `html` with [`NETWORK_SCRIPT`] before anything of its own: only a doctype
/// it starts with stays first.
fn held_frame(html: &str) -> String {
    let start = html.trim_start();
    let doctype = start
        .get(..9)
        .is_some_and(|s| s.eq_ignore_ascii_case("<!doctype"));
    let at = match start.find('>') {
        Some(end) if doctype => html.len() - start.len() + end + 1,
        _ => 0,
    };
    format!(
        "{}<script>{NETWORK_SCRIPT}</script>{}",
        &html[..at],
        &html[at..]
    )
}

/// Goes first in a page shown in a `srcdoc` frame. The frame's base is the
/// blank page around it, so a link to `#end` would put an empty page in this
/// one's place; with its own address as the base, the browser follows and
/// scrolls such a link itself, once the page's own handlers are through. A link
/// to nothing or to a blank page would still empty it: with a `#`, one leads to
/// the top and the other nowhere ([`own_document`]). The address counts, however
/// the link writes it.
const PART_LINKS_HEAD: &str = "<base href=\"about:srcdoc\"><script>\
addEventListener('click',(e)=>{\
const a=e.target&&e.target.closest?e.target.closest('a[href]'):null;if(!a)return;\
let to=a.getAttribute('href').trim();\
if(to)try{to=new URL(to).href;}catch(_){return;}\
if(/^(about:(blank|srcdoc))?$/.test(to))a.setAttribute('href',to+'#');},true);</script>";

/// Whether a page made here may go to `url`: its own document and its frame's,
/// at exactly their addresses. Any other `about:` address (`about:blank#end`,
/// `about:blank?x`, `about:BLANK`) is an empty page in the frame's place.
pub fn own_document(url: &str) -> bool {
    matches!(url, "about:blank" | "about:srcdoc")
        || url.starts_with("about:srcdoc#")
        || url.starts_with("data:")
}

/// `snippet` placed at the start of `html`'s head: after `<head>` when it
/// has one, else after `<html>`, else after a doctype, else first.
fn into_head(html: &str, snippet: &str) -> String {
    let at = head_start(html);
    format!("{}{snippet}{}", &html[..at], &html[at..])
}

/// Where the head of a page begins: after its doctype, `<html>` and `<head>`,
/// those it has, with nothing but comments between them. One that comes later
/// is none: it stands in a comment, a value or a script.
fn head_start(html: &str) -> usize {
    let (mut at, mut from) = (0, 0);
    loop {
        let rest = html[from..].trim_start_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        let start = html.len() - rest.len();
        if let Some(comment) = rest.strip_prefix("<!--") {
            let Some(end) = comment.find("-->") else {
                return at;
            };
            from = start + "<!--".len() + end + "-->".len();
            continue;
        }
        let tag = ["<!doctype", "<html", "<head"].into_iter().find(|tag| {
            let named = rest.get(..tag.len());
            named.is_some_and(|named| named.eq_ignore_ascii_case(tag))
                && rest[tag.len()..].starts_with(|c: char| c == '>' || c.is_whitespace())
        });
        let Some((tag, end)) = tag.zip(tag_end(rest)) else {
            return at;
        };
        (at, from) = (start + end, start + end);
        if tag == "<head" {
            return at;
        }
    }
}

/// Where the tag `html` begins with ends, quoted values aside.
fn tag_end(html: &str) -> Option<usize> {
    let mut quote = None;
    for (i, c) in html.char_indices() {
        match quote {
            Some(open) if c == open => quote = None,
            Some(_) => {}
            None if c == '"' || c == '\'' => quote = Some(c),
            None if c == '>' => return Some(i + 1),
            None => {}
        }
    }
    None
}

/// The page that previews `code` as `kind`.
pub fn preview_document(kind: PreviewKind, code: &str, theme: &PreviewTheme) -> String {
    let dark = theme.dark;
    match kind {
        PreviewKind::Html => {
            // The page's own colours win; one that sets none follows the
            // window's mode, as Safari's Reader does.
            let mut head = format!(
                "<meta name=\"color-scheme\" content=\"{scheme}\">\
                 <style>:root{{color-scheme:{scheme}}}\
                 html{{background:{bg};color:{fg}}}</style>",
                scheme = theme.scheme(),
                bg = theme.background,
                fg = theme.text,
            );
            head.push_str(PART_LINKS_HEAD);
            // Chart.js is offered to pages that use it (its CDN is blocked).
            if code.contains("Chart") || code.contains("chart.js") {
                head.push_str(&format!("<script>{}</script>", script_safe(CHART_JS)));
            }
            let inner = held_frame(&into_head(code, &head));
            page(
                theme,
                "",
                &format!(
                    "<iframe sandbox=\"allow-scripts\" srcdoc=\"{}\"></iframe>",
                    escape_html(&inner)
                ),
            )
        }
        // Monochrome, in the window's own greys: Mermaid's `base` theme
        // with every colour set, so no default lavender shows through.
        PreviewKind::Mermaid => page(
            theme,
            &format!("<script>{}</script>", script_safe(MERMAID_JS)),
            &format!(
                "<div class=\"wrap\"><pre class=\"mermaid\">{code}</pre></div>\
                 <script>try{{mermaid.initialize({{startOnLoad:true,\
                 securityLevel:'strict',theme:'base',themeVariables:{{\
                 darkMode:{dark},background:'{bg}',fontFamily:'-apple-system,\
                 BlinkMacSystemFont,sans-serif',fontSize:'14px',\
                 primaryColor:'{fill}',primaryTextColor:'{fg}',\
                 primaryBorderColor:'{line}',secondaryColor:'{alt}',\
                 secondaryTextColor:'{fg}',secondaryBorderColor:'{line}',\
                 tertiaryColor:'{alt}',tertiaryTextColor:'{fg}',\
                 tertiaryBorderColor:'{line}',lineColor:'{line}',textColor:'{fg}',\
                 mainBkg:'{fill}',nodeBorder:'{line}',clusterBkg:'{alt}',\
                 clusterBorder:'{line}',edgeLabelBackground:'{bg}',\
                 titleColor:'{fg}',noteBkgColor:'{alt}',noteTextColor:'{fg}',\
                 noteBorderColor:'{line}',actorBkg:'{fill}',actorBorder:'{line}',\
                 actorTextColor:'{fg}',signalColor:'{fg}',signalTextColor:'{fg}',\
                 labelBoxBkgColor:'{fill}',labelBoxBorderColor:'{line}',\
                 labelTextColor:'{fg}'}}}});}}catch(e){{\
                 document.body.innerHTML='<p class=error></p>';\
                 document.querySelector('.error').textContent=String(e);}}</script>",
                code = escape_html(code),
                bg = theme.background,
                fg = theme.text,
                line = theme.line,
                fill = theme.fill,
                alt = theme.fill_alt,
            ),
        ),
        PreviewKind::Chart => {
            // A Chart.js config as JSON, or a script that draws into
            // `#chart`.
            let run = if serde_json::from_str::<serde_json::Value>(code).is_ok() {
                format!(
                    "new Chart(document.getElementById('chart'),{});",
                    script_safe(code)
                )
            } else {
                script_safe(code)
            };
            let inner = page(
                theme,
                &format!("<script>{}</script>", script_safe(CHART_JS)),
                &format!(
                    "<div class=\"wrap\"><canvas id=\"chart\"></canvas></div>\
                     <script>(function(){{var g=document.getElementById.bind(document);\
                     document.getElementById=function(i){{return g(i)||g('chart');}};\
                     try{{{run}}}catch(e){{var p=document.createElement('p');\
                     p.className='error';p.textContent=String(e);\
                     document.body.appendChild(p);}}}})();</script>"
                ),
            );
            // The model's code runs in the sandboxed frame, as HTML's does:
            // it cannot navigate the page, open windows or reach the
            // network, in the window or in a browser (Open in Browser).
            page(
                theme,
                "",
                &format!(
                    "<iframe sandbox=\"allow-scripts\" srcdoc=\"{}\"></iframe>",
                    escape_html(&inner)
                ),
            )
        }
    }
}

/// An embed's height until its page says one.
pub const EMBED_DEFAULT_HEIGHT: f32 = 360.;

/// How high a page is shown that says it is `height` high: the core's
/// `webEmbedShownHeight`. One a little over the limit is shown whole.
pub fn shown_height(height: f32) -> f32 {
    const MAX: f32 = 900.;
    if height > MAX * 1.25 {
        MAX
    } else {
        height.max(48.)
    }
}

/// A string as a JavaScript literal that cannot close a `<script>` or start
/// markup inside one (the core's `jsonForInlineScript`).
pub fn js_string(value: &str) -> String {
    serde_json::to_string(value)
        .unwrap_or_else(|_| "\"\"".into())
        .replace('&', "\\u0026")
        .replace('<', "\\u003C")
        .replace('>', "\\u003E")
}

/// Runs in the embed's own frame. Its height is told by the core's script, as
/// on the phones, and a link the user clicked goes to the app. So does the place
/// of a part of the page that one leads to, once the browser has gone there.
pub const EMBED_FRAME_SCRIPT: &str = concat!(
    include_str!("../../../assets/embed/height.js"),
    "(()=>{const tellPart=",
    include_str!("../../../assets/embed/part.js"),
    ";\
const partOf=(name)=>{let id=name;try{id=decodeURIComponent(name);}catch(_){}\
const find=(id)=>document.getElementById(id)||\
[...document.getElementsByName(id)].find((n)=>n.localName==='a');\
return find(name)||find(id)||(/^(top)?$/i.test(id)?document.documentElement:null);};\
addEventListener('click',(e)=>{if(!e.isTrusted||parent===window)return;\
const a=e.target&&e.target.closest?e.target.closest('a'):null;if(!a)return;\
const href=a.getAttribute('href')??a.getAttributeNS('http://www.w3.org/1999/xlink','href');\
if(href===null)return;let url;try{url=new URL(href,document.baseURI).href;}catch(_){return;}\
const at=url.indexOf('#');if(at>=0&&url.slice(0,at)===location.href.split('#')[0]){\
const to=a.getAttribute('target')||document.querySelector('base[target]')?.getAttribute('target');\
if(to&&to!==window.name&&!/^_self$/i.test(to))return;setTimeout(()=>{\
const part=e.defaultPrevented?null:partOf(url.slice(at+1));if(part)tellPart(part);},0);return;}\
if(!/^https?:/i.test(url))return;e.preventDefault();\
parent.postMessage({type:'conduit-open-link',url},'*');},true);})();"
);

/// Tells the app of an Esc in any of the page's frames, those the page makes
/// too, once the page has had the key and left it unused:
/// `{"type":"escape"}`. A page can post the same, so the app asks
/// `web_guard` whether the key was pressed.
pub const ESCAPE_SCRIPT: &str = "(()=>{\
addEventListener('keydown',(e)=>{if(!e.isTrusted||e.key!=='Escape')return;\
setTimeout(()=>{if(!e.defaultPrevented)top.postMessage({type:'conduit-escape'},'*');},0);},true);\
if(top===window)addEventListener('message',(e)=>{if((e.data||{}).type==='conduit-escape')\
window.webkit.messageHandlers.conduitHost.postMessage('{\"type\":\"escape\"}');});})();";

/// The host page's half: what the embed's frame posts goes on to the app
/// through its own handler (the top document's only: see `web_guard`), as
/// `{"type":"height","height":N}`, `{"type":"open","url":"…"}` or
/// `{"type":"part","top":N}`. The app opens a link, or moves to a part, only
/// after a click or key press it saw in the web view.
const EMBED_HOST_SCRIPT: &str = "<script>window.addEventListener('message',(e)=>{\
const f=document.getElementById('embed-frame');if(!f||e.source!==f.contentWindow)return;\
const d=e.data||{};\
const host=(m)=>window.webkit.messageHandlers.conduitHost.postMessage(JSON.stringify(m));\
if(d.type==='conduit-embed-height'){const h=Number(d.height);\
if(Number.isFinite(h)&&h>0)host({type:'height',height:h});}\
else if(d.type==='conduit-open-link'&&typeof d.url==='string'){\
host({type:'open',url:d.url});}\
else if(d.type==='conduit-embed-part'){const top=Number(d.top);\
if(Number.isFinite(top))host({type:'part',top});}});</script>";

/// The core's scripts that keep the text of an answer's page readable, as on
/// the phones: what is seen of it is told by the page itself, before its own
/// scripts, and the page around it takes the ground for it. The core's tests
/// hold these copies to its own.
const EMBED_TEXT_SCRIPT: &str = include_str!("../../../assets/embed/text.js");
const EMBED_GROUND_SCRIPT: &str = include_str!("../../../assets/embed/ground.js");

/// The page for HTML or SVG a tool returned, shown inline in an answer:
/// the Preview window's policy (no network: inline scripts and styles,
/// `data:`/`blob:` media, nothing fetched), the markup in a
/// `sandbox="allow-scripts allow-forms"` frame, given the tool call's
/// arguments as `window.args` (as the phone gives them) and reporting its
/// height. Chart.js is offered to a page that uses it, its CDN being
/// blocked. It gets no colours of the app's, which a card of its own could
/// swallow, but a ground its text shows on.
pub fn embed_document(source: &str, args_text: &str, dark: bool) -> String {
    let head = format!("<script>{EMBED_TEXT_SCRIPT}</script>");
    let ground = format!("<script>{EMBED_GROUND_SCRIPT}conduitEmbedDark({dark});</script>");
    html_document(source, args_text, head, &ground)
}

/// The same for an HTML file, on the paper a browser puts behind a page that
/// names no colour of its own.
pub fn file_document(source: &str) -> String {
    html_document(source, "", String::new(), "")
}

fn html_document(source: &str, args_text: &str, mut head: String, around: &str) -> String {
    if !args_text.trim().is_empty() {
        head.push_str(&format!(
            "<script>window.args = {};</script>",
            js_string(args_text)
        ));
    }
    head.push_str(PART_LINKS_HEAD);
    head.push_str(&format!("<script>{EMBED_FRAME_SCRIPT}</script>"));
    if source.contains("Chart") || source.contains("chart.js") {
        head.push_str(&format!("<script>{}</script>", script_safe(CHART_JS)));
    }
    let inner = into_head(source, &head);
    embed_page(
        "light",
        CSP,
        &format!(
            "{around}<iframe id=\"embed-frame\" sandbox=\"allow-scripts allow-forms\" \
             referrerpolicy=\"no-referrer\" srcdoc=\"{}\"></iframe>",
            escape_html(&inner)
        ),
    )
}

/// The page for a web page an answer embeds by its address: the page in a
/// `sandbox="allow-scripts allow-forms"` frame, and nothing else reachable
/// from the host page itself. The page is the network's, as on the phone.
pub fn remote_embed_document(url: &url::Url, theme: &PreviewTheme) -> String {
    let origin = url.origin().ascii_serialization();
    let csp = format!(
        "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; \
         frame-src {origin}; child-src {origin}; connect-src 'none'; \
         form-action 'none'; base-uri 'none'"
    );
    embed_page(
        theme.scheme(),
        &csp,
        &format!(
            "<iframe id=\"embed-frame\" sandbox=\"allow-scripts allow-forms\" \
             referrerpolicy=\"no-referrer\" src=\"{}\"></iframe>",
            escape_html(url.as_str())
        ),
    )
}

/// The host page around an embed's frame, which fills it.
fn embed_page(scheme: &str, csp: &str, body: &str) -> String {
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\">\
         <meta http-equiv=\"Content-Security-Policy\" content=\"{csp}\">\
         <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\
         <meta name=\"color-scheme\" content=\"{scheme}\">\
         <style>html,body{{margin:0;height:100%;background:transparent;\
         color-scheme:{scheme};overflow:hidden}}\
         iframe{{border:0;width:100%;height:100%;display:block;background:transparent}}</style>\
         {EMBED_HOST_SCRIPT}</head><body>{body}</body></html>"
    )
}

/// Opens a Preview window for a code block (the markdown plugin's hook):
/// subtitled with the main window's open chat when the block is in it
/// (Quick Ask's has no title of its own to show).
pub fn open_code_preview(lang: &str, code: &str, window: &mut Window, cx: &mut App) {
    let main = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_window)
        .is_some_and(|h| h == window.window_handle());
    let subtitle = if main { open_chat_title(cx) } else { None };
    open_preview_titled(lang, code, subtitle, cx);
}

/// Preview on a block of row `key` (`message`): in the main window on the
/// Mac, the side pane opens on the artifact holding it; elsewhere (Quick
/// Ask, a window of its own, a main window too narrow for the pane, Windows
/// and Linux) [`open_code_preview`].
pub fn open_block_preview(
    message: &str,
    lang: &str,
    code: &str,
    window: &mut Window,
    cx: &mut App,
) {
    #[cfg(target_os = "macos")]
    {
        // A window too narrow for the pane beside the chat: a Preview
        // window, as before, so Preview always shows something.
        if let Some(pane) = side_pane_here(window, cx) {
            pane.update(cx, |p, cx| p.show_block(message, lang, code, cx));
            return;
        }
    }
    let _ = message;
    open_code_preview(lang, code, window, cx)
}

/// The side pane, when `window` is the main one and has room for it.
#[cfg(target_os = "macos")]
pub fn side_pane_here(
    window: &Window,
    cx: &App,
) -> Option<gpui_kit::Entity<crate::views::side_pane::SidePane>> {
    let state = cx.try_global::<crate::AppState>()?;
    let view = state.main_view.as_ref()?.read(cx);
    (state.main_window? == window.window_handle() && view.side_pane_fits(window, cx))
        .then(|| view.side_pane.clone())
}

/// The main window's open chat's title, if it has one.
fn open_chat_title(cx: &App) -> Option<String> {
    let state = cx.try_global::<crate::AppState>()?;
    let id = state.stores.navigation.read(cx).selected_chat()?;
    let title = state
        .stores
        .chat_list
        .read(cx)
        .find(id)?
        .title
        .trim()
        .to_string();
    (!title.is_empty()).then_some(title)
}

/// Opens a Preview window for a block of the main window's open chat;
/// returns it.
pub fn open_preview(lang: &str, code: &str, cx: &mut App) -> Option<gpui_kit::AnyWindowHandle> {
    let subtitle = open_chat_title(cx);
    open_preview_titled(lang, code, subtitle, cx)
}

/// The file a block saves as: its kind's extension on `stem` (the chat's
/// title, or the window's), with what a file name can't hold taken out.
pub fn save_name(kind: PreviewKind, stem: &str) -> String {
    let ext = match kind {
        PreviewKind::Html => "html",
        PreviewKind::Mermaid => "mmd",
        PreviewKind::Chart => "json",
    };
    let clean: String = stem
        .chars()
        .map(|c| {
            if matches!(c, '/' | ':' | '\\') || c.is_control() {
                '-'
            } else {
                c
            }
        })
        .collect();
    let clean = clean.trim().trim_start_matches('.');
    let stem = if clean.is_empty() { "Preview" } else { clean };
    format!("{stem}.{ext}")
}

/// Opens a Preview window subtitled `subtitle` (the chat's title).
pub fn open_preview_titled(
    lang: &str,
    code: &str,
    subtitle: Option<String>,
    cx: &mut App,
) -> Option<gpui_kit::AnyWindowHandle> {
    let theme = PreviewTheme::from_theme(conduit_components::ActiveConduitTheme::conduit(cx));
    open_preview_themed(lang, code, subtitle, theme, cx)
}

/// [`open_preview_titled`] in the colours of `theme` (the side pane's,
/// when it moves its page to a window).
pub fn open_preview_themed(
    lang: &str,
    code: &str,
    subtitle: Option<String>,
    theme: PreviewTheme,
    cx: &mut App,
) -> Option<gpui_kit::AnyWindowHandle> {
    let kind = preview_kind(lang)?;
    let html = preview_document(kind, code, &theme);
    let l10n = crate::l10n::ActiveL10n::l10n(cx);
    let title = match kind {
        PreviewKind::Html => l10n.desktop_preview_html_title(),
        PreviewKind::Mermaid => l10n.desktop_preview_diagram_title(),
        PreviewKind::Chart => l10n.desktop_preview_chart_title(),
    };
    #[cfg(target_os = "macos")]
    {
        // A page in the app's colours keeps to them when the appearance
        // changes, as the side pane's does; one in colours of its own (a
        // light page moved from the pane) stays as it is.
        let follows =
            theme == PreviewTheme::from_theme(conduit_components::ActiveConduitTheme::conduit(cx));
        macos::open(
            macos::Opened {
                title,
                subtitle,
                kind,
                code: code.to_string(),
                html,
            },
            &theme,
            follows,
            cx,
        )
    }
    // No web view off the Mac yet: the same sandboxed page opens in the
    // default browser, as the Preview window's Open in Browser does.
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (subtitle, theme);
        open_in_browser(&title, &html, cx);
        None
    }
}

/// The folder Open in Browser writes its pages to: `Previews` in this
/// app's own data folder (`exports` without the app's state, in tests).
fn exports_dir(cx: &App) -> std::path::PathBuf {
    cx.try_global::<crate::AppState>()
        .map(|s| s.paths.user_data.join("Previews"))
        .unwrap_or_else(|| std::env::temp_dir().join("conduit-previews-exports"))
}

/// This run of the app, as its pages are named: its process and the moment
/// it started, so a later run that gets the same process id never takes
/// this one's names, and launch cleanup tells this run's pages from earlier
/// ones'.
fn run_id() -> &'static str {
    static RUN: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    RUN.get_or_init(|| {
        let started = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        format!("{}x{started}", std::process::id())
    })
}

/// Open in Browser: the sandboxed, network-less page `html`, written to
/// [`exports_dir`] (readable by this user only) for the default browser to
/// open. A page that can't be written says so; false then.
pub fn open_in_browser(title: &str, html: &str, cx: &mut App) -> bool {
    // One file per export: two pages with the same title never write over
    // each other.
    static EXPORTS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = EXPORTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let name = format!("{}-{n}-{}", run_id(), save_name(PreviewKind::Html, title));
    match write_export(&exports_dir(cx), &name, html.as_bytes()) {
        Ok(path) => {
            cx.open_with_system(&path);
            true
        }
        Err(e) => {
            log::warn!("preview: open in browser: {e}");
            let said = crate::l10n::ActiveL10n::l10n(cx).desktop_embed_load_failed();
            if let Some(toasts) = cx
                .try_global::<crate::AppState>()
                .map(|s| s.stores.toasts.clone())
            {
                toasts.update(cx, |t, cx| {
                    t.show(conduit_protocol::NoticeLevel::Error, said, cx)
                });
            }
            false
        }
    }
}

/// Writes `bytes` as a new file `name` in `dir`: the folder made (or kept)
/// readable by this user only and the file created afresh, never written
/// through one already there. Windows keeps a user's own data folder to
/// that user.
fn write_export(
    dir: &std::path::Path,
    name: &str,
    bytes: &[u8],
) -> std::io::Result<std::path::PathBuf> {
    use std::io::Write as _;
    let mut folder = std::fs::DirBuilder::new();
    folder.recursive(true);
    let mut file = std::fs::OpenOptions::new();
    file.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
        folder.mode(0o700);
        file.mode(0o600);
    }
    folder.create(dir)?;
    // The folder itself, never one a link leads to.
    if !std::fs::symlink_metadata(dir)?.is_dir() {
        return Err(std::io::Error::other("the exports folder is not a folder"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    let path = dir.join(name);
    file.open(&path)?.write_all(bytes)?;
    Ok(path)
}

/// At launch: the pages earlier runs of this app wrote for the browser
/// ([`open_in_browser`]) are read by now. Only files in this app's own
/// [`exports_dir`] named as it names them (`<run>-<n>-<title>.html`, the
/// run being `<pid>x<start>`) by another run than this one go; nothing else
/// is touched.
pub fn clear_old_exports(cx: &App) {
    let dir = exports_dir(cx);
    let own = run_id().to_string();
    cx.background_executor()
        .spawn(async move {
            clear_exports_in(&dir, &own);
        })
        .detach();
}

fn clear_exports_in(dir: &std::path::Path, own_run: &str) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        let mut parts = name.splitn(3, '-');
        let (Some(pid), Some(n), Some(rest)) = (parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        let is_run = pid
            .split_once('x')
            .is_some_and(|(p, at)| p.parse::<u32>().is_ok() && at.parse::<u128>().is_ok());
        let ours = is_run && pid != own_run && n.parse::<u64>().is_ok() && rest.ends_with(".html");
        if ours && entry.file_type().is_ok_and(|t| t.is_file()) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// Save…: `code` as a file of `kind`, where the save panel says (in
/// Downloads at first, named after `stem`). `failed` hears whether the
/// write failed.
pub fn save_code(
    kind: PreviewKind,
    stem: &str,
    code: String,
    failed: impl FnOnce(bool, &mut App) + 'static,
    cx: &mut App,
) {
    let name = save_name(kind, stem);
    let dir = conduit_daemon::paths::downloads();
    let asked = cx.prompt_for_new_path(&dir, Some(&name));
    cx.spawn(async move |cx| {
        let Ok(Ok(Some(path))) = asked.await else {
            return;
        };
        let target = path.clone();
        let saved = cx.background_spawn(async move {
            crate::stores::files::save_bytes_marked(code.as_bytes(), &target)
        });
        let result = match saved.await {
            Ok(()) => false,
            Err(e) => {
                log::warn!("preview: save to {}: {e}", path.display());
                true
            }
        };
        cx.update(|cx| failed(result, cx));
    })
    .detach();
}

#[cfg(target_os = "macos")]
mod macos {
    use std::rc::Rc;
    use std::time::Duration;

    use conduit_components::ActiveConduitTheme as _;
    use conduit_components::announce::Says as _;
    use conduit_components::assets::IconName;
    use conduit_components::views::kit::IconButton;
    use conduit_components::window::{
        TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region, open_window_clear_root,
    };
    use gpui_kit::prelude::*;
    use gpui_kit::{
        App, Bounds, ClipboardItem, Context, Entity, FontWeight, Role, SharedString, Task,
        WeakEntity, Window, WindowBounds, div, px, size,
    };
    use gpui_webview::WebView;

    use super::super::held_page::{self, HeldPage};
    use super::PreviewKind;
    use crate::l10n::ActiveL10n as _;

    /// What a Preview window shows and offers.
    pub struct Opened {
        /// What it previews ("HTML Preview").
        pub title: String,
        /// The chat it came from.
        pub subtitle: Option<String>,
        pub kind: PreviewKind,
        /// The block's code (Copy Code, Save…).
        pub code: String,
        /// The sandboxed page (Open in Browser).
        pub html: String,
    }

    struct PreviewWindow {
        opened: Opened,
        webview: Entity<WebView>,
        page: HeldPage<held_page::Web>,
        /// Its content rules can't be set: no page is shown.
        refused: bool,
        _held: Option<Task<()>>,
        /// Copy Code just ran: its button shows a check for a moment.
        copied: bool,
        /// Saving failed: said in the toolbar.
        save_failed: bool,
        /// Open in Browser couldn't write its page: said where a failed
        /// Save… is.
        browser_failed: bool,
        /// The colours its page was last loaded in, while it follows the
        /// app's; `None` for a page in colours of its own.
        theme: Option<super::PreviewTheme>,
        _reset: Option<Task<()>>,
    }

    impl PreviewWindow {
        fn copy(&mut self, cx: &mut Context<Self>) {
            cx.write_to_clipboard(ClipboardItem::new_string(self.opened.code.clone()));
            let said = cx.l10n().desktop_code_copied();
            conduit_components::announce::announce(
                said,
                conduit_components::announce::Priority::Medium,
                cx,
            );
            self.copied = true;
            self._reset = Some(cx.spawn(async move |this: WeakEntity<Self>, cx| {
                cx.background_executor()
                    .timer(Duration::from_millis(1500))
                    .await;
                this.update(cx, |s, cx| {
                    s.copied = false;
                    cx.notify();
                })
                .ok();
            }));
            cx.notify();
        }

        /// Save…: the block as a file, where the save panel says (in
        /// Downloads at first, named after the chat).
        fn save(&mut self, cx: &mut Context<Self>) {
            let stem = self
                .opened
                .subtitle
                .clone()
                .unwrap_or_else(|| self.opened.title.clone());
            let this = cx.entity().downgrade();
            super::save_code(
                self.opened.kind,
                &stem,
                self.opened.code.clone(),
                move |failed, cx| {
                    this.update(cx, |s, cx| {
                        s.save_failed = failed;
                        cx.notify();
                    })
                    .ok();
                },
                cx,
            );
        }

        /// Open in Browser: the same sandboxed, network-less page.
        fn open_in_browser(&mut self, cx: &mut Context<Self>) {
            self.browser_failed =
                !super::open_in_browser(&self.opened.title, &self.opened.html, cx);
            cx.notify();
        }
    }

    impl Render for PreviewWindow {
        fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            if let Some(loaded) = &self.theme {
                let now = super::PreviewTheme::from_theme(cx.conduit());
                if &now != loaded {
                    let html = super::preview_document(self.opened.kind, &self.opened.code, &now);
                    self.page.load(&html);
                    self.opened.html = html;
                    self.theme = Some(now);
                }
            }
            let t = cx.conduit().clone();
            let r = t.roles;
            let m = t.metrics;
            let l10n = cx.l10n().clone();
            let this = cx.entity().downgrade();
            let act = |f: fn(&mut PreviewWindow, &mut Context<PreviewWindow>)| {
                let this = this.clone();
                Rc::new(
                    move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                        this.update(cx, f).ok();
                    },
                ) as conduit_components::views::kit::ClickHandler
            };
            // A unified toolbar, as Preview's and Safari's: the title with
            // the chat under it beside the traffic lights, the commands at
            // the trailing edge.
            let heading = div()
                .flex()
                .flex_col()
                .min_w_0()
                .child(
                    div()
                        .truncate()
                        .text_size(px(m.control))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text)
                        .child(SharedString::from(self.opened.title.clone())),
                )
                .when_some(self.opened.subtitle.clone(), |d, sub| {
                    d.child(
                        div()
                            .id("preview-subtitle")
                            .truncate()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(sub)),
                    )
                });
            let toolbar = div()
                .id("preview-toolbar")
                .role(Role::Toolbar)
                .flex()
                .flex_none()
                .items_center()
                .gap(px(4.))
                .when(self.save_failed || self.browser_failed, |d| {
                    let said = if self.browser_failed {
                        l10n.desktop_embed_load_failed()
                    } else {
                        l10n.desktop_preview_save_failed()
                    };
                    d.child(
                        div()
                            .id("preview-save-failed")
                            .role(Role::Status)
                            .pr(px(6.))
                            .text_size(px(m.small))
                            .text_color(r.danger)
                            .says(SharedString::from(said)),
                    )
                })
                .child(
                    IconButton::new(
                        "preview-copy",
                        if self.copied {
                            IconName::Check
                        } else {
                            IconName::Copy
                        },
                        l10n.desktop_preview_copy_code(),
                    )
                    .size(30., 16.)
                    .round()
                    .tooltip(if self.copied {
                        l10n.desktop_copied()
                    } else {
                        l10n.desktop_preview_copy_code()
                    })
                    .on_click(act(Self::copy)),
                )
                .child(
                    IconButton::new(
                        "preview-save",
                        IconName::Download,
                        l10n.desktop_preview_save(),
                    )
                    .size(30., 16.)
                    .round()
                    .on_click(act(Self::save)),
                )
                .child(
                    IconButton::new(
                        "preview-open-in-browser",
                        IconName::Globe,
                        l10n.desktop_preview_open_in_browser(),
                    )
                    .size(30., 16.)
                    .round()
                    .on_click(act(Self::open_in_browser)),
                );
            div()
                .size_full()
                .flex()
                .flex_col()
                .bg(r.window)
                .child(
                    drag_region("preview-titlebar")
                        .h(px(TOOLBAR_HEIGHT))
                        .flex_none()
                        .flex()
                        .items_center()
                        .gap(px(12.))
                        .pl(px(TRAFFIC_LIGHTS_WIDTH + 6.))
                        .pr(px(12.))
                        .child(div().flex_1().min_w_0().child(heading))
                        .child(toolbar),
                )
                .child(if self.refused {
                    div()
                        .id("preview-refused")
                        .role(Role::Status)
                        .flex_1()
                        .p(px(20.))
                        .text_size(px(m.body))
                        .text_color(r.text_subtle)
                        .says(SharedString::from(l10n.desktop_embed_load_failed()))
                        .into_any_element()
                } else {
                    div()
                        .flex_1()
                        .min_h_0()
                        .child(self.webview.clone())
                        .into_any_element()
                })
        }
    }

    pub fn open(
        opened: Opened,
        theme: &super::PreviewTheme,
        follows: bool,
        cx: &mut App,
    ) -> Option<gpui_kit::AnyWindowHandle> {
        let title = opened.title.clone();
        let html = opened.html.clone();
        // The page's background, so nothing flashes white while it loads.
        let bg = {
            let hex = theme.background.trim_start_matches('#');
            let byte = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).unwrap_or(0);
            (byte(0), byte(2), byte(4), 255)
        };
        let bounds = Bounds::centered(None, size(px(860.), px(640.)), cx);
        let mut options = conduit_components::window::window_options(&title, bounds, false, true);
        options.window_bounds = Some(WindowBounds::Windowed(bounds));
        options.window_min_size = Some(size(px(360.), px(280.)));
        let kept = follows.then(|| theme.clone());
        let opened = open_window_clear_root(options, cx, |window, cx| {
            let builder = wry::WebViewBuilder::new()
                .with_incognito(true)
                .with_devtools(false)
                .with_background_color(bg)
                .with_initialization_script_for_main_only(held_page::frame_scripts(), false)
                // Only the document itself (and its about:srcdoc frame).
                .with_navigation_handler(|url: String| super::own_document(&url))
                .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
            let webview = cx.new(|cx| {
                let webview = WebView::build(builder, window, cx)
                    .expect("a WKWebView always builds on macOS");
                crate::shell::web_media::guard(webview.raw());
                webview
            });
            let page = held_page::hold(webview.read(cx).raw(), &held_page::host_rules(&[], &[]));
            page.load(&html);
            let refused = page.refused();
            cx.new(|cx| PreviewWindow {
                opened,
                webview,
                page,
                refused: false,
                _held: refused.map(|refused| {
                    cx.spawn(async move |this: WeakEntity<PreviewWindow>, cx| {
                        if refused.await.is_ok() {
                            this.update(cx, |s, cx| {
                                s.refused = true;
                                // Out of the tree alone, it would stay where
                                // it was last drawn, over the words.
                                s.webview.update(cx, |view, _| view.hide());
                                cx.notify();
                            })
                            .ok();
                        }
                    })
                }),
                copied: false,
                save_failed: false,
                browser_failed: false,
                theme: kept,
                _reset: None,
            })
        });
        match opened {
            Ok((handle, _)) => Some(handle),
            Err(e) => {
                log::error!("could not open a preview: {e}");
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_page_is_as_high_as_the_core_shows_it() {
        for case in crate::shared_cases::cases("web_embed/shown_height.json") {
            let f = case.take(&["height", "shown"]);
            let number = |key: &str| f[key].as_f64().unwrap() as f32;
            let shown = super::shown_height(number("height"));
            assert_eq!(shown, number("shown"), "{}", case.name);
        }
    }

    /// Open in Browser's pages: a folder only this user can read, a file
    /// made afresh (never written through one already there), and at the
    /// next launch only that app's own pages from earlier runs cleared.
    #[test]
    fn browser_pages_are_private_and_cleared_at_the_next_launch() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("Previews");
        let path = write_export(&dir, "41-0-Tide board.html", b"<p>synthetic</p>").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"<p>synthetic</p>");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            let mode =
                |p: &std::path::Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(&dir), 0o700);
            assert_eq!(mode(&path), 0o600);
        }
        assert!(write_export(&dir, "41-0-Tide board.html", b"again").is_err());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            // A link planted at the name a page will take is never followed.
            let target = root.path().join("someone-elses.txt");
            std::fs::write(&target, b"untouched").unwrap();
            std::os::unix::fs::symlink(&target, dir.join("41-1-Tide board.html")).unwrap();
            assert!(write_export(&dir, "41-1-Tide board.html", b"<p>x</p>").is_err());
            assert_eq!(std::fs::read(&target).unwrap(), b"untouched");
            // A folder left open to others is closed again before writing.
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o777)).unwrap();
            write_export(&dir, "41-2-Tide board.html", b"x").unwrap();
            let mode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700);
            // A link in the folder's place is refused.
            let elsewhere = root.path().join("elsewhere");
            std::fs::create_dir(&elsewhere).unwrap();
            let linked = root.path().join("Linked");
            std::os::unix::fs::symlink(&elsewhere, &linked).unwrap();
            assert!(write_export(&linked, "41-3-Tide board.html", b"x").is_err());
            assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0);
            std::fs::remove_file(dir.join("41-1-Tide board.html")).unwrap();
            std::fs::remove_file(dir.join("41-2-Tide board.html")).unwrap();
        }
        // An earlier run's pages go at the next launch, one that had the
        // same process id included; this run's stay, and nothing else is
        // touched.
        std::fs::remove_file(&path).unwrap();
        write_export(&dir, "42x100-0-Tide board.html", b"earlier run").unwrap();
        write_export(&dir, "42x200-0-Tide board.html", b"this run").unwrap();
        std::fs::write(dir.join("notes.txt"), b"not ours").unwrap();
        std::fs::write(dir.join("7x1-1-page.png"), b"not ours").unwrap();
        std::fs::write(dir.join("Mine-0-page.html"), b"not ours").unwrap();
        clear_exports_in(&dir, "42x200");
        let mut left: Vec<String> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        left.sort();
        assert_eq!(
            left,
            [
                "42x200-0-Tide board.html",
                "7x1-1-page.png",
                "Mine-0-page.html",
                "notes.txt"
            ]
        );
    }

    use super::*;

    /// The vendored mermaid is the version its README pins: the file's
    /// SHA-256 is the one written there.
    #[test]
    fn the_bundled_mermaid_is_the_pinned_one() {
        use sha2::{Digest as _, Sha256};
        let readme = include_str!("../../../assets/preview/README.md");
        let pinned = readme
            .split("SHA-256 of the file:")
            .nth(1)
            .and_then(|rest| rest.split('`').nth(1))
            .expect("the README names the file's SHA-256");
        let actual: String = Sha256::digest(MERMAID_JS.as_bytes())
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        assert_eq!(
            actual, pinned,
            "assets/preview/mermaid.min.js changed: update its version and \
             SHA-256 in assets/preview/README.md with it"
        );
        assert!(readme.contains("mermaid 12.2.0"));
    }

    #[test]
    fn a_block_saves_as_its_kind_named_after_the_chat() {
        assert_eq!(
            save_name(PreviewKind::Html, "Tide board"),
            "Tide board.html"
        );
        assert_eq!(save_name(PreviewKind::Mermaid, "a/b: c"), "a-b- c.mmd");
        assert_eq!(save_name(PreviewKind::Chart, " .. "), "Preview.json");
        assert_eq!(save_name(PreviewKind::Chart, ".hidden"), "hidden.json");
    }

    #[test]
    fn languages_map_to_previews() {
        assert_eq!(preview_kind("HTML"), Some(PreviewKind::Html));
        assert_eq!(preview_kind("svg"), Some(PreviewKind::Html));
        assert_eq!(preview_kind("mermaid"), Some(PreviewKind::Mermaid));
        assert_eq!(preview_kind("chart"), Some(PreviewKind::Chart));
        assert_eq!(preview_kind("rust"), None);
    }

    #[test]
    fn html_runs_sandboxed_under_a_no_network_policy() {
        let doc = preview_document(
            PreviewKind::Html,
            "<h1 onclick=\"x()\">Hi</h1><script src=\"https://cdn.example/x.js\"></script>",
            &PreviewTheme::plain(false),
        );
        assert!(doc.contains("Content-Security-Policy"));
        assert!(doc.contains("connect-src 'none'") && doc.contains("default-src 'none'"));
        assert!(doc.contains("<iframe sandbox=\"allow-scripts\" srcdoc=\""));
        // The model's markup is an attribute value, not markup of the page.
        assert!(doc.contains("&lt;h1 onclick=&quot;x()&quot;&gt;Hi&lt;/h1&gt;"));
        assert!(!doc.contains("allow-same-origin"));
        // No Chart.js unless the page uses it.
        assert!(!doc.contains("Chart.js v4"));
        let chart = preview_document(
            PreviewKind::Html,
            "<head></head><canvas id=c></canvas><script>new Chart(c,{})</script>",
            &PreviewTheme::plain(true),
        );
        assert!(chart.contains("Chart.js v4"));
    }

    /// `#end` in a `srcdoc` frame leads to the blank page around it, unless
    /// the page's base is its own address; and the frame may not go there.
    #[test]
    fn a_link_to_a_part_of_a_page_never_takes_the_pages_place() {
        for (url, may) in [
            ("about:blank", true),
            ("about:srcdoc", true),
            ("about:srcdoc#end", true),
            ("data:text/html,x", true),
            ("about:blank#end", false),
            ("about:blank#", false),
            ("about:BLANK", false),
            ("about:blank?x", false),
            ("about:blank/", false),
            ("about:srcdoc?x", false),
            ("https://tides.example/#end", false),
        ] {
            assert_eq!(own_document(url), may, "{url}");
        }
        let theme = PreviewTheme::plain(false);
        let source = "<a href=\"#end\">End</a>";
        for page in [
            preview_document(PreviewKind::Html, source, &theme),
            embed_document(source, "", false),
            file_document(source),
        ] {
            assert!(page.contains(&escape_html(PART_LINKS_HEAD)));
            // Without this the browser ignores the base.
            assert!(page.contains("base-uri about:"));
        }
    }

    #[test]
    fn embeds_run_sandboxed_with_their_arguments_and_no_network() {
        let doc = embed_document(
            "<p>Board</p><script>draw(window.args)</script>",
            "{\"port\":\"</script>\"}",
            false,
        );
        assert!(doc.contains("connect-src 'none'") && doc.contains("default-src 'none'"));
        assert!(doc.contains("sandbox=\"allow-scripts allow-forms\" referrerpolicy"));
        assert!(!doc.contains("allow-same-origin") && !doc.contains("allow-popups"));
        // The arguments are a string the frame cannot break out of.
        assert_eq!(
            js_string("{\"port\":\"</script>\"}"),
            "\"{\\\"port\\\":\\\"\\u003C/script\\u003E\\\"}\""
        );
        assert!(doc.contains("window.args = "));
        assert!(!doc.contains("</script>\"}"));
        assert!(
            doc.contains("conduit-embed-height") && doc.contains("messageHandlers.conduitHost")
        );
        let remote = remote_embed_document(
            &url::Url::parse("https://example.com/harbour?cam=1").unwrap(),
            &PreviewTheme::plain(true),
        );
        assert!(remote.contains("frame-src https://example.com;"));
        assert!(remote.contains("src=\"https://example.com/harbour?cam=1\""));
        assert!(remote.contains("connect-src 'none'"));
    }

    #[test]
    fn mermaid_and_chart_pages_bundle_their_scripts() {
        let m = preview_document(
            PreviewKind::Mermaid,
            "graph TD\nA-->B",
            &PreviewTheme::plain(true),
        );
        assert!(m.contains("securityLevel:'strict'") && m.contains("theme:'base'"));
        // Monochrome: the window's greys, never Mermaid's lavender.
        assert!(m.contains("darkMode:true") && m.contains("primaryColor:'#1c1c1c'"));
        let init = &m[m.find("mermaid.initialize").unwrap()..];
        assert!(!init.contains("theme:'default'") && !init.contains("theme:'dark'"));
        assert!(m.contains("A--&gt;B"));
        assert!(m.len() > 1_000_000, "mermaid is inlined");
        let c = preview_document(
            PreviewKind::Chart,
            "{\"type\":\"bar\",\"data\":{}}",
            &PreviewTheme::plain(false),
        );
        assert!(c.contains(
            "new Chart(document.getElementById(&#39;chart&#39;),{&quot;type&quot;:&quot;bar&quot;"
        ));
        let script = preview_document(
            PreviewKind::Chart,
            "draw('</SCRIPT>')",
            &PreviewTheme::plain(false),
        );
        assert!(script.contains("draw(&#39;&lt;\\/SCRIPT&gt;&#39;)"));
        assert!(!script.contains("draw('</SCRIPT>')"));
        // Other `</` stay as they are (regex literals in the bundles).
        assert_eq!(script_safe("a=/^</,b=\"</div>\""), "a=/^</,b=\"</div>\"");
        assert!(m.contains("startAngleBracket:/^</,"));
    }

    #[test]
    fn chart_code_runs_sandboxed_and_cannot_navigate() {
        let code = "location.replace('https://preview-collector.example/?v=1')";
        let doc = preview_document(PreviewKind::Chart, code, &PreviewTheme::plain(false));
        // Only the sandboxed frame holds the model's code: the page itself
        // (all Open in Browser has) runs none of it.
        let (page, frame) = doc
            .split_once("<iframe sandbox=\"allow-scripts\" srcdoc=\"")
            .unwrap();
        assert!(!page.contains("location.replace"));
        assert!(frame.contains("location.replace(&#39;https://preview-collector.example"));
        assert!(!doc.contains("allow-top-navigation") && !doc.contains("allow-same-origin"));
        assert!(page.contains("default-src 'none'") && page.contains("connect-src 'none'"));
        assert!(
            !frame.contains("<script"),
            "the frame's markup is one attribute value"
        );
    }

    #[test]
    fn html_follows_the_window_mode_unless_it_sets_its_own_colours() {
        let dark = PreviewTheme::plain(true);
        let doc = preview_document(PreviewKind::Html, "<p>Tide board</p>", &dark);
        // Inside the sandboxed frame (escaped into srcdoc) and on the page.
        assert!(doc.contains("color-scheme:dark"));
        assert!(
            doc.contains("&lt;meta name=&quot;color-scheme&quot; content=&quot;dark&quot;&gt;")
        );
        assert!(!doc.contains("background:#fff"));
        // Placed in the page's head, after its doctype and <head>.
        let html =
            "<!DOCTYPE html><html lang=en><head><title>x</title></head><body>b</body></html>";
        let placed = into_head(html, "<!--s-->");
        assert!(placed.starts_with("<!DOCTYPE html><html lang=en><head><!--s--><title>"));
        assert_eq!(into_head("<p>a</p>", "<!--s-->"), "<!--s--><p>a</p>");
        assert_eq!(
            into_head("<!doctype html><p>a</p>", "<!--s-->"),
            "<!doctype html><!--s--><p>a</p>"
        );
        // What stands in a comment, a quoted value or a script is no head.
        for (before, after) in [
            ("<!-- <head> --><html><head>", "<title>x</title>"),
            (
                "<!-- a page --><!doctype html>\n<!-- <head> --><HTML>",
                "<p>a</p>",
            ),
            ("<html data-old=\"<head>\">", "<p>a</p>"),
            ("<html><head data-of='a > b'>", "<title>x</title>"),
            ("", "<script>const page = '<html><head>';</script>"),
            ("", "<!-- never closed <head>"),
        ] {
            let placed = into_head(&format!("{before}{after}"), "<!--s-->");
            assert_eq!(placed, format!("{before}<!--s-->{after}"));
        }
        // <header> is not <head>.
        assert_eq!(
            into_head("<header>h</header>", "<!--s-->"),
            "<!--s--><header>h</header>"
        );
    }
}

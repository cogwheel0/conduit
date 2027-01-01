//! `--fixture plain-http`: what web views load over plain http, in real ones, in a real
//! window ([`crate::shell::web_gate`]).
//!
//! A sign-in window's web view loads a page and its parts. The four kinds whose pages a
//! model, a tool or a server writes load none of that: a page a model made, one a tool
//! gave by its address, an MCP App that declares the host, and a port preview. Each also
//! has a picture at 127.0.0.1, which it does load, so its page did run.
//!
//! The program is not in a bundle, where macOS lets every web view load plain http, as
//! with the bundle's key. The address they are kept from leads back to this Mac, in a
//! spelling the rule does not except: nothing leaves it.
//!
//! Prints `FIXTURE plain-http <json>` (what came) and `FIXTURE passed` or
//! `FIXTURE FAILED`; `tests/plain_http.rs` runs it. Its window may be behind others.

use std::rc::Rc;
use std::time::Duration;

use conduit_components::assets::ConduitAssets;
use conduit_components::window as cw;
use conduit_protocol::ArtifactDocument;
use gpui_kit::prelude::*;
use gpui_kit::{App, AsyncApp, Bounds, Context, Entity, Window, div, px, size};
use serde_json::json;

use crate::chart_page_fixture::{Came, always_seen, serve, stay_awake};
use crate::shell::web_gate;
use crate::views::chat::held_page::{HeldPage, Web};
use crate::views::chat::inline_web::InlineWebView;
use crate::views::chat::web_guard::Guard;
use crate::views::side_pane::page_view;

/// The kinds that load no plain http.
const SHUT: [&str; 4] = ["model", "tool", "app", "port"];
/// What each tries.
const PARTS: [&str; 7] = [
    "picture", "script", "style", "frame", "asked", "moved", "socket",
];

pub fn requested(args: &[String]) -> bool {
    crate::scripted::value(args, "--fixture").is_some_and(|m| m == "plain-http")
}

/// The server here, by an address every web view may load from, and by one that only a
/// sign-in may.
#[derive(Clone)]
struct Server {
    near: String,
    far: String,
}

impl Server {
    /// A page of `kind` that tries each of [`PARTS`].
    fn page(&self, kind: &str) -> String {
        let (near, far) = (&self.near, format!("{}/{kind}", self.far));
        let socket = far.replacen("http", "ws", 1);
        format!(
            "<!doctype html><link rel=stylesheet href='{far}/style'>\
             <img src='{far}/picture'><script src='{far}/script'></script>\
             <iframe src='{far}/frame'></iframe><img src='{near}/{kind}/near'>\
             <script>fetch('{far}/asked').catch(() => {{}});\
             new Image().src = '{far}/moved'; new WebSocket('{socket}/socket');</script>"
        )
    }
}

/// Kept as long as the window: a page that is dropped loads nothing.
#[derive(Default)]
struct FixtureView {
    inline: Vec<Rc<InlineWebView>>,
    guards: Vec<Guard>,
    windowed: Vec<Entity<gpui_webview::WebView>>,
    held: Vec<HeldPage<Web>>,
}

impl Render for FixtureView {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full()
    }
}

fn builder() -> wry::WebViewBuilder<'static> {
    wry::WebViewBuilder::new().with_incognito(true)
}

impl FixtureView {
    fn open(server: &Server, window: &mut Window, cx: &mut Context<Self>) -> Option<Self> {
        let mut this = Self::default();
        let base = format!("{}/model/", server.near);
        let page = ArtifactDocument {
            html: server.page("model"),
            base_url: base.clone(),
            hosts: vec![],
            any_site: true,
            frame_scripts: String::new(),
            content_rules: None,
            loads_other_sites: false,
            web_address: base,
            page_id: "page".into(),
        };
        let (made, guard) = page_view(&page, None, false, |_| {}, |_| {}, window)?;
        this.guards.push(guard);
        this.inline.push(made);

        // As an embed's: the address in a frame, in a page of the app's.
        let tool = InlineWebView::new(builder(), window)?;
        tool.load(&format!(
            "{}<iframe src='{}/tool/page'></iframe>",
            server.page("tool"),
            server.far
        ));
        this.inline.push(tool);

        let hosts = [server.near.clone(), server.far.clone()];
        let app = InlineWebView::held(builder(), window, &hosts, &hosts)?;
        app.load(&server.page("app"));
        this.inline.push(app);
        this.inline.iter().for_each(|view| always_seen(view));

        // A port preview goes to an address; a page of it has the parts.
        for address in [true, false] {
            let view = Self::windowed(window, cx);
            let held = web_gate::shut(view.read(cx).raw());
            match address {
                true => held.go(&format!("{}/port/page", server.far)),
                false => held.load(&server.page("port")),
            }
            this.held.push(held);
            this.windowed.push(view);
        }

        for address in [true, false] {
            let view = Self::windowed(window, cx);
            web_gate::for_sign_in(view.read(cx).raw());
            let _ = match address {
                true => view
                    .read(cx)
                    .raw()
                    .load_url(&format!("{}/sign-in/page", server.far)),
                false => view.read(cx).raw().load_html(&server.page("sign-in")),
            };
            this.windowed.push(view);
        }
        Some(this)
    }

    fn windowed(window: &mut Window, cx: &mut Context<Self>) -> Entity<gpui_webview::WebView> {
        cx.new(|cx| {
            gpui_webview::WebView::build(builder(), window, cx)
                .expect("a WKWebView always builds on macOS")
        })
    }
}

/// Whether `path` was asked for.
fn has(came: &Came, path: &str) -> bool {
    let line = format!("GET /{path} ");
    came.lock().unwrap().iter().any(|l| l.starts_with(&line))
}

pub fn run() {
    stay_awake();
    let (port, came) = serve().expect("a free port");
    let server = Server {
        near: format!("http://127.0.0.1:{port}"),
        far: format!("http://[::ffff:7f00:1]:{port}"),
    };
    let app = gpui_kit::application().with_assets(ConduitAssets);
    app.run(move |cx: &mut App| {
        gpui_kit::init(cx);
        let bounds = Bounds::centered(None, size(px(640.), px(480.)), cx);
        let options = cw::window_options("Conduit plain http fixture", bounds, true, true);
        let opened = cw::open_window_clear_root(options, cx, |window, cx| {
            cx.new(|cx| FixtureView::open(&server, window, cx).unwrap_or_default())
        });
        if opened.is_err() {
            println!("FIXTURE FAILED no window");
            cx.quit();
            return;
        }
        cx.spawn(async move |cx: &mut AsyncApp| {
            let wanted: Vec<String> = (PARTS.iter().chain(&["page", "near"]))
                .map(|part| format!("sign-in/{part}"))
                .chain(SHUT.iter().map(|kind| format!("{kind}/near")))
                .collect();
            let missing = || -> Vec<&String> { wanted.iter().filter(|p| !has(&came, p)).collect() };
            let clock = cx.background_executor().clone();
            for _ in 0..200 {
                if missing().is_empty() {
                    break;
                }
                clock.timer(Duration::from_millis(100)).await;
            }
            // What they try beside it has come by then, if it comes at all.
            clock.timer(Duration::from_secs(2)).await;
            let past: Vec<String> = (SHUT.iter())
                .flat_map(|kind| {
                    PARTS
                        .iter()
                        .chain(&["page"])
                        .map(move |p| format!("{kind}/{p}"))
                })
                .filter(|path| has(&came, path))
                .collect();
            let passed = missing().is_empty() && past.is_empty();
            println!(
                "FIXTURE plain-http {}",
                json!({"missing": missing(), "past": past, "came": *came.lock().unwrap()})
            );
            println!("FIXTURE {}", if passed { "passed" } else { "FAILED" });
            cx.update(|cx| cx.quit());
        })
        .detach();
    });
}

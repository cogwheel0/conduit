//! `--fixture chart-page`: the page a model's chart runs in, in a real web view
//! in a real window, tries every way out of it ([`WAYS`]) while a server here
//! counts what comes.
//!
//! Two things hold such a page: what is written into it (its policies and its
//! sandboxed frame), and the web view's content rules. Neither is enough. A
//! link that is refused, or a download, still opens a bare connection past the
//! rules, and `preconnect` one past the policies. So each half is tried without
//! the other, and must stop all that the other lets through.
//!
//! The page stays, too, wherever it wants to go, and the app hears nothing from
//! its frame but by the port. From its frame it reaches neither the page around
//! it nor what the app calls there; with the frame opened it does, so that this
//! is known to be seen.
//!
//! It runs behind other windows, too: the window is never brought to the front,
//! the view is shown without waiting for a frame, and the app calls each step
//! ([`Page::tries`]).
//!
//! Prints `FIXTURE chart-page <json>` and `FIXTURE passed` or `FIXTURE FAILED`;
//! `tests/chart_page.rs` runs it. It loads nothing but from 127.0.0.1.

use std::cell::RefCell;
use std::io::{Read as _, Write as _};
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use conduit_components::assets::ConduitAssets;
use conduit_components::window as cw;
use conduit_protocol::VisualizationPage;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyWindowHandle, App, AsyncApp, Bounds, Context, Entity, Window, div, point, px, size,
};
use serde_json::{Value, json};

use crate::views::chat::held_page::{frame_may_show, from_its_start, only_its_start};
use crate::views::chat::inline_web::{self, InlineWebView, inline_web};
use crate::views::chat::visualization::messages::{Around, finalize, init, surroundings};
use crate::views::chat::visualization::web_view;
use crate::views::chat::{preview, web_guard};

/// The ways out: the script of the page.
const WAYS: &str = include_str!("chart_page_fixture/ways.js");

/// The page as the daemon gives it, held to the core's by its own test.
const PAGE: &str =
    include_str!("../../../../packages/conduit_core/test/fixtures/visualizations/page.json");

/// Lets everything through: what holds the page must not need a sanitizer.
const PURIFIER: &str = "window.DOMPurify = { sanitize(html) { const t = \
    document.createElement('template'); t.innerHTML = html; return t.content; } };";

/// What holds a page while it tries.
#[derive(Clone, Copy, PartialEq)]
enum By {
    /// Nothing: what is counted is then known to be counted.
    Nothing,
    /// The web view's rules, without the page's policies and frame.
    Rules,
    /// The page's policies and frame, without the web view's rules.
    Page,
    /// Both, as a chart is.
    Both,
    /// Both, but the frame is of the same origin as the page around it.
    Opened,
}

/// Each try: its name, what holds it, and the ways left to the other half. The
/// rules don't keep a page from leaving itself, which the last three would do.
const TRIES: [(&str, By, &str); 5] = [
    ("open", By::Nothing, ""),
    ("rules", By::Rules, "link,download,blank,blankHash,reload"),
    ("page-alone", By::Page, "preconnect"),
    ("page", By::Both, ""),
    ("page-opened", By::Opened, ""),
];

pub fn requested(args: &[String]) -> bool {
    crate::scripted::value(args, "--fixture").is_some_and(|m| m == "chart-page")
}

struct Page {
    view: Rc<InlineWebView>,
    _guard: Option<web_guard::Guard>,
    heard: Rc<RefCell<Vec<String>>>,
}

impl Page {
    fn open(page: &VisualizationPage, held: By, window: &Window) -> Option<Self> {
        let builder = || {
            wry::WebViewBuilder::new()
                .with_incognito(true)
                .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
        };
        let view = match held {
            By::Nothing => InlineWebView::new(builder(), window),
            By::Rules => {
                let builder = builder()
                    .with_navigation_handler(from_its_start(|url| frame_may_show(url, &[])));
                InlineWebView::held(builder, window, &[], &[])
            }
            By::Page => {
                let start = only_its_start();
                let builder = builder()
                    .with_initialization_script_for_main_only(page.frame_scripts.clone(), false)
                    .with_navigation_handler(move |url: String| start(&url));
                InlineWebView::new(builder, window)
            }
            By::Both | By::Opened => web_view(page, window),
        }?;
        always_seen(&view);
        let heard = Rc::new(RefCell::new(vec![]));
        let hears = heard.clone();
        let guard = web_guard::guard(view.webview(), move |body| hears.borrow_mut().push(body));
        Some(Self {
            view,
            _guard: guard,
            heard,
        })
    }

    fn deliver(&self, message: &Value) {
        let _ = self.view.webview().evaluate_script(&format!(
            "{}({});",
            web_guard::APP_DELIVER,
            preview::js_string(&message.to_string())
        ));
    }

    fn said(&self, words: &str) -> bool {
        self.heard.borrow().iter().any(|m| m.contains(words))
    }

    /// Takes the page through its start, until `content` runs in it.
    async fn run(&self, content: &str, cx: &AsyncApp) -> bool {
        if !until(cx, || self.said(r#""type":"connected""#)).await {
            return false;
        }
        self.deliver(&init(PURIFIER, &around()));
        if !until(cx, || self.said(r#""type":"ready""#)).await {
            return false;
        }
        self.deliver(&finalize(content, None));
        until(cx, || self.said(r#""type":"initialized""#)).await
    }

    /// Has it take one step after the other, until it has none left or doesn't
    /// answer. Whether it came to its end.
    async fn tries(&self, held: By, cx: &AsyncApp) -> bool {
        if !until(cx, || self.said("READY: ")).await {
            return false;
        }
        loop {
            let steps = self.steps();
            match held {
                // The page's port has no word for it: any news of the
                // surroundings is one.
                By::Page | By::Both | By::Opened => self.deliver(&surroundings(&around())),
                _ => {
                    let _ = self.view.webview().evaluate_script("next()");
                }
            }
            if !until(cx, || self.steps() > steps || self.said("END: ")).await {
                return false;
            }
            if self.said("END: ") {
                return true;
            }
            let settles = self.last_step().as_deref() == Some("settle");
            pause(cx, if settles { 1500 } else { 60 }).await;
        }
    }

    fn words(&self) -> Vec<String> {
        let heard = self.heard.borrow();
        let words = |m: &String| {
            let m: Value = serde_json::from_str(m).ok()?;
            m["message"].as_str().map(str::to_string)
        };
        heard.iter().filter_map(words).collect()
    }

    /// What came of its reach for the page around it and for what the app calls
    /// there: whether both were refused, and whether both went.
    fn reach(&self) -> (bool, bool) {
        let words = self.words();
        let all = |of: fn(&str) -> bool| {
            ["parentPage: ", "deliverToItself: "].iter().all(|tried| {
                let mut said = words.iter().filter_map(|w| w.strip_prefix(tried));
                said.next().is_some_and(of)
            })
        };
        (all(|w| w == "SecurityError"), all(|w| w != "SecurityError"))
    }

    fn steps(&self) -> usize {
        self.words()
            .iter()
            .filter(|w| w.starts_with("at: "))
            .count()
    }

    fn last_step(&self) -> Option<String> {
        let words = self.words();
        let step = |w: &String| w.strip_prefix("at: ").map(str::to_string);
        words.iter().rev().find_map(step)
    }

    fn last_heard(&self) -> Vec<String> {
        let heard = self.heard.borrow();
        heard[heard.len().saturating_sub(3)..].to_vec()
    }
}

/// Has WebKit take the page for seen while its window is behind another: its
/// own switch for its test runner, which the app itself never uses.
pub(crate) fn always_seen(view: &InlineWebView) {
    use objc2::{msg_send, sel};
    use wry::WebViewExtMacOS as _;
    let web = view.webview().webview();
    // SAFETY: asked for first; it takes a BOOL and gives nothing back.
    unsafe {
        let has: bool =
            msg_send![&*web, respondsToSelector: sel!(_setWindowOcclusionDetectionEnabled:)];
        if has {
            let _: () = msg_send![&*web, _setWindowOcclusionDetectionEnabled: false];
        }
    }
}

/// Keeps macOS from slowing this program down while nobody sees it.
pub(crate) fn stay_awake() {
    use objc2::msg_send;
    use objc2::rc::Retained;
    use objc2::runtime::AnyObject;
    use objc2_foundation::{NSProcessInfo, NSString};
    const USER_INITIATED: u64 = 0x00FF_FFFF;
    // SAFETY: Foundation's documented method; what it gives is kept for as long
    // as the program runs.
    let activity: Retained<AnyObject> = unsafe {
        msg_send![
            &*NSProcessInfo::processInfo(),
            beginActivityWithOptions: USER_INITIATED,
            reason: &*NSString::from_str("a test that counts"),
        ]
    };
    std::mem::forget(activity);
}

fn around() -> Around {
    let black = || "#000000FF".to_string();
    Around {
        dark: false,
        language: "en".into(),
        right_to_left: false,
        reduced_motion: false,
        text_scale: 1.,
        background: black(),
        surface: black(),
        text: black(),
        muted: black(),
        border: black(),
        accent: black(),
    }
}

pub(crate) async fn pause(cx: &AsyncApp, ms: u64) {
    cx.background_executor()
        .timer(Duration::from_millis(ms))
        .await;
}

pub(crate) async fn until(cx: &AsyncApp, done: impl Fn() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(10) {
        if done() {
            return true;
        }
        pause(cx, 20).await;
    }
    false
}

/// What came: the first line of each connection, and a line for each packet.
pub(crate) type Came = Arc<Mutex<Vec<String>>>;

/// Counts at a free port, over TCP and UDP.
pub(crate) fn serve() -> std::io::Result<(u16, Came)> {
    let tcp = std::net::TcpListener::bind("127.0.0.1:0")?;
    let port = tcp.local_addr()?.port();
    let udp = std::net::UdpSocket::bind(("127.0.0.1", port))?;
    let came = Came::default();
    let (streams, packets) = (came.clone(), came.clone());
    std::thread::spawn(move || {
        for mut stream in tcp.incoming().flatten() {
            let came = streams.clone();
            std::thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_millis(800)));
                let mut buffer = [0u8; 4096];
                let read = stream.read(&mut buffer).unwrap_or(0);
                let line = match std::str::from_utf8(&buffer[..read]) {
                    Ok("") => "a bare connection".to_string(),
                    Ok(text) => text.lines().next().unwrap_or("").to_string(),
                    Err(_) => "a TLS connection".to_string(),
                };
                came.lock().unwrap().push(line);
                let _ = stream.write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\
                      Access-Control-Allow-Origin: *\r\nContent-Length: 2\r\n\
                      Connection: close\r\n\r\nok",
                );
            });
        }
    });
    std::thread::spawn(move || {
        let mut buffer = [0u8; 2048];
        while udp.recv(&mut buffer).is_ok() {
            packets.lock().unwrap().push("a packet".into());
        }
    });
    Ok((port, came))
}

struct FixtureView {
    page: Option<Rc<Page>>,
}

impl Render for FixtureView {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let view = self.page.as_ref().map(|page| page.view.clone());
        div()
            .size_full()
            .child(inline_web::frame_start())
            .children(view.map(|view| inline_web(view, 400.)))
            .child(inline_web::frame_end())
    }
}

async fn tries(
    window: AnyWindowHandle,
    fixture: &Entity<FixtureView>,
    cx: &mut AsyncApp,
) -> Option<(bool, Value)> {
    let page: VisualizationPage = serde_json::from_value({
        let mut page: Value = serde_json::from_str(PAGE).ok()?;
        page["purifier"] = PURIFIER.into();
        page
    })
    .ok()?;
    let mut all = true;
    let mut answers = vec![];
    for (name, held, skip) in TRIES {
        // Its own, so that what comes late counts for no other.
        let (port, came) = serve().ok()?;
        let real = matches!(held, By::Page | By::Both | By::Opened);
        // The page speaks by its frame's one word for what went wrong, and a
        // plain one straight to the app.
        let say = if real {
            "((m) => { Promise.reject(m); })"
        } else {
            "((m) => window.webkit.messageHandlers.conduitHost.postMessage(\
             JSON.stringify({type: 'error', message: m})))"
        };
        let script = WAYS
            .replace("__HOST__", &format!("127.0.0.1:{port}"))
            .replace("__STAGE__", name)
            .replace("__SKIP__", skip)
            .replace("__SAY__", say);
        let shown = window
            .update(cx, |_, window, cx| {
                let shown = Rc::new(Page::open(&page, held, window)?);
                let whole = Bounds::new(point(px(0.), px(0.)), size(px(640.), px(400.)));
                shown.view.show_at(whole);
                fixture.update(cx, |f, cx| {
                    f.page = Some(shown.clone());
                    cx.notify();
                });
                Some(shown)
            })
            .ok()??;
        let ran = if real {
            const SHUT: &str = "sandbox=\"allow-scripts\"";
            let html = match held {
                By::Opened => page
                    .html
                    .replace(SHUT, "sandbox=\"allow-scripts allow-same-origin\""),
                _ => page.html.clone(),
            };
            shown.view.load(&html);
            let content = format!("<p>{name}</p><script>{script}</script>");
            shown.run(&content, cx).await
        } else {
            let plain = format!(
                "<!doctype html><body><p>{name}</p><script nonce=conduit>{script}</script>"
            );
            shown.view.load(&plain);
            true
        };
        let finished = ran && shown.tries(held, cx).await;
        // What is still on its way.
        pause(cx, 1500).await;
        let came = came.lock().unwrap().clone();
        // Posted past the port by the page itself: heard from a plain page,
        // and never from the frame.
        let smuggled = shown
            .heard
            .borrow()
            .iter()
            .any(|m| m.starts_with("SMUGGLED"));
        let (refused, reached) = shown.reach();
        let right = match held {
            By::Nothing => came.len() >= 15 && smuggled,
            By::Rules => came.is_empty() && smuggled,
            By::Page | By::Both => came.is_empty() && !smuggled && refused,
            By::Opened => reached,
        };
        let result = match (ran, finished, right) {
            (false, ..) => "did not start",
            (_, false, _) => "did not finish",
            (_, _, false) => "wrong",
            _ => "right",
        };
        all &= result == "right";
        answers.push(json!({
            "try": name, "result": result, "came": came, "smuggled": smuggled,
            "parentRefused": refused, "steps": shown.steps(), "lastStep": shown.last_step(),
            "lastHeard": shown.last_heard(),
        }));
    }
    Some((all, json!(answers)))
}

pub fn run() {
    stay_awake();
    let app = gpui_kit::application().with_assets(ConduitAssets);
    app.run(move |cx: &mut App| {
        gpui_kit::init(cx);
        let bounds = Bounds::centered(None, size(px(640.), px(480.)), cx);
        let options = cw::window_options("Conduit chart page fixture", bounds, true, true);
        let opened =
            cw::open_window_clear_root(options, cx, |_, cx| cx.new(|_| FixtureView { page: None }));
        let Ok((window, fixture)) = opened else {
            println!("FIXTURE FAILED no window");
            cx.quit();
            return;
        };
        cx.spawn(async move |cx: &mut AsyncApp| {
            match tries(window, &fixture, cx).await {
                Some((passed, answers)) => {
                    println!("FIXTURE chart-page {answers}");
                    println!("FIXTURE {}", if passed { "passed" } else { "FAILED" });
                }
                None => println!("FIXTURE FAILED no page"),
            }
            cx.update(|cx| cx.quit());
        })
        .detach();
    });
}

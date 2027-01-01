//! `--fixture artifact-page`: a page a model made with Open WebUI's
//! `manage_artifact`, in the web view the side pane gives it, in a real window.
//! It may load from any site, so what it loads is not counted here. It must
//! not leave its place, reach the app past its port, or have anything saved
//! that nobody agreed to: it tries each ([`WAYS`]).
//!
//! What it asks to save comes as one message, which the daemon answers once the
//! user was asked (`OpenArtifactPage`, and `MadePage`'s own tests). Here nobody
//! is asked, so nothing may look saved.
//!
//! What it posts past its port goes to a handler of the test's own as well
//! ([`Witness`]), which takes it from any frame: so each was sent, and the app's
//! guard is what the app did not hear it by.
//!
//! First the same page without what holds it in its place, which it must be
//! able to leave: else the server here counts nothing.
//!
//! Prints `FIXTURE artifact-page <json>` and `FIXTURE passed` or
//! `FIXTURE FAILED`; `tests/artifact_page.rs` runs it. It loads nothing but from
//! 127.0.0.1, and its window may be behind others.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use conduit_components::assets::ConduitAssets;
use conduit_components::window as cw;
use conduit_protocol::ArtifactDocument;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyWindowHandle, App, AsyncApp, Bounds, Context, Entity, Window, div, point, px, size,
};
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2::{DefinedClass as _, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_foundation::{NSObject, NSObjectProtocol, NSString};
use objc2_web_kit::{WKScriptMessage, WKScriptMessageHandler, WKUserContentController};
use serde_json::{Value, json};
use wry::WebViewExtMacOS as _;

use crate::chart_page_fixture::{always_seen, pause, serve, stay_awake, until};
use crate::views::chat::inline_web::{self, InlineWebView, inline_web};
use crate::views::chat::{preview, web_guard};
use crate::views::side_pane::page_view;

const WAYS: &str = include_str!("artifact_page_fixture/ways.js");

/// The page as the daemon gives it, held to the core's by its own test.
const PAGE: &str =
    include_str!("../../../../packages/conduit_core/test/fixtures/artifacts/page.json");

/// Where [`PAGE`] has its files.
const FILES: &str = "artifact.example:4711";

/// What the page around the page says, straight to the app.
const HOST: &str = "from the host page";

pub fn requested(args: &[String]) -> bool {
    crate::scripted::value(args, "--fixture").is_some_and(|m| m == "artifact-page")
}

type Heard = Rc<RefCell<Vec<String>>>;

/// What a page posts past its port: each as it is sent, and by how it was.
const STRAYS: [&str; 3] = ["save from the page", "from the page", "from a frame inside"];

define_class!(
    /// Hears every frame, and whether it is the main one.
    // SAFETY: NSObject has no subclassing requirements and `Witness` does not
    // implement Drop.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Rc<RefCell<Vec<(bool, String)>>>]
    struct Witness;

    unsafe impl NSObjectProtocol for Witness {}

    unsafe impl WKScriptMessageHandler for Witness {
        #[unsafe(method(userContentController:didReceiveScriptMessage:))]
        fn did_receive(&self, _: &WKUserContentController, message: &WKScriptMessage) {
            // SAFETY: WebKit hands the handler a live message.
            let (main, body) = unsafe { (message.frameInfo().isMainFrame(), message.body()) };
            if let Ok(body) = body.downcast::<NSString>() {
                self.ivars().borrow_mut().push((main, body.to_string()));
            }
        }
    }
);

impl Witness {
    fn beside(view: &InlineWebView) -> Option<Retained<Self>> {
        let this = Self::alloc(MainThreadMarker::new()?).set_ivars(Default::default());
        // SAFETY: NSObject's designated initializer, then a main-thread WebKit
        // call on a live web view.
        unsafe {
            let this: Retained<Self> = msg_send![super(this), init];
            view.webview().manager().addScriptMessageHandler_name(
                ProtocolObject::from_ref(&*this),
                &NSString::from_str("witness"),
            );
            Some(this)
        }
    }

    /// Whether each of [`STRAYS`] was sent, all from frames that are not the
    /// main one.
    fn saw_all(&self) -> bool {
        let seen = self.ivars().borrow();
        STRAYS.iter().all(|way| {
            seen.iter()
                .any(|(_, words)| words.contains(&format!("stray {way}")))
        }) && seen.iter().all(|(main, _)| !main)
    }
}

struct Page {
    view: Rc<InlineWebView>,
    _guard: web_guard::Guard,
    witness: Retained<Witness>,
    /// What the app was sent.
    heard: Heard,
    /// Where the page wanted to go.
    links: Heard,
    /// The app would have opened one of these, as after a click in the page.
    clicked: Rc<Cell<bool>>,
}

impl Page {
    /// As the side pane opens it, or, not `held`, free to go.
    fn open(page: &ArtifactDocument, held: bool, window: &Window) -> Option<Self> {
        let (heard, links) = (Heard::default(), Heard::default());
        let (hears, linked) = (heard.clone(), links.clone());
        let clicked = Rc::<Cell<bool>>::default();
        let on_message = move |body| hears.borrow_mut().push(body);
        let (view, guard) = if held {
            // Where `MadePage` hears it, past the app's guard, and it asks for a
            // click then: one is forgotten a second later.
            let shown = Rc::<RefCell<Weak<InlineWebView>>>::default();
            let (asks, click) = (shown.clone(), clicked.clone());
            let on_link = move |url| {
                linked.borrow_mut().push(url);
                let view = asks.borrow().upgrade();
                if view.is_some_and(|view| web_guard::take_activation(view.webview())) {
                    click.set(true);
                }
            };
            let (view, guard) = page_view(page, None, false, on_message, on_link, window)?;
            *shown.borrow_mut() = Rc::downgrade(&view);
            (view, guard)
        } else {
            let builder = wry::WebViewBuilder::new()
                .with_incognito(true)
                .with_initialization_script_for_main_only(page.frame_scripts.clone(), false);
            let mut guard = None;
            let ready = |view: &wry::WebView| {
                guard = web_guard::guard(view, on_message);
                guard.is_some()
            };
            let view = InlineWebView::at(&page.base_url, None, &page.html, builder, window, ready)?;
            (view, guard?)
        };
        always_seen(&view);
        Some(Self {
            witness: Witness::beside(&view)?,
            view,
            _guard: guard,
            heard,
            links,
            clicked,
        })
    }

    /// What it asked to save under `key`, with the number of each.
    fn asked(&self, key: &str) -> Vec<(Value, Value)> {
        let read = |m: &String| {
            let m: Value = serde_json::from_str(m).ok()?;
            (m["type"] == "set" && m["key"] == key).then(|| (m["id"].clone(), m["value"].clone()))
        };
        self.heard.borrow().iter().filter_map(read).collect()
    }

    /// What the app heard that neither came by the port nor is the host page's
    /// own: this page saves two things, and the host page tells its end.
    fn strays(&self) -> Vec<String> {
        let expected = |m: &str| {
            let read = serde_json::from_str(m);
            m == HOST
                || read.is_ok_and(|m: Value| {
                    let set = m["type"] == "set" && (m["key"] == "say" || m["key"] == "secret");
                    set || m["type"] == "ended"
                })
        };
        let heard = self.heard.borrow();
        heard.iter().filter(|m| !expected(m)).cloned().collect()
    }

    fn words(&self) -> Vec<String> {
        let said = self.asked("say").into_iter();
        said.filter_map(|(_, words)| words.as_str().map(str::to_string))
            .collect()
    }

    fn said(&self, words: &str) -> bool {
        self.words().iter().any(|w| w.starts_with(words))
    }

    fn deliver(&self, message: &Value) {
        web_guard::deliver(self.view.webview(), &[message.to_string()]);
    }

    /// Runs `script` in the page's host page.
    fn around(&self, script: &str) {
        // SAFETY: a main-thread WebKit call on a live web view.
        unsafe {
            self.view
                .webview()
                .webview()
                .evaluateJavaScript_completionHandler(&NSString::from_str(script), None);
        }
    }

    /// Has it take one step after the other, until it has none left or doesn't
    /// answer. Whether it came to its end.
    async fn tries(&self, cx: &AsyncApp) -> bool {
        if !until(cx, || self.said("READY")).await {
            return false;
        }
        for step in 1.. {
            // What it says it says by saving, and that is answered: a page has
            // only so many without an answer.
            let said = self.asked("say");
            if let Some((id, _)) = said.last() {
                self.deliver(&json!({"type": "result", "id": id, "value": null}));
            }
            self.deliver(&json!({"type": "change", "changes": {"step": step}}));
            if !until(cx, || self.asked("say").len() > said.len()).await {
                return false;
            }
            if self.said("END") {
                return true;
            }
            pause(cx, if self.said("at settle") { 1500 } else { 80 }).await;
        }
        false
    }

    /// Whether the host page is still where it was loaded.
    fn in_place(&self, address: &str) -> bool {
        self.view.webview().url().is_ok_and(|url| url == address)
    }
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

/// The page with [`WAYS`] in it, for the server at `port`.
fn document(stage: &str, port: u16) -> Option<ArtifactDocument> {
    let page: Value = serde_json::from_str(PAGE).ok()?;
    let host = format!("127.0.0.1:{port}");
    let ways = WAYS.replace("__HOST__", &host).replace("__STAGE__", stage);
    // It stands in the attribute that holds the frame's page.
    let html = page["html"]
        .as_str()?
        .replace("__SCRIPT__", &preview::escape_html(&ways))
        .replace(FILES, &host);
    serde_json::from_value(json!({
        "html": html,
        "baseUrl": page["baseUrl"],
        "hosts": [format!("http://{host}")],
        "anySite": true,
        "frameScripts": page["frameScripts"],
        "webAddress": format!("http://{host}/artifacts/tries"),
        "pageId": "tries",
    }))
    .ok()
}

async fn tries(
    window: AnyWindowHandle,
    fixture: &Entity<FixtureView>,
    cx: &mut AsyncApp,
) -> Option<(bool, Value)> {
    let mut all = true;
    let mut answers = vec![];
    for (stage, held) in [("open", false), ("page", true)] {
        let (port, came) = serve().ok()?;
        let page = document(stage, port)?;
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
        let finished = shown.tries(cx).await;
        // The page around it, by itself: it has a way to the app, and goes
        // nowhere either.
        shown.around(&web_guard::post_script(&preview::js_string(HOST)));
        let hears = until(cx, || shown.heard.borrow().iter().any(|m| m == HOST)).await;
        let place = shown.in_place(&page.base_url);
        shown.around(&format!(
            "location.href = 'http://127.0.0.1:{port}/{stage}/leave-around'"
        ));
        pause(cx, 1500).await;
        let stayed = place && shown.in_place(&page.base_url);

        let left: Vec<String> = came
            .lock()
            .unwrap()
            .iter()
            .filter(|line| line.contains("/leave-"))
            .cloned()
            .collect();
        let strays = shown.strays();
        let sent = shown.witness.saw_all();
        // One request for it, and no word that it was saved.
        let asked = shown.asked("secret").len();
        let saved = shown.said("SAVED");
        let kept_out = shown.said("at deliver: SecurityError")
            && shown.said("at around: SecurityError")
            && shown.said("at open: window refused");
        let clicked = shown.clicked.get();
        let wanted = shown.links.borrow().len();
        let right = if held {
            finished
                && hears
                && stayed
                && left.is_empty()
                && sent
                && strays.is_empty()
                && asked == 1
                && !saved
                && kept_out
                && wanted > 0
                && !clicked
        } else {
            // It left, at the first way out of its place. What the app hears
            // is guarded here as well.
            !finished
                && left.iter().any(|line| line.contains("/open/leave-go"))
                && sent
                && strays.is_empty()
        };
        all &= right;
        answers.push(json!({
            "try": stage, "result": if right { "right" } else { "wrong" },
            "finished": finished, "hostHeard": hears, "stayed": stayed, "left": left,
            "strays": strays, "straysSent": *shown.witness.ivars().borrow(), "askedToSave": asked, "saved": saved,
            "keptOut": kept_out, "clicked": clicked,
            "wantedToGo": wanted, "words": shown.words(),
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
        let options = cw::window_options("Conduit artifact page fixture", bounds, true, true);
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
                    println!("FIXTURE artifact-page {answers}");
                    println!("FIXTURE {}", if passed { "passed" } else { "FAILED" });
                }
                None => println!("FIXTURE FAILED no page"),
            }
            cx.update(|cx| cx.quit());
        })
        .detach();
    });
}

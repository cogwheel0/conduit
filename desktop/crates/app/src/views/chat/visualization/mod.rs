//! A chart, diagram or explainer the model drew with Open WebUI's
//! `render_visualization` tool, in its place in the answer, as the phones draw
//! it (`VisualizationToolCall`).
//!
//! A model wrote what runs here, so it runs in the core's page
//! (`embeds.visualization`): a sandboxed frame with an origin of its own, whose
//! only way out is a message port. The web view under it
//! ([`InlineWebView::held_by`]) loads nothing from anywhere, has a store of its
//! own, goes nowhere, opens no window, no menu and no file, and is handed
//! none. The page can say how high it is, that something failed, and that it
//! would like to send a message ([`messages`]), which the person is asked
//! about each time ([`super::page_message`]). It is under the rule of the
//! server's admin ([`super::server_rule`]), and starts again under another.
//!
//! It shows what has streamed in with its scripts off, and runs the whole once
//! the server accepted it. A page exists only near the middle of the window
//! ([`live`]); one that comes back starts again, at the height it had.

pub mod live;
pub mod messages;
pub mod row;

use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::{composite, palette};
use conduit_protocol::{
    VisualizationDto, VisualizationLibraryQuery, VisualizationPage, VisualizationPageQuery,
    VisualizationStateDto, methods,
};
use futures::StreamExt as _;
use futures::channel::{mpsc, oneshot};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, Context, ElementId, Role, SharedString, Subscription,
    Task, WeakEntity, Window, canvas, div, px,
};
use serde_json::Value;

use self::messages::{Around, FromPage};
use super::inline_web::{InlineWebView, inline_web};
use super::page_message;
use super::rows::RowHost;
use super::server_rule;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, present_sheet};

const FIRST_HEIGHT: f32 = 160.;
const MAX_HEIGHT: f32 = 2400.;

/// How often what streams in is drawn at most.
const PREVIEW_EVERY: Duration = Duration::from_millis(100);

/// How long the page may take to start before it is said not to.
const START_LIMIT: Duration = Duration::from_secs(10);

/// No menu on a right click: it would offer to load what is under it.
const NO_MENU: &str = "addEventListener('contextmenu', (e) => e.preventDefault(), true);";

/// The web view a page is in, as far as the app speaks to it.
trait Frame {
    fn deliver(&self, message: &Value);
    /// What the row draws, where there is one.
    fn view(&self) -> Option<Rc<InlineWebView>>;
}

struct Web {
    view: Rc<InlineWebView>,
    #[cfg(target_os = "macos")]
    _guard: Option<super::web_guard::Guard>,
}

impl Frame for Web {
    fn deliver(&self, message: &Value) {
        #[cfg(target_os = "macos")]
        {
            let _ = self.view.webview().evaluate_script(&format!(
                "{}({});",
                super::web_guard::APP_DELIVER,
                super::preview::js_string(&message.to_string())
            ));
        }
        #[cfg(not(target_os = "macos"))]
        let _ = message;
    }

    fn view(&self) -> Option<Rc<InlineWebView>> {
        Some(self.view.clone())
    }
}

/// An open page and how far it is.
struct Page {
    frame: Box<dyn Frame>,
    purifier: String,
    connected: bool,
    ready: bool,
    /// It ran the accepted content.
    ran: bool,
    /// The surroundings it was last told.
    told: Option<Around>,
    /// The content it was given to run.
    submitted: Option<(bool, String)>,
    /// What it asked to send while it was still starting.
    held: Option<(String, Option<String>)>,
    _tasks: Vec<Task<()>>,
}

/// Why nothing is drawn.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Missing {
    /// The server gave no scripts. Asked again once it was out of sight.
    Libraries { retry: bool },
    /// Its rules could not be set, or there is no web view.
    Held,
    /// The rule of the server's admin isn't known.
    Rule,
}

pub struct VisualizationView {
    id: String,
    host: RowHost,
    shown: VisualizationDto,
    /// The call ended: what was never accepted is incomplete.
    done: bool,
    /// A follow-up may be sent now.
    can_send: bool,
    height: f32,
    page: Option<Page>,
    opening: Option<Task<()>>,
    missing: Option<Missing>,
    late: bool,
    failure: Option<String>,
    ever_ran: bool,
    /// The person is being asked whether to send.
    asking: bool,
    preview: Option<Task<()>>,
    /// The admin's rule its page was asked for under.
    under: Option<String>,
    _session: Option<Subscription>,
    /// The daemon asks for the rule while this waits for it.
    _asks: Option<Task<()>>,
    /// Another for each page, so that an answer for the last one is dropped.
    generation: usize,
}

impl VisualizationView {
    pub fn new(id: String, host: RowHost, shown: VisualizationDto) -> Self {
        Self {
            id,
            host,
            shown,
            done: false,
            can_send: false,
            height: FIRST_HEIGHT,
            page: None,
            opening: None,
            missing: None,
            late: false,
            failure: None,
            ever_ran: false,
            asking: false,
            preview: None,
            under: None,
            _session: None,
            _asks: None,
            generation: 0,
        }
    }

    /// The same drawing as the answer has it now.
    pub fn set(
        &mut self,
        shown: &VisualizationDto,
        done: bool,
        can_send: bool,
        cx: &mut Context<Self>,
    ) {
        self.can_send = can_send;
        if *shown == self.shown && done == self.done {
            return;
        }
        if shown.html != self.shown.html {
            self.failure = None;
        }
        self.shown = shown.clone();
        self.done = done;
        let content = self.content();
        let other = |page: &Page| page.submitted.as_ref().is_some_and(|s| *s != content);
        if self.page.as_ref().is_some_and(other) {
            // Accepted content that changed runs in a page of its own.
            self.close();
        } else {
            self.push(cx);
        }
        cx.notify();
    }

    fn content(&self) -> (bool, String) {
        (self.shown.chartjs, self.shown.html.clone())
    }

    fn accepted(&self) -> bool {
        self.shown.state == VisualizationStateDto::Accepted
    }

    /// Whether there is something to draw in a page.
    fn draws(&self) -> bool {
        self.missing.is_none()
            && self.shown.state != VisualizationStateDto::Invalid
            && !self.shown.html.is_empty()
    }

    /// Whether the call's own row shows above it: it waits on the person or
    /// ended without running, or it can't be drawn or doesn't start.
    pub fn needs_tool_row(&self) -> bool {
        let empty = self.accepted() && self.shown.html.is_empty();
        self.shown.shows_tool_row
            || self.missing.is_some()
            || self.late
            || self.shown.state == VisualizationStateDto::Invalid
            || self.done && !self.accepted()
            || empty
    }

    // -- Its page ------------------------------------------------------------

    /// Whether [`Self::wake`] would do something.
    pub fn wants_page(&self) -> bool {
        self.page.is_none()
            && self.opening.is_none()
            && match self.missing {
                None => self.draws(),
                Some(Missing::Libraries { retry }) => retry,
                Some(Missing::Held | Missing::Rule) => false,
            }
    }

    /// Whether it counts among a window's pages: it has one, or would get one, or
    /// has said why it has none yet and is not to be asked on and on.
    pub fn takes_a_place(&self) -> bool {
        self.page.is_some()
            || self.opening.is_some()
            || matches!(
                self.missing,
                Some(Missing::Libraries { .. } | Missing::Rule)
            )
            || self.wants_page()
    }

    /// The person is being asked about its message: its page stays until then.
    pub fn is_asking(&self) -> bool {
        self.asking
    }

    fn rule(&self, cx: &App) -> Option<String> {
        server_rule::of_chat(self.host.store.upgrade()?.read(cx), cx)
    }

    /// The session has something new. A page goes by the rule it is under now,
    /// and without one there is none: the account may be another.
    fn look(&mut self, cx: &mut Context<Self>) {
        let Some(rule) = self.rule(cx) else {
            if self.under.take().is_some() && (self.page.is_some() || self.opening.is_some()) {
                self.opening = None;
                self.close();
                self.wait_for_rule(cx);
            }
            return;
        };
        if self.missing == Some(Missing::Rule) {
            self.missing = None;
            self._asks = None;
        } else if self.under.as_ref().is_some_and(|under| *under != rule) {
            self.under = None;
            self.opening = None;
            self.close();
        } else {
            return;
        }
        // Drawn again, it is woken.
        cx.notify();
    }

    fn wait_for_rule(&mut self, cx: &mut Context<Self>) {
        self.missing = Some(Missing::Rule);
        self._asks = server_rule::wait(cx);
        cx.notify();
    }

    /// It is near the middle of the window: it gets a page.
    pub fn wake(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.wants_page() {
            return;
        }
        let Some(store) = self.host.store.upgrade() else {
            return;
        };
        if self._session.is_none()
            && let Some(state) = cx.try_global::<crate::AppState>()
        {
            let session = state.stores.session.clone();
            self._session = Some(cx.observe(&session, |v, _, cx| v.look(cx)));
        }
        self.under = self.rule(cx);
        if self.under.is_none() {
            return self.wait_for_rule(cx);
        }
        let call =
            store
                .read(cx)
                .rpc()
                .call::<methods::EmbedsVisualization>(&VisualizationPageQuery {
                    title: self.title(cx),
                });
        self.opening = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let answer = call.await;
                let _ = this.update_in(cx, |v, window, cx| {
                    v.opening = None;
                    match answer {
                        Ok(page) => {
                            v.missing = None;
                            if v.draws() {
                                v.open(page, window, cx);
                            }
                        }
                        Err(e) => {
                            log::warn!("a visualization got no page: {e}");
                            v.missing = Some(Missing::Libraries { retry: false });
                        }
                    }
                    cx.notify();
                });
            },
        ));
    }

    /// It left the middle of the window, or others are nearer: its page goes.
    pub fn sleep(&mut self, cx: &mut Context<Self>) {
        if let Some(Missing::Libraries { retry }) = &mut self.missing {
            *retry = true;
        }
        if self.missing == Some(Missing::Rule) {
            self.missing = None;
            self._asks = None;
        }
        self.opening = None;
        if self.page.is_some() {
            self.close();
            cx.notify();
        }
    }

    fn close(&mut self) {
        self.generation += 1;
        self.preview = None;
        self.page = None;
    }

    fn open(&mut self, page: VisualizationPage, window: &mut Window, cx: &mut Context<Self>) {
        let Some(view) = web_view(&page, window) else {
            return self.held_back(cx);
        };
        let (tx, rx) = mpsc::unbounded::<String>();
        #[cfg(target_os = "macos")]
        let guard = super::web_guard::guard(view.webview(), move |body| {
            let _ = tx.unbounded_send(body);
        });
        #[cfg(not(target_os = "macos"))]
        drop(tx);
        // Once its rules are set, and never before.
        view.load(&page.html);
        let refused = view.refused();
        let frame = Web {
            view,
            #[cfg(target_os = "macos")]
            _guard: guard,
        };
        self.begin(Box::new(frame), page.purifier, refused, rx, window, cx);
    }

    /// `frame` is starting: its messages come by `said`, and by `refused` that
    /// its rules can't be set, so that it has no page.
    fn begin(
        &mut self,
        frame: Box<dyn Frame>,
        purifier: String,
        refused: Option<oneshot::Receiver<()>>,
        mut said: mpsc::UnboundedReceiver<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.close();
        self.late = false;
        self.failure = None;
        let mut tasks = vec![];
        if let Some(refused) = refused {
            tasks.push(cx.spawn(async move |this: WeakEntity<Self>, cx| {
                if refused.await.is_ok() {
                    let _ = this.update(cx, |v, cx| v.held_back(cx));
                }
            }));
        }
        tasks.push(
            cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
                while let Some(body) = said.next().await {
                    let heard = this.update_in(cx, |v, window, cx| v.heard(&body, window, cx));
                    if heard.is_err() {
                        break;
                    }
                }
            }),
        );
        tasks.push(cx.spawn(async move |this: WeakEntity<Self>, cx| {
            cx.background_executor().timer(START_LIMIT).await;
            let _ = this.update(cx, |v, cx| {
                if v.page.as_ref().is_some_and(|page| !page.ready) {
                    v.late = true;
                    cx.notify();
                }
            });
        }));
        self.page = Some(Page {
            frame,
            purifier,
            connected: false,
            ready: false,
            ran: false,
            told: None,
            submitted: None,
            held: None,
            _tasks: tasks,
        });
        cx.notify();
    }

    /// Nothing holds the page to its limits, so there is none.
    fn held_back(&mut self, cx: &mut Context<Self>) {
        log::error!("a visualization can't be held to its limits: not shown");
        self.close();
        self.missing = Some(Missing::Held);
        cx.notify();
    }

    // -- What it says --------------------------------------------------------

    fn heard(&mut self, body: &str, window: &mut Window, cx: &mut Context<Self>) {
        let around = around(cx);
        let (Some(message), Some(page)) = (messages::from_page(body), &mut self.page) else {
            return;
        };
        match message {
            FromPage::Connected => {
                if !std::mem::replace(&mut page.connected, true) {
                    page.frame.deliver(&messages::init(&page.purifier, &around));
                    page.told = Some(around);
                }
            }
            FromPage::Ready => {
                page.ready = true;
                if std::mem::take(&mut self.late) {
                    cx.notify();
                }
                self.tell(cx);
                self.push(cx);
            }
            FromPage::Initialized => {
                page.ran = true;
                let held = page.held.take();
                if !std::mem::replace(&mut self.ever_ran, true) {
                    cx.notify();
                }
                if let Some((request, text)) = held {
                    self.asked(request, text, window, cx);
                }
            }
            FromPage::Height(height) => {
                let height = (height as f32).clamp(1., MAX_HEIGHT).ceil();
                if (height - self.height).abs() > 1. {
                    self.height = height;
                    cx.notify();
                }
            }
            FromPage::Error(words) => {
                self.failure = Some(words);
                cx.notify();
            }
            FromPage::Send { request, text } => {
                if page.ran {
                    self.asked(request, text, window, cx);
                } else {
                    page.held.get_or_insert((request, text));
                }
            }
        }
    }

    /// Tells the page of its surroundings, when they are others than it knows.
    fn tell(&mut self, cx: &App) {
        let around = around(cx);
        if let Some(page) = self.page.as_mut().filter(|page| page.ready)
            && page.told.as_ref() != Some(&around)
        {
            page.frame.deliver(&messages::surroundings(&around));
            page.told = Some(around);
        }
    }

    /// Gives the page what it is to show now: the accepted whole once, or what
    /// there is so far, no more often than [`PREVIEW_EVERY`].
    fn push(&mut self, cx: &mut Context<Self>) {
        let accepted = self.accepted();
        let content = self.content();
        let Some(page) = self.page.as_mut().filter(|page| page.ready) else {
            return;
        };
        if accepted {
            self.preview = None;
            if page.submitted.is_none() {
                page.submitted = Some(content);
                self.finalize(cx);
            }
        } else if page.submitted.is_none() && self.preview.is_none() {
            self.preview = Some(cx.spawn(async move |this: WeakEntity<Self>, cx| {
                cx.background_executor().timer(PREVIEW_EVERY).await;
                let _ = this.update(cx, |v, _| {
                    v.preview = None;
                    if let Some(page) = v.page.as_ref().filter(|_| !v.accepted()) {
                        page.frame.deliver(&messages::preview(&v.shown.html));
                    }
                });
            }));
        }
    }

    fn finalize(&mut self, cx: &mut Context<Self>) {
        let (chartjs, html) = self.content();
        let store = self.host.store.upgrade().filter(|_| chartjs);
        let Some(store) = store else {
            if let Some(page) = &self.page {
                page.frame.deliver(&messages::finalize(&html, None));
            }
            return;
        };
        let call = store
            .read(cx)
            .rpc()
            .call::<methods::EmbedsVisualizationLibrary>(&VisualizationLibraryQuery {
                library: "chartjs".into(),
            });
        let reading = cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let answer = call.await;
            let _ = this.update(cx, |v, cx| match answer {
                Ok(library) => {
                    if let Some(page) = &v.page {
                        page.frame
                            .deliver(&messages::finalize(&html, Some(&library.source)));
                    }
                }
                Err(e) => {
                    log::warn!("a visualization got no Chart.js: {e}");
                    v.close();
                    v.missing = Some(Missing::Libraries { retry: false });
                    cx.notify();
                }
            });
        });
        if let Some(page) = &mut self.page {
            page._tasks.push(reading);
        }
    }

    // -- Sending -------------------------------------------------------------

    /// The chat it stands in while its window shows that chat.
    fn chat(&self, cx: &App) -> Option<String> {
        let store = self.host.store.upgrade()?;
        let chat = store.read(cx).chat_id().to_string();
        self.host.shows(&chat, cx).then_some(chat)
    }

    /// The page asks to send `text` as the person's next message
    /// ([`super::page_message`]).
    fn asked(
        &mut self,
        request: String,
        text: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let chat = self.chat(cx);
        let page = format!("{}:{}", chat.as_deref().unwrap_or_default(), self.id);
        let question =
            page_message::app(|m| m.ask(&page, text.as_deref(), chat.as_deref(), self.can_send));
        let Some(question) = question else {
            return self.answer(&request, false);
        };
        self.asking = true;
        let generation = self.generation;
        let l10n = cx.l10n().clone();
        let spec = SheetSpec::new(
            l10n.answer_send_message_title(),
            question.text.clone(),
            l10n.send(),
            l10n.cancel(),
        );
        let agreed = present_sheet(window, spec, cx);
        cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
            let agreed = agreed.await;
            let sending = this.update_in(cx, |v, window, cx| {
                v.asking = false;
                // It may have no place of its own any more ([`live`]).
                cx.notify();
                // Another page by now is not the one that asked.
                let chat = v.chat(cx).filter(|_| generation == v.generation);
                let words = page_message::app(|m| {
                    m.answered(question, agreed, chat.as_deref(), v.can_send)
                });
                let pane = v.host.pane.clone();
                words.and_then(|words| pane.send_alone(words, window, cx))
            });
            // Only once the chat took it, or didn't.
            let sent = match sending {
                Ok(Some(sending)) => sending.await,
                _ => false,
            };
            let _ = this.update(cx, |v, _| {
                if generation == v.generation {
                    v.answer(&request, sent);
                }
            });
        })
        .detach();
    }

    fn answer(&self, request: &str, sent: bool) {
        if let Some(page) = &self.page {
            page.frame.deliver(&messages::send_result(request, sent));
        }
    }

    // -- Drawing -------------------------------------------------------------

    fn title(&self, cx: &App) -> String {
        match self.shown.title.trim() {
            "" => cx.l10n().visualization_fallback_title(),
            title => title.to_string(),
        }
    }

    /// The line under it, and whether it says what went wrong.
    fn line(&self, cx: &App) -> Option<(String, bool)> {
        let l10n = cx.l10n();
        let wrong = |words: String| Some((words, true));
        match self.missing {
            Some(Missing::Libraries { .. }) => {
                return wrong(l10n.visualization_libraries_unavailable());
            }
            Some(Missing::Held) => return wrong(l10n.visualization_could_not_start()),
            Some(Missing::Rule) => return wrong(l10n.we_couldnt_reach_server()),
            None => {}
        }
        let empty = self.accepted() && self.shown.html.is_empty();
        if empty || self.shown.state == VisualizationStateDto::Invalid {
            return wrong(l10n.visualization_invalid_arguments());
        }
        if let Some(words) = &self.failure {
            return wrong(words.clone());
        }
        if self.late {
            return wrong(l10n.visualization_could_not_start());
        }
        match (self.accepted(), self.done) {
            (true, _) if self.ever_ran => None,
            (true, _) => Some((l10n.visualization_preparing(), false)),
            (false, true) => Some((l10n.visualization_incomplete(), false)),
            (false, false) => Some((l10n.visualization_drawing_preview(), false)),
        }
    }
}

/// The web view for `page`, held to its limits and not loaded yet; none where
/// there is none to be had.
pub fn web_view(page: &VisualizationPage, window: &Window) -> Option<Rc<InlineWebView>> {
    let start = super::held_page::only_its_start();
    let builder = wry::WebViewBuilder::new()
        .with_incognito(true)
        .with_devtools(false)
        .with_transparent(true)
        .with_initialization_script_for_main_only(NO_MENU.to_string(), false)
        .with_navigation_handler(move |url: String| start(&url))
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
    let rules = serde_json::from_str(&page.content_rules).ok()?;
    InlineWebView::held_by(builder, window, &page.frame_scripts, &rules)
}

/// The window as the page is told of it.
fn around(cx: &App) -> Around {
    let t = cx.conduit();
    let r = t.roles;
    let solid = |color| palette::to_hex(composite(color, r.content));
    Around {
        dark: t.dark,
        language: cx.l10n().locale().replace('_', "-"),
        // None of the app's languages is written from the right.
        right_to_left: false,
        reduced_motion: cx.reduce_motion(),
        text_scale: 1.,
        background: solid(r.content),
        surface: solid(r.raised),
        text: solid(r.text),
        muted: solid(r.text_subtle),
        border: solid(r.border),
        accent: solid(r.control_accent),
    }
}

impl Render for VisualizationView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.tell(cx);
        let t = cx.conduit().clone();
        let (r, m) = (t.roles, t.metrics);
        let title = self.title(cx);
        let (id, this) = (cx.entity_id(), cx.entity().downgrade());
        let view = self.page.as_ref().and_then(|page| page.frame.view());
        let frame = self.draws().then(|| -> AnyElement {
            div()
                .id("frame")
                .debug_selector(|| "visualization-frame".into())
                .relative()
                .w_full()
                .h(px(self.height))
                .children(view.map(|view| inline_web(view, self.height)))
                .into_any_element()
        });
        div()
            .id(ElementId::Name(format!("visualization-{}", self.id).into()))
            .role(Role::Group)
            .aria_label(SharedString::from(title.clone()))
            .relative()
            .w_full()
            .flex()
            .flex_col()
            .gap(px(4.))
            .child(
                canvas(
                    move |bounds, window, _| live::drawn(id, this.clone(), bounds, window),
                    |_, _, _, _| {},
                )
                .absolute()
                .size_full(),
            )
            .child(
                div()
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .line_clamp(2)
                    .child(SharedString::from(title)),
            )
            .children(frame)
            .children(self.line(cx).map(|(words, wrong)| {
                div()
                    .text_size(px(m.small))
                    .text_color(if wrong { r.danger } else { r.text_subtle })
                    .child(SharedString::from(words))
            }))
    }
}

#[cfg(test)]
pub(crate) mod tests;

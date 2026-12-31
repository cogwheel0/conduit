//! Rich content in an answer, as the phone's `WebContentEmbed` and
//! `McpAppEmbed` show it: a card that loads it only when the user opens
//! it, then the content inline in the transcript, sized to it, in a sealed
//! web view ([`super::inline_web`]).
//!
//! * **HTML a tool returned:** the core's page (`embeds.document`), under the
//!   rules and scripts it comes with: no network, a sandboxed frame, the tool's
//!   arguments as `window.args`. The page reports its height (kept within
//!   48–900 pt, as on the phone), and may ask to send a message ([`sending`]).
//! * **A page by its address:** the core's page around it, a sandboxed frame;
//!   it may load what it needs, as on the phone. Nothing else is reachable.
//!
//!   In both, a link the user clicks asks for a window, and opens in the
//!   browser or as a new mail ([`window_link`]).
//! * **An MCP App:** the daemon reads the page through the server's app RPC
//!   and hosts its bridge (`mcpApps.*`); the page is a host page with the
//!   app in a sandboxed frame, under the server's content security policy.
//!   Its messages go to the daemon through [`super::web_guard`], and the
//!   daemon's come back as `mcpApps.event` (through the chat's
//!   store), with its height (100–1600 pt) and its start. Tool calls and
//!   links it asks for are confirmed on the approvals card. An app that
//!   does not start in 30 s, or that the server refuses, says so, with
//!   Retry.
//!
//! A page not shown by its address is held to the hosts it may reach
//! ([`super::held_page`]): none for a tool's HTML, an app's the ones it
//! declared.
//!
//! Every web view is incognito, has no developer tools, hands its page no
//! dropped file ([`super::dropped_files`]), refuses new
//! windows and every navigation but its own page's. Its page loads only
//! once the daemon's Tailscale web view rule is attached to its data store
//! (`tailscale.webviewProxy`, as for the sign-in windows), and the rule
//! follows Tailscale while it is open: a server set to Always is reached
//! only through the node, and refused while the node is not ready. A page
//! by its address that the rule refuses is not loaded; the card says why.
//! One that is open closes, with Retry, when its rule can't be refreshed.

mod sending;

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::Button;
use conduit_protocol::{
    EmbedDocument, EmbedDocumentQuery, EmbedDto, EmbedKind, McpAppContext, McpAppEvent,
    McpAppEventKind, McpAppMessage, McpAppOpen, McpAppRef, methods,
};
use futures::StreamExt as _;
use futures::channel::oneshot;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, Context, ElementId, FontWeight, Role, SharedString,
    Subscription, WeakEntity, Window, div, px,
};

use super::held_page::{frame_may_show, from_its_start};
use super::inline_web::{InlineWebView, inline_web};
use super::markdown::{open_web_link, web_link};
use super::preview::{self, CHART_JS, EMBED_DEFAULT_HEIGHT};
use super::server_rule;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{ChatStore, ChatStoreEvent};

/// An MCP App's view: its first height, and the bounds a height it asks for
/// is kept in (the phone's).
const APP_INITIAL_HEIGHT: f32 = 300.;
const APP_MIN_HEIGHT: f32 = 100.;
const APP_MAX_HEIGHT: f32 = 1600.;

#[derive(Clone, Debug, PartialEq)]
enum State {
    /// The card: nothing loaded yet.
    Closed,
    /// An app's page is on its way.
    Loading,
    Open,
    Failed(String),
}

/// A theme as an app's host names it.
fn theme_name(dark: bool) -> &'static str {
    if dark { "dark" } else { "light" }
}

/// What an embed's page may reach.
enum Reach {
    /// Any host: the page shown by this address.
    Network(String),
    /// None, by the core's rules (a rule list's JSON) and scripts for every
    /// frame.
    Nothing {
        rules: serde_json::Value,
        scripts: String,
    },
    /// These, and sites from `frames` in frames; none at first.
    Hosts {
        hosts: Vec<String>,
        frames: Vec<String>,
    },
}

impl Reach {
    /// The address it is shown by; empty for a page with none.
    fn target(&self) -> &str {
        match self {
            Self::Network(address) => address,
            Self::Nothing { .. } | Self::Hosts { .. } => "",
        }
    }
}

/// What the page sent over IPC.
#[derive(Debug, PartialEq)]
pub enum PageMessage {
    Height(f32),
    Open(String),
    /// A clicked link leads to a part of the page, this far down in it.
    Part(f32),
    /// It would like to send this as the person's next message.
    Send(String),
    /// Esc was pressed in the page, which has no use for it.
    Escape,
}

/// Reads what an embed's host page sends (`{"type":"height",…}`,
/// `{"type":"open",…}`).
pub fn page_message(body: &str) -> Option<PageMessage> {
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    match value.get("type")?.as_str()? {
        "height" => {
            let h = value.get("height")?.as_f64()? as f32;
            (h.is_finite() && h > 0.).then_some(PageMessage::Height(h))
        }
        "open" => {
            let url = value.get("url")?.as_str()?;
            let parsed = url::Url::parse(url).ok()?;
            matches!(parsed.scheme(), "http" | "https")
                .then(|| PageMessage::Open(parsed.to_string()))
        }
        "part" => {
            let top = value.get("top")?.as_f64()? as f32;
            top.is_finite().then_some(PageMessage::Part(top))
        }
        "sendMessage" => Some(PageMessage::Send(value.get("text")?.as_str()?.into())),
        "escape" => Some(PageMessage::Escape),
        _ => None,
    }
}

/// What an embed's web view tells the app. Only the Mac's tells it anything.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
enum FromPage {
    /// Its top document's message.
    Message(String),
    /// The address of a window that a page asked for.
    Window(String),
}

/// Whether a frame of an embed's page may go to `url`: a site's to another web
/// page or an empty one, any to a document it wrote itself (the core's
/// `navigation.json`).
///
/// A site keeps to its own origin all the same: the core's page around it names
/// that alone for its frame, and WebKit goes by it. Here nobody can tell, as wry
/// doesn't say which frame asks, and a frame in the site may show another one.
fn may_load(url: &str, site: bool) -> bool {
    frame_may_show(url, &[])
        || site
            && (url == "about:blank"
                || url::Url::parse(url).is_ok_and(|u| matches!(u.scheme(), "http" | "https")))
}

/// The link to open for a window that an embed's page asked for: to a web page
/// or a new mail, and only where the user `clicked` in the page.
pub fn window_link(url: &str, clicked: impl FnOnce() -> bool) -> Option<String> {
    let link = web_link(url)?;
    if clicked() {
        return Some(link.into());
    }
    log::warn!("an embed asked to open a link without a click: refused");
    None
}

/// The web view for the core's page of the HTML `source`. Chart.js is there for
/// a page that names it, whose own copy can't load.
pub fn html_view(source: &str) -> wry::WebViewBuilder<'static> {
    let builder = wry::WebViewBuilder::new()
        .with_incognito(true)
        .with_devtools(false)
        // The page's ground is the chat's, in the dark and in the light.
        .with_transparent(true)
        .with_navigation_handler(from_its_start(|url| may_load(url, false)))
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
    if !source.contains("Chart") && !source.contains("chart.js") {
        return builder;
    }
    let charts = format!("if (window !== top && parent === top) {{\n{CHART_JS}\n}}");
    builder.with_initialization_script_for_main_only(charts, false)
}

/// Whether `new` shows another version of the answer than `old`: its embeds
/// start closed, one with the same page too. Not an answer that gains a
/// version, whose old one keeps its own while it leaves. Nor one written
/// again: it is counted as the newest version from the start, and shows the
/// old one until its first words.
pub(super) fn switched_version(
    old: &crate::stores::chat::RowItem,
    new: &crate::stores::chat::RowItem,
) -> bool {
    old.stored
        && new.stored
        && matches!((old.version, new.version), (Some((from, had)), Some((to, has))) if from != to && had == has)
}

pub struct EmbedView {
    id: String,
    embed: EmbedDto,
    /// Returned by a tool call (its card says "Tool Output").
    tool: bool,
    store: WeakEntity<ChatStore>,
    /// The daemon (a call is sent as it is made, so a dropped view can
    /// still close its app).
    rpc: Option<crate::stores::rpc::Rpc>,
    state: State,
    height: f32,
    view: Option<Rc<InlineWebView>>,
    /// The app's own message handler and UI delegate on `view`.
    #[cfg(target_os = "macos")]
    guard: Option<super::web_guard::Guard>,
    /// The app's run, once the daemon started it.
    app_id: Option<String>,
    /// The app finished its handshake.
    started: bool,
    /// The chat was told that this page or this run of the app is shown.
    told: bool,
    /// The app was last told of a dark theme (first as it opens).
    dark: bool,
    _theme: Subscription,
    _page: Option<gpui_kit::Task<()>>,
    /// Waits for word that the page's content rules can't be set.
    _held: Option<gpui_kit::Task<()>>,
    /// The Tailscale rule asked for before the page loads.
    _rule: Option<gpui_kit::Task<()>>,
    /// Keeps the open view's Tailscale rule current.
    #[cfg(target_os = "macos")]
    _follow: Option<crate::shell::sso::tailscale_proxy::Following>,
    _store: Option<Subscription>,
    /// The rule of the server's admin its page was asked for under.
    under: Option<String>,
    /// Hears of another ([`Self::follow_admin_rule`]).
    _admin_rule: Vec<Subscription>,
    _asks: Option<gpui_kit::Task<()>>,
    /// What sends for its page; none outside an answer.
    sender: Option<sending::Sender>,
    /// Another for each page, so that an answer for the last one is dropped.
    run: usize,
}

impl EmbedView {
    pub fn new(
        id: String,
        embed: EmbedDto,
        tool: bool,
        store: WeakEntity<ChatStore>,
        cx: &mut Context<Self>,
    ) -> Self {
        let rpc = store.upgrade().map(|s| s.read(cx).rpc());
        let subscription = store.upgrade().map(|store| {
            cx.subscribe(&store, |this: &mut Self, _, event: &ChatStoreEvent, cx| {
                if let ChatStoreEvent::McpApp(event) = event {
                    this.app_event(event, cx);
                }
            })
        });
        Self {
            id,
            embed,
            tool,
            store,
            rpc,
            state: State::Closed,
            height: EMBED_DEFAULT_HEIGHT,
            view: None,
            #[cfg(target_os = "macos")]
            guard: None,
            app_id: None,
            started: false,
            told: false,
            dark: false,
            _theme: cx.observe_global::<ConduitTheme>(|this, cx| this.tell_theme(cx)),
            _page: None,
            _held: None,
            _rule: None,
            under: None,
            _admin_rule: Vec::new(),
            _asks: None,
            #[cfg(target_os = "macos")]
            _follow: None,
            _store: subscription,
            sender: None,
            run: 0,
        }
    }

    /// The same embed drawn again: a new one (another version of the
    /// answer) closes what was open.
    pub fn set(&mut self, embed: &EmbedDto, cx: &mut Context<Self>) {
        if *embed != self.embed {
            self.close(cx);
            self.embed = embed.clone();
        }
    }

    /// Takes the web view out, with its guard.
    fn drop_view(&mut self) {
        self.run += 1;
        #[cfg(target_os = "macos")]
        {
            self.guard = None;
            self._follow = None;
        }
        self.view = None;
        self._held = None;
        self._rule = None;
        self._admin_rule.clear();
        self._asks = None;
    }

    fn close(&mut self, cx: &mut Context<Self>) {
        self.stop_app(cx);
        self.drop_view();
        self._page = None;
        self.state = State::Closed;
        self.started = false;
        cx.notify();
    }

    fn stop_app(&mut self, _: &mut Context<Self>) {
        if let (Some(app_id), Some(rpc)) = (self.app_id.take(), &self.rpc) {
            // Sent as it is made; nothing waits for the answer.
            drop(rpc.call::<methods::McpAppsClose>(&McpAppRef { app_id }));
        }
    }

    /// What it embeds.
    pub fn embed(&self) -> &EmbedDto {
        &self.embed
    }

    /// Open, its page or app loaded.
    pub fn is_open(&self) -> bool {
        self.state == State::Open && self.view.is_some()
    }

    /// The app finished its handshake.
    pub fn started(&self) -> bool {
        self.started
    }

    /// Its height now, in points.
    pub fn height(&self) -> f32 {
        self.height
    }

    /// Why it could not be shown, if it could not.
    pub fn failure(&self) -> Option<&str> {
        match &self.state {
            State::Failed(reason) => Some(reason),
            _ => None,
        }
    }

    pub fn open(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        match self.embed.kind {
            EmbedKind::McpApp => self.open_app(window, cx),
            EmbedKind::Html | EmbedKind::Url => self.open_page(window, cx),
            EmbedKind::Unknown => {}
        }
    }

    /// Its web view is there. A page takes its room, and the chat hears of it,
    /// at once: held to rules, once those are set and it loads. Where they are
    /// `refused` ([`InlineWebView::refused`]), it never does. An app may still
    /// not start: until it does, it only waits.
    pub(super) fn opened(
        &mut self,
        refused: Option<oneshot::Receiver<()>>,
        cx: &mut Context<Self>,
    ) {
        self.told = false;
        self.state = State::Loading;
        let waits = refused.is_some() && self.embed.kind != EmbedKind::McpApp;
        self._held = refused.map(|refused| {
            cx.spawn(
                async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                    let refused = refused.await.is_ok();
                    let _ = this.update(cx, |s, cx| {
                        if refused {
                            s.drop_view();
                            s._page = None;
                            s.failed(cx);
                        } else if waits {
                            s.show_there(cx);
                        }
                    });
                },
            )
        });
        if !waits {
            self.show_there(cx);
        }
        cx.notify();
    }

    fn show_there(&mut self, cx: &mut Context<Self>) {
        self.state = State::Open;
        if self.embed.kind != EmbedKind::McpApp {
            self.tell_shown(cx);
        }
        cx.notify();
    }

    /// Once: somebody may have gone back to the chat's end since.
    fn tell_shown(&mut self, cx: &mut Context<Self>) {
        if std::mem::replace(&mut self.told, true) {
            return;
        }
        let _ = self
            .store
            .update(cx, |_, cx| cx.emit(ChatStoreEvent::EmbedOpened));
    }

    fn builder(&self, cx: &Context<Self>) -> wry::WebViewBuilder<'static> {
        let t = cx.conduit();
        let theme = preview::PreviewTheme::from_theme(t);
        let bg = {
            let hex = theme.background.trim_start_matches('#');
            let byte = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).unwrap_or(0);
            (byte(0), byte(2), byte(4), 255)
        };
        wry::WebViewBuilder::new()
            .with_incognito(true)
            .with_devtools(false)
            .with_background_color(bg)
            .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
    }

    /// A page from the answer: the card opens to it once the daemon gave it.
    fn open_page(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.embed.kind == EmbedKind::Html {
            self.under = self.rule(cx);
            self.follow_admin_rule(window, cx);
            if self.under.is_none() {
                self.state = State::Failed(cx.l10n().we_couldnt_reach_server());
                self._asks = server_rule::wait(cx);
                return cx.notify();
            }
        }
        let Some(rpc) = &self.rpc else {
            return self.failed(cx);
        };
        let call = rpc.call::<methods::EmbedsDocument>(&EmbedDocumentQuery {
            embed: self.embed.clone(),
            reports_height: true,
            under_server_rule: self.store.upgrade().is_none_or(|chat| {
                // Not known yet, it may be the server's.
                server_rule::is_servers(chat.read(cx), cx) != Some(false)
            }),
            asks_to_send: self.asks_to_send(),
        });
        self.state = State::Loading;
        self.height = EMBED_DEFAULT_HEIGHT;
        cx.notify();
        self._page = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let page = call.await;
                let _ = this.update_in(cx, |s, window, cx| match page {
                    Ok(page) => s.start_page(page, window, cx),
                    Err(e) => {
                        log::warn!("embed: no page: {e}");
                        s.failed(cx);
                    }
                });
            },
        ));
    }

    fn start_page(&mut self, page: EmbedDocument, window: &mut Window, cx: &mut Context<Self>) {
        let source = self.embed.source.clone().unwrap_or_default();
        let scripts = format!("{}\n;{}", page.frame_scripts, page.page_script);
        if self.embed.kind == EmbedKind::Url {
            let Ok(url) = url::Url::parse(&source) else {
                return self.failed(cx);
            };
            let builder = self
                .builder(cx)
                // What a browser puts behind a site without a ground.
                .with_background_color((255, 255, 255, 255))
                .with_initialization_script_for_main_only(scripts, false)
                .with_navigation_handler(|url: String| may_load(&url, true));
            return self.show(builder, page.html, Reach::Network(url.into()), window, cx);
        }
        // Without the rules nothing would hold it.
        let rules = page.content_rules.as_deref().map(serde_json::from_str);
        let Some(Ok(rules)) = rules else {
            return self.failed(cx);
        };
        let reach = Reach::Nothing { rules, scripts };
        self.show(html_view(&source), page.html, reach, window, cx);
    }

    /// The rule of the server's admin a tool's page is under.
    fn rule(&self, cx: &App) -> Option<String> {
        // Its chat gone, nobody knows whose page it is.
        let store = self.store.upgrade()?;
        server_rule::of_chat(store.read(cx), cx)
    }

    /// Starts again when the rule is another, or known at last. Without one there
    /// is no page: the account may be another.
    fn follow_admin_rule(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let look = |this: &mut Self, window: &mut Window, cx: &mut Context<Self>| {
            if !this._admin_rule.is_empty() && this.rule(cx) != this.under {
                this.drop_view();
                this._page = None;
                this.open(window, cx);
            }
        };
        self._admin_rule.clear();
        if let Some(state) = cx.try_global::<crate::AppState>() {
            let session = state.stores.session.clone();
            let said = cx.observe_in(&session, window, move |this, _, window, cx| {
                look(this, window, cx)
            });
            self._admin_rule.push(said);
        }
        // Once read, the chat may turn out to be under no rule.
        if let Some(chat) = self.store.upgrade() {
            let read = cx.observe_in(&chat, window, move |this, _, window, cx| {
                look(this, window, cx)
            });
            self._admin_rule.push(read);
        }
    }

    /// Asks for the Tailscale rule for the page `reach` shows (by its
    /// address, if it has one), then [`Self::show_with`].
    fn show(
        &mut self,
        builder: wry::WebViewBuilder<'static>,
        document: String,
        reach: Reach,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(target_os = "macos")]
        if cx.try_global::<crate::AppState>().is_some() {
            use crate::shell::sso::tailscale_proxy;
            self.state = State::Loading;
            cx.notify();
            let this = cx.entity().downgrade();
            let handle = window.window_handle();
            let asking = tailscale_proxy::with_current_rule(
                reach.target().to_string(),
                None,
                cx,
                move |rule, cx| {
                    let _ = handle.update(cx, |_, window, cx| {
                        this.update(cx, |s, cx| {
                            s.show_with(builder, &document, &reach, rule, window, cx)
                        })
                    });
                    gpui_kit::Task::ready(Ok(()))
                },
                Err,
            );
            self._rule = Some(cx.spawn(
                async move |this: WeakEntity<Self>, cx: &mut gpui_kit::AsyncApp| {
                    if let Err(e) = asking.await {
                        log::warn!("embed: not loaded: {e:?}");
                        let _ = this.update(cx, |s, cx| {
                            s.failed(cx);
                            if e == crate::shell::sso::NoPage::ServersUnread {
                                let why = cx.l10n().desktop_embed_servers_unread();
                                s.state = State::Failed(why);
                            }
                        });
                    }
                },
            ));
            return;
        }
        self.show_with(builder, &document, &reach, None, window, cx);
    }

    /// The embed could not be shown: an app the daemon started for it ends
    /// (Try Again starts another).
    fn failed(&mut self, cx: &mut Context<Self>) {
        self.stop_app(cx);
        self.state = State::Failed(cx.l10n().desktop_embed_load_failed());
        cx.notify();
    }

    /// Shows the web view `builder` makes with `rule` attached, then loads
    /// `document` in it; its top document's messages go to
    /// [`Self::on_page`] through the app's own handler (see
    /// [`super::web_guard`]); no wry IPC handler, which takes every frame's.
    /// A page by its address that the rule refuses is not loaded, and neither
    /// is anything when the rule could not be attached, or the content rules
    /// that hold it to `reach` could not be set.
    fn show_with(
        &mut self,
        builder: wry::WebViewBuilder<'static>,
        document: &str,
        reach: &Reach,
        rule: Option<conduit_protocol::TailscaleWebViewProxyDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let target = reach.target();
        #[cfg(target_os = "macos")]
        use crate::shell::sso::tailscale_proxy;
        #[cfg(target_os = "macos")]
        if !target.is_empty()
            && rule
                .as_ref()
                .is_some_and(|rule| tailscale_proxy::refuses(rule, target))
        {
            self.stop_app(cx);
            self.state = State::Failed(cx.l10n().desktop_embed_needs_tailscale());
            cx.notify();
            return;
        }
        let (tx, mut rx) = futures::channel::mpsc::unbounded::<FromPage>();
        let view = match reach {
            Reach::Network(_) => {
                InlineWebView::new(super::dropped_files::keep_from_page(builder), window)
            }
            Reach::Nothing { rules, scripts } => {
                InlineWebView::held_by(builder, window, scripts, rules)
            }
            Reach::Hosts { hosts, frames } => InlineWebView::held(builder, window, hosts, frames),
        };
        match view {
            Some(view) => {
                // Inside the card's border.
                view.round(cx.conduit().card_radius() - px(1.));
                #[cfg(target_os = "macos")]
                {
                    if !tailscale_proxy::attach(view.webview(), rule.as_ref()) {
                        self.failed(cx);
                        return;
                    }
                    let asks = tx.clone();
                    self.guard = super::web_guard::guard_with_windows(
                        view.webview(),
                        move |body| {
                            let _ = tx.unbounded_send(FromPage::Message(body));
                        },
                        move |url| {
                            let _ = asks.unbounded_send(FromPage::Window(url));
                        },
                    );
                    view.load(document);
                    self.follow_rule(target.to_string(), cx);
                }
                #[cfg(not(target_os = "macos"))]
                {
                    drop(tx);
                    let _ = (document, target, rule);
                }
                let refused = view.refused();
                self.view = Some(view);
                self.opened(refused, cx);
                self._page = Some(cx.spawn_in(
                    window,
                    async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                        while let Some(told) = rx.next().await {
                            let heard = this.update_in(cx, |s, window, cx| match told {
                                FromPage::Message(body) => s.on_page(body, window, cx),
                                FromPage::Window(url) => s.on_window(&url, cx),
                            });
                            if heard.is_err() {
                                break;
                            }
                        }
                    },
                ));
            }
            None => self.failed(cx),
        }
        cx.notify();
    }

    /// Keeps the open view's Tailscale rule current.
    #[cfg(target_os = "macos")]
    fn follow_rule(&mut self, target: String, cx: &mut Context<Self>) {
        self._follow =
            crate::shell::sso::tailscale_proxy::follow_page(target, None, Self::take_rule, cx);
    }

    /// Tailscale changed while the view is open: it takes the rule as it is
    /// now, or ends when there is none to be had.
    #[cfg(target_os = "macos")]
    fn take_rule(
        &mut self,
        rule: Result<Option<conduit_protocol::TailscaleWebViewProxyDto>, String>,
        cx: &mut Context<Self>,
    ) {
        use crate::shell::sso::tailscale_proxy;
        let kept = rule.is_ok_and(|rule| {
            self.view
                .as_ref()
                .is_some_and(|view| tailscale_proxy::attach(view.webview(), rule.as_ref()))
        });
        if !kept {
            log::warn!("embed: no current Tailscale rule, closed");
            self.drop_view();
            self._page = None;
            self.failed(cx);
        }
    }

    /// What the page sent.
    pub(crate) fn on_page(&mut self, body: String, window: &mut Window, cx: &mut Context<Self>) {
        if self.embed.kind == EmbedKind::McpApp {
            if let (Some(app_id), Some(rpc)) = (self.app_id.clone(), &self.rpc) {
                drop(rpc.call::<methods::McpAppsMessage>(&McpAppMessage {
                    app_id,
                    payload: body,
                }));
            }
            return;
        }
        match page_message(&body) {
            Some(PageMessage::Height(h)) => {
                let h = preview::shown_height(h);
                if (h - self.height).abs() >= 1. {
                    self.height = h;
                    cx.notify();
                }
            }
            // Which only the chat can bring into view: a page shown whole has
            // nothing to scroll. Only right after a click or key press in this
            // web view, which the app saw itself, and within the page.
            Some(PageMessage::Part(top)) => {
                let Some(view) = self.view.clone().filter(|_| self.led_to_part()) else {
                    return;
                };
                // Scrolled out of view since, or in a chat left since, it has no
                // place to go by.
                let Some(at) = view.top() else {
                    return;
                };
                let y = at + px(top.clamp(0., self.height));
                let _ = self
                    .store
                    .update(cx, |_, cx| cx.emit(ChatStoreEvent::PagePart { y }));
            }
            Some(PageMessage::Send(text)) => self.asked(&text, window, cx),
            _ => {}
        }
    }

    /// A page asked for a window. An MCP App's links go through its host, which
    /// asks first.
    fn on_window(&mut self, url: &str, cx: &mut Context<Self>) {
        if self.embed.kind != EmbedKind::McpApp
            && let Some(link) = window_link(url, || self.user_activated())
        {
            open_web_link(&link, cx);
        }
    }

    /// Whether the user just clicked or pressed a key in this embed's web
    /// view (used up by the one link it lets open).
    fn user_activated(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.view
                .as_ref()
                .is_some_and(|v| super::web_guard::take_activation(v.webview()))
        }
        #[cfg(not(target_os = "macos"))]
        false
    }

    /// [`Self::user_activated`], for a part of the page.
    fn led_to_part(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.view
                .as_ref()
                .is_some_and(|v| super::web_guard::take_activation_for_part(v.webview()))
        }
        #[cfg(not(target_os = "macos"))]
        false
    }

    /// An MCP App: the daemon loads its page and starts its host.
    fn open_app(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (Some(app), Some(store)) = (self.embed.app.clone(), self.store.upgrade()) else {
            return;
        };
        self.dark = cx.conduit().dark;
        let call = store
            .read(cx)
            .rpc()
            .call::<methods::McpAppsOpen>(&McpAppOpen {
                chat_id: store.read(cx).chat_id().to_string(),
                app,
                theme: theme_name(self.dark).into(),
                locale: cx.l10n().locale().to_string(),
                width: 0.,
            });
        self.state = State::Loading;
        self.started = false;
        self.height = APP_INITIAL_HEIGHT;
        cx.notify();
        self._page = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| match result {
                    Ok(session) => s.start_app(session, window, cx),
                    Err(e) => {
                        let reason = e
                            .args
                            .get("detail")
                            .cloned()
                            .filter(|d| !d.is_empty())
                            .unwrap_or_else(|| cx.l10n().error_message());
                        s.state = State::Failed(cx.l10n().mcp_app_load_failed(&reason));
                        cx.notify();
                    }
                });
            },
        ));
    }

    fn start_app(
        &mut self,
        session: conduit_protocol::McpAppSession,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.app_id = Some(session.app_id.clone());
        // It may have changed while the page was on its way.
        self.tell_theme(cx);
        let frames = session.frame_domains.clone();
        let builder = self
            .builder(cx)
            // The host page has no ground: the app stands on the chat's, which
            // a theme it follows goes with. WebKit's own is white.
            .with_transparent(true)
            // The page is loaded once and never navigates, and the app's
            // links go through the host (confirmed first): only frames do.
            .with_navigation_handler(from_its_start(move |url| frame_may_show(url, &frames)));
        let reach = Reach::Hosts {
            hosts: [session.connect_domains, session.resource_domains].concat(),
            frames: session.frame_domains,
        };
        self.show(builder, session.document, reach, window, cx);
    }

    /// Tells the running app of the window's theme, when it is another than
    /// the app was told last.
    fn tell_theme(&mut self, cx: &mut Context<Self>) {
        let dark = cx.conduit().dark;
        let (Some(app_id), Some(rpc)) = (&self.app_id, &self.rpc) else {
            return;
        };
        if std::mem::replace(&mut self.dark, dark) != dark {
            drop(rpc.call::<methods::McpAppsContext>(&McpAppContext {
                app_id: app_id.clone(),
                theme: Some(theme_name(dark).into()),
                width: None,
            }));
        }
    }

    fn app_event(&mut self, event: &McpAppEvent, cx: &mut Context<Self>) {
        if self.app_id.as_deref() != Some(event.app_id.as_str()) {
            return;
        }
        match event.kind {
            McpAppEventKind::Deliver => {
                if let (Some(view), Some(message)) = (&self.view, &event.message) {
                    #[cfg(target_os = "macos")]
                    {
                        let _ = view.webview().evaluate_script(&format!(
                            "{}({});",
                            super::web_guard::APP_DELIVER,
                            preview::js_string(message)
                        ));
                    }
                    #[cfg(not(target_os = "macos"))]
                    let _ = (view, message);
                }
            }
            McpAppEventKind::Resize => {
                if let Some(h) = event.height {
                    self.tell_shown(cx);
                    self.height = (h as f32).clamp(APP_MIN_HEIGHT, APP_MAX_HEIGHT);
                    cx.notify();
                }
            }
            McpAppEventKind::Started => {
                self.started = true;
                self.tell_shown(cx);
                cx.notify();
            }
            McpAppEventKind::Closed => {
                self.app_id = None;
                self.drop_view();
                self._page = None;
                self.state = State::Failed(if self.started {
                    cx.l10n().desktop_embed_load_failed()
                } else {
                    cx.l10n().mcp_app_did_not_start()
                });
                cx.notify();
            }
            McpAppEventKind::Unknown => {}
        }
    }

    fn card(
        &self,
        title: String,
        message: String,
        action: Option<(String, bool)>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let r = t.roles;
        let m = t.metrics;
        let this = cx.entity().downgrade();
        let glyph = if self.embed.kind == EmbedKind::McpApp {
            IconName::AppWindow
        } else {
            IconName::Globe
        };
        div()
            .id(ElementId::Name(format!("embed-card-{}", self.id).into()))
            .role(Role::Group)
            .aria_label(SharedString::from(title.clone()))
            .w_full()
            .px(px(12.))
            .py(px(10.))
            .flex()
            .flex_col()
            .gap(px(6.))
            .rounded(t.card_radius())
            .border_1()
            .border_color(r.border)
            .bg(conduit_components::views::kit::raised_fill(t))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(icon(glyph, 14., r.text_subtle))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(px(m.control))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(r.text)
                            .child(SharedString::from(title)),
                    ),
            )
            .child(
                div()
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(message)),
            )
            .when_some(action, |d, (label, busy)| {
                d.child(
                    div().flex().child(
                        Button::new(
                            ElementId::Name(format!("embed-open-{}", self.id).into()),
                            label,
                        )
                        .disabled(busy)
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = this.update(cx, |s, cx| s.open(window, cx));
                        })),
                    ),
                )
            })
            .into_any_element()
    }
}

impl Drop for EmbedView {
    fn drop(&mut self) {
        // The daemon's host for the app goes with its view.
        if let (Some(app_id), Some(rpc)) = (self.app_id.take(), &self.rpc) {
            drop(rpc.call::<methods::McpAppsClose>(&McpAppRef { app_id }));
        }
    }
}

impl Render for EmbedView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let app = self.embed.app.clone();
        let title = match (&app, self.tool) {
            (Some(app), _) => app.tool_name.clone(),
            (None, true) => l10n.desktop_embed_tool_title(),
            (None, false) => l10n.desktop_embed_title(),
        };
        match &self.state {
            State::Closed => {
                let (message, action) = match (&app, self.embed.kind) {
                    (Some(app), _) => (
                        l10n.mcp_app_preview_description(&app.server_id),
                        l10n.mcp_app_open(),
                    ),
                    (None, EmbedKind::Url) => (
                        self.embed.source.clone().unwrap_or_default(),
                        l10n.open_preview(),
                    ),
                    _ => (l10n.desktop_embed_description(), l10n.open_preview()),
                };
                self.card(title, message, Some((action, false)), &t, cx)
            }
            State::Loading => self.card(title, l10n.desktop_loading(), None, &t, cx),
            State::Failed(reason) => {
                let reason = reason.clone();
                self.card(title, reason, Some((l10n.retry(), false)), &t, cx)
            }
            State::Open => {
                let Some(view) = self.view.clone() else {
                    return div().h(px(self.height)).into_any_element();
                };
                let this = cx.entity().downgrade();
                let waiting = self.embed.kind == EmbedKind::McpApp && !self.started;
                div()
                    .id(ElementId::Name(format!("embed-{}", self.id).into()))
                    .role(Role::Group)
                    .aria_label(SharedString::from(title.clone()))
                    .w_full()
                    .flex()
                    .flex_col()
                    .gap(px(4.))
                    .child(
                        div()
                            .relative()
                            .w_full()
                            .rounded(t.card_radius())
                            .overflow_hidden()
                            .border_1()
                            .border_color(r.border)
                            .child(inline_web(view, self.height))
                            .when(waiting, |d| {
                                d.child(
                                    div()
                                        .absolute()
                                        .inset_0()
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .child(super::blocks::spinner(
                                            ElementId::Name(
                                                format!("embed-wait-{}", self.id).into(),
                                            ),
                                            16.,
                                            r.text_subtle,
                                        )),
                                )
                            }),
                    )
                    .child(
                        div().flex().justify_end().child(
                            conduit_components::views::kit::IconButton::new(
                                ElementId::Name(format!("embed-close-{}", self.id).into()),
                                IconName::X,
                                l10n.desktop_embed_close(),
                            )
                            .size(24., 12.)
                            .tooltip(l10n.desktop_embed_close())
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = this.update(cx, |s, cx| s.close(cx));
                            })),
                        ),
                    )
                    .into_any_element()
            }
        }
    }
}

#[cfg(test)]
mod tests;

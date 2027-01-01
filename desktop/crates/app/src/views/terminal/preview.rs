//! A listening port's page in a window of its own, as mobile's port
//! preview: Back, Forward, Reload and Open in Browser, the page's address
//! (`localhost:5173/docs`) in the title bar.
//!
//! The page loads from the daemon's preview listener on this Mac
//! (`terminal.previewPort`), which adds the terminal's credential and a
//! sign-in proxy's cookies on the way through, so the web view holds
//! neither. The core's navigation script follows the links Open WebUI's
//! proxy reports instead of following them; a page's link to the port
//! (`http://localhost:5173/x`) stays in the preview, any other web address
//! opens in the default browser, and anything else is refused.
//!
//! What the page loads may come from anywhere, so it loads only once the
//! daemon's Tailscale web view rule is attached to its data store, as an
//! embed in a chat does, and the rule follows Tailscale while it is open.
//! When the rule can't be refreshed the page goes, and the window offers
//! Retry.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::window::{
    TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region, open_window_clear_root,
};
use conduit_protocol::{TerminalPortRef, methods};
use futures::StreamExt as _;
use futures::channel::mpsc;
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Bounds, ClickEvent, Context, Entity, FontWeight, Role, SharedString, Task, Window,
    WindowBounds, div, px, size,
};
use gpui_webview::WebView;

use crate::l10n::ActiveL10n as _;
use crate::shell::sso::NoPage;
use crate::stores::Stores;
#[cfg(target_os = "macos")]
use crate::views::chat::held_page::{self, HeldPage};

/// Where a navigation the page starts may go.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
    /// The preview's own page, or `about:`: load it.
    Allow,
    /// The port's address on the terminal's machine: load this instead.
    Load(String),
    /// Another web address: the default browser.
    External(String),
    Block,
}

/// `url`'s route in the preview served at `origin` (`http://127.0.0.1:P`)
/// for `port` on the terminal's machine.
pub fn route(url: &str, origin: &str, port: u16) -> Route {
    if url.starts_with("about:") {
        return Route::Allow;
    }
    let Ok(parsed) = url::Url::parse(url) else {
        return Route::Block;
    };
    if !matches!(parsed.scheme(), "http" | "https") {
        return Route::Block;
    }
    let own = url::Url::parse(origin).ok();
    if own.as_ref().is_some_and(|o| {
        o.host_str() == parsed.host_str()
            && o.port_or_known_default() == parsed.port_or_known_default()
    }) {
        return Route::Allow;
    }
    let local = matches!(
        parsed.host_str(),
        Some("localhost" | "127.0.0.1" | "0.0.0.0" | "[::1]" | "::1")
    );
    if local && parsed.port_or_known_default() == Some(port) {
        let mut path = parsed.path().to_string();
        if let Some(q) = parsed.query() {
            path.push('?');
            path.push_str(q);
        }
        if let Some(f) = parsed.fragment() {
            path.push('#');
            path.push_str(f);
        }
        return Route::Load(format!("{origin}{path}"));
    }
    if local {
        // Another port on the terminal's machine (or this Mac): not shown.
        return Route::Block;
    }
    Route::External(url.to_string())
}

/// What the title bar says for a page at `url`: `localhost:5173/docs`.
pub fn address(url: &str, origin: &str, port: u16) -> String {
    let rest = url.strip_prefix(origin).unwrap_or("/");
    let rest = if rest == "/" { "" } else { rest };
    let rest = if rest.starts_with("/.conduit-preview/") {
        ""
    } else {
        rest
    };
    format!("localhost:{port}{rest}")
}

/// The entry address with the page to land on: Open in Browser.
pub fn entry_to(entry: &str, url: &str, origin: &str) -> String {
    let path = url.strip_prefix(origin).unwrap_or("/");
    let path = if path.is_empty() || path.starts_with("/.conduit-preview/") {
        "/"
    } else {
        path
    };
    let encoded: String = url::form_urlencoded::byte_serialize(path.as_bytes()).collect();
    format!("{entry}?to={encoded}")
}

enum PageEvent {
    Loaded(String),
    Load(String),
    External(String),
}

pub struct PortPreview {
    /// None when it had to go: the window then offers Retry.
    page: Option<Page>,
    /// Retry's lookup of the Tailscale rule.
    asking: Option<Task<()>>,
    /// Why Retry found no page.
    why: Option<NoPage>,
    scripts: Vec<String>,
    /// The terminal the page comes from: its rule goes by that, as the page's
    /// own address is the daemon's.
    server: String,
    origin: String,
    entry: String,
    port: u16,
    url: String,
    can_back: bool,
    can_forward: bool,
}

struct Page {
    webview: Entity<WebView>,
    _events: Task<()>,
    /// Keeps the page's Tailscale rule current.
    #[cfg(target_os = "macos")]
    _follow: Option<crate::shell::sso::tailscale_proxy::Following>,
    /// The app's rules for a page it did not write: no file picker,
    /// capture or new window, and a link out only right after a click or
    /// key press in the page ([`crate::views::chat::web_guard`]).
    #[cfg(target_os = "macos")]
    _guard: Option<crate::views::chat::web_guard::Guard>,
    /// What its pages load through.
    #[cfg(target_os = "macos")]
    held: HeldPage<held_page::Web>,
    /// Ends the page when that can't be.
    #[cfg(target_os = "macos")]
    _refused: Option<Task<()>>,
}

impl PortPreview {
    /// What the title bar says: `localhost:5173/about`.
    pub fn address(&self) -> String {
        address(&self.url, &self.origin, self.port)
    }

    /// Runs `js` in the page (the E2E's clicks).
    pub fn eval(&self, js: &str, cx: &App) {
        if let Some(page) = &self.page {
            let _ = page.webview.read(cx).raw().evaluate_script(js);
        }
    }

    fn in_page(&self, cx: &mut Context<Self>, f: impl FnOnce(&mut WebView)) {
        if let Some(page) = &self.page {
            page.webview.update(cx, |w, _| f(w));
        }
    }

    fn go(&self, url: &str, cx: &mut Context<Self>) {
        #[cfg(target_os = "macos")]
        if let Some(page) = &self.page {
            let _ = cx;
            page.held.go(url);
        }
        #[cfg(not(target_os = "macos"))]
        self.in_page(cx, |w| crate::shell::web_gate::go(w.raw(), url));
    }

    fn back(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.in_page(cx, |w| {
            let _ = w.back();
        });
    }

    fn forward(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.in_page(cx, |w| {
            let _ = w.forward();
        });
    }

    /// Whether the user just clicked or pressed a key in the page (used up
    /// by the one link it lets open).
    fn user_activated(&self, cx: &App) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.page.as_ref().is_some_and(|page| {
                crate::views::chat::web_guard::take_activation(page.webview.read(cx).raw())
            })
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = cx;
            false
        }
    }

    fn reload(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.in_page(cx, |w| {
            let _ = w.raw().reload();
        });
    }

    fn open_in_browser(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        cx.open_url(&entry_to(&self.entry, &self.url, &self.origin));
    }

    /// Loads `start` in a web view that has the Tailscale `rule`. One that
    /// can't be given it loads nothing.
    fn show(
        &mut self,
        start: &str,
        rule: Option<conduit_protocol::TailscaleWebViewProxyDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let (tx, mut rx) = mpsc::unbounded::<PageEvent>();
        let (nav, loads) = (tx.clone(), tx);
        let (nav_origin, port) = (self.origin.clone(), self.port);
        let mut builder = wry::WebViewBuilder::new()
            .with_incognito(true)
            .with_devtools(false)
            .with_navigation_handler(move |url: String| match route(&url, &nav_origin, port) {
                Route::Allow => true,
                Route::Load(to) => {
                    let _ = nav.unbounded_send(PageEvent::Load(to));
                    false
                }
                Route::External(to) => {
                    let _ = nav.unbounded_send(PageEvent::External(to));
                    false
                }
                Route::Block => false,
            })
            .with_on_page_load_handler(move |event, url| {
                if matches!(event, wry::PageLoadEvent::Finished) {
                    let _ = loads.unbounded_send(PageEvent::Loaded(url));
                }
            })
            .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
        for script in &self.scripts {
            builder = builder.with_initialization_script(script.clone());
        }
        let webview = cx.new(|cx| {
            WebView::build(builder, window, cx).expect("a WKWebView always builds on macOS")
        });
        #[cfg(target_os = "macos")]
        let held = crate::shell::web_gate::shut(webview.read(cx).raw());
        #[cfg(target_os = "macos")]
        if !crate::shell::sso::tailscale_proxy::attach(webview.read(cx).raw(), rule.as_ref()) {
            return self.end(cx);
        }
        #[cfg(not(target_os = "macos"))]
        let _ = rule;
        self.page = Some(Page {
            _events: cx.spawn(async move |this, cx| {
                while let Some(event) = rx.next().await {
                    if this
                        .update(cx, |p: &mut Self, cx| p.on_page(event, cx))
                        .is_err()
                    {
                        break;
                    }
                }
            }),
            #[cfg(target_os = "macos")]
            _follow: self.follow_rule(cx),
            #[cfg(target_os = "macos")]
            _guard: crate::views::chat::web_guard::guard(webview.read(cx).raw(), |_| {}),
            #[cfg(target_os = "macos")]
            _refused: held.refused().map(|refused| {
                cx.spawn(async move |this, cx| {
                    if refused.await.is_ok() {
                        let _ = this.update(cx, |p: &mut Self, cx| p.end(cx));
                    }
                })
            }),
            #[cfg(target_os = "macos")]
            held,
            webview,
        });
        self.go(start, cx);
        cx.notify();
    }

    /// Keeps the open page's Tailscale rule current.
    #[cfg(target_os = "macos")]
    fn follow_rule(
        &self,
        cx: &mut Context<Self>,
    ) -> Option<crate::shell::sso::tailscale_proxy::Following> {
        crate::shell::sso::tailscale_proxy::follow_page(
            self.server.clone(),
            None,
            Self::take_rule,
            cx,
        )
    }

    /// Tailscale changed while the page is open: it takes the rule as it is
    /// now, or goes when there is none to be had.
    #[cfg(target_os = "macos")]
    fn take_rule(
        &mut self,
        rule: Result<Option<conduit_protocol::TailscaleWebViewProxyDto>, String>,
        cx: &mut Context<Self>,
    ) {
        use crate::shell::sso::tailscale_proxy;
        let kept = rule.is_ok_and(|rule| {
            self.page.as_ref().is_some_and(|page| {
                tailscale_proxy::attach(page.webview.read(cx).raw(), rule.as_ref())
            })
        });
        if !kept {
            log::warn!("port preview: no current Tailscale rule, closed");
            self.end(cx);
        }
    }

    /// The page goes; the window stays, with Retry.
    #[cfg(target_os = "macos")]
    fn end(&mut self, cx: &mut Context<Self>) {
        self.page = None;
        self.why = None;
        self.can_back = false;
        self.can_forward = false;
        cx.notify();
    }

    /// Shows the page it was on again, once there is a rule for it.
    fn retry(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let start = entry_to(&self.entry, &self.url, &self.origin);
        let this = cx.entity().downgrade();
        let handle = window.window_handle();
        let asking = with_rule(&self.server, cx, move |rule, cx| {
            let _ = handle.update(cx, |_, window, cx| {
                this.update(cx, |p, cx| p.show(&start, rule, window, cx))
            });
        });
        self.asking = Some(cx.spawn(async move |this, cx| {
            let asked = asking.await;
            let _ = this.update(cx, |p, cx| {
                p.asking = None;
                p.why = asked.err();
                cx.notify();
            });
        }));
        cx.notify();
    }

    fn on_page(&mut self, event: PageEvent, cx: &mut Context<Self>) {
        match event {
            PageEvent::Loaded(url) => {
                self.url = url;
                #[cfg(target_os = "macos")]
                if let Some(page) = &self.page {
                    use wry::WebViewExtMacOS as _;
                    let view = page.webview.read(cx).raw().webview();
                    // SAFETY: plain property reads on the main thread.
                    unsafe {
                        self.can_back = view.canGoBack();
                        self.can_forward = view.canGoForward();
                    }
                }
                cx.notify();
            }
            PageEvent::Load(url) => {
                self.go(&url, cx);
            }
            // A link the page opens elsewhere: http(s) or mailto only, and
            // only right after a click or key press in the page (a page
            // navigating on its own opens nothing).
            PageEvent::External(url) => {
                if self.user_activated(cx) {
                    crate::views::chat::markdown::open_web_link(&url, cx);
                } else {
                    log::warn!("a port preview asked to open a link without a click: refused");
                }
            }
        }
    }
}

impl Render for PortPreview {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let l = cx.l10n().clone();
        let title = address(&self.url, &self.origin, self.port);
        let this = cx.entity().downgrade();
        let act = |f: fn(&mut PortPreview, &mut Window, &mut Context<PortPreview>)| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                this.update(cx, |p, cx| f(p, window, cx)).ok();
            }) as conduit_components::views::kit::ClickHandler
        };
        let toolbar = div()
            .id("port-preview-toolbar")
            .role(Role::Toolbar)
            .flex()
            .items_center()
            .gap(px(2.))
            .child(
                IconButton::new("port-preview-back", IconName::ArrowLeft, l.back())
                    .size(30., 16.)
                    .round()
                    .disabled(!self.can_back)
                    .on_click(act(Self::back)),
            )
            .child(
                IconButton::new(
                    "port-preview-forward",
                    IconName::ArrowRight,
                    l.terminal_port_preview_forward(),
                )
                .size(30., 16.)
                .round()
                .disabled(!self.can_forward)
                .on_click(act(Self::forward)),
            )
            .child(
                IconButton::new(
                    "port-preview-reload",
                    IconName::RotateCw,
                    l.terminal_port_preview_reload(),
                )
                .size(30., 16.)
                .round()
                .disabled(self.page.is_none())
                .on_click(act(Self::reload)),
            );
        let open = IconButton::new(
            "port-preview-open-in-browser",
            IconName::ExternalLink,
            l.terminal_open_in_browser_action(),
        )
        .size(30., 16.)
        .round()
        .on_click(act(Self::open_in_browser));
        let content = match &self.page {
            Some(page) => div().flex_1().min_h_0().child(page.webview.clone()),
            None => div()
                .flex_1()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(12.))
                .text_size(px(m.control))
                .text_color(r.text_subtle)
                .child(SharedString::from(no_page_words(self.why.as_ref(), &l)))
                .child(
                    Button::new("port-preview-retry", l.retry())
                        .disabled(self.asking.is_some())
                        .on_click(act(Self::retry)),
                ),
        };
        div()
            .size_full()
            .flex()
            .flex_col()
            .bg(r.window)
            .child(
                drag_region("port-preview-titlebar")
                    .h(px(TOOLBAR_HEIGHT))
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .pl(px(TRAFFIC_LIGHTS_WIDTH + 6.))
                    .pr(px(12.))
                    .child(toolbar)
                    .child(
                        div()
                            .id("port-preview-address")
                            .role(Role::Heading)
                            .aria_label(SharedString::from(title.clone()))
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_center()
                            .text_size(px(m.control))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(r.text)
                            .child(SharedString::from(title)),
                    )
                    .child(open),
            )
            .child(content)
    }
}

/// Asks the daemon for a preview of `port` and opens it in a window.
pub fn open(stores: Stores, handle: String, port: u16, cx: &mut App) {
    let asked_under = cx.default_global::<super::AccountWindows>().0;
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::TerminalPreviewPort>(&TerminalPortRef {
        handle,
        port: port.into(),
    });
    cx.spawn(async move |cx| match call.await {
        Ok(preview) => {
            cx.update(|cx| {
                // Another account signed in meanwhile: the preview was the
                // last account's, and its windows are closed.
                if cx.default_global::<super::AccountWindows>().0 == asked_under {
                    open_window(stores, asked_under, preview, port, cx);
                }
            });
        }
        Err(e) => {
            log::warn!("terminal.previewPort: {e}");
            cx.update(|cx| {
                if cx.default_global::<super::AccountWindows>().0 == asked_under {
                    not_opened(&stores, None, cx);
                }
            });
        }
    })
    .detach();
}

/// Why there is no page.
fn no_page_words(why: Option<&NoPage>, l10n: &crate::l10n::L10n) -> String {
    match why {
        Some(NoPage::ServersUnread) => l10n.desktop_embed_servers_unread(),
        _ => l10n.terminal_port_preview_load_failed(),
    }
}

fn not_opened(stores: &Stores, why: Option<NoPage>, cx: &mut App) {
    let text = no_page_words(why.as_ref(), cx.l10n());
    stores.toasts.update(cx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Error, text, cx)
    });
}

/// The preview windows open now, for the E2E.
#[derive(Default)]
/// Weak: a closed preview's page goes with its window.
pub struct OpenPreviews(
    pub  Vec<(
        u16,
        gpui_kit::AnyWindowHandle,
        gpui_kit::WeakEntity<PortPreview>,
    )>,
);

impl gpui_kit::Global for OpenPreviews {}

/// Runs `open` with the daemon's Tailscale rule for a page that may load
/// from anywhere; why not when it can't be had, and `open` doesn't run.
fn with_rule(
    server: &str,
    cx: &mut App,
    open: impl FnOnce(Option<conduit_protocol::TailscaleWebViewProxyDto>, &mut App) + 'static,
) -> Task<Result<(), NoPage>> {
    #[cfg(target_os = "macos")]
    return crate::shell::sso::tailscale_proxy::with_current_rule(
        server.to_string(),
        None,
        cx,
        move |rule, cx| {
            open(rule, cx);
            Task::ready(Ok(()))
        },
        |e| {
            log::warn!("port preview: not loaded: {e:?}");
            Err(e)
        },
    );
    #[cfg(not(target_os = "macos"))]
    {
        let _ = server;
        open(None, cx);
        Task::ready(Ok(()))
    }
}

/// Opens the preview's window once its Tailscale rule is known, unless
/// another account signed in since `asked_under`.
fn open_window(
    stores: Stores,
    asked_under: u64,
    preview: conduit_protocol::TerminalPreview,
    port: u16,
    cx: &mut App,
) {
    let current = move |cx: &mut App| cx.default_global::<super::AccountWindows>().0 == asked_under;
    let server = preview.server.clone();
    let opening = with_rule(&server, cx, move |rule, cx| {
        if current(cx) {
            open_with_rule(preview, port, rule, cx);
        }
    });
    cx.spawn(async move |cx| {
        if let Err(why) = opening.await {
            cx.update(|cx| {
                if current(cx) {
                    not_opened(&stores, Some(why), cx);
                }
            });
        }
    })
    .detach();
}

fn open_with_rule(
    preview: conduit_protocol::TerminalPreview,
    port: u16,
    rule: Option<conduit_protocol::TailscaleWebViewProxyDto>,
    cx: &mut App,
) {
    let entry = preview.url;
    let Ok(parsed) = url::Url::parse(&entry) else {
        return;
    };
    let origin = format!(
        "{}://{}:{}",
        parsed.scheme(),
        parsed.host_str().unwrap_or("127.0.0.1"),
        parsed.port_or_known_default().unwrap_or(80)
    );
    let title = format!("localhost:{port}");
    let bounds = Bounds::centered(None, size(px(1000.), px(720.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(420.), px(320.)));
    let opened = open_window_clear_root(options, cx, move |window, cx| {
        cx.new(|cx| {
            let mut view = PortPreview {
                page: None,
                asking: None,
                why: None,
                scripts: preview.scripts,
                server: preview.server,
                url: format!("{origin}/"),
                origin,
                entry: entry.clone(),
                port,
                can_back: false,
                can_forward: false,
            };
            view.show(&entry, rule, window, cx);
            view
        })
    });
    match opened {
        Ok((handle, view)) => {
            let open = &mut cx.default_global::<OpenPreviews>().0;
            open.retain(|(_, _, v)| v.upgrade().is_some());
            open.push((port, handle, view.downgrade()));
        }
        Err(e) => log::error!("could not open a port preview: {e}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ORIGIN: &str = "http://127.0.0.1:50123";
    const SERVER: &str = "https://terminal.example.com";

    /// A preview answered after another account signed in opens no window:
    /// the account change already ended the last account's previews.
    #[gpui_kit::test]
    fn a_preview_answered_after_an_account_change_opens_nothing(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalPreviewPort>(conduit_protocol::TerminalPreview {
            url: "http://127.0.0.1:50123/?key=k".into(),
            scripts: vec![],
            server: SERVER.into(),
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let late = daemon.hold::<methods::TerminalPreviewPort>();
        cx.update(|cx| open(stores.clone(), "handle-avery".into(), 5173, cx));
        cx.run_until_parked();
        cx.update(super::super::close_account_windows);
        drop(late);
        cx.run_until_parked();
        cx.update(|cx| {
            assert!(
                cx.default_global::<OpenPreviews>().0.is_empty(),
                "the last account's preview opened after the change"
            )
        });
    }

    /// #1863: a preview asks for its Tailscale rule and opens nothing until
    /// it has it; without one it never opens, and a notice says so. The Mac's
    /// only: elsewhere there is no rule.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_preview_waits_for_its_tailscale_rule(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalPreviewPort>(conduit_protocol::TerminalPreview {
            url: "http://127.0.0.1:50123/?key=k".into(),
            scripts: vec![],
            server: SERVER.into(),
        });
        daemon.once::<methods::TailscaleWebviewProxy>(Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::DISCONNECTED,
            "lost",
        )));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        cx.update(|cx| crate::install_state_for_test(stores.clone(), cx));
        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        cx.update(|cx| open(stores.clone(), "handle-avery".into(), 5173, cx));
        cx.run_until_parked();
        assert_eq!(rule_lookups(&daemon), 1);
        assert_eq!(cx.windows().len(), 0, "opened before it had its rule");
        held.release();
        cx.run_until_parked();
        assert_eq!(cx.windows().len(), 0, "opened without a rule");
        let said = cx.update(|cx| cx.l10n().terminal_port_preview_load_failed());
        cx.update(|cx| {
            let toasts = &stores.toasts.read(cx).toasts;
            assert!(toasts.iter().any(|t| t.message == said));
        });
    }

    /// How often a preview asked for its rule: each time for the terminal's
    /// page, and with no routing of its own.
    #[cfg(target_os = "macos")]
    fn rule_lookups(daemon: &crate::stores::rpc::fake::FakeDaemon) -> usize {
        let calls = daemon.calls::<methods::TailscaleWebviewProxy>();
        for call in &calls {
            assert_eq!(call["targetUrl"], SERVER);
            assert!(call["routing"].is_null());
        }
        calls.len()
    }

    /// A preview whose rule can't be refreshed ends its page, and Retry
    /// is what is left. A test window has no web view, so `page` is none
    /// from the start; Back going shows the page was ended.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn an_open_preview_ends_when_its_rule_cannot_be_refreshed(cx: &mut gpui_kit::TestAppContext) {
        use gpui_kit::AppContext as _;

        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        daemon.once::<methods::TailscaleWebviewProxy>(Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::DISCONNECTED,
            "lost",
        )));
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| Stores::for_test(daemon.rpc(), temp.path(), cx));
        let tailscale = stores.tailscale.clone();
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let preview = cx.new(|_| PortPreview {
            page: None,
            asking: None,
            why: None,
            scripts: vec![],
            server: SERVER.into(),
            origin: ORIGIN.into(),
            entry: format!("{ORIGIN}/?key=k"),
            port: 5173,
            url: format!("{ORIGIN}/docs"),
            can_back: true,
            can_forward: false,
        });
        let _following = preview.update(cx, |p, cx| p.follow_rule(cx));
        tailscale.update(cx, |_, cx| cx.notify());
        cx.run_until_parked();
        assert_eq!(rule_lookups(&daemon), 1);
        preview.read_with(cx, |p, _| assert!(p.page.is_none() && !p.can_back));
    }

    /// Try Again says why there is no page still, as the first opening does.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_retry_says_that_the_saved_servers_are_unread(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TailscaleWebviewProxy>(
            conduit_protocol::TailscaleWebViewProxyDto {
                enabled: true,
                host: "127.0.0.1".into(),
                port: 1,
                servers_unread: true,
                ..Default::default()
            },
        );
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let (preview, vcx) = cx.add_window_view(|_, _| PortPreview {
            page: None,
            asking: None,
            why: None,
            scripts: vec![],
            server: SERVER.into(),
            origin: ORIGIN.into(),
            entry: format!("{ORIGIN}/?key=k"),
            port: 5173,
            url: format!("{ORIGIN}/docs"),
            can_back: false,
            can_forward: false,
        });
        preview.update_in(vcx, |p, window, cx| p.retry(window, cx));
        vcx.run_until_parked();
        let (said, unread) = vcx.update(|_, cx| {
            let why = preview.read(cx).why.as_ref();
            (
                no_page_words(why, cx.l10n()),
                cx.l10n().desktop_embed_servers_unread(),
            )
        });
        assert_eq!(said, unread);
    }

    #[test]
    fn the_preview_keeps_its_own_pages_and_the_port() {
        assert_eq!(
            route("http://127.0.0.1:50123/about", ORIGIN, 5173),
            Route::Allow
        );
        assert_eq!(route("about:blank", ORIGIN, 5173), Route::Allow);
        assert_eq!(
            route("http://localhost:5173/docs?a=1#b", ORIGIN, 5173),
            Route::Load(format!("{ORIGIN}/docs?a=1#b"))
        );
        assert_eq!(
            route("http://127.0.0.1:5173/", ORIGIN, 5173),
            Route::Load(format!("{ORIGIN}/"))
        );
    }

    #[test]
    fn other_addresses_leave_or_are_refused() {
        assert_eq!(
            route("https://example.com/x", ORIGIN, 5173),
            Route::External("https://example.com/x".into())
        );
        assert_eq!(route("http://localhost:8080/", ORIGIN, 5173), Route::Block);
        assert_eq!(route("file:///etc/hosts", ORIGIN, 5173), Route::Block);
        assert_eq!(route("javascript:alert(1)", ORIGIN, 5173), Route::Block);
    }

    #[test]
    fn the_title_and_open_in_browser_name_the_page() {
        assert_eq!(
            address(&format!("{ORIGIN}/"), ORIGIN, 5173),
            "localhost:5173"
        );
        assert_eq!(
            address(&format!("{ORIGIN}/docs?p=2"), ORIGIN, 5173),
            "localhost:5173/docs?p=2"
        );
        assert_eq!(
            address(&format!("{ORIGIN}/.conduit-preview/k"), ORIGIN, 5173),
            "localhost:5173"
        );
        assert_eq!(
            entry_to(
                &format!("{ORIGIN}/.conduit-preview/k"),
                &format!("{ORIGIN}/a b?x=1"),
                ORIGIN
            ),
            format!("{ORIGIN}/.conduit-preview/k?to=%2Fa+b%3Fx%3D1")
        );
    }
}

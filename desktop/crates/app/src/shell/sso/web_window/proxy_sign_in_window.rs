//! The window of a sign-in behind a sign-in proxy
//! ([`crate::shell::sso::proxy_sign_in`]): the proxy's page first, then Open
//! WebUI's own, in one web view with one store.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use futures::FutureExt as _;
use futures::channel::{mpsc, oneshot};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyWindowHandle, App, AsyncApp, Bounds, Entity, Task, WeakEntity, WindowBounds, px, size,
};
use gpui_webview::WebView;

use super::{SsoWindow, close, cookies_sent_to, tailscale_proxy};
use crate::shell::sso::NoPage;
use crate::shell::sso::attempt::Attempt;
use crate::shell::sso::proxy_sign_in::{Account, ProxyWindow, Reports, sign_in};
use crate::shell::sso::web_sign_in::{Nav, WebSignInOutcome, nav, proxy_nav};
use crate::shell::sso::{origin_of, start_url};
use crate::stores::rpc::Rpc;
use conduit_components::window::open_window_clear_root;

/// Where the approval page's callback goes, once there is an approval page.
type Prefix = Arc<Mutex<Option<String>>>;

struct Open {
    handle: AnyWindowHandle,
    view: WeakEntity<SsoWindow>,
    server_url: String,
    prefix: Prefix,
    attempt: Attempt,
    cx: AsyncApp,
}

impl ProxyWindow for Open {
    fn cookies(&self) -> Result<BTreeMap<String, String>, String> {
        // Read outside any GPUI borrow: wry pumps the run loop while it
        // waits for WKHTTPCookieStore.
        let webview = self
            .view
            .read_with(&self.cx, |v, cx| {
                v.webview.as_ref().map(|w| w.read(cx).handle())
            })
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "the sign-in window has no web view".to_string())?;
        cookies_sent_to(webview.raw(), &self.server_url)
    }

    fn approve(&self, url: &str, callback_prefix: &str) -> bool {
        // As the URL parser writes it: wry unwraps what NSURL makes of it.
        let Ok(url) = url::Url::parse(url) else {
            return false;
        };
        let Some(webview) = self
            .view
            .read_with(&self.cx, |v, cx| {
                v.webview.as_ref().map(|w| w.read(cx).handle())
            })
            .ok()
            .flatten()
        else {
            return false;
        };
        let Ok(mut prefix) = self.prefix.lock() else {
            return false;
        };
        *prefix = Some(callback_prefix.to_string());
        drop(prefix);
        webview.raw().load_url(url.as_str()).is_ok()
    }

    fn answered(&self) {
        self.attempt.answered();
    }

    fn close(&self) {
        close(self.handle, &self.view, &mut self.cx.clone());
    }
}

pub fn run(
    account: Account,
    title: String,
    rpc: Rpc,
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let Some(start) = start_url(&account.refusal.address) else {
        return Task::ready(WebSignInOutcome::Failed(
            "not an http(s) server address".into(),
        ));
    };
    attempt.clone().open(
        start.clone(),
        None,
        WebSignInOutcome::Cancelled,
        cx,
        move |rule, cx| run_with_rule(account, start, title, rpc, attempt, rule, cx),
        WebSignInOutcome::from,
    )
}

fn run_with_rule(
    account: Account,
    start: String,
    title: String,
    rpc: Rpc,
    attempt: Attempt,
    rule: Option<conduit_protocol::TailscaleWebViewProxyDto>,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let (pages_tx, pages) = mpsc::unbounded::<()>();
    let (callbacks_tx, callbacks) = mpsc::unbounded::<String>();
    let (closed_tx, closed) = oneshot::channel::<()>();
    let (refuse, refused) = oneshot::channel::<NoPage>();
    let prefix = Prefix::default();
    let bounds = Bounds::centered(None, size(px(520.), px(700.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(420.), px(480.)));
    let (nav_prefix, load_prefix) = (prefix.clone(), prefix.clone());
    let server_url = account.refusal.address.clone();
    let build_error: std::rc::Rc<std::cell::RefCell<Option<String>>> =
        std::rc::Rc::new(std::cell::RefCell::new(None));
    let opened = open_window_clear_root(options, cx, |window, cx| {
        let commits = tailscale_proxy::Commits::default();
        let seen = commits.clone();
        let server = server_url.clone();
        let origin = origin_of(&server_url);
        // Caught once: a second callback (a page sending it twice) is no
        // answer.
        let caught = std::cell::Cell::new(false);
        let mut builder = wry::WebViewBuilder::new()
            // A fresh, non-persistent store: what the sign-in leaves goes
            // with the window.
            .with_incognito(true)
            .with_navigation_handler(move |url: String| {
                let prefix = nav_prefix.lock().ok().and_then(|p| p.clone());
                let Some(prefix) = prefix else {
                    return proxy_nav(&url, &server);
                };
                match nav(&url, &prefix, &[server.as_str()]) {
                    Nav::Allow => true,
                    Nav::Callback => {
                        if !caught.replace(true) {
                            let _ = callbacks_tx.unbounded_send(url);
                        }
                        false
                    }
                    Nav::Block => {
                        log::info!("web sign-in: a navigation was blocked");
                        false
                    }
                }
            })
            .with_on_page_load_handler(move |event, url: String| {
                seen.saw(&event);
                // The approval page only has to show: it may lead on.
                let approving = load_prefix.lock().is_ok_and(|p| p.is_some());
                let counts = match event {
                    wry::PageLoadEvent::Started => approving,
                    wry::PageLoadEvent::Finished => !approving && origin_of(&url) == origin,
                };
                if counts {
                    let _ = pages_tx.unbounded_send(());
                }
            });
        if rule.is_none() {
            builder = builder.with_url(&start);
        }
        let webview = match WebView::build(builder, window, cx) {
            Ok(webview) => {
                crate::shell::web_media::guard(webview.raw());
                let shown = tailscale_proxy::open_first_page(webview.raw(), rule.as_ref(), &start);
                Some(cx.new(|cx| {
                    tailscale_proxy::follow(start.clone(), None, shown, commits, refuse, cx);
                    webview
                }))
            }
            Err(e) => {
                *build_error.borrow_mut() = Some(format!(
                    "the sign-in window's web view could not be built: {e}"
                ));
                None
            }
        };
        cx.new(|_| SsoWindow {
            title: title.clone().into(),
            webview,
            _closed: closed_tx,
        })
    });
    let (handle, view): (AnyWindowHandle, Entity<SsoWindow>) = match opened {
        Ok(opened) => opened,
        Err(e) => return Task::ready(WebSignInOutcome::Failed(e.to_string())),
    };
    if let Some(why) = build_error.borrow_mut().take() {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
        return Task::ready(WebSignInOutcome::Failed(why));
    }
    attempt.opened(handle);
    let view = view.downgrade();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let window = Open {
            handle,
            view,
            server_url: account.refusal.address.clone(),
            prefix,
            attempt,
            cx: cx.clone(),
        };
        let clock = cx.background_executor().clone();
        // Refused its Tailscale rule, it ends in either part.
        let refused = refused.shared();
        sign_in(
            &window,
            account,
            Reports {
                pages,
                callbacks,
                closed: closed.map(|_| ()),
            },
            |wait| {
                tailscale_proxy::cut_short(
                    clock.timer(wait),
                    refused.clone(),
                    WebSignInOutcome::TimedOut,
                    WebSignInOutcome::from,
                )
            },
            |work| cx.foreground_executor().spawn(work).detach(),
            rpc,
        )
        .await
    })
}

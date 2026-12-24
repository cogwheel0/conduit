//! The window of a sign-in through Open WebUI's own page
//! ([`crate::shell::sso::web_sign_in`]).

use std::sync::{Arc, Mutex};

use conduit_protocol::{ToolSignInStarted, WebSignInCallback, WebSignInStarted, methods};
use futures::FutureExt as _;
use futures::channel::{mpsc, oneshot};
use gpui_kit::prelude::*;
use gpui_kit::{AnyWindowHandle, App, AsyncApp, Bounds, Entity, Task, WindowBounds, px, size};
use gpui_webview::WebView;

use super::{SsoWindow, close, tailscale_proxy};
use crate::shell::sso::tool_sign_in;
use crate::shell::sso::web_sign_in::{
    EndRequest, Nav, WEB_SIGN_IN_TIMEOUT, WebSignInOutcome, follow, nav,
};
use crate::stores::rpc::Rpc;
use conduit_components::window::open_window_clear_root;

pub fn run(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    end: EndRequest,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    tailscale_proxy::with_current_rule(
        started.approval_url.clone(),
        None,
        cx,
        move |rule, cx| run_with_proxy(started, server_url, title, rpc, end, rule, cx),
        WebSignInOutcome::Failed,
    )
}

fn run_with_proxy(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    end: EndRequest,
    tailscale_proxy_cfg: Option<conduit_protocol::TailscaleWebViewProxyDto>,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let prefix = started.callback_prefix.clone();
    let rule = move |url: &str| nav(url, &prefix, &[server_url.as_str()]);
    let page = match open_page(started.approval_url, title, rule, tailscale_proxy_cfg, cx) {
        Ok(page) => page,
        // No window to show the page: `finish` ends the request.
        Err(e) => return Task::ready(WebSignInOutcome::Failed(e)),
    };
    let Page {
        handle,
        callbacks,
        closed,
    } = page;
    cx.spawn(async move |cx: &mut AsyncApp| {
        let timeout = cx.background_executor().timer(WEB_SIGN_IN_TIMEOUT);
        let complete = |callback_url| {
            rpc.call::<methods::AuthCompleteWebSignIn>(&WebSignInCallback { callback_url })
        };
        follow(
            callbacks,
            closed.map(|_| ()),
            timeout,
            complete,
            &end,
            || close(handle, cx),
        )
        .await
    })
}

/// The sign-in page of a tool ([`crate::shell::sso::tool_sign_in::show`]).
pub fn run_tool(
    started: ToolSignInStarted,
    title: String,
    stop: oneshot::Receiver<()>,
    cx: &mut App,
) -> Task<tool_sign_in::PageEnd> {
    tailscale_proxy::with_current_rule(
        started.approval_url.clone(),
        None,
        cx,
        move |proxy, cx| {
            let ToolSignInStarted {
                approval_url: start,
                callback_prefix,
                ..
            } = started;
            let site = start.clone();
            let rule = move |url: &str| tool_sign_in::nav(url, &callback_prefix, &site);
            let page = match open_page(start, title, rule, proxy, cx) {
                Ok(page) => page,
                Err(e) => return Task::ready(tool_sign_in::PageEnd::Failed(e)),
            };
            cx.spawn(async move |cx: &mut AsyncApp| {
                let timeout = cx.background_executor().timer(WEB_SIGN_IN_TIMEOUT);
                let closed = page.closed.map(|_| ());
                let end = tool_sign_in::follow(page.callbacks, closed, stop, timeout).await;
                close(page.handle, cx);
                end
            })
        },
        tool_sign_in::PageEnd::Failed,
    )
}

/// A sign-in page's window: the callbacks it caught (one at most), and when
/// it is closed.
struct Page {
    handle: AnyWindowHandle,
    callbacks: mpsc::UnboundedReceiver<String>,
    closed: oneshot::Receiver<()>,
}

/// Opens a window at `start`, which asks `rule` about each navigation.
fn open_page(
    start: String,
    title: String,
    rule: impl Fn(&str) -> Nav + 'static,
    tailscale_proxy_cfg: Option<conduit_protocol::TailscaleWebViewProxyDto>,
    cx: &mut App,
) -> Result<Page, String> {
    let (callbacks_tx, callbacks) = mpsc::unbounded::<String>();
    let (closed_tx, closed) = oneshot::channel::<()>();
    let bounds = Bounds::centered(None, size(px(520.), px(700.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(420.), px(480.)));
    // Caught once: a second callback (a page sending it twice) is no answer.
    let caught = Arc::new(Mutex::new(false));
    let opened = open_window_clear_root(options, cx, |window, cx| {
        let commits = tailscale_proxy::Commits::default();
        let seen = commits.clone();
        let mut builder = wry::WebViewBuilder::new()
            // A fresh, non-persistent store: the sign-in is the user's own,
            // now, and the server's browser session for it goes with the
            // window.
            .with_incognito(true)
            .with_navigation_handler(move |url: String| {
                match rule(&url) {
                    Nav::Allow => true,
                    Nav::Callback => {
                        if let Ok(mut caught) = caught.lock()
                            && !*caught
                        {
                            *caught = true;
                            let _ = callbacks_tx.unbounded_send(url);
                        }
                        false
                    }
                    // WebKit does not say here whether the page or a frame
                    // in it asked: the page stays where it is, and the
                    // window can be closed.
                    Nav::Block => {
                        log::info!("web sign-in: a navigation was blocked");
                        false
                    }
                }
            })
            .with_on_page_load_handler(move |event, _| seen.saw(&event));
        if tailscale_proxy_cfg.is_none() {
            builder = builder.with_url(&start);
        }
        let webview = cx.new(|cx| {
            let webview =
                WebView::build(builder, window, cx).expect("a WKWebView always builds on macOS");
            crate::shell::web_media::guard(webview.raw());
            let shown = tailscale_proxy::open_first_page(
                webview.raw(),
                tailscale_proxy_cfg.as_ref(),
                &start,
            );
            tailscale_proxy::follow(start.clone(), None, shown, commits, cx);
            webview
        });
        cx.new(|_| SsoWindow {
            title: title.clone().into(),
            webview,
            _closed: closed_tx,
        })
    });
    let (handle, _): (AnyWindowHandle, Entity<SsoWindow>) = opened.map_err(|e| e.to_string())?;
    Ok(Page {
        handle,
        callbacks,
        closed,
    })
}

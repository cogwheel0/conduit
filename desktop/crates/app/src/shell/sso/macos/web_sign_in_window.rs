//! The window of a sign-in through Open WebUI's own page
//! ([`crate::shell::sso::web_sign_in`]).

use std::sync::{Arc, Mutex};

use conduit_protocol::{WebSignInCallback, WebSignInCancel, WebSignInStarted, methods};
use futures::channel::{mpsc, oneshot};
use futures::{FutureExt as _, StreamExt as _};
use gpui_kit::prelude::*;
use gpui_kit::{AnyWindowHandle, App, AsyncApp, Bounds, Entity, Task, WindowBounds, px, size};
use gpui_webview::WebView;

use super::{SsoWindow, close, tailscale_proxy};
use crate::shell::sso::web_sign_in::{
    Nav, WEB_SIGN_IN_TIMEOUT, WebSignInOutcome, after_close, nav,
};
use crate::stores::rpc::Rpc;
use conduit_components::window::open_window_clear_root;

pub fn run(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    tailscale_proxy::with_current_rule(
        started.approval_url.clone(),
        None,
        cx,
        move |rule, cx| run_with_proxy(started, server_url, title, rpc, rule, cx),
        WebSignInOutcome::Failed,
    )
}

fn run_with_proxy(
    started: WebSignInStarted,
    server_url: String,
    title: String,
    rpc: Rpc,
    tailscale_proxy_cfg: Option<conduit_protocol::TailscaleWebViewProxyDto>,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let (callbacks_tx, mut callbacks) = mpsc::unbounded::<String>();
    let (closed_tx, closed) = oneshot::channel::<()>();
    let bounds = Bounds::centered(None, size(px(520.), px(700.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(420.), px(480.)));
    let start = started.approval_url.clone();
    let prefix = started.callback_prefix.clone();
    // Caught once: a second callback (a page sending it twice) is no answer.
    let caught = Arc::new(Mutex::new(false));
    let opened = open_window_clear_root(options, cx, |window, cx| {
        let commits = tailscale_proxy::Commits::default();
        let seen = commits.clone();
        let (nav_prefix, nav_server) = (prefix.clone(), server_url.clone());
        let mut builder = wry::WebViewBuilder::new()
            // A fresh, non-persistent store: the sign-in is the user's own,
            // now, and the server's browser session for it goes with the
            // window.
            .with_incognito(true)
            .with_navigation_handler(move |url: String| {
                match nav(&url, &nav_prefix, &[nav_server.as_str()]) {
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
    let (handle, _): (AnyWindowHandle, Entity<SsoWindow>) = match opened {
        Ok(opened) => opened,
        Err(e) => {
            // No window to show the page: the request ends now.
            let cancel = rpc.call::<methods::AuthCancelWebSignIn>(&WebSignInCancel {
                callback_prefix: prefix,
            });
            return cx.background_executor().spawn(async move {
                let _ = cancel.await;
                WebSignInOutcome::Failed(e.to_string())
            });
        }
    };
    cx.spawn(async move |cx: &mut AsyncApp| {
        let cancel = || {
            rpc.call::<methods::AuthCancelWebSignIn>(&WebSignInCancel {
                callback_prefix: prefix.clone(),
            })
        };
        let mut closed = closed.fuse();
        let mut timeout = cx.background_executor().timer(WEB_SIGN_IN_TIMEOUT).fuse();
        let callback_url = futures::select_biased! {
            _ = closed => {
                let _ = cancel().await;
                return WebSignInOutcome::Cancelled;
            }
            _ = timeout => {
                let _ = cancel().await;
                close(handle, cx);
                return WebSignInOutcome::TimedOut;
            }
            url = callbacks.next() => match url {
                Some(url) => url,
                None => {
                    let _ = cancel().await;
                    return WebSignInOutcome::Cancelled;
                }
            },
        };
        log::info!("web sign-in: the server's page answered; asking the daemon");
        let call = rpc
            .call::<methods::AuthCompleteWebSignIn>(&WebSignInCallback { callback_url })
            .fuse();
        futures::pin_mut!(call);
        // Closed (or out of time) while the daemon exchanges the code: the
        // request ends, and its answer signs in only what it kept already.
        let ended = futures::select_biased! {
            answer = call => Ok(answer),
            _ = closed => Err(WebSignInOutcome::Cancelled),
            _ = timeout => Err(WebSignInOutcome::TimedOut),
        };
        let outcome = match ended {
            Ok(answer) => WebSignInOutcome::Completed(Box::new(answer)),
            Err(ended) => {
                let _ = cancel().await;
                after_close(call.await, ended)
            }
        };
        close(handle, cx);
        outcome
    })
}

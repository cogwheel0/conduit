//! The window of a sign-in through Open WebUI's own page
//! ([`crate::shell::sso::web_sign_in`]).

use std::sync::{Arc, Mutex};

use conduit_protocol::{ToolSignInStarted, WebSignInCallback, WebSignInStarted, methods};
use futures::channel::{mpsc, oneshot};
use futures::{FutureExt as _, StreamExt as _};
use gpui_kit::prelude::*;
use gpui_kit::{AnyWindowHandle, App, AsyncApp, Bounds, Entity, Task, WindowBounds, px, size};
use gpui_webview::WebView;

use super::{SsoWindow, close, tailscale_proxy};
use crate::shell::sso::NoPage;
use crate::shell::sso::attempt::Attempt;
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
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    // Left while the rule is asked for, or without a window to show the page:
    // `finish` ends the request.
    attempt.clone().open(
        started.approval_url.clone(),
        None,
        WebSignInOutcome::Cancelled,
        cx,
        move |rule, cx| {
            let WebSignInStarted {
                approval_url: start,
                callback_prefix,
                ..
            } = started;
            let allowed = move |url: &str| nav(url, &callback_prefix, &[server_url.as_str()]);
            let page = match open_page(start, title, allowed, rule, cx) {
                Ok(page) => page,
                Err(e) => return Task::ready(WebSignInOutcome::Failed(e)),
            };
            attempt.opened(page.handle);
            follow_page(page, rpc, end, attempt, cx)
        },
        WebSignInOutcome::from,
    )
}

fn follow_page(
    page: Page,
    rpc: Rpc,
    end: EndRequest,
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    let Page {
        handle,
        view,
        callbacks,
        closed,
        refused,
    } = page;
    cx.spawn(async move |cx: &mut AsyncApp| {
        let ended = tailscale_proxy::cut_short(
            cx.background_executor().timer(WEB_SIGN_IN_TIMEOUT),
            refused,
            WebSignInOutcome::TimedOut,
            WebSignInOutcome::from,
        );
        let complete = |callback_url| {
            attempt.answered();
            rpc.call::<methods::AuthCompleteWebSignIn>(&WebSignInCallback {
                callback_url,
                proxy_cookies: None,
            })
        };
        let callbacks = callbacks.map(Ok);
        follow(callbacks, closed.map(|_| ()), ended, complete, &end, || {
            close(handle, &view, cx)
        })
        .await
    })
}

/// The sign-in page of a tool ([`crate::shell::sso::tool_sign_in::show`]).
pub fn run_tool(
    started: ToolSignInStarted,
    title: String,
    mut stop: oneshot::Receiver<()>,
    cx: &mut App,
) -> Task<tool_sign_in::PageEnd> {
    tailscale_proxy::with_current_rule(
        started.approval_url.clone(),
        None,
        cx,
        move |proxy, cx| {
            // Ended while the rule was asked for.
            if stop.try_recv().is_err() {
                return Task::ready(tool_sign_in::PageEnd::Replaced);
            }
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
                let ended = tailscale_proxy::cut_short(
                    cx.background_executor().timer(WEB_SIGN_IN_TIMEOUT),
                    page.refused,
                    tool_sign_in::PageEnd::TimedOut,
                    tool_sign_in::PageEnd::from,
                );
                let closed = page.closed.map(|_| ());
                let end = tool_sign_in::follow(page.callbacks, closed, stop, ended).await;
                close(page.handle, &page.view, cx);
                end
            })
        },
        tool_sign_in::PageEnd::from,
    )
}

/// A sign-in page's window: the callbacks it caught (one at most), when it is
/// closed, and why it was refused its Tailscale rule.
struct Page {
    handle: AnyWindowHandle,
    view: gpui_kit::WeakEntity<SsoWindow>,
    callbacks: mpsc::UnboundedReceiver<String>,
    closed: oneshot::Receiver<()>,
    refused: oneshot::Receiver<NoPage>,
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
    let (refuse, refused) = oneshot::channel::<NoPage>();
    let bounds = Bounds::centered(None, size(px(520.), px(700.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(420.), px(480.)));
    // Caught once: a second callback (a page sending it twice) is no answer.
    let caught = Arc::new(Mutex::new(false));
    let build_error: std::rc::Rc<std::cell::RefCell<Option<String>>> =
        std::rc::Rc::new(std::cell::RefCell::new(None));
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
        let webview = match WebView::build(builder, window, cx) {
            Ok(webview) => {
                crate::shell::web_media::guard(webview.raw());
                let shown = tailscale_proxy::open_first_page(
                    webview.raw(),
                    tailscale_proxy_cfg.as_ref(),
                    &start,
                );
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
    let (handle, view): (AnyWindowHandle, Entity<SsoWindow>) = opened.map_err(|e| e.to_string())?;
    if let Some(why) = build_error.borrow_mut().take() {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
        return Err(why);
    }
    Ok(Page {
        handle,
        view: view.downgrade(),
        callbacks,
        closed,
        refused,
    })
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use conduit_protocol::TailscaleWebViewProxyDto;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn a_tool_sign_in_ended_during_the_tailscale_look_up_opens_no_window(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TailscaleWebviewProxy>(TailscaleWebViewProxyDto {
            page_script: String::new(),
            servers_unread: false,
            enabled: false,
            host: "127.0.0.1".into(),
            port: 0,
            username: String::new(),
            password: String::new(),
            match_domains: vec![],
            excluded_domains: vec![],
        });
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        let started = ToolSignInStarted {
            attempt_id: "attempt-1".into(),
            approval_url: "https://login.example/authorize".into(),
            callback_prefix: "https://chat.example/callback".into(),
        };
        let (open, stop) = oneshot::channel();
        let window = cx.update(|cx| run_tool(started, "Ferry desk".into(), stop, cx));
        cx.run_until_parked();
        drop(open);
        held.release();
        cx.run_until_parked();
        assert!(cx.windows().is_empty());
        let end = cx.foreground_executor().block_test(window);
        assert_eq!(end, tool_sign_in::PageEnd::Replaced);
    }
}

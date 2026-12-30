//! Linux has no inbuilt Tailscale, so a sign-in window here has no rule
//! to follow: the page goes the way the system routes it. These stand-ins
//! keep the window code shared with the Mac.

use std::cell::Cell;
use std::rc::Rc;

use conduit_protocol::TailscaleWebViewProxyDto;
use futures::FutureExt as _;
use futures::channel::oneshot;
use gpui_kit::{App, Task};

use super::super::NoPage;
use super::Shown;

/// Linux never commits a rule, so nothing is tracked.
#[derive(Clone, Default)]
pub struct Commits(Rc<Cell<bool>>);

impl Commits {
    pub fn any(&self) -> bool {
        self.0.get()
    }

    pub fn saw(&self, event: &wry::PageLoadEvent) {
        if matches!(event, wry::PageLoadEvent::Started) {
            self.0.set(true);
        }
    }
}

/// The window's first page: with no rule there is none to attach, and the
/// builder already loads the page.
pub(super) fn open_first_page(
    _webview: &wry::WebView,
    _rule: Option<&TailscaleWebViewProxyDto>,
    target: &str,
) -> Shown {
    Shown::opened(None, true, target)
}

/// Without a rule there is nothing to keep current. Dropping `refuse`
/// tells [`cut_short`] that the window was not refused: it waits for its
/// timeout only.
pub(super) fn follow(
    _target_url: String,
    _routing: Option<String>,
    _shown: Shown,
    _commits: Commits,
    _refuse: oneshot::Sender<NoPage>,
    _cx: &mut gpui_kit::Context<gpui_webview::WebView>,
) {
}

/// What ends a window that is neither closed nor done: `timed_out` at its
/// `timeout`, or `failed` with why once [`follow`] refused it.
pub(super) async fn cut_short<T, W>(
    timeout: impl Future<Output = ()>,
    refused: impl Future<Output = Result<W, oneshot::Canceled>>,
    timed_out: T,
    failed: impl FnOnce(W) -> T,
) -> T {
    let (timeout, refused) = (timeout.fuse(), refused.fuse());
    futures::pin_mut!(timeout, refused);
    futures::select_biased! {
        why = refused => match why {
            Ok(why) => failed(why),
            Err(_) => {
                timeout.await;
                timed_out
            }
        },
        _ = timeout => timed_out,
    }
}

/// Runs `open` at once, with no rule: nothing is asked of a Tailscale that
/// is not in this build.
pub fn with_current_rule<T: 'static>(
    _target_url: String,
    _routing: Option<String>,
    cx: &mut App,
    open: impl FnOnce(Option<TailscaleWebViewProxyDto>, &mut App) -> Task<T> + 'static,
    _failed: impl FnOnce(NoPage) -> T + 'static,
) -> Task<T> {
    open(None, cx)
}

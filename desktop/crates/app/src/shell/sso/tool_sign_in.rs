//! The sign-in page of a tool that wants a sign-in of the user's own (an
//! MCP server of the account's Open WebUI server).
//!
//! The window only shows the tool's sign-in site, in a store of its own, and
//! hands back the navigation to the server's callback instead of loading it.
//! The daemon asks the server for the sign-in and hands it the callback
//! (`composer.beginToolSignIn`, `composer.completeToolSignIn`), so nothing of
//! the account is ever in the page.
//!
//! WebKit asks about each navigation synchronously, so [`nav`] is the
//! desktop's copy of the core's `classifyToolSignInNavigation`, held to the
//! core's cases (`tool_sign_in_navigation.json`).

use std::future::Future;

use conduit_protocol::ToolSignInStarted;
use futures::FutureExt as _;
use futures::StreamExt as _;
use futures::channel::oneshot;
use futures::stream::FusedStream;
use gpui_kit::{App, Task};
use url::Url;

use super::web_sign_in::{self, Nav};

/// [`Nav`] for `url` while the page that began at `sign_in_url` waits for
/// `callback`: that exact origin and path. Of the addresses on this Mac only
/// the sign-in site's own origin loads, which the core has checked.
pub fn nav(url: &str, callback: &str, sign_in_url: &str) -> Nav {
    let Ok(callback) = Url::parse(callback) else {
        return Nav::Block;
    };
    web_sign_in::web_nav(url, &[sign_in_url], |u, _| {
        u.origin() == callback.origin() && u.path() == callback.path()
    })
}

/// What the window ends with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PageEnd {
    /// The navigation to the callback, for the daemon.
    Caught(String),
    /// The user closed it.
    Closed,
    TimedOut,
    /// Another sign-in, or another account, took its place, or the daemon
    /// it began with is gone.
    Replaced,
    /// As [`super::SsoOutcome::ServersUnread`].
    ServersUnread,
    /// As [`super::SsoOutcome::Blocked`].
    Blocked(String),
    Failed(String),
}

impl From<super::NoPage> for PageEnd {
    fn from(why: super::NoPage) -> Self {
        match why {
            super::NoPage::ServersUnread => Self::ServersUnread,
            super::NoPage::NotLoaded => Self::Failed("its page was not loaded".into()),
            super::NoPage::Blocked(host) => Self::Blocked(host),
            super::NoPage::Rule(why) => Self::Failed(why),
        }
    }
}

/// An open window's task: the page's first of `callbacks`, unless the
/// window is `closed`, replaced (`stop` is dropped) or `ended` first: out of
/// time, or refused its Tailscale rule.
pub async fn follow(
    mut callbacks: impl FusedStream<Item = String> + Unpin,
    closed: impl Future<Output = ()>,
    stop: oneshot::Receiver<()>,
    ended: impl Future<Output = PageEnd>,
) -> PageEnd {
    let (closed, stop, ended) = (closed.fuse(), stop.fuse(), ended.fuse());
    futures::pin_mut!(closed, stop, ended);
    futures::select_biased! {
        _ = stop => PageEnd::Replaced,
        _ = closed => PageEnd::Closed,
        end = ended => end,
        url = callbacks.next() => url.map_or(PageEnd::Closed, PageEnd::Caught),
    }
}

/// Shows `started`'s page in a window named `title` until it ends; the
/// window is gone by then.
#[cfg(target_os = "macos")]
pub fn show(
    started: ToolSignInStarted,
    title: String,
    stop: oneshot::Receiver<()>,
    cx: &mut App,
) -> Task<PageEnd> {
    if super::origin_of(&started.approval_url).is_none() {
        return Task::ready(PageEnd::Failed("not an http(s) sign-in page".into()));
    }
    super::macos::web_sign_in_window::run_tool(started, title, stop, cx)
}

#[cfg(not(target_os = "macos"))]
pub fn show(
    _: ToolSignInStarted,
    _: String,
    _: oneshot::Receiver<()>,
    _: &mut App,
) -> Task<PageEnd> {
    Task::ready(PageEnd::Failed("needs macOS for now".into()))
}

#[cfg(test)]
mod tests {
    use futures::channel::mpsc;
    use futures::executor::block_on;
    use futures::future::{pending, ready};

    use super::*;

    /// The core's cases, against the desktop's copy of the rule.
    #[test]
    fn navigations_read_as_the_cores_shared_cases_read_them() {
        let file = crate::shared_cases::file("tool_sign_in_navigation.json");
        let cases = file["cases"].as_array().expect("cases");
        assert!(!cases.is_empty());
        for case in cases {
            let of = |key: &str| {
                case.get(key)
                    .unwrap_or(&file[key])
                    .as_str()
                    .expect("text")
                    .to_string()
            };
            let got = match nav(&of("url"), &of("callback"), &of("signIn")) {
                Nav::Callback => "callback",
                Nav::Block => "block",
                Nav::Allow => "allow",
            };
            assert_eq!(got, of("expected"), "{}", of("case"));
        }
    }

    #[test]
    fn a_page_ends_with_its_callback_a_close_or_its_replacement() {
        let caught = |url: &str| {
            let (tx, rx) = mpsc::unbounded();
            tx.unbounded_send(url.to_string()).unwrap();
            rx
        };
        let (stop, stopped) = oneshot::channel::<()>();
        assert_eq!(
            block_on(follow(caught("a"), pending(), stopped, pending())),
            PageEnd::Caught("a".into())
        );
        drop(stop);
        // Replaced: a callback already caught is nobody's any more.
        let (stop, stopped) = oneshot::channel::<()>();
        drop(stop);
        assert_eq!(
            block_on(follow(caught("a"), pending(), stopped, pending())),
            PageEnd::Replaced
        );
        let (_stop, stopped) = oneshot::channel::<()>();
        let (_open, none) = mpsc::unbounded::<String>();
        assert_eq!(
            block_on(follow(none, ready(()), stopped, pending())),
            PageEnd::Closed
        );
        for ended in [PageEnd::TimedOut, PageEnd::Failed("no rule".into())] {
            let (_stop, stopped) = oneshot::channel::<()>();
            let (_open, none) = mpsc::unbounded::<String>();
            let end = ready(ended.clone());
            assert_eq!(block_on(follow(none, pending(), stopped, end)), ended);
        }
    }
}

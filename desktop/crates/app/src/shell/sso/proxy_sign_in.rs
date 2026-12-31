//! Sign-in through Open WebUI's own page behind a sign-in proxy whose session
//! ran out: one window for both, so the proxy's page is passed once.
//!
//! The window opens the server's address, where the proxy shows its page.
//! Each time a page finishes there with other cookies than the proxy last
//! turned away, the daemon asks the server for the sign-in through them
//! (`auth.beginWebSignIn`): whether the proxy is passed is the server's to
//! say, never guessed from an address. Each try goes on from the refusal
//! before it, by its name, and once only. Then the same window loads the
//! approval page, and goes on as [`super::web_sign_in`] does. A server
//! without that page (before 0.14.2) is refused as `unsupported`: it has a
//! window of its own.
//!
//! What the window has is the account's only with the session it leads to:
//! one closed before that keeps nothing.
//!
//! A request the proxy turned away leaves nothing on the server; one the
//! server took is a record there for ten minutes and counts against its
//! limit, so one is asked for at a time, and none after one was taken.

use std::collections::BTreeMap;
use std::future::Future;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{ErrorCode, WebSignInCallback, WebSignInStart, WebSignInStarted, methods};
use futures::FutureExt as _;
use futures::StreamExt as _;
use futures::future::{Fuse, FusedFuture as _, LocalBoxFuture};
use futures::stream::FusedStream;
use gpui_kit::{App, Task};
use url::Url;

use super::attempt::Attempt;
use super::web_sign_in::{EndRequest, WEB_SIGN_IN_TIMEOUT, WebSignInOutcome, finish, follow};
use super::{SSO_TIMEOUT, origin_of};
use crate::keymap::KeyOs;
use crate::stores::rpc::Rpc;

type Cookies = BTreeMap<String, String>;

/// How long the approval page has to show itself. A load that failed says
/// nothing of it: wry reports only the pages that begin.
const APPROVAL_SHOWS: Duration = Duration::from_secs(30);

/// What the sign-in needs of its window.
pub trait ProxyWindow {
    /// The cookies the web view would itself send to the account's address,
    /// by name ([`super::cookies_for_server`]).
    fn cookies(&self) -> Result<Cookies, String>;
    /// Loads `url`, and from now on hands navigations to `callback_prefix`
    /// to the sign-in instead of loading them. False when it could not.
    fn approve(&self, url: &str, callback_prefix: &str) -> bool;
    /// The page called back, and the daemon finishes the sign-in.
    fn answered(&self);
    fn close(&self);
}

/// Who signs in, and where.
#[derive(Clone)]
pub struct Account {
    pub id: Option<String>,
    pub refusal: Refusal,
}

/// The daemon's answer for a request a sign-in proxy turned away: the name
/// that goes on from it, and the server's address it was turned away at.
#[derive(Clone, Debug, PartialEq)]
pub struct Refusal {
    pub name: String,
    pub address: String,
}

impl Refusal {
    pub fn of(e: &RpcError) -> Option<Self> {
        let arg = |key| e.args.get(key).cloned();
        if e.code != ErrorCode::SignInFailed
            || arg("reason").as_deref() != Some("proxySignInRequired")
        {
            return None;
        }
        Some(Self {
            name: arg("refusal")?,
            address: arg("address")?,
        })
    }
}

/// What an answer to `auth.beginWebSignIn` means for the open window.
#[derive(Debug, PartialEq)]
enum Step {
    /// Still the proxy's to ask: the window stays, and goes on from this.
    Stay(Refusal),
    /// The server took the request: its page loads next.
    Approve(WebSignInStarted),
    /// Not the proxy's to pass, or not at this address any more.
    Refused(RpcError),
}

/// For the window at `address`, its base path included: a refusal at another
/// is not its to pass, and its cookies are not for it.
fn step(answer: Result<WebSignInStarted, RpcError>, address: &str) -> Step {
    match answer {
        Ok(started) => Step::Approve(started),
        Err(e) => match Refusal::of(&e) {
            Some(next) if next.address == address => Step::Stay(next),
            _ => Step::Refused(e),
        },
    }
}

/// Whether `page` is one of the server at `address`, under its base path.
fn is_page_of(page: &str, address: &str) -> bool {
    let (Ok(page), Ok(base)) = (Url::parse(page), Url::parse(address)) else {
        return false;
    };
    page.has_host()
        && page.origin() == base.origin()
        && page
            .path()
            .strip_prefix(base.path().trim_end_matches('/'))
            .is_some_and(|rest| rest.starts_with('/'))
}

/// Whether the proxy's page has a window on `os`. Where it has none, the server's
/// custom headers are the way through.
pub fn has_window(os: KeyOs) -> bool {
    matches!(os, KeyOs::Mac | KeyOs::Linux)
}

/// The system the views offer a proxy's sign-in for.
pub fn os(cx: &App) -> KeyOs {
    cx.try_global::<SignInOs>()
        .map_or(KeyOs::CURRENT, |os| os.0)
}

/// Test hook: the system [`os`] answers with.
#[derive(Clone, Copy, Debug)]
pub struct SignInOs(pub KeyOs);

impl gpui_kit::Global for SignInOs {}

/// Opens the window for `account`'s server and resolves once it signed in,
/// was refused, closed or ran out of time. Leaving `attempt` closes it.
pub fn run(
    account: Account,
    title: String,
    rpc: Rpc,
    attempt: Attempt,
    cx: &mut App,
) -> Task<WebSignInOutcome> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        super::web_window::proxy_sign_in_window::run(account, title, rpc, attempt, cx)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (account, title, rpc, attempt, cx);
        Task::ready(WebSignInOutcome::Failed(
            "needs macOS or Linux for now".into(),
        ))
    }
}

/// What the window reports to the sign-in.
pub struct Reports<P, C, E> {
    /// A page finished loading at the server's address; once the approval
    /// page is asked for, that one began to show.
    pub pages: P,
    /// The approval page's callback.
    pub callbacks: C,
    /// The window went.
    pub closed: E,
}

/// Runs the whole sign-in in `window`. `cut_short` is what ends a part that
/// takes longer than its time, or whose window is refused its rule.
///
/// It ends once. What the daemon has still to call off then goes to `later`,
/// so that nobody waits for it, unless the callback went to the daemon
/// already, which may have kept a session.
pub async fn sign_in<T: Future<Output = WebSignInOutcome>>(
    window: &impl ProxyWindow,
    account: Account,
    reports: Reports<
        impl FusedStream<Item = ()> + Unpin,
        impl FusedStream<Item = String> + Unpin,
        impl Future<Output = ()>,
    >,
    cut_short: impl Fn(Duration) -> T,
    later: impl Fn(LocalBoxFuture<'static, ()>),
    rpc: Rpc,
) -> WebSignInOutcome {
    let Reports {
        mut pages,
        callbacks,
        closed,
    } = reports;
    let closed = closed.shared();
    let passed = pass_proxy(
        window,
        &account,
        &mut pages,
        closed.clone(),
        cut_short(SSO_TIMEOUT),
        &later,
        &rpc,
    );
    let started = match passed.await {
        Ok(started) => started,
        Err(outcome) => {
            window.close();
            return outcome;
        }
    };
    let end = EndRequest::new(rpc.clone(), started.callback_prefix.clone());
    let outcome = async {
        // A page that finished before says nothing of the approval page.
        while let Some(Some(())) = pages.next().now_or_never() {}
        if !is_page_of(&started.approval_url, &account.refusal.address)
            || !window.approve(&started.approval_url, &started.callback_prefix)
        {
            window.close();
            return WebSignInOutcome::Failed("the approval page was not loaded".into());
        }
        let (gone, slow) = (closed.clone().fuse(), cut_short(APPROVAL_SHOWS).fuse());
        futures::pin_mut!(gone, slow);
        let ended = futures::select_biased! {
            _ = gone => Some(WebSignInOutcome::Cancelled),
            outcome = slow => Some(outcome),
            page = pages.next() => page.is_none().then_some(WebSignInOutcome::Cancelled),
        };
        if let Some(outcome) = ended {
            window.close();
            return outcome;
        }
        // The proxy may have renewed its cookie since the begin.
        let callbacks = callbacks.map(|callback_url| match window.cookies() {
            Ok(cookies) => Ok(WebSignInCallback {
                callback_url,
                proxy_cookies: Some(cookies),
            }),
            Err(e) => Err(WebSignInOutcome::Failed(e)),
        });
        let complete = |callback| {
            window.answered();
            rpc.call::<methods::AuthCompleteWebSignIn>(&callback)
        };
        follow(
            callbacks,
            closed.clone(),
            cut_short(WEB_SIGN_IN_TIMEOUT),
            complete,
            &end,
            || window.close(),
        )
        .await
    }
    .await;
    if end.was_asking() {
        return finish(futures::future::ready(outcome), &end).await;
    }
    later(async move { end.send().await }.boxed_local());
    outcome
}

/// Asks for the sign-in with the window's cookies until the server takes it,
/// or the window has to end.
async fn pass_proxy(
    window: &impl ProxyWindow,
    account: &Account,
    pages: &mut (impl FusedStream<Item = ()> + Unpin),
    closed: impl Future<Output = ()>,
    cut_short: impl Future<Output = WebSignInOutcome>,
    later: &impl Fn(LocalBoxFuture<'static, ()>),
    rpc: &Rpc,
) -> Result<WebSignInStarted, WebSignInOutcome> {
    let (closed, cut_short) = (closed.fuse(), cut_short.fuse());
    futures::pin_mut!(closed, cut_short);
    // The request under way, and the cookies it went with; those the proxy
    // last turned away; and whether a page finished since they were read.
    let mut asking: Fuse<LocalBoxFuture<'static, Result<WebSignInStarted, RpcError>>> =
        Fuse::terminated();
    let mut refusal = account.refusal.clone();
    let mut sent = Cookies::new();
    let mut turned_away: Option<Cookies> = None;
    let mut read_again = false;
    let ended = loop {
        if read_again && asking.is_terminated() {
            read_again = false;
            let cookies = window.cookies().map_err(WebSignInOutcome::Failed)?;
            // Reading them runs the window's own events: it may have to end.
            futures::select_biased! {
                _ = closed => break WebSignInOutcome::Cancelled,
                outcome = cut_short => break outcome,
                default => {}
            }
            if !cookies.is_empty() && turned_away.as_ref() != Some(&cookies) {
                sent = cookies.clone();
                let start = WebSignInStart {
                    account: account.id.clone(),
                    provider: None,
                    proxy_cookies: Some(cookies),
                    proxy_origin: origin_of(&refusal.address),
                    proxy_refusal: Some(refusal.name.clone()),
                };
                asking = rpc
                    .call::<methods::AuthBeginWebSignIn>(&start)
                    .boxed_local()
                    .fuse();
            }
        }
        futures::select_biased! {
            _ = closed => break WebSignInOutcome::Cancelled,
            outcome = cut_short => break outcome,
            answer = asking => match step(answer, &refusal.address) {
                Step::Stay(next) => {
                    refusal = next;
                    turned_away = Some(std::mem::take(&mut sent));
                }
                Step::Approve(started) => return Ok(started),
                Step::Refused(e) => return Err(WebSignInOutcome::Completed(Box::new(Err(e)))),
            },
            page = pages.next() => match page {
                Some(()) => read_again = true,
                None => break WebSignInOutcome::Cancelled,
            },
        }
    };
    // A request still under way may be taken yet: nobody will show it.
    if !asking.is_terminated() {
        let rpc = rpc.clone();
        later(
            async move {
                if let Ok(started) = asking.await {
                    EndRequest::new(rpc, started.callback_prefix).send().await;
                }
            }
            .boxed_local(),
        );
    }
    Err(ended)
}

#[cfg(test)]
mod tests;

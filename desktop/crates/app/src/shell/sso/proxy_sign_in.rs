//! Sign-in through Open WebUI's own page behind a sign-in proxy whose session
//! ran out: one window for both, so the proxy's page is passed once.
//!
//! The window opens the server's address, where the proxy shows its page.
//! Each time a page finishes there with other cookies than the proxy last
//! turned away, the daemon asks the server for the sign-in through them
//! (`auth.beginWebSignIn`): whether the proxy is passed is the server's to
//! say, never guessed from an address. Each try goes on from the refusal
//! before it, by its name, and once only. Then the same window loads the
//! approval page, and goes on as [`super::web_sign_in`] does.
//!
//! A request the proxy turned away leaves nothing on the server; one the
//! server took is a record there for ten minutes and counts against its
//! limit, so one is asked for at a time, and none after one was taken.

use std::collections::BTreeMap;
use std::future::Future;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{
    AuthSnapshot, ErrorCode, ExternalAuthCompletion, WebSignInCallback, WebSignInCancel,
    WebSignInStart, WebSignInStarted, methods,
};
use futures::FutureExt as _;
use futures::StreamExt as _;
use futures::future::{Fuse, FusedFuture as _, LocalBoxFuture};
use futures::stream::FusedStream;
use gpui_kit::{App, Task};

use super::web_sign_in::{EndRequest, WEB_SIGN_IN_TIMEOUT, WebSignInOutcome, finish, follow};
use super::{SSO_TIMEOUT, origin_of};
use crate::stores::rpc::Rpc;

type Cookies = BTreeMap<String, String>;

/// What the sign-in needs of its window.
pub trait ProxyWindow {
    /// The cookies the web view would itself send to the account's address,
    /// by name ([`super::cookies_for_server`]).
    fn cookies(&self) -> Result<Cookies, String>;
    /// Loads `url`, and from now on hands navigations to `callback_prefix`
    /// to the sign-in instead of loading them. False when it could not.
    fn approve(&self, url: &str, callback_prefix: &str) -> bool;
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
    /// The proxy is passed, but the server has no such page (before 0.14.2):
    /// the window goes on until the person signed in there.
    ReadSession,
    Refused(RpcError),
}

/// For the window at `address`: a refusal at another is not its to pass.
fn step(answer: Result<WebSignInStarted, RpcError>, address: &str) -> Step {
    let e = match answer {
        Ok(started) => return Step::Approve(started),
        Err(e) => e,
    };
    match Refusal::of(&e) {
        Some(next) if origin_of(&next.address) == origin_of(address) => Step::Stay(next),
        None if e.code == ErrorCode::SignInFailed
            && e.args.get("reason").map(String::as_str) == Some("unsupported") =>
        {
            Step::ReadSession
        }
        _ => Step::Refused(e),
    }
}

/// How the proxy's part ended.
enum Passed {
    Approve(WebSignInStarted, Cookies),
    /// Signed in on a server without the page: `token` is Open WebUI's own.
    Session(Cookies, String),
    /// Closed once the proxy was passed, before any sign-in.
    Left(Cookies),
    /// Closed, out of time or refused its rule, with nothing to keep.
    Ended(WebSignInOutcome),
    Refused(RpcError),
}

/// Opens the window for `account`'s server and resolves once it signed in,
/// was refused, closed or ran out of time.
pub fn run(account: Account, title: String, rpc: Rpc, cx: &mut App) -> Task<WebSignInOutcome> {
    #[cfg(target_os = "macos")]
    {
        super::macos::proxy_sign_in_window::run(account, title, rpc, cx)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (account, title, rpc, cx);
        Task::ready(WebSignInOutcome::Failed("needs macOS for now".into()))
    }
}

/// Runs the whole sign-in in `window`: `pages` says that a page finished
/// loading at the server's address, `callbacks` brings the approval page's
/// callback, `closed` that the window went, and `cut_short` what ends a part
/// that takes longer than its time, or whose window is refused its rule.
pub async fn sign_in<T: Future<Output = WebSignInOutcome>>(
    window: &impl ProxyWindow,
    account: Account,
    pages: impl FusedStream<Item = ()> + Unpin,
    callbacks: impl FusedStream<Item = String> + Unpin,
    closed: impl Future<Output = ()>,
    cut_short: impl Fn(Duration) -> T,
    rpc: Rpc,
) -> WebSignInOutcome {
    let closed = closed.shared();
    let left = async |cookies: Cookies| match complete(&rpc, &account, cookies, None).await {
        // The password form passes the proxy with it.
        Ok(snapshot) => WebSignInOutcome::Completed(Box::new(Ok(snapshot))),
        Err(_) => WebSignInOutcome::Cancelled,
    };
    match pass_proxy(
        window,
        &account,
        pages,
        closed.clone(),
        cut_short(SSO_TIMEOUT),
        &rpc,
    )
    .await
    {
        Passed::Approve(started, cookies) => {
            let end = EndRequest::new(rpc.clone(), started.callback_prefix.clone());
            let page = async {
                // The address is the server's word for its own page.
                let own = origin_of(&started.approval_url).is_some()
                    && origin_of(&started.approval_url) == origin_of(&account.refusal.address);
                if !own || !window.approve(&started.approval_url, &started.callback_prefix) {
                    window.close();
                    return WebSignInOutcome::Failed("the approval page was not loaded".into());
                }
                let complete = |callback_url| {
                    rpc.call::<methods::AuthCompleteWebSignIn>(&WebSignInCallback { callback_url })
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
            };
            match finish(page, &end).await {
                WebSignInOutcome::Cancelled => left(cookies).await,
                outcome => outcome,
            }
        }
        Passed::Session(cookies, token) => {
            window.close();
            WebSignInOutcome::Completed(Box::new(
                complete(&rpc, &account, cookies, Some(token)).await,
            ))
        }
        Passed::Left(cookies) => left(cookies).await,
        Passed::Ended(outcome) => {
            window.close();
            outcome
        }
        Passed::Refused(e) => {
            window.close();
            WebSignInOutcome::Completed(Box::new(Err(e)))
        }
    }
}

/// Hands what the window has to the daemon, which proves it before it keeps
/// anything of it.
async fn complete(
    rpc: &Rpc,
    account: &Account,
    cookies: Cookies,
    token: Option<String>,
) -> Result<AuthSnapshot, RpcError> {
    rpc.call::<methods::AuthCompleteExternal>(&ExternalAuthCompletion {
        origin: origin_of(&account.refusal.address).unwrap_or_default(),
        cookies,
        token,
        account: account.id.clone(),
    })
    .await
}

async fn pass_proxy(
    window: &impl ProxyWindow,
    account: &Account,
    mut pages: impl FusedStream<Item = ()> + Unpin,
    closed: impl Future<Output = ()>,
    cut_short: impl Future<Output = WebSignInOutcome>,
    rpc: &Rpc,
) -> Passed {
    let (closed, cut_short) = (closed.fuse(), cut_short.fuse());
    futures::pin_mut!(closed, cut_short);
    // The request under way, and the cookies it went with; those the proxy
    // last turned away; and whether a page finished since they were read.
    let mut asking: Fuse<LocalBoxFuture<'_, Result<WebSignInStarted, RpcError>>> =
        Fuse::terminated();
    let mut refusal = account.refusal.clone();
    let mut sent = Cookies::new();
    let mut turned_away: Option<Cookies> = None;
    let mut read_again = false;
    // On a server without the page: the cookies that passed its proxy.
    let mut through: Option<Cookies> = None;
    loop {
        if read_again && asking.is_terminated() {
            read_again = false;
            let cookies = match window.cookies() {
                Ok(cookies) => cookies,
                Err(e) => return Passed::Ended(WebSignInOutcome::Failed(e)),
            };
            if through.is_some() {
                if let Some(token) = cookies.get("token").filter(|t| !t.is_empty()).cloned() {
                    return Passed::Session(cookies, token);
                }
                through = Some(cookies);
            } else if !cookies.is_empty() && turned_away.as_ref() != Some(&cookies) {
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
        let ended = futures::select_biased! {
            _ = closed => WebSignInOutcome::Cancelled,
            outcome = cut_short => outcome,
            answer = asking => {
                match step(answer, &refusal.address) {
                    Step::Stay(next) => {
                        refusal = next;
                        turned_away = Some(std::mem::take(&mut sent));
                    }
                    Step::Approve(started) => return Passed::Approve(started, sent),
                    Step::ReadSession => {
                        through = Some(std::mem::take(&mut sent));
                        read_again = true;
                    }
                    Step::Refused(e) => return Passed::Refused(e),
                }
                continue;
            }
            page = pages.next() => match page {
                Some(()) => {
                    read_again = true;
                    continue;
                }
                None => WebSignInOutcome::Cancelled,
            },
        };
        // A request still under way may be taken yet: nobody will show it.
        if !asking.is_terminated() {
            window.close();
            if let Ok(started) = asking.await {
                let _ = rpc
                    .call::<methods::AuthCancelWebSignIn>(&WebSignInCancel {
                        callback_prefix: started.callback_prefix,
                    })
                    .await;
            }
        } else if let (Some(cookies), WebSignInOutcome::Cancelled) = (through, &ended) {
            return Passed::Left(cookies);
        }
        return Passed::Ended(ended);
    }
}

#[cfg(test)]
mod tests;

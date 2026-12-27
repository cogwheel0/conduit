//! Where a password has to go when its server only sends the app on from its
//! `http` address: said in place of the fields, with Use https to go on.

use conduit_protocol::{ServerUseHttpsRequest, SignInHttpsRequest, methods};
use gpui_kit::{App, AsyncApp, AsyncWindowContext, Context, WeakEntity, Window};

use super::{Method, SignInView};
use crate::l10n::ActiveL10n as _;
use crate::views::forms;
use crate::views::https_address::{Moved, is_http, use_https};

/// What the daemon said of one way of signing in, for one account at one
/// address.
#[derive(Default)]
struct Known {
    account: String,
    url: String,
    address: Option<String>,
    /// The question it last answered or still waits for.
    asked: u64,
}

#[derive(Default)]
pub(super) struct HttpsNeeded {
    password: Known,
    ldap: Known,
}

impl HttpsNeeded {
    fn of(&self, method: Method) -> Option<&Known> {
        match method {
            Method::Password => Some(&self.password),
            Method::Ldap => Some(&self.ldap),
            Method::Token => None,
        }
    }

    fn of_mut(&mut self, method: Method) -> Option<&mut Known> {
        match method {
            Method::Password => Some(&mut self.password),
            Method::Ldap => Some(&mut self.ldap),
            Method::Token => None,
        }
    }
}

impl SignInView {
    /// The connection is back: what gave no address may not have been told, so
    /// it is asked again once it is shown.
    pub(super) fn https_again(&mut self, cx: &mut Context<Self>) {
        for known in [&mut self.https.password, &mut self.https.ldap] {
            if known.address.is_none() {
                known.account.clear();
            }
        }
        cx.notify();
    }

    /// The `https` address a password has to go to, by the method shown.
    pub fn https_needed(&self, cx: &App) -> Option<String> {
        let account = self.stores.accounts.read(cx).active()?;
        self.https
            .of(self.method)
            .filter(|k| k.account == account.id && k.url == account.connection.url)?
            .address
            .clone()
    }

    /// Asks where the method shown has to send a password, once for an account
    /// at an address, and `again` after a sign-in failed: the client may have
    /// been shown more than the daemon's own question is.
    pub(super) fn learn_https(&mut self, again: bool, cx: &mut Context<Self>) {
        let accounts = self.stores.accounts.read(cx);
        let Some((account, url)) = accounts
            .active()
            .map(|a| (a.id.clone(), a.connection.url.clone()))
        else {
            return;
        };
        let method = self.method;
        let Some(known) = self.https.of_mut(method) else {
            return;
        };
        let same = known.account == account && known.url == url;
        if !is_http(&url) || same && !again {
            return;
        }
        *known = Known {
            address: known.address.take().filter(|_| same),
            asked: known.asked + 1,
            account: account.clone(),
            url,
        };
        let asked = known.asked;
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::ServersSignInHttps>(&SignInHttpsRequest {
                account_id: account,
                ldap: method == Method::Ldap,
            });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let answer = call.await;
            let _ = this.update(cx, |s, cx| {
                let Some(known) = s.https.of_mut(method).filter(|k| k.asked == asked) else {
                    return;
                };
                match answer {
                    Ok(answer) => known.address = answer.address,
                    Err(e) => log::debug!("servers.signInHttps: {e}"),
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Use https: the saved address moves there, and the fields are back.
    pub fn use_https(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (Some(address), Some(account), false) =
            (self.https_needed(cx), self.scope.0.clone(), self.busy)
        else {
            return;
        };
        self.busy = true;
        self.touched = true;
        self.error = None;
        self.note = None;
        cx.notify();
        let l10n = cx.l10n().clone();
        let rpc = self.stores.connection.read(cx).rpc();
        let accounts = self.stores.accounts.clone();
        let attempt = self.attempt.clone();
        let request = ServerUseHttpsRequest {
            account_id: Some(account),
            server: None,
            address: Some(address),
            confirmation_id: None,
            send_session_confirmed: false,
            stop_replies: false,
        };
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let moved = use_https(&rpc, request, &l10n, cx).await;
                accounts.update(cx, |a, cx| a.refresh(cx));
                let _ = this.update_in(cx, |s, window, cx| {
                    if attempt.ended() {
                        return;
                    }
                    s.busy = false;
                    match moved {
                        Moved::Done => forms::focus_invalid(&s.email.clone(), window, cx),
                        Moved::Declined => {}
                        Moved::Failed(why) => s.error = Some(why),
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }
}

//! The `https` address of an Open WebUI server typed or saved with `http` that
//! sends requests on there: offered before the address is checked or an
//! account added at it, and moved to (`servers.httpsOffer`,
//! `servers.useHttps`).

use conduit_protocol::{
    ServerAddressChangeOutcome, ServerAddressConfirmation, ServerAddressSaveResult,
    ServerHttpsOfferRequest, ServerUseHttpsRequest, methods,
};
use gpui_kit::AsyncWindowContext;

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::connection::ConnectionEvent;
use crate::stores::rpc::Rpc;
use crate::views::{privacy, words};

/// Whether an address that couldn't be asked about before may answer now.
pub fn may_answer_now(event: &ConnectionEvent) -> bool {
    use ConnectionEvent::{Connected, Gap, Reachable};
    matches!(event, Connected { .. } | Gap | Reachable)
}

/// Whether an address could have an `https` one to offer.
pub fn is_http(url: &str) -> bool {
    url.trim()
        .get(..7)
        .is_some_and(|scheme| scheme.eq_ignore_ascii_case("http://"))
}

/// Whether an address was typed with `https`. One without a scheme is tried
/// with `http` first.
fn names_https(url: &str) -> bool {
    url.trim()
        .get(..8)
        .is_some_and(|scheme| scheme.eq_ignore_ascii_case("https://"))
}

/// What the user made of the offer.
pub enum Chosen {
    /// Nothing to offer, or Keep http.
    AsTyped,
    Https(String),
    /// The window is gone.
    Left,
}

/// Offers the `https` address of `request`'s, when its server has one, on a
/// sheet.
pub async fn choose_https(
    rpc: &Rpc,
    request: ServerHttpsOfferRequest,
    cx: &mut AsyncWindowContext,
) -> Chosen {
    if names_https(&request.url) {
        return Chosen::AsTyped;
    }
    let offered = match rpc.call::<methods::ServersHttpsOffer>(&request).await {
        Ok(offer) => offer.address,
        Err(e) => {
            log::debug!("servers.httpsOffer: {e}");
            None
        }
    };
    let ask = cx.update(|window, cx| {
        let l10n = cx.l10n().clone();
        offered.map(|address| {
            let spec = SheetSpec::new(
                l10n.server_https_offer_title(),
                l10n.server_https_offer_message(&privacy::host(&address, cx)),
                l10n.server_https_offer_accept(),
                l10n.server_https_offer_decline(),
            );
            (present_sheet(window, spec, cx), address)
        })
    });
    let Ok(ask) = ask else {
        return Chosen::Left;
    };
    let Some((answer, address)) = ask else {
        return Chosen::AsTyped;
    };
    let agreed = answer.await;
    match cx.update(|_, _| ()) {
        Err(_) => Chosen::Left,
        Ok(()) if agreed => Chosen::Https(address),
        Ok(()) => Chosen::AsTyped,
    }
}

/// What moving a saved address to `https` came to.
pub enum Moved {
    /// It is there; or nothing was saved at the `http` one.
    Done,
    /// The user said no to a question.
    Declined,
    Failed(String),
}

/// Moves the address `request` names, asking what the core asks.
pub async fn use_https(
    rpc: &Rpc,
    mut request: ServerUseHttpsRequest,
    l10n: &L10n,
    cx: &mut AsyncWindowContext,
) -> Moved {
    loop {
        let result = match rpc.call::<methods::ServersUseHttps>(&request).await {
            Ok(result) => result,
            Err(e) => return Moved::Failed(words::connect_error(&e, l10n)),
        };
        match result.outcome {
            ServerAddressChangeOutcome::Done => return Moved::Done,
            ServerAddressChangeOutcome::NeedsConfirmation => {
                request.confirmation_id = result.confirmation_id.clone();
                match result.confirmation {
                    Some(ServerAddressConfirmation::ReplyInProgress) => request.stop_replies = true,
                    _ => request.send_session_confirmed = true,
                }
                let spec = confirmation_spec(&result, l10n);
                let Ok(ask) = cx.update(|window, cx| present_sheet(window, spec, cx)) else {
                    return Moved::Declined;
                };
                if !ask.await {
                    return Moved::Declined;
                }
            }
            _ => {
                return match (result.problem, result.error_text) {
                    (Some(problem), _) => {
                        Moved::Failed(words::server_address_problem(problem, None, l10n))
                    }
                    (None, Some(text)) => Moved::Failed(text),
                    (None, None) => Moved::Declined,
                };
            }
        }
    }
}

/// What a change of an address asks first: that a session goes to another
/// host, or that a reply arriving through the address in use stops.
pub fn confirmation_spec(result: &ServerAddressSaveResult, l10n: &L10n) -> SheetSpec {
    match result.confirmation {
        Some(ServerAddressConfirmation::ReplyInProgress) => reply_spec(l10n),
        _ => SheetSpec::new(
            l10n.accounts_address_confirm_title(),
            l10n.accounts_address_confirm_message(&result.host.clone().unwrap_or_default()),
            l10n.accounts_address_confirm_action(),
            l10n.cancel(),
        ),
    }
}

/// The sheet asking before the address in use changes while a reply
/// arrives through it.
pub fn reply_spec(l10n: &L10n) -> SheetSpec {
    SheetSpec::new(
        l10n.accounts_reply_in_progress_title(),
        l10n.accounts_address_change_stops_reply(),
        l10n.accounts_address_change_anyway(),
        l10n.cancel(),
    )
    .destructive()
}

#[cfg(test)]
mod tests;

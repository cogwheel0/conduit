//! How the window words what the daemon reports: error codes (the daemon
//! sends codes, never prose) and account-change notices.

use std::collections::BTreeMap;

use conduit_daemon::RpcError;
use conduit_protocol::{
    AccessPrincipals, ErrorCode, NoticeLevel, ServerAddressCheckResult, ServerAddressProblemCode,
    ServerAddressSaveResult, ServerReachability, ServerStatus,
};

use crate::l10n::L10n;
use crate::stores::accounts::AccountNotice;
use crate::stores::ui_requests::Card;
use crate::views::chat::error_words::refusal_text;

/// Apple's on-device engine's failure (the daemon's `appleFailure.*` and
/// `appleUnavailable.*` types) in this language; None for another type,
/// whose block keeps the words it came with.
pub fn apple_error_text(kind: &str, l10n: &L10n) -> Option<String> {
    Some(match kind {
        "appleUnavailable.systemTooOld" => l10n.desktop_apple_error_system_too_old(),
        "appleUnavailable.deviceNotEligible" => l10n.desktop_apple_mac_not_eligible(),
        "appleUnavailable.appleIntelligenceNotEnabled" => {
            l10n.desktop_apple_error_intelligence_off()
        }
        "appleUnavailable.modelNotReady" => l10n.desktop_apple_error_model_not_ready(),
        "appleUnavailable.notOffered" => l10n.desktop_apple_error_pcc_not_offered(),
        "appleUnavailable.other" => l10n.desktop_apple_error_unavailable(),
        "appleFailure.contextExceeded" => l10n.desktop_apple_error_context_exceeded(),
        "appleFailure.notReady" => l10n.desktop_apple_error_not_ready(),
        "appleFailure.guardrail" => l10n.desktop_apple_error_guardrail(),
        "appleFailure.refusal" => l10n.desktop_apple_error_refusal(),
        "appleFailure.unsupported" => l10n.desktop_apple_error_unsupported(),
        "appleFailure.decoding" => l10n.desktop_apple_error_decoding(),
        "appleFailure.busy" => l10n.desktop_apple_error_busy(),
        "appleFailure.timedOut" => l10n.desktop_apple_error_timed_out(),
        "appleFailure.invalidRequest" => l10n.desktop_apple_error_invalid_request(),
        "appleFailure.invalidSchema" => l10n.desktop_apple_error_invalid_schema(),
        "appleFailure.invalidToolSchema" => l10n.desktop_apple_error_invalid_tool_schema(),
        "appleFailure.invalidStream" => l10n.desktop_apple_error_invalid_stream(),
        "appleFailure.failed" => l10n.desktop_apple_error_failed(),
        _ => return None,
    })
}

/// What a search for people and groups says where it didn't reach the server:
/// for one of the kinds (`user`, `group`) this window `offers`, or at all.
pub fn search_not_reached(
    found: &Result<AccessPrincipals, RpcError>,
    offers: impl Fn(&str) -> bool,
    l10n: &L10n,
) -> Option<String> {
    let away = match found {
        Ok(found) => found.not_reached.iter().any(|kind| offers(kind)),
        Err(e) => e.code == ErrorCode::ConnectionFailed,
    };
    away.then(|| l10n.desktop_couldnt_reach_server())
}

/// A reply refused because its server is set to Always and Tailscale
/// could not reach it (the daemon's `tailscaleAlways*` block types), or
/// because the saved servers could not be read.
pub fn refused_block(kind: &str, l10n: &L10n) -> Option<String> {
    match kind {
        "tailscaleAlwaysNotConnected" => Some(l10n.tailscale_always_not_connected()),
        "tailscaleAlwaysNotInBuild" => Some(l10n.tailscale_always_not_in_build()),
        "tailscaleAlwaysNoRoute" => Some(l10n.tailscale_always_no_route()),
        "tailscaleNotAllowed" => Some(l10n.tailscale_not_allowed()),
        "savedServersUnread" => Some(l10n.saved_servers_unread()),
        _ => None,
    }
}

/// The words for a request refused because its server is set to Always
/// use Tailscale and Tailscale isn't connected (#1860), when the daemon says
/// so (`routing: always`), because its device turned this one away on the
/// tailnet, or because the saved servers could not be read. A tailnet address set to Automatic reads as a server not reached instead.
pub fn tailscale_always_refusal(error: &RpcError, l10n: &L10n) -> Option<String> {
    if !matches!(error.code, ErrorCode::TailscaleNotConnected) {
        return None;
    }
    tailscale_always_words(&error.args, l10n)
}

/// [`tailscale_always_refusal`] for a value that carries the error's code
/// and arguments (`servers.status`, `auth.status`).
pub fn tailscale_always_coded(
    code: Option<&str>,
    args: &BTreeMap<String, String>,
    l10n: &L10n,
) -> Option<String> {
    if code != Some(ErrorCode::TailscaleNotConnected.as_str()) {
        return None;
    }
    tailscale_always_words(args, l10n)
}

/// The same for an error of which only the arguments are kept.
pub fn tailscale_always_words(args: &BTreeMap<String, String>, l10n: &L10n) -> Option<String> {
    let arg = |key: &str| args.get(key).map(String::as_str);
    let reason = AlwaysReason::of(arg("reason"));
    let says_why = matches!(reason, AlwaysReason::NotAllowed | AlwaysReason::ListUnread);
    (arg("routing") == Some("always") || says_why).then(|| tailscale_always_said(reason, l10n))
}

/// The same for a card the daemon put again, as Tailscale held its last answer
/// back (`detail.heldBack`).
pub fn held_back_words(detail: &serde_json::Value, l10n: &L10n) -> Option<String> {
    let args = serde_json::from_value(detail.get("heldBack")?.clone()).ok()?;
    tailscale_always_words(&args, l10n)
}

/// What the card of a Hermes question says when its answer did not arrive:
/// why, when it was `refused` for Tailscale.
pub fn hermes_answer_failed(card: &Card, refused: Option<&RpcError>, l10n: &L10n) -> String {
    refused
        .and_then(|error| tailscale_always_refusal(error, l10n))
        .unwrap_or_else(|| match card {
            Card::HermesClarify { .. } => l10n.hermes_clarify_send_failed(),
            _ => l10n.desktop_approval_failed(),
        })
}

/// Why a server set to Always use Tailscale, or one that may be, was not
/// asked.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AlwaysReason {
    NotConnected,
    NotInBuild,
    /// Tailscale is connected and has no route to the server's address.
    NoRoute,
    /// Its device turned this one away on the tailnet.
    NotAllowed,
    /// A list of saved servers could not be read (#1864).
    ListUnread,
}

impl AlwaysReason {
    /// The refusal's `reason` as the daemon names it.
    pub fn of(reason: Option<&str>) -> Self {
        match reason {
            Some("notInBuild") => Self::NotInBuild,
            Some("noRoute") => Self::NoRoute,
            Some("notAllowed") => Self::NotAllowed,
            Some("savedServersUnread") => Self::ListUnread,
            _ => Self::NotConnected,
        }
    }
}

/// Why Always, just picked for a server, was not saved. The setting shows the
/// saved one again by then, so [`tailscale_always_refusal`]'s "this server is
/// set to" would contradict it.
pub fn tailscale_always_not_saved(error: &RpcError, l10n: &L10n) -> Option<String> {
    let words = tailscale_always_refusal(error, l10n)?;
    let reason = AlwaysReason::of(error.args.get("reason").map(String::as_str));
    Some(match reason {
        AlwaysReason::NotConnected => l10n.tailscale_always_not_saved_not_connected(),
        AlwaysReason::NotInBuild => l10n.tailscale_always_not_saved_not_in_build(),
        AlwaysReason::NoRoute => l10n.tailscale_always_not_saved_no_route(),
        AlwaysReason::NotAllowed | AlwaysReason::ListUnread => words,
    })
}

/// What an answer waiting for its server, set to Always, says: the waiting
/// title (`offline` or not), and why ([`tailscale_always_said`]).
pub fn queued_always(offline: bool, reason: AlwaysReason, l10n: &L10n) -> (String, String) {
    let title = if offline {
        l10n.chat_queued_offline_title()
    } else {
        l10n.chat_queued_pending_title()
    };
    (title, tailscale_always_said(reason, l10n))
}

/// What an answer that stopped retrying says: that it failed, and why when
/// its account's settings could not be read or it may not do this there.
pub fn queued_failed(settings_unread: bool, not_allowed: bool, l10n: &L10n) -> (String, String) {
    let message = if settings_unread {
        l10n.settings_unread()
    } else if not_allowed {
        l10n.auth_forbidden()
    } else {
        l10n.desktop_queued_failed_message()
    };
    (l10n.chat_queued_failed_title(), message)
}

/// The Always sentence for `reason`.
pub fn tailscale_always_said(reason: AlwaysReason, l10n: &L10n) -> String {
    match reason {
        AlwaysReason::NotConnected => l10n.tailscale_always_not_connected(),
        AlwaysReason::NotInBuild => l10n.tailscale_always_not_in_build(),
        AlwaysReason::NoRoute => l10n.tailscale_always_no_route(),
        AlwaysReason::NotAllowed => l10n.tailscale_not_allowed(),
        AlwaysReason::ListUnread => l10n.saved_servers_unread(),
    }
}

/// A sign-in call that failed with `error`: as [`sign_in_error`] words its
/// code, but a Tailscale refusal says Always only when the daemon says so.
pub fn sign_in_rpc_error(error: &RpcError, l10n: &L10n) -> String {
    if matches!(error.code, ErrorCode::TailscaleNotConnected) {
        return tailscale_always_refusal(error, l10n)
            .unwrap_or_else(|| l10n.desktop_couldnt_reach_server());
    }
    if let Some(unfinished) = sign_out_unfinished(error, l10n) {
        return unfinished;
    }
    sign_in_error(error.code.as_str(), l10n)
}

/// What is said when an earlier sign-out is unfinished on this computer and
/// what it left can't be cleared; none for any other error.
fn sign_out_unfinished(error: &RpcError, l10n: &L10n) -> Option<String> {
    (error.args.get("reason")? == "signOutUnfinished").then(|| l10n.earlier_sign_in_not_cleared())
}

/// A failed connect or server check.
pub fn connect_error(error: &RpcError, l10n: &L10n) -> String {
    if let Some(unfinished) = sign_out_unfinished(error, l10n) {
        return unfinished;
    }
    if let Some(refused) = tailscale_always_refusal(error, l10n) {
        return refused;
    }
    match &error.code {
        ErrorCode::InvalidParams => l10n.desktop_invalid_server_address(),
        // A server set to always use Tailscale while it is not connected:
        // not reached either (#1860).
        ErrorCode::ConnectionFailed
        | ErrorCode::Offline
        | ErrorCode::ServerError
        | ErrorCode::TailscaleNotConnected => l10n.desktop_couldnt_reach_server(),
        ErrorCode::Timeout => l10n.connection_timed_out(),
        ErrorCode::TlsUntrusted => l10n.desktop_certificate_untrusted(),
        _ => l10n.could_not_connect_generic(),
    }
}

/// A change to a chat or a folder that failed: that the server was not reached
/// when `error` is that, else `failed` and what the server said as it refused
/// it, as the phones say it. Without a `name` a `detail` is no server's words.
pub fn failed_or_not_reached(error: &RpcError, failed: String, l10n: &L10n) -> String {
    match error.code {
        ErrorCode::ConnectionFailed => l10n.desktop_couldnt_reach_server(),
        _ if error.args.contains_key("name") => refusal_text(failed, error, l10n),
        _ => failed,
    }
}

/// Whether the daemon refused a connection's form because the connection is
/// not saved any more as the form was filled.
pub fn changed_elsewhere(error: &RpcError) -> bool {
    error
        .args
        .get("reason")
        .is_some_and(|r| r == "changedElsewhere")
}

/// Why the Test or Save of a connection's form was refused, for every such
/// form: the daemon says whether the connection changed elsewhere, or those a
/// new one joins. A conflict with another cause (the account was switched) is
/// neither.
pub fn connection_error(error: &RpcError, l10n: &L10n) -> String {
    match error.args.get("reason").map(String::as_str) {
        _ if changed_elsewhere(error) => l10n.direct_connection_save_conflict(),
        Some("othersChangedElsewhere") => l10n.desktop_connections_changed_elsewhere(),
        _ if error.code == ErrorCode::Conflict => l10n.direct_connection_save_failed(),
        _ => connect_error(error, l10n),
    }
}

/// Whether a failed connect was the credentials' fault (a refused key),
/// not the address's: the form puts focus on the key then.
pub fn is_unauthorized(error: &RpcError) -> bool {
    matches!(
        error.code,
        ErrorCode::Unauthorized | ErrorCode::Unauthenticated | ErrorCode::InvalidCredentials
    )
}

/// Why a server the user entered cannot be used, if it cannot. One newer than
/// this app knows can be: the main window says so
/// ([`crate::views::status::server_version_banner`]).
pub fn server_problem(status: &ServerStatus, l10n: &L10n) -> Option<String> {
    match status.reachability {
        ServerReachability::Reachable => None,
        ServerReachability::NotOpenWebUi => Some(l10n.desktop_not_open_web_ui()),
        ServerReachability::Unreachable => {
            let code = status.error_code.as_deref();
            Some(
                tailscale_always_coded(code, &status.error_args, l10n).unwrap_or_else(
                    || match code {
                        Some("net.tlsUntrusted") => l10n.desktop_certificate_untrusted(),
                        Some("rpc.timeout") => l10n.connection_timed_out(),
                        _ => l10n.desktop_couldnt_reach_server(),
                    },
                ),
            )
        }
        ServerReachability::Unknown => Some(l10n.could_not_connect_generic()),
    }
}

/// A failed sign-in (or second step), from the call's error or the
/// snapshot's code, in the phone's words where it has specific ones.
pub fn sign_in_error(code: &str, l10n: &L10n) -> String {
    match code {
        "auth.invalidCredentials" => l10n.desktop_wrong_credentials(),
        "auth.sessionExpired" => l10n.desktop_sign_in_again_body(),
        "auth.signInDisabled" => l10n.open_web_ui_app_sessions_disabled(),
        "auth.pendingApproval" => l10n.sign_in_account_pending_approval(),
        "auth.accountArchived" => l10n.desktop_sign_in_account_archived(),
        "auth.apiKeyNotSupported" => l10n.api_key_not_supported(),
        "auth.apiKeyNoLongerSupported" => l10n.api_key_no_longer_supported(),
        "auth.tokenTooShort" => l10n.token_too_short(),
        "auth.ldapNotEnabled" | "capability.unsupported" => l10n.desktop_ldap_not_enabled(),
        "auth.twoStepRequired" => l10n.sign_in_two_step_verification_required(),
        "auth.twoStepInvalidCode" => l10n.two_step_invalid_code(),
        "auth.twoStepExpired" => l10n.two_step_expired(),
        "auth.twoStepTooManyAttempts" => l10n.two_step_too_many_attempts(),
        "auth.twoStepFailed" => l10n.two_step_failed(),
        "net.serverRedirect" => l10n.server_redirecting_https(),
        "net.connectionFailed" | "net.offline" | "net.serverError" => {
            l10n.desktop_couldnt_reach_server()
        }
        // Only a server set to Always is reported so by `auth.status`.
        "net.tailscaleNotConnected" => l10n.tailscale_always_not_connected(),
        "net.tlsUntrusted" => l10n.desktop_certificate_untrusted(),
        "rpc.timeout" => l10n.connection_timed_out(),
        _ => l10n.desktop_sign_in_failed(),
    }
}

/// An account notice as a toast, or `None` for one that needs no toast.
pub fn account_notice(notice: &AccountNotice, l10n: &L10n) -> Option<(NoticeLevel, String)> {
    use AccountNotice as N;
    Some(match notice {
        N::AddedNeedsSignIn => (
            NoticeLevel::Info,
            l10n.desktop_account_added_needs_sign_in(),
        ),
        N::SwitchedTo { name } => (NoticeLevel::Success, l10n.desktop_account_switched_to(name)),
        N::SwitchedNeedsSignIn { name } => (
            NoticeLevel::Warning,
            l10n.desktop_account_switched_needs_sign_in(name),
        ),
        N::AlreadyActive { name } => (NoticeLevel::Info, l10n.desktop_account_already_active(name)),
        N::SignedOut { name, next: None } => {
            (NoticeLevel::Success, l10n.desktop_account_signed_out(name))
        }
        N::SignedOut {
            name,
            next: Some(next),
        } => (
            NoticeLevel::Success,
            l10n.desktop_account_signed_out_next(name, next),
        ),
        N::SignedOutNextNeedsSignIn { name, next } => (
            NoticeLevel::Warning,
            l10n.desktop_account_signed_out_next_needs_sign_in(name, next),
        ),
        N::Added | N::AddCancelled { .. } => return None,
        N::NothingToCancel => (NoticeLevel::Info, l10n.desktop_account_nothing_to_cancel()),
        N::UnknownOutcome => (NoticeLevel::Warning, l10n.desktop_account_unknown_outcome()),
        N::Failed { error } => (
            NoticeLevel::Error,
            match error.code {
                ErrorCode::ConnectionFailed | ErrorCode::Offline => {
                    l10n.desktop_couldnt_reach_server()
                }
                _ => l10n.desktop_account_change_failed(),
            },
        ),
    })
}

/// What the window says for an address `problem` of a saved server (the
/// core's `ServerAddressProblem`): the phone's words for each
/// (`server_address_wording.dart`). `header` is the header a reserved or
/// repeated name is about.
pub fn server_address_problem(
    problem: ServerAddressProblemCode,
    header: Option<&str>,
    l10n: &L10n,
) -> String {
    use ServerAddressProblemCode as P;
    let header = header.unwrap_or_default();
    match problem {
        P::AddressEmpty => l10n.server_url_empty(),
        P::InvalidAddress => l10n.invalid_url_format(),
        P::UnsupportedScheme => l10n.only_http_https(),
        P::MissingHost => l10n.server_address_required(),
        P::PortOutOfRange => l10n.port_range(),
        P::InvalidIpAddress => l10n.invalid_ip_format(),
        P::HeaderFieldMissing => l10n.auth_field_required(),
        P::HeaderNameTooLong => l10n.header_name_too_long(),
        P::HeaderNameInvalidCharacters => l10n.header_name_invalid_chars(),
        P::HeaderNameReserved => l10n.header_name_reserved(header),
        P::HeaderValueTooLong => l10n.header_value_too_long(),
        P::HeaderValueInvalidCharacters => l10n.header_value_invalid_chars(),
        P::HeaderValueUnsafe => l10n.header_value_unsafe(),
        P::HeaderAlreadyAdded => l10n.header_already_exists(header),
        P::TooManyHeaders => l10n.max_headers_reached_detail(),
        P::MutualTlsIncomplete => l10n.mutual_tls_missing_credential_pair(),
        P::CertificatePemRequired => l10n.mutual_tls_certificate_pem_required(),
        P::PrivateKeyPemRequired => l10n.mutual_tls_private_key_pem_required(),
        P::PemFileUnreadable => l10n.mutual_tls_file_read_failed(),
        P::MutualTlsRefused => l10n.mutual_tls_handshake_failed(),
        P::MutualTlsConnectionClosed => l10n.mutual_tls_connection_closed(),
        P::Unreachable => l10n.could_not_connect_generic(),
        P::TailscaleAlwaysNotConnected => l10n.tailscale_always_not_connected(),
        P::TailscaleAlwaysNotInBuild => l10n.tailscale_always_not_in_build(),
        P::TailscaleAlwaysNoRoute => l10n.tailscale_always_no_route(),
        P::TailscaleNotAllowed => l10n.tailscale_not_allowed(),
        P::SavedServersUnread => l10n.saved_servers_unread(),
        P::NotOpenWebUi => l10n.server_not_open_web_ui(),
        P::ServerUnavailable => l10n.server_error_unavailable(),
        P::ServerError => l10n.server_error_generic(),
        P::CertificateRejected => l10n.security_certificate_error(),
        P::DifferentServer | P::SavedOnAnotherServer => l10n.accounts_address_different_server(),
        P::NeedsSignIn => l10n.accounts_address_needs_sign_in(),
        P::ProxySessionRevoked => l10n.proxy_auth_failed(),
        P::ProxyVerificationFailed => l10n.proxy_server_verification_failed(),
        P::ServerMissing => l10n.personal_connections_not_found(),
        P::Unknown => l10n.error_message(),
    }
}

/// What the window says where an address was not saved: its problem's words, a
/// server it is saved on named as in Accounts, else the error's own. None when
/// the user chose not to go on.
pub fn server_address_not_saved(result: &ServerAddressSaveResult, l10n: &L10n) -> Option<String> {
    match (result.problem, &result.saved_as) {
        (Some(ServerAddressProblemCode::SavedOnAnotherServer), Some(server)) => {
            Some(l10n.accounts_address_saved_as(server))
        }
        (Some(problem), _) => Some(server_address_problem(problem, None, l10n)),
        (None, _) => result.error_text.clone(),
    }
}

/// What the window says for a refused address check: its problem's words,
/// else the error's own (sanitized) text.
pub fn server_address_refusal(found: &ServerAddressCheckResult, l10n: &L10n) -> String {
    match (&found.problem, &found.error_text) {
        (Some(problem), _) => server_address_problem(*problem, found.header_name.as_deref(), l10n),
        (None, Some(text)) => text.clone(),
        (None, None) => l10n.error_message(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use conduit_daemon::protocol::error;

    #[test]
    fn a_refused_connection_says_what_changed() {
        let l10n = L10n::new("en");
        for (code, reason, says) in [
            (
                ErrorCode::Conflict,
                Some("changedElsewhere"),
                "This connection changed elsewhere. Reopen it before saving.",
            ),
            (
                ErrorCode::Conflict,
                Some("othersChangedElsewhere"),
                "Your connections changed elsewhere. Try again.",
            ),
            (ErrorCode::Conflict, None, "Could not save this connection."),
            (ErrorCode::Timeout, None, &l10n.connection_timed_out()),
        ] {
            let mut e = RpcError::new(code);
            if let Some(reason) = reason {
                e.args.insert("reason".into(), reason.into());
            }
            assert_eq!(connection_error(&e, &l10n), says, "{reason:?}");
        }
    }

    #[test]
    fn every_notice_but_a_cancelled_addition_is_worded() {
        let l10n = L10n::new("en");
        let notices = [
            AccountNotice::AddedNeedsSignIn,
            AccountNotice::SwitchedTo { name: "A".into() },
            AccountNotice::SwitchedNeedsSignIn { name: "A".into() },
            AccountNotice::AlreadyActive { name: "A".into() },
            AccountNotice::SignedOut {
                name: "A".into(),
                next: None,
            },
            AccountNotice::SignedOut {
                name: "A".into(),
                next: Some("B".into()),
            },
            AccountNotice::SignedOutNextNeedsSignIn {
                name: "A".into(),
                next: "B".into(),
            },
            AccountNotice::NothingToCancel,
            AccountNotice::UnknownOutcome,
            AccountNotice::Failed {
                error: error("rpc.internal", "x"),
            },
        ];
        for n in &notices {
            let (_, text) = account_notice(n, &l10n).expect("worded");
            assert!(!text.is_empty() && !text.contains('{'), "{n:?}: {text}");
        }
        assert_eq!(
            account_notice(&AccountNotice::AddCancelled { name: None }, &l10n),
            None
        );
        assert_eq!(account_notice(&AccountNotice::Added, &l10n), None);
        let (_, t) = account_notice(
            &AccountNotice::SignedOut {
                name: "Avery".into(),
                next: Some("Blake".into()),
            },
            &l10n,
        )
        .unwrap();
        assert!(t.contains("Avery") && t.contains("Blake"), "{t}");
    }

    /// A request refused because its server must go through Tailscale is
    /// told as one that did not reach the server, never as wrong details.
    #[test]
    fn a_tailscale_refusal_reads_as_an_unreached_server() {
        let l10n = L10n::new("en");
        // A tailnet address set to Automatic.
        let refused = error("net.tailscaleNotConnected", "x");
        assert_eq!(
            connect_error(&refused, &l10n),
            l10n.desktop_couldnt_reach_server()
        );
    }

    /// #1860: a server set to Always is told as that, here as on the phone.
    #[test]
    fn a_refusal_for_a_server_set_to_always_says_so() {
        let l10n = L10n::new("en");
        let mut refused = error("net.tailscaleNotConnected", "x");
        refused.args.insert("routing".into(), "always".into());
        refused.args.insert("reason".into(), "needsLogin".into());
        assert_eq!(
            connect_error(&refused, &l10n),
            l10n.tailscale_always_not_connected()
        );
        refused.args.insert("reason".into(), "notInBuild".into());
        assert_eq!(
            connect_error(&refused, &l10n),
            l10n.tailscale_always_not_in_build()
        );
        assert_eq!(
            sign_in_rpc_error(&refused, &l10n),
            l10n.tailscale_always_not_in_build()
        );
        // auth.status gives the code only for Always; its arguments say
        // which refusal.
        assert_eq!(
            sign_in_error("net.tailscaleNotConnected", &l10n),
            l10n.tailscale_always_not_connected()
        );
        assert_eq!(
            tailscale_always_coded(Some("net.tailscaleNotConnected"), &refused.args, &l10n),
            Some(l10n.tailscale_always_not_in_build())
        );
        // A sign-in call refused for a tailnet address set to Automatic.
        let automatic = error("net.tailscaleNotConnected", "x");
        assert_eq!(
            sign_in_rpc_error(&automatic, &l10n),
            l10n.desktop_couldnt_reach_server()
        );
    }

    /// Its device turned this one away on the tailnet: said however the server is
    /// routed.
    #[test]
    fn a_refusal_by_the_servers_device_is_said() {
        let l10n = L10n::new("en");
        let mut refused = error("net.tailscaleNotConnected", "x");
        refused.args.insert("reason".into(), "notAllowed".into());
        let words = l10n.tailscale_not_allowed();
        assert_eq!(connect_error(&refused, &l10n), words);
        assert_eq!(sign_in_rpc_error(&refused, &l10n), words);
        assert_eq!(tailscale_always_not_saved(&refused, &l10n), Some(words));
    }

    /// #1864: refused because a saved-server list could not be read: that
    /// is the reason said, whatever the server's own routing.
    #[test]
    fn a_refusal_for_an_unread_server_list_names_the_list() {
        let l10n = L10n::new("en");
        let mut refused = error("net.tailscaleNotConnected", "x");
        refused
            .args
            .insert("reason".into(), "savedServersUnread".into());
        let words = l10n.saved_servers_unread();
        assert_eq!(connect_error(&refused, &l10n), words);
        assert_eq!(sign_in_rpc_error(&refused, &l10n), words);
        assert_eq!(
            refused_block("savedServersUnread", &l10n),
            Some(words.clone())
        );
        let waiting = conduit_protocol::QueuedCompletionDto {
            always_refused: Some("savedServersUnread".into()),
            ..Default::default()
        };
        let state = crate::stores::chat::QueuedState::of(&waiting);
        assert_eq!(
            crate::views::chat::rows::queued_words(
                state,
                &l10n,
                crate::views::proxy_sign_in_again::Way::Again
            )
            .1,
            words
        );
    }

    /// Add Server's check of a server set to Always says so from the
    /// status's arguments; a tailnet address set to Automatic does not.
    #[test]
    fn a_status_refused_for_a_server_set_to_always_says_so() {
        let l10n = L10n::new("en");
        let status = |args: serde_json::Value| -> ServerStatus {
            serde_json::from_value(serde_json::json!({
                "reachability": "unreachable", "maxSupportedVersion": "0.14.2",
                "errorCode": "net.tailscaleNotConnected", "errorArgs": args,
            }))
            .unwrap()
        };
        assert_eq!(
            server_problem(
                &status(serde_json::json!({"reason": "off", "routing": "always"})),
                &l10n
            ),
            Some(l10n.tailscale_always_not_connected())
        );
        assert_eq!(
            server_problem(&status(serde_json::json!({"reason": "off"})), &l10n),
            Some(l10n.desktop_couldnt_reach_server())
        );
    }

    #[test]
    fn every_address_problem_is_worded_as_on_the_phone() {
        use ServerAddressProblemCode as P;
        let l10n = L10n::new("en");
        let all = [
            P::AddressEmpty,
            P::InvalidAddress,
            P::UnsupportedScheme,
            P::MissingHost,
            P::PortOutOfRange,
            P::InvalidIpAddress,
            P::HeaderFieldMissing,
            P::HeaderNameTooLong,
            P::HeaderNameInvalidCharacters,
            P::HeaderNameReserved,
            P::HeaderValueTooLong,
            P::HeaderValueInvalidCharacters,
            P::HeaderValueUnsafe,
            P::HeaderAlreadyAdded,
            P::TooManyHeaders,
            P::MutualTlsIncomplete,
            P::CertificatePemRequired,
            P::PrivateKeyPemRequired,
            P::PemFileUnreadable,
            P::MutualTlsRefused,
            P::MutualTlsConnectionClosed,
            P::Unreachable,
            P::TailscaleAlwaysNotConnected,
            P::TailscaleAlwaysNotInBuild,
            P::TailscaleAlwaysNoRoute,
            P::TailscaleNotAllowed,
            P::SavedServersUnread,
            P::NotOpenWebUi,
            P::ServerUnavailable,
            P::ServerError,
            P::CertificateRejected,
            P::ServerMissing,
            P::DifferentServer,
            P::SavedOnAnotherServer,
            P::NeedsSignIn,
            P::ProxySessionRevoked,
            P::ProxyVerificationFailed,
        ];
        for p in all {
            let text = server_address_problem(p, Some("X-Lab"), &l10n);
            assert!(!text.is_empty() && !text.contains('{'), "{p:?}: {text}");
        }
        assert!(
            server_address_problem(P::HeaderNameReserved, Some("Authorization"), &l10n)
                .contains("Authorization")
        );
        assert_eq!(
            server_address_problem(P::DifferentServer, None, &l10n),
            "This address reaches a different server, or a different account on it."
        );
        let not_saved: ServerAddressSaveResult = serde_json::from_value(serde_json::json!({
            "outcome": "notSaved", "problem": "savedOnAnotherServer", "savedAs": "Reef"
        }))
        .unwrap();
        assert_eq!(
            server_address_not_saved(&not_saved, &l10n),
            Some(l10n.accounts_address_saved_as("Reef"))
        );
        // An error the server put in words keeps them.
        let found = ServerAddressCheckResult {
            outcome: conduit_protocol::ServerAddressCheckOutcome::Unusable,
            check_id: None,
            url: None,
            tailscale_routing: None,
            problem: None,
            error_text: Some("TLS alert 42".into()),
            header_name: None,
        };
        assert_eq!(server_address_refusal(&found, &l10n), "TLS alert 42");
    }

    #[test]
    fn sign_in_codes_map_to_specific_wording() {
        let l10n = L10n::new("en");
        assert_eq!(
            sign_in_error("auth.invalidCredentials", &l10n),
            "The email or password didn't match. Try again."
        );
        assert_eq!(
            connect_error(&error("rpc.invalidParams", "x"), &l10n),
            "Enter an address that starts with http:// or https://."
        );
        assert_eq!(sign_in_error("weird", &l10n), l10n.desktop_sign_in_failed());
        assert_eq!(
            sign_in_error("auth.signInFailed", &l10n),
            l10n.desktop_sign_in_failed()
        );
        // The phone's words, never the generic failure, where it has them.
        for code in [
            "auth.pendingApproval",
            "auth.accountArchived",
            "auth.apiKeyNotSupported",
            "auth.apiKeyNoLongerSupported",
            "auth.tokenTooShort",
            "auth.ldapNotEnabled",
            "auth.twoStepRequired",
            "auth.twoStepInvalidCode",
            "auth.twoStepExpired",
            "auth.twoStepTooManyAttempts",
            "auth.twoStepFailed",
            "net.serverRedirect",
        ] {
            let text = sign_in_error(code, &l10n);
            assert_ne!(text, l10n.desktop_sign_in_failed(), "{code}");
            assert!(!text.is_empty() && !text.contains('{'), "{code}: {text}");
        }
        assert_eq!(
            sign_in_error("auth.pendingApproval", &l10n),
            "Your account is waiting for an administrator to approve it. Try again once it's approved."
        );
        assert_eq!(
            sign_in_error("auth.apiKeyNotSupported", &l10n),
            l10n.api_key_not_supported()
        );
    }
}

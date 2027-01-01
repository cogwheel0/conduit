//! A check that fails because its server is set to Always use Tailscale,
//! while Tailscale isn't connected, says so in place of "couldn't reach the
//! server": `hermes.connections.test` and `direct.test` fail with the
//! refusal (`net.tailscaleNotConnected`, `routing: always`).

use conduit_daemon::RpcError;
use conduit_protocol::{DirectConnectionSummary, ErrorCode, HermesConnections, methods};
use gpui_kit::TestAppContext;
use serde_json::json;

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::direct::form::DirectView;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::proxy_sign_in_again::Way;
use crate::views::sheet;

fn refused() -> RpcError {
    RpcError {
        code: ErrorCode::TailscaleNotConnected,
        args: [("reason", "off"), ("routing", "always")]
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .into(),
        debug_message: None,
        retryable: true,
    }
}

fn stores(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Stores {
    let scratch = crate::temp_dir_kept_for_test();
    cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    })
}

#[gpui_kit::test]
fn hermes_connections_test_says_why(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    daemon.once::<methods::HermesConnectionsTest>(Err(refused()));
    let connections: HermesConnections = serde_json::from_value(json!({
        "enabled": true, "activeId": "a", "connection": "0a1b2c3d:a",
        "connections": [{"id": "a", "name": "Lab agent",
            "baseUrl": "https://agent.internal.lan:8642", "mode": "responses",
            "tailscaleRouting": "always", "active": true}],
    }))
    .unwrap();
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(connections, cx));
    let s = stores.clone();
    vcx.update(|window, cx| hermes_connection::open(&s, Some("a".into()), window, cx));
    vcx.run_until_parked();
    let editor = vcx
        .update(|_, cx| sheet::current::<HermesConnectionSheet>(cx))
        .expect("the editor opens");
    vcx.update(|_, cx| {
        let window = sheet::current_window(cx).expect("the sheet's window");
        let _ = window.update(cx, |_, window, cx| {
            editor.update(cx, |s, cx| s.test(window, cx))
        });
    });
    vcx.run_until_parked();
    let words = vcx.update(|_, cx| cx.l10n().tailscale_always_not_connected());
    editor.read_with(vcx, |s, _| {
        assert_eq!(s.error.as_deref(), Some(words.as_str()))
    });
}

#[gpui_kit::test]
fn direct_test_says_why(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.once::<methods::DirectTest>(Err(refused()));
    let stores = stores(&daemon, cx);
    let summary: DirectConnectionSummary = serde_json::from_value(json!({
        "id": "c1", "name": "Lab models", "kind": "openai",
        "baseUrl": "https://models.internal.lan/v1", "apiMode": "chat",
        "enabled": true, "hasApiKey": true, "customHeaderNames": [],
        "manualModelIds": [], "allowSelfSignedCertificates": false,
        "openRouter": false, "ollamaCloud": false, "openWebUi": false,
        "compatible": true, "tags": [], "tailscaleRouting": "always",
    }))
    .unwrap();
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::editing(stores, summary, window, cx));
    view.update_in(vcx, |v, window, cx| v.test(window, cx));
    vcx.run_until_parked();
    let words = vcx.update(|_, cx| cx.l10n().tailscale_always_not_connected());
    view.read_with(vcx, |v, _| {
        assert_eq!(v.error.as_deref(), Some(words.as_str()))
    });
}

/// An answer waiting for its server, set to Always while Tailscale isn't
/// connected, says why in its banner; one that failed keeps its own words.
#[test]
fn a_queued_answer_waiting_for_an_always_server_says_why() {
    use crate::stores::chat::QueuedState as Q;
    use crate::views::chat::rows::queued_words;
    let l10n = crate::l10n::L10n::new("en");
    let waiting = |offline, reason: &str| conduit_protocol::QueuedCompletionDto {
        offline,
        always_refused: Some(reason.into()),
        ..Default::default()
    };
    let (title, message) = queued_words(Q::of(&waiting(true, "off")), &l10n, Way::Again);
    assert_eq!(title, l10n.chat_queued_offline_title());
    assert_eq!(message, l10n.tailscale_always_not_connected());
    let (title, message) = queued_words(Q::of(&waiting(false, "notInBuild")), &l10n, Way::Again);
    assert_eq!(title, l10n.chat_queued_pending_title());
    assert_eq!(message, l10n.tailscale_always_not_in_build());
    let (_, message) = queued_words(Q::of(&waiting(false, "noRoute")), &l10n, Way::Again);
    assert_eq!(message, l10n.tailscale_always_no_route());
    let (_, message) = queued_words(Q::of(&waiting(false, "notAllowed")), &l10n, Way::Again);
    assert_eq!(message, l10n.tailscale_not_allowed());
    let failed = conduit_protocol::QueuedCompletionDto {
        failed: true,
        ..waiting(false, "off")
    };
    assert_eq!(
        queued_words(Q::of(&failed), &l10n, Way::Again).1,
        l10n.desktop_queued_failed_message()
    );
}

/// A card put again says why Tailscale held its last answer back, and nothing
/// for any other reason.
#[test]
fn a_card_put_again_says_why_its_answer_was_held_back() {
    use crate::views::words::held_back_words;
    let l10n = crate::l10n::L10n::new("en");
    let said = |detail| held_back_words(&detail, &l10n);
    assert_eq!(
        said(json!({"heldBack": {"reason": "needsLogin", "routing": "always"}})),
        Some(l10n.tailscale_always_not_connected())
    );
    assert_eq!(
        said(json!({"failed": true, "heldBack": {"reason": "savedServersUnread"}})),
        Some(l10n.saved_servers_unread())
    );
    assert_eq!(said(json!({"failed": true})), None);
}

/// An answer to a Hermes question refused for Tailscale says why on its card;
/// one that failed otherwise keeps the card's words.
#[gpui_kit::test]
fn a_hermes_answer_held_back_says_why(cx: &mut TestAppContext) {
    use crate::stores::ui_requests::{UiRequestsStore, card};
    use crate::views::words::hermes_answer_failed;
    use gpui_kit::AppContext as _;
    let daemon = FakeDaemon::new();
    daemon.once::<methods::HermesDecisionsAnswer>(Err(refused()));
    let store = cx.new(|_| UiRequestsStore::new(daemon.rpc()));
    let request: conduit_protocol::UiRequest = serde_json::from_value(json!({
        "requestId": "s", "kind": "hermesSecret", "messageCode": "hermes.secret",
        "messageArgs": {}, "detail": {}, "defaultChoice": "none",
    }))
    .unwrap();
    store.update(cx, |s, cx| {
        s.on_request(request.clone(), cx);
        s.answer_hermes(
            "s",
            vec![],
            Some("synthetic-value".into()),
            Default::default(),
            cx,
        );
    });
    cx.run_until_parked();
    let l10n = crate::l10n::L10n::new("en");
    let error = store.read_with(cx, |s, _| s.hermes_failed["s"].clone());
    assert_eq!(
        hermes_answer_failed(&card(&request), error.as_ref(), &l10n),
        l10n.tailscale_always_not_connected()
    );
    assert_eq!(
        hermes_answer_failed(&card(&request), None, &l10n),
        l10n.desktop_approval_failed()
    );
}

/// The core's shared cases for what a queued answer's card says.
#[test]
fn the_core_shared_queued_card_cases() {
    use crate::shared_cases::{cases, cases_at, same, str_at, verdict};
    use crate::stores::chat::QueuedState as Q;
    use crate::views::chat::rows::queued::{QueuedAction, queued_actions};
    use crate::views::chat::rows::queued_words;
    const FILE: &str = "transcript/queued_card.json";
    let l10n = crate::l10n::L10n::new("en");
    let results = cases(FILE)
        .iter()
        .chain(&cases_at(FILE, "httpsOnlyCases"))
        .chain(&cases_at(FILE, "notAllowedCases"))
        .map(|case| {
            let f = case.take(&["waits", "expected"]);
            let waits = f["waits"].as_object().unwrap();
            let on = |key: &str| waits.get(key).is_some_and(|v| v == true);
            let queued = conduit_protocol::QueuedCompletionDto {
                failed: on("failed"),
                parent_gone: on("parentGone"),
                offline: on("offline"),
                // In the order the daemon asks them.
                error_type: [
                    ("proxyAsks", "proxySignIn"),
                    ("settingsUnread", "settingsUnread"),
                    ("httpsOnly", "httpsOnly"),
                    ("notAllowed", "notAllowed"),
                ]
                .into_iter()
                .find(|(waits, _)| on(waits))
                .map(|(_, wire)| wire.into()),
                always_refused: str_at(waits, "alwaysRefused").map(Into::into),
                ..Default::default()
            };
            let expected = f["expected"].as_object().unwrap();
            let title = match str_at(expected, "title").unwrap() {
                "failed" => l10n.chat_queued_failed_title(),
                "offline" => l10n.chat_queued_offline_title(),
                "pending" => l10n.chat_queued_pending_title(),
                other => panic!("{other} is new: say what the Mac shows for it"),
            };
            let line = match str_at(expected, "line").unwrap() {
                "none" => String::new(),
                "tailscaleNotInBuild" => l10n.tailscale_always_not_in_build(),
                "tailscaleNoRoute" => l10n.tailscale_always_no_route(),
                "tailscaleNotAllowed" => l10n.tailscale_not_allowed(),
                "tailscaleNotConnected" => l10n.tailscale_always_not_connected(),
                "savedServersUnread" => l10n.saved_servers_unread(),
                "settingsUnread" => l10n.settings_unread(),
                "httpsOnly" => l10n.queued_needs_https(),
                "notAllowed" => l10n.auth_forbidden(),
                "proxySignIn" => l10n.proxy_sign_in_ended(),
                "failed" => l10n.desktop_queued_failed_message(),
                "offline" => l10n.chat_queued_offline_message(),
                "pending" => l10n.chat_queued_pending_message(),
                other => panic!("{other} is new: say what the Mac shows for it"),
            };
            let button = match str_at(expected, "button").unwrap_or("retry") {
                _ if waits.get("parentGone").is_some_and(|v| v == true) => QueuedAction::Remove,
                "retry" => QueuedAction::Retry,
                "useHttps" => QueuedAction::UseHttps,
                "signInToProxy" => QueuedAction::SignInToProxy,
                other => panic!("{other} is new: say what the Mac shows for it"),
            };
            let (title_said, line_said) = queued_words(Q::of(&queued), &l10n, Way::Again);
            let offered = queued_actions(Q::of(&queued), false, Way::Again)[0];
            (
                case.name.clone(),
                same((title_said, line_said, offered), (title, line, button)),
            )
        })
        .collect();
    verdict(FILE, results, &[]);
}

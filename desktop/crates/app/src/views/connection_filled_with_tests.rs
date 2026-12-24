//! A connection's form is sent with what it was filled with. Refused as
//! changed elsewhere, it says so and keeps what was typed.

use conduit_daemon::RpcError;
use conduit_protocol::{DirectConnectionSummary, ErrorCode, HermesConnections, methods};
use gpui_kit::{Context, Entity, TestAppContext, VisualTestContext, Window};
use serde_json::{Value, json};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::direct::form::DirectView;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::sheet::{self, SheetBody as _};

fn conflict<T>() -> Result<T, RpcError> {
    Err(RpcError::new(ErrorCode::Conflict))
}

fn gateway(headers: Value, token: bool) -> HermesConnections {
    serde_json::from_value(json!({
        "enabled": true, "activeId": "a", "savedId": "a",
        "connections": [{"id": "a", "name": "Lab agent",
            "baseUrl": "https://agent.example.com", "mode": "desktop",
            "desktopAuthKind": "legacyToken", "active": true,
            "hasLegacyToken": token, "accessHeaderNames": headers}],
    }))
    .unwrap()
}

/// Opens the editor on a Gateway with a token and a header saved.
fn opened(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Entity<HermesConnectionSheet>,
    &mut VisualTestContext,
) {
    let (daemon, stores, vcx) = sheet::bench::bench(cx);
    stores.hermes_admin.update(vcx, |a, cx| {
        a.adopt_connections(gateway(json!(["X-Team"]), true), cx)
    });
    vcx.update(|window, cx| hermes_connection::open(&stores, Some("a".into()), window, cx));
    vcx.run_until_parked();
    let editor = vcx
        .update(|_, cx| sheet::current::<HermesConnectionSheet>(cx))
        .expect("the editor opens");
    (daemon, editor, vcx)
}

fn on_sheet(
    editor: &Entity<HermesConnectionSheet>,
    vcx: &mut VisualTestContext,
    f: impl FnOnce(&mut HermesConnectionSheet, &mut Window, &mut Context<HermesConnectionSheet>),
) {
    vcx.update(|_, cx| {
        let window = sheet::current_window(cx).expect("the sheet's window");
        let _ = window.update(cx, |_, window, cx| {
            editor.update(cx, |s, cx| f(s, window, cx))
        });
    });
    vcx.run_until_parked();
}

#[gpui_kit::test]
fn a_hermes_form_says_the_connection_changed_and_keeps_what_was_typed(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx);
    let words = vcx.update(|_, cx| cx.l10n().direct_connection_save_conflict());
    on_sheet(&editor, vcx, |s, window, cx| {
        s.token
            .update(cx, |i, cx| i.set_value("typed-token", window, cx));
    });
    daemon.once::<methods::HermesConnectionsTest>(conflict());
    daemon.once::<methods::HermesConnectionsProfiles>(conflict());
    daemon.once::<methods::HermesConnectionsSave>(conflict());
    for ask in [
        HermesConnectionSheet::test,
        HermesConnectionSheet::load_profiles,
        HermesConnectionSheet::save,
    ] {
        on_sheet(&editor, vcx, |s, window, cx| {
            s.error = None;
            ask(s, window, cx);
        });
        editor.read_with(vcx, |s, cx| {
            assert_eq!(s.error.as_deref(), Some(words.as_str()));
            assert_eq!(s.token.read(cx).value(), "typed-token");
            assert!(s.can_save(cx));
        });
    }
    let sent = &daemon.calls::<methods::HermesConnectionsSave>()[0];
    assert_eq!(sent["filledWith"]["name"], "Lab agent");
    assert_eq!(sent["filledWith"]["accessHeaderNames"], json!(["X-Team"]));
}

/// Signing out takes the saved token and headers along: the form shows it,
/// and its next Save is not refused for it, nor brings a header back.
#[gpui_kit::test]
fn a_hermes_form_follows_its_own_sign_out(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx);
    daemon.on::<methods::HermesSignOut>(|_| Ok(json!({})));
    daemon.returns::<methods::HermesConnectionsList>(gateway(json!([]), false));
    on_sheet(&editor, vcx, |s, window, cx| s.sign_out(window, cx));
    editor.read_with(vcx, |s, cx| {
        assert!(s.headers.is_empty());
        assert!(!s.unsaved(cx), "nothing was edited");
    });
    daemon.once::<methods::HermesConnectionsSave>(conflict());
    on_sheet(&editor, vcx, |s, window, cx| s.save(window, cx));
    let sent = &daemon.calls::<methods::HermesConnectionsSave>()[0];
    let filled = &sent["filledWith"];
    assert_ne!(filled["accessHeaderNames"], json!(["X-Team"]));
    assert_ne!(filled["hasLegacyToken"], true);
    assert_eq!(sent.get("accessHeaders"), None);
}

#[gpui_kit::test]
fn a_direct_form_says_the_connection_changed(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.once::<methods::DirectTest>(conflict());
    daemon.once::<methods::DirectSave>(conflict());
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let summary: DirectConnectionSummary = serde_json::from_value(json!({
        "id": "c1", "name": "Lab models", "kind": "openai",
        "baseUrl": "https://models.example.com/v1", "hasApiKey": true,
        "enabled": false, "customHeaderNames": ["X-Team"],
    }))
    .unwrap();
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::editing(stores, summary, window, cx));
    let words = vcx.update(|_, cx| cx.l10n().direct_connection_save_conflict());
    for ask in [DirectView::test, DirectView::save] {
        view.update_in(vcx, |v, window, cx| {
            v.error = None;
            v.tailscale_routing = "never".into();
            ask(v, window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error.as_deref(), Some(words.as_str()));
            assert_eq!(v.tailscale_routing, "never");
        });
    }
    let tested = &daemon.calls::<methods::DirectTest>()[0];
    let sent = &daemon.calls::<methods::DirectSave>()[0];
    assert_eq!(tested["filledWith"], sent["filledWith"]);
    assert_eq!(sent["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent["filledWith"]["customHeaderNames"], json!(["X-Team"]));
}

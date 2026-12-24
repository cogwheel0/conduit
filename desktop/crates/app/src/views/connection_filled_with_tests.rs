//! A connection's form sends what it was filled with, so the daemon can tell
//! what was changed here from what another window changed meanwhile.

use conduit_daemon::RpcError;
use conduit_protocol::{
    DirectConnectionSummary, ErrorCode, HermesConnections, HermesProfiles, methods,
};
use gpui_kit::{Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::direct::form::DirectView;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::sheet;

fn agent(changes: Value) -> HermesConnections {
    let mut agent = json!({"id": "a", "name": "Lab agent",
        "baseUrl": "https://agent.example.com", "mode": "responses",
        "hasApiKey": true, "active": true});
    for (key, value) in changes.as_object().unwrap() {
        agent[key] = value.clone();
    }
    serde_json::from_value(json!({
        "enabled": true, "activeId": "a", "savedId": "a", "connections": [agent],
    }))
    .unwrap()
}

/// The sheet stays open after a Save (a sign-in's, or with words typed
/// meanwhile): it then shows what the other window set, and the next Save
/// is told from that.
#[gpui_kit::test]
fn a_hermes_form_shows_what_a_save_kept_of_another_window(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = sheet::bench::bench(cx);
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(agent(json!({})), cx));
    let s = stores.clone();
    vcx.update(|window, cx| hermes_connection::open(&s, Some("a".into()), window, cx));
    vcx.run_until_parked();
    let editor = vcx
        .update(|_, cx| sheet::current::<HermesConnectionSheet>(cx))
        .expect("the editor opens");
    let mut save = |typed: &'static str| {
        let held = daemon.hold::<methods::HermesConnectionsSave>();
        vcx.update(|_, cx| {
            let window = sheet::current_window(cx).expect("the sheet's window");
            let _ = window.update(cx, |_, window, cx| {
                editor.update(cx, |s, cx| {
                    s.save(window, cx);
                    // Keeps the sheet open: still to save.
                    s.api_key.update(cx, |i, cx| i.set_value(typed, window, cx));
                })
            });
        });
        vcx.run_until_parked();
        drop(held);
        vcx.run_until_parked();
    };
    daemon.returns::<methods::HermesConnectionsSave>(agent(json!({
        "name": "Theirs", "tailscaleRouting": "always",
        "allowSelfSignedCertificates": true, "accessHeaderNames": ["X-Theirs"],
    })));
    save("typed-key");
    save("another-key");
    let sent = daemon.calls::<methods::HermesConnectionsSave>();
    assert_eq!(sent[0]["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent[0]["tailscaleRouting"], "auto");
    assert_eq!(sent[1]["filledWith"]["tailscaleRouting"], "always");
    assert_eq!(sent[1]["tailscaleRouting"], "always");
    assert_eq!(sent[1]["allowSelfSignedCertificates"], true);
    assert_eq!(sent[1].get("name"), None, "their name is not renamed back");
    assert_eq!(sent[1].get("accessHeaders"), None, "their header stays");
}

/// Opens the editor on `now`, and the fields a Save keeps open.
fn opened(
    cx: &mut TestAppContext,
    now: Value,
) -> (
    FakeDaemon,
    Entity<HermesConnectionSheet>,
    &mut VisualTestContext,
) {
    let (daemon, stores, vcx) = sheet::bench::bench(cx);
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(agent(now), cx));
    let s = stores.clone();
    vcx.update(|window, cx| hermes_connection::open(&s, Some("a".into()), window, cx));
    vcx.run_until_parked();
    let editor = vcx
        .update(|_, cx| sheet::current::<HermesConnectionSheet>(cx))
        .expect("the editor opens");
    (daemon, editor, vcx)
}

/// Saves with `typed` as the key meanwhile, which keeps the sheet open.
fn save(
    daemon: &FakeDaemon,
    editor: &Entity<HermesConnectionSheet>,
    vcx: &mut VisualTestContext,
    typed: &'static str,
) {
    let held = daemon.hold::<methods::HermesConnectionsSave>();
    vcx.update(|_, cx| {
        let window = sheet::current_window(cx).expect("the sheet's window");
        let _ = window.update(cx, |_, window, cx| {
            editor.update(cx, |s, cx| {
                s.save(window, cx);
                s.api_key.update(cx, |i, cx| i.set_value(typed, window, cx));
            })
        });
    });
    vcx.run_until_parked();
    drop(held);
    vcx.run_until_parked();
}

/// Header names are the same in any case: one respelled elsewhere is still
/// the row's, and the next Save does not take it away.
#[gpui_kit::test]
fn a_header_respelled_in_another_window_stays(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, json!({"accessHeaderNames": ["X-Team"]}));
    daemon.returns::<methods::HermesConnectionsSave>(agent(json!({
        "accessHeaderNames": ["x-team"],
    })));
    save(&daemon, &editor, vcx, "typed-key");
    save(&daemon, &editor, vcx, "another-key");
    let sent = daemon.calls::<methods::HermesConnectionsSave>();
    assert_eq!(
        sent[1]["filledWith"]["accessHeaderNames"],
        json!(["x-team"])
    );
    assert_eq!(sent[1].get("accessHeaders"), None, "the header stays");
}

/// Profiles asked for before a Save fill in nothing over what it took over
/// from another window (`theirs`).
fn profiles_asked_before(cx: &mut TestAppContext, theirs: Value) {
    let (daemon, editor, vcx) = opened(cx, json!({"mode": "desktop"}));
    daemon.returns::<methods::HermesConnectionsProfiles>(profiles("old"));
    let asked = daemon.hold::<methods::HermesConnectionsProfiles>();
    vcx.update(|window, cx| editor.update(cx, |s, cx| s.load_profiles(window, cx)));
    vcx.run_until_parked();
    daemon.returns::<methods::HermesConnectionsSave>(agent(theirs));
    save(&daemon, &editor, vcx, "typed-key");
    drop(asked);
    vcx.run_until_parked();
    editor.read_with(vcx, |s, _| assert_eq!(s.profile, "theirs"));
}

#[gpui_kit::test]
fn profiles_asked_before_a_save_leave_a_profile_it_took_over(cx: &mut TestAppContext) {
    profiles_asked_before(cx, json!({"mode": "desktop", "desktopProfile": "theirs"}));
}

#[gpui_kit::test]
fn profiles_asked_of_an_address_a_save_replaced_are_dropped(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, json!({"mode": "desktop"}));
    daemon.returns::<methods::HermesConnectionsProfiles>(profiles("old"));
    let asked = daemon.hold::<methods::HermesConnectionsProfiles>();
    vcx.update(|window, cx| editor.update(cx, |s, cx| s.load_profiles(window, cx)));
    vcx.run_until_parked();
    daemon.returns::<methods::HermesConnectionsSave>(agent(json!({
        "mode": "desktop", "tailscaleRouting": "always",
    })));
    save(&daemon, &editor, vcx, "typed-key");
    drop(asked);
    vcx.run_until_parked();
    editor.read_with(vcx, |s, _| {
        assert_eq!(s.profile, "default");
        assert!(s.profiles.names.is_empty(), "asked by the old route");
    });
}

fn profiles(selected: &str) -> HermesProfiles {
    serde_json::from_value(json!({
        "profiles": ["default", selected], "selected": selected,
    }))
    .unwrap()
}

#[gpui_kit::test]
fn a_direct_form_sends_what_it_was_filled_with(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let conflict = || RpcError::new(ErrorCode::Conflict);
    daemon.once::<methods::DirectTest>(Err(conflict()));
    daemon.once::<methods::DirectSave>(Err(conflict()));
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
    for save in [false, true] {
        view.update_in(vcx, |v, window, cx| {
            v.tailscale_routing = "never".into();
            if save {
                v.save(window, cx)
            } else {
                v.test(window, cx)
            }
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.error.as_deref(), Some(words.as_str()))
        });
    }
    let sent = &daemon.calls::<methods::DirectSave>()[0];
    assert_eq!(sent["tailscaleRouting"], "never");
    assert_eq!(sent["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent["filledWith"]["customHeaderNames"], json!(["X-Team"]));
}

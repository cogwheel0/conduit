//! A connection's form sends what it was filled with, so the daemon can tell
//! what was changed here from what another window changed meanwhile.

use conduit_daemon::RpcError;
use conduit_protocol::{
    DirectConnectionSummary, ErrorCode, HermesConnections, HermesProfiles, methods,
};
use gpui_kit::{Context, Entity, TestAppContext, VisualTestContext, Window};
use serde_json::{Value, json};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::direct::form::DirectView;
use crate::views::forms;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::sheet::{self, SheetBody as _};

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

/// Opens the editor on `now`.
fn opened_with_stores(
    cx: &mut TestAppContext,
    now: Value,
) -> (
    FakeDaemon,
    Stores,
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
    (daemon, stores, editor, vcx)
}

/// [`opened_with_stores`], without them.
fn opened(
    cx: &mut TestAppContext,
    now: Value,
) -> (
    FakeDaemon,
    Entity<HermesConnectionSheet>,
    &mut VisualTestContext,
) {
    let (daemon, _, editor, vcx) = opened_with_stores(cx, now);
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

/// A Gateway signed in to in the browser: the one form a Save leaves open.
fn gateway(changes: Value) -> Value {
    let mut gateway = json!({"mode": "desktop", "desktopAuthKind": "nativePkce"});
    for (key, value) in changes.as_object().unwrap() {
        gateway[key] = value.clone();
    }
    gateway
}

/// The form a sign-in leaves open is filled anew with what its Save
/// answered: what another window set shows, and the next Save is told from
/// that.
#[gpui_kit::test]
fn a_sign_in_fills_the_form_with_what_its_save_answered(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, gateway(json!({"accessHeaderNames": ["X-Team"]})));
    daemon.returns::<methods::HermesConnectionsSave>(agent(gateway(json!({
        "name": "Theirs", "tailscaleRouting": "always",
        "allowSelfSignedCertificates": true, "accessHeaderNames": ["x-team", "X-Theirs"],
        "hasApiKey": false, "hasLegacyToken": true,
    }))));
    daemon.on::<methods::HermesSignIn>(|_| Ok(json!({})));
    on_sheet(&editor, vcx, |s, window, cx| {
        s.name.update(cx, |i, cx| i.set_value("", window, cx));
        s.headers[0]
            .value
            .update(cx, |i, cx| i.set_value("typed-value", window, cx));
        s.sign_in(window, cx);
    });
    editor.read_with(vcx, |s, cx| {
        assert_eq!(s.name.read(cx).value(), "Theirs");
        let rows: Vec<_> = s
            .headers
            .iter()
            .map(|r| (r.name.read(cx).value(), r.value.read(cx).value()))
            .collect();
        assert_eq!(rows.len(), 2);
        assert_eq!((rows[0].0.as_ref(), rows[0].1.as_ref()), ("x-team", ""));
        assert_eq!((rows[1].0.as_ref(), rows[1].1.as_ref()), ("X-Theirs", ""));
        let l = cx.l10n();
        let hints = [&s.api_key, &s.token].map(|i| forms::hint(i, cx));
        assert_eq!(hints[0], Some(l.hermes_api_key_placeholder().into()));
        assert_eq!(
            hints[1],
            Some(l.hermes_configured_replace_placeholder().into())
        );
        assert!(!s.unsaved(cx), "nothing is typed any more");
    });
    on_sheet(&editor, vcx, |s, window, cx| s.sign_in(window, cx));
    let sent = daemon.calls::<methods::HermesConnectionsSave>();
    assert_eq!(sent[0]["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent[0]["tailscaleRouting"], "auto");
    assert_eq!(sent[1]["filledWith"]["tailscaleRouting"], "always");
    assert_eq!(sent[1]["tailscaleRouting"], "always");
    assert_eq!(sent[1]["allowSelfSignedCertificates"], true);
    assert_eq!(sent[1].get("name"), None, "their name is not renamed back");
    assert_eq!(sent[1].get("accessHeaders"), None, "their headers stay");
}

/// Profiles asked for before a Save fill in nothing over what it answered.
#[gpui_kit::test]
fn profiles_asked_before_a_save_are_dropped(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, gateway(json!({})));
    daemon.returns::<methods::HermesConnectionsProfiles>(profiles("old"));
    let asked = daemon.hold::<methods::HermesConnectionsProfiles>();
    on_sheet(&editor, vcx, |s, window, cx| s.load_profiles(window, cx));
    daemon.returns::<methods::HermesConnectionsSave>(agent(gateway(json!({
        "desktopProfile": "theirs", "allowSelfSignedCertificates": true,
    }))));
    // Kept out: once it has ended, the profiles are read anew.
    let _signing_in = daemon.hold::<methods::HermesSignIn>();
    on_sheet(&editor, vcx, |s, window, cx| s.sign_in(window, cx));
    assert_eq!(daemon.calls::<methods::HermesSignIn>().len(), 1);
    drop(asked);
    vcx.run_until_parked();
    editor.read_with(vcx, |s, _| {
        assert_eq!(s.profile, "theirs");
        assert!(s.profiles.names.is_empty(), "asked with the old settings");
    });
}

/// Every text field shown takes typing, or none does.
fn takes_typing(editor: &Entity<HermesConnectionSheet>, vcx: &mut VisualTestContext) -> bool {
    editor.read_with(vcx, |s, cx| {
        let row = &s.headers[0];
        let mut shown = vec![&s.name, &s.url, &row.name, &row.value];
        if !s.desktop {
            shown.extend([&s.api_key, &s.memory_key]);
        }
        let open: Vec<_> = shown.iter().map(|i| i.read(cx).is_editable()).collect();
        assert!(open.iter().all(|o| *o == open[0]), "{open:?}");
        open[0]
    })
}

/// The fields wait for a Save, and show it; refused, they hold every word
/// typed, the secrets too.
#[gpui_kit::test]
fn the_fields_wait_for_a_save_and_keep_every_word_when_it_fails(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, json!({"accessHeaderNames": ["X-Team"]}));
    assert!(takes_typing(&editor, vcx));
    daemon.once::<methods::HermesConnectionsSave>(Err(RpcError::new(ErrorCode::Conflict)));
    let held = daemon.hold::<methods::HermesConnectionsSave>();
    on_sheet(&editor, vcx, |s, window, cx| {
        for (input, typed) in [
            (&s.name, "Greenhouse"),
            (&s.api_key, "typed-key"),
            (&s.memory_key, "typed-memory"),
            (&s.headers[0].value, "typed-value"),
        ] {
            input.update(cx, |i, cx| i.set_value(typed, window, cx));
        }
        s.save(window, cx);
    });
    assert!(!takes_typing(&editor, vcx), "typed into a Save that is out");
    drop(held);
    vcx.run_until_parked();
    assert!(takes_typing(&editor, vcx), "still locked");
    editor.read_with(vcx, |s, cx| {
        assert_eq!(s.name.read(cx).value(), "Greenhouse");
        assert_eq!(s.api_key.read(cx).value(), "typed-key");
        assert_eq!(s.memory_key.read(cx).value(), "typed-memory");
        assert_eq!(s.headers[0].value.read(cx).value(), "typed-value");
        assert!(s.error.is_some());
        assert!(s.can_save(cx) && s.unsaved(cx));
    });
}

/// A Save answered with the connection at another server: the form takes
/// nothing over, the sign-in does not go on, and only closing is left.
#[gpui_kit::test]
fn a_save_answered_by_another_server_ends_the_form(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, gateway(json!({"accessHeaderNames": ["X-Team"]})));
    daemon.returns::<methods::HermesConnectionsSave>(agent(gateway(json!({
        "baseUrl": "https://elsewhere.example.net",
    }))));
    on_sheet(&editor, vcx, |s, window, cx| s.sign_in(window, cx));
    assert!(daemon.calls::<methods::HermesSignIn>().is_empty());
    only_closes(&editor, vcx);
    editor.read_with(vcx, |s, cx| {
        assert_eq!(s.url.read(cx).value(), "https://agent.example.com");
    });
}

/// The daemon refuses what was typed for a server the connection has left.
#[gpui_kit::test]
fn a_form_refused_as_moved_only_closes(cx: &mut TestAppContext) {
    for save in [false, true] {
        let (daemon, editor, vcx) = opened(cx, json!({"accessHeaderNames": ["X-Team"]}));
        daemon.once::<methods::HermesConnectionsTest>(moved());
        daemon.once::<methods::HermesConnectionsSave>(moved());
        on_sheet(&editor, vcx, |s, window, cx| {
            s.api_key
                .update(cx, |i, cx| i.set_value("typed-key", window, cx));
            if save {
                s.save(window, cx)
            } else {
                s.test(window, cx)
            }
        });
        only_closes(&editor, vcx);
        on_sheet(&editor, vcx, |_, _, cx| sheet::dismiss(cx));
    }
}

fn moved<T>() -> Result<T, RpcError> {
    let mut e = RpcError::new(ErrorCode::Conflict);
    e.args.insert("reason".into(), "moved".into());
    Err(e)
}

/// A profile read says it too.
#[gpui_kit::test]
fn a_profile_read_refused_as_moved_only_closes(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, gateway(json!({"accessHeaderNames": ["X-Team"]})));
    daemon.once::<methods::HermesConnectionsProfiles>(moved());
    on_sheet(&editor, vcx, |s, window, cx| s.load_profiles(window, cx));
    only_closes(&editor, vcx);
}

/// A Test that answers once only closing is left says and asks nothing.
#[gpui_kit::test]
fn a_test_answered_after_the_form_ended_changes_nothing(cx: &mut TestAppContext) {
    let consent: RpcError = serde_json::from_value(
        json!({"code": "rpc.invalidParams", "args": {"reason": "plainHttpConsent"}}),
    )
    .unwrap();
    let reached = serde_json::from_value(json!({"ok": true, "suggestedName": "Late"})).unwrap();
    for answer in [
        Ok(reached),
        Err(consent),
        Err(RpcError::new(ErrorCode::SessionExpired)),
    ] {
        let (daemon, editor, vcx) = opened(cx, gateway(json!({"accessHeaderNames": ["X-Team"]})));
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        daemon.once::<methods::HermesConnectionsTest>(answer);
        let held = daemon.hold::<methods::HermesConnectionsTest>();
        on_sheet(&editor, vcx, |s, window, cx| {
            s.name.update(cx, |i, cx| i.set_value("", window, cx));
            s.test(window, cx);
        });
        daemon.once::<methods::HermesConnectionsProfiles>(moved());
        on_sheet(&editor, vcx, |s, window, cx| s.load_profiles(window, cx));
        only_closes(&editor, vcx);
        drop(held);
        vcx.run_until_parked();
        only_closes(&editor, vcx);
        editor.read_with(vcx, |s, cx| {
            assert_eq!(s.note, None);
            assert_eq!(s.name.read(cx).value(), "");
        });
        assert_eq!(daemon.calls::<methods::HermesConnectionsTest>().len(), 1);
        on_sheet(&editor, vcx, |_, _, cx| sheet::dismiss(cx));
    }
}

/// A profile read out when a Save starts picks no other profile, and is
/// asked again once the Save was refused.
#[gpui_kit::test]
fn a_save_drops_a_profile_read_that_is_out(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, gateway(json!({})));
    daemon.once::<methods::HermesConnectionsProfiles>(Ok(profiles("old")));
    let asked = daemon.hold::<methods::HermesConnectionsProfiles>();
    on_sheet(&editor, vcx, |s, window, cx| s.load_profiles(window, cx));
    let asked_before = daemon.calls::<methods::HermesConnectionsProfiles>().len();
    daemon.once::<methods::HermesConnectionsSave>(Err(RpcError::new(ErrorCode::Conflict)));
    let saving = daemon.hold::<methods::HermesConnectionsSave>();
    on_sheet(&editor, vcx, |s, window, cx| s.save(window, cx));
    drop(asked);
    vcx.run_until_parked();
    editor.read_with(vcx, |s, _| assert_eq!(s.profile, "default"));
    daemon.returns::<methods::HermesConnectionsProfiles>(profiles("default"));
    drop(saving);
    vcx.run_until_parked();
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(1));
    vcx.run_until_parked();
    let asks = daemon.calls::<methods::HermesConnectionsProfiles>().len();
    assert_eq!(asks, asked_before + 1);
    editor.read_with(vcx, |s, _| assert!(!s.profiles.names.is_empty()));
}

/// Quit waits for a Save whose editor was closed.
#[gpui_kit::test]
fn quit_waits_for_the_save_of_a_closed_form(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx, json!({}));
    daemon.returns::<methods::HermesConnectionsSave>(agent(json!({})));
    let held = daemon.hold::<methods::HermesConnectionsSave>();
    on_sheet(&editor, vcx, |s, window, cx| s.save(window, cx));
    on_sheet(&editor, vcx, |s, window, cx| s.cancel(window, cx));
    let quits = std::rc::Rc::new(std::cell::Cell::new(0));
    let counted = quits.clone();
    vcx.update(|_, cx| {
        assert!(!sheet::is_open(cx));
        sheet::quit_with(
            cx,
            std::rc::Rc::new(move |_| counted.set(counted.get() + 1)),
        )
    });
    vcx.run_until_parked();
    assert_eq!(quits.get(), 0, "quit with the Save out");
    drop(held);
    vcx.run_until_parked();
    assert_eq!(quits.get(), 1);
}

fn only_closes(editor: &Entity<HermesConnectionSheet>, vcx: &mut VisualTestContext) {
    let words = vcx.update(|_, cx| cx.l10n().direct_connection_save_conflict());
    assert!(!takes_typing(editor, vcx));
    editor.read_with(vcx, |s, cx| {
        assert_eq!(s.error.as_deref(), Some(words.as_str()));
        assert!(!s.can_save(cx), "a press would send what was typed");
    });
}

/// A Save that hangs keeps nobody: the sheet closes unasked, and what became
/// of the Save is said when it answers.
#[gpui_kit::test]
fn the_form_closes_while_a_save_is_out(cx: &mut TestAppContext) {
    for fails in [false, true] {
        let (daemon, stores, editor, vcx) = opened_with_stores(cx, json!({}));
        let held = daemon.hold::<methods::HermesConnectionsSave>();
        if fails {
            daemon.once::<methods::HermesConnectionsSave>(Err(RpcError::new(ErrorCode::Conflict)));
        } else {
            daemon.returns::<methods::HermesConnectionsSave>(agent(json!({"name": "Mine"})));
        }
        on_sheet(&editor, vcx, |s, window, cx| {
            s.name.update(cx, |i, cx| i.set_value("Mine", window, cx));
            s.save(window, cx);
        });
        on_sheet(&editor, vcx, |s, window, cx| s.cancel(window, cx));
        assert!(!vcx.update(|_, cx| sheet::is_open(cx)));
        // Opened again before the answer: that is another sheet.
        let s = stores.clone();
        vcx.update(|window, cx| hermes_connection::open(&s, Some("a".into()), window, cx));
        vcx.run_until_parked();
        drop(held);
        vcx.run_until_parked();
        let (said, conflict) = vcx.update(|_, cx| {
            let l = cx.l10n().clone();
            let toasts = stores.toasts.read(cx).toasts.clone();
            let said: Vec<_> = toasts.into_iter().map(|t| t.message).collect();
            (said, [l.saved(), l.direct_connection_save_conflict()])
        });
        assert_eq!(said, [conflict[usize::from(fails)].clone()]);
        let listed = stores.hermes_admin.read_with(vcx, |a, _| {
            a.connections.as_ref().unwrap().connections[0].name.clone()
        });
        assert_eq!(listed, if fails { "Lab agent" } else { "Mine" });
        vcx.update(|_, cx| sheet::dismiss(cx));
    }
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
    let tested = &daemon.calls::<methods::DirectTest>()[0];
    let sent = &daemon.calls::<methods::DirectSave>()[0];
    assert_eq!(tested["filledWith"], sent["filledWith"]);
    assert_eq!(sent["tailscaleRouting"], "never");
    assert_eq!(sent["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent["filledWith"]["customHeaderNames"], json!(["X-Team"]));
}

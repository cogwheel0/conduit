//! A connection's form is sent with what it was filled with. Refused as
//! changed elsewhere, it says so and keeps what was typed. With another
//! server's address, it names the saved secrets that stay behind.

use std::cell::Cell;
use std::rc::Rc;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{
    DirectConnectionList, DirectConnectionSummary, ErrorCode, HermesConnections, McpServerList,
    methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::{App, AppContext as _, Context, Entity, TestAppContext, VisualTestContext, Window};
use serde_json::{Value, json};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::direct::editor::DirectEditorSheet;
use crate::views::direct::form::{Auth, DirectView};
use crate::views::direct::mcp::McpServerSheet;
use crate::views::direct::pane::DirectPane;
use crate::views::forms::PemFile;
use crate::views::hermes_connection::{self, HermesConnectionSheet};
use crate::views::sheet::{self, SheetBody as _};

fn conflict<T>() -> Result<T, RpcError> {
    let mut e = RpcError::new(ErrorCode::Conflict);
    e.args.insert("reason".into(), "changedElsewhere".into());
    Err(e)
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
    let listed = daemon.calls::<methods::HermesConnectionsList>().len();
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
    assert_eq!(
        daemon.calls::<methods::HermesConnectionsList>().len(),
        listed + 3,
        "reopened, the editor would be filled with the old connection"
    );
    let sent = &daemon.calls::<methods::HermesConnectionsSave>()[0];
    assert_eq!(sent["filledWith"]["name"], "Lab agent");
    assert_eq!(sent["filledWith"]["accessHeaderNames"], json!(["X-Team"]));
}

/// Refused for something else, reopening would not help.
#[gpui_kit::test]
fn a_hermes_form_does_not_blame_every_conflict_on_a_change(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx);
    let other = vcx.update(|_, cx| cx.l10n().direct_connection_save_failed());
    daemon.once::<methods::HermesConnectionsSave>(Err(RpcError::new(ErrorCode::Conflict)));
    on_sheet(&editor, vcx, |s, window, cx| s.save(window, cx));
    editor.read_with(vcx, |s, _| {
        assert_eq!(s.error.as_deref(), Some(other.as_str()))
    });
}

/// Signing out takes the saved token and headers along: the form shows it,
/// and its next Save is not refused for it, nor brings a header back.
#[gpui_kit::test]
fn a_hermes_form_follows_its_own_sign_out(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx);
    daemon.on::<methods::HermesSignOut>(|_| Ok(json!({})));
    daemon.returns::<methods::HermesConnectionsList>(gateway(json!([]), false));
    on_sheet(&editor, vcx, |s, window, cx| {
        s.headers[0]
            .name
            .update(cx, |i, cx| i.set_value("X-Renamed", window, cx));
        s.add_header(window, cx);
        s.headers[1]
            .name
            .update(cx, |i, cx| i.set_value("X-Added", window, cx));
        s.sign_out(window, cx);
    });
    on_sheet(&editor, vcx, |s, window, cx| {
        assert_eq!(s.headers.len(), 1, "only the row added here stays");
        assert_eq!(s.headers[0].name.read(cx).value(), "X-Added");
        s.remove_header(0, window, cx);
    });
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
    let (words, other) = vcx.update(|_, cx| {
        let l = cx.l10n();
        (
            l.direct_connection_save_conflict(),
            l.direct_connection_save_failed(),
        )
    });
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
    // Refused for something else: a switched account, say.
    daemon.once::<methods::DirectSave>(Err(RpcError::new(ErrorCode::Conflict)));
    view.update_in(vcx, |v, window, cx| v.save(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.error.as_deref(), Some(other.as_str()))
    });
    let tested = &daemon.calls::<methods::DirectTest>()[0];
    let sent = &daemon.calls::<methods::DirectSave>()[0];
    assert_eq!(tested["filledWith"], sent["filledWith"]);
    assert_eq!(sent["filledWith"]["tailscaleRouting"], "auto");
    assert_eq!(sent["filledWith"]["customHeaderNames"], json!(["X-Team"]));
}

/// The welcome screen's form stays open when Direct can't be chosen: each
/// Connect is for what the one before it saved, and not refused for it.
#[gpui_kit::test]
fn a_direct_form_is_for_what_it_saved_last(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::DirectSave>(|edit| {
        Ok(json!({"savedId": "made", "connections": [{
            "id": "old", "name": "Other", "kind": "openai",
            "baseUrl": "https://other.example.com/v1",
        }, {
            "id": "made", "name": edit["name"], "kind": "openai",
            "baseUrl": edit["baseUrl"], "hasApiKey": false,
        }]}))
    });
    daemon.on::<methods::DirectSetPreferred>(|_| Err(RpcError::new(ErrorCode::Timeout)));
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::new(stores, true, window, cx));
    for name in ["Kite", "Reef", "Tide"] {
        view.update_in(vcx, |v, window, cx| {
            // No key to ask for: a local server.
            v.auth = Auth::None;
            v.base_url.update(cx, |i, cx| {
                i.set_value("http://127.0.0.1:11434/v1", window, cx)
            });
            v.name.update(cx, |i, cx| i.set_value(name, window, cx));
            v.save(window, cx);
        });
        vcx.run_until_parked();
    }
    let sent = daemon.calls::<methods::DirectSave>();
    let filled: Vec<_> = sent.iter().map(|s| &s["filledWith"]["name"]).collect();
    assert_eq!(filled, [&Value::Null, &json!("Kite"), &json!("Reef")]);
    let ids: Vec<_> = sent.iter().map(|s| &s["id"]).collect();
    assert_eq!(ids, [&Value::Null, &json!("made"), &json!("made")]);
}

/// While a save or the step after it is out the form takes no typing: it is
/// filled with what was saved then, and a correction would be lost.
#[gpui_kit::test]
fn a_direct_form_takes_no_typing_while_it_saves(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::DirectSave>(|edit| {
        Ok(json!({"savedId": "made", "connections": [{
            "id": "made", "name": edit["name"], "kind": "openai",
            "baseUrl": edit["baseUrl"], "hasApiKey": true,
        }]}))
    });
    daemon.on::<methods::DirectSetPreferred>(|_| Err(RpcError::new(ErrorCode::Timeout)));
    let held = daemon.hold::<methods::DirectSetPreferred>();
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::new(stores, true, window, cx));
    let types = |vcx: &mut VisualTestContext| {
        let fields: [fn(&DirectView) -> _; 2] = [
            |v: &DirectView| v.name.clone(),
            |v: &DirectView| v.base_url.clone(),
        ];
        for field in fields {
            view.update_in(vcx, |v, window, cx| {
                field(v).update(cx, |i, cx| i.focus(window, cx))
            });
            vcx.run_until_parked();
            vcx.simulate_input("7");
        }
        view.read_with(vcx, |v, cx| {
            [&v.name, &v.base_url].map(|f| f.read(cx).value().to_string())
        })
    };
    view.update_in(vcx, |v, window, cx| {
        for (field, value) in [
            (&v.name, "Kite"),
            (&v.base_url, "https://models.example.com/v"),
            (&v.api_key, "typed-key"),
        ] {
            field.update(cx, |i, cx| i.set_value(value, window, cx));
        }
        v.save(window, cx);
    });
    vcx.run_until_parked();
    let saved = ["Kite", "https://models.example.com/v"];
    assert_eq!(types(vcx), saved);
    held.release();
    vcx.run_until_parked();
    assert_ne!(types(vcx), saved, "it takes typing again");
}

/// What was typed as a secret is saved by then: with the address changed
/// after it, the form has none to send to the other server.
#[gpui_kit::test]
fn a_direct_form_keeps_no_secret_it_saved(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::DirectSave>(|edit| {
        Ok(json!({"savedId": "made", "connections": [{
            "id": "made", "name": edit["name"], "kind": "openai",
            "baseUrl": edit["baseUrl"], "hasApiKey": true,
            "customHeaderNames": ["X-Team"], "certificateLabel": "client.pem",
            "privateKeyLabel": "client.key",
        }]}))
    });
    daemon.on::<methods::DirectSetPreferred>(|_| Err(RpcError::new(ErrorCode::Timeout)));
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::new(stores, true, window, cx));
    view.update_in(vcx, |v, window, cx| {
        let pem = |label: &str| PemFile {
            label: label.into(),
            pem: "synthetic".into(),
        };
        v.certificate = Some(pem("client.pem"));
        v.private_key = Some(pem("client.key"));
        v.add_header(window, cx);
        for (field, value) in [
            (&v.base_url, "https://models.example.com/v1"),
            (&v.api_key, "typed-key"),
            (&v.key_password, "typed-password"),
            (&v.headers[0].name, "X-Team"),
            (&v.headers[0].value, "typed-header"),
        ] {
            field.update(cx, |i, cx| i.set_value(value, window, cx));
        }
        v.save(window, cx);
    });
    vcx.run_until_parked();
    view.update_in(vcx, |v, window, cx| {
        v.base_url.update(cx, |i, cx| {
            i.set_value("https://other.example.com/v1", window, cx)
        });
        let l = cx.l10n();
        let left = [
            l.desktop_api_key(),
            "X-Team".to_string(),
            l.mutual_tls_certificate_ready(),
            l.desktop_private_key(),
        ];
        assert_eq!(v.not_sent(cx), left, "the form says so");
        v.save(window, cx);
    });
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::DirectSave>();
    let secrets = [
        "apiKey",
        "customHeaders",
        "certificatePem",
        "privateKeyPem",
        "privateKeyPassword",
    ];
    for secret in secrets {
        assert!(!sent[0][secret].is_null(), "{secret} was typed");
        assert!(sent[1][secret].is_null(), "{secret} went to another server");
    }
    assert_eq!(sent[1]["id"], "made");
    assert_eq!(sent[1]["baseUrl"], "https://other.example.com/v1");
}

/// Settings opens the two editors from its own list: after a refusal it reads
/// the list again, or reopening would be refused for the same reason.
#[gpui_kit::test]
fn settings_reads_its_list_again_after_a_refusal(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = sheet::bench::bench(cx);
    let connections = |name: &str| -> DirectConnectionList {
        serde_json::from_value(json!({"connections": [{
            "id": "c1", "name": name, "kind": "openai",
            "baseUrl": "https://models.example.com/v1", "hasApiKey": true,
        }]}))
        .unwrap()
    };
    let servers = |name: &str| -> McpServerList {
        serde_json::from_value(json!({"servers": [{
            "id": "m1", "name": name, "endpoint": "https://tools.example.com/mcp",
        }]}))
        .unwrap()
    };
    daemon.returns::<methods::DirectReload>(connections("0"));
    daemon.returns::<methods::McpList>(servers("0"));
    let pane = vcx.update(|window, cx| cx.new(|cx| DirectPane::new(stores, window, cx)));
    vcx.run_until_parked();
    for (i, which) in ["test", "save", "tool server"].into_iter().enumerate() {
        let theirs = (i + 1).to_string();
        daemon.returns::<methods::DirectList>(connections(&theirs));
        daemon.returns::<methods::McpList>(servers(&theirs));
        daemon.once::<methods::DirectTest>(conflict());
        daemon.once::<methods::DirectSave>(conflict());
        daemon.once::<methods::McpSave>(conflict());
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                if which == "tool server" {
                    let shown = p.mcp.as_ref().unwrap().servers[0].clone();
                    p.open_mcp(Some(shown), window, cx);
                } else {
                    let shown = p.list.as_ref().unwrap().connections[0].clone();
                    p.open_editor(Some(shown), false, window, cx);
                }
            })
        });
        vcx.run_until_parked();
        vcx.update(|_, cx| {
            let window = sheet::current_window(cx).expect("the sheet's window");
            let direct = sheet::current::<DirectEditorSheet>(cx);
            let mcp = sheet::current::<McpServerSheet>(cx);
            let _ = window.update(cx, |_, window, cx| match (direct, mcp) {
                (Some(d), _) => {
                    let form = d.read(cx).form.clone();
                    form.update(cx, |f, cx| {
                        if which == "test" {
                            f.test(window, cx)
                        } else {
                            f.save(window, cx)
                        }
                    });
                }
                (_, Some(m)) => m.update(cx, |m, cx| m.save(window, cx)),
                _ => panic!("no editor for {which}"),
            });
        });
        vcx.run_until_parked();
        if which == "tool server" {
            vcx.update(|_, cx| {
                let sheet = sheet::current::<McpServerSheet>(cx).expect("it stays open");
                let words = cx.l10n().direct_connection_save_conflict();
                assert_eq!(sheet.read(cx).error, Some(words));
            });
        }
        pane.read_with(vcx, |p, _| {
            assert_eq!(
                p.list.as_ref().unwrap().connections[0].name,
                theirs,
                "{which}"
            );
            assert_eq!(p.mcp.as_ref().unwrap().servers[0].name, theirs, "{which}");
        });
        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();
    }
}

/// Another server gets no saved header and no saved token: the form names the
/// ones not typed again, and none at the saved address.
#[gpui_kit::test]
fn a_hermes_form_names_what_another_server_does_not_get(cx: &mut TestAppContext) {
    let (_daemon, editor, vcx) = opened(cx);
    let token = vcx.update(|_, cx| cx.l10n().hermes_legacy_session_token());
    let team = "X-Team".to_string();
    let address = |url: &'static str, vcx: &mut VisualTestContext| {
        on_sheet(&editor, vcx, |s, window, cx| {
            s.url.update(cx, |i, cx| i.set_value(url, window, cx))
        });
        editor.read_with(vcx, |s, cx| s.not_sent(cx))
    };
    assert!(address("https://agent.example.com/other", vcx).is_empty());
    let both = vec![team.clone(), token];
    assert_eq!(address("https://new.example.com", vcx), both);
    // Another sign-in does not use the token, and it is removed all the same.
    on_sheet(&editor, vcx, |s, _, _| {
        s.auth = hermes_connection::Auth::Dashboard
    });
    assert_eq!(address("https://new.example.com", vcx), both);
    on_sheet(&editor, vcx, |s, window, cx| {
        s.auth = hermes_connection::Auth::Token;
        assert!(s.can_save(cx), "saving stays possible");
        s.token
            .update(cx, |i, cx| i.set_value("typed-token", window, cx));
    });
    assert_eq!(address("https://new.example.com", vcx), [team]);
    // A token typed for a sign-in that does not use it is not sent.
    on_sheet(&editor, vcx, |s, _, _| {
        s.auth = hermes_connection::Auth::Dashboard
    });
    assert_eq!(address("https://new.example.com", vcx), both);
    on_sheet(&editor, vcx, |s, _, _| {
        s.auth = hermes_connection::Auth::Token
    });
    on_sheet(&editor, vcx, |s, window, cx| {
        s.headers[0]
            .value
            .update(cx, |i, cx| i.set_value("typed", window, cx));
    });
    assert!(address("https://new.example.com", vcx).is_empty());
    // Hermes takes a value of only spaces as it is.
    on_sheet(&editor, vcx, |s, window, cx| {
        s.headers[0]
            .value
            .update(cx, |i, cx| i.set_value("  ", window, cx));
    });
    assert!(address("https://new.example.com", vcx).is_empty());
    // Typed again in another row, under the name the first one had.
    on_sheet(&editor, vcx, |s, window, cx| {
        let first = &s.headers[0];
        first
            .name
            .update(cx, |i, cx| i.set_value("X-Crew", window, cx));
        first.value.update(cx, |i, cx| i.set_value("", window, cx));
        s.add_header(window, cx);
        let again = &s.headers[1];
        again
            .name
            .update(cx, |i, cx| i.set_value("X-Team", window, cx));
        again
            .value
            .update(cx, |i, cx| i.set_value("typed", window, cx));
    });
    assert!(address("https://new.example.com", vcx).is_empty());
    // A saved API key is removed too, also while a Gateway does not use it.
    let key = vcx.update(|_, cx| cx.l10n().hermes_api_key_title());
    on_sheet(&editor, vcx, |s, _, _| {
        s.existing.as_mut().unwrap().has_api_key = true
    });
    assert_eq!(address("https://new.example.com", vcx), [key]);
    on_sheet(&editor, vcx, |s, window, cx| {
        s.token.update(cx, |i, cx| i.set_value("", window, cx));
    });
    assert!(address("https://agent.example.com", vcx).is_empty());
}

/// Types `text` into `input`: setting a value alone tells no one.
fn type_over(input: &Entity<InputState>, text: &'static str, window: &mut Window, cx: &mut App) {
    input.update(cx, |i, cx| {
        i.set_value(text, window, cx);
        cx.emit(InputEvent::Change);
    });
}

/// An address half typed gets no header or token by itself: the profiles are
/// read there only when asked for.
#[gpui_kit::test]
fn a_hermes_form_reads_no_profiles_of_another_server_unasked(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = opened(cx);
    let rest = |url: &'static str, vcx: &mut VisualTestContext| {
        on_sheet(&editor, vcx, |s, window, cx| {
            type_over(&s.url, url, window, cx);
            type_over(&s.headers[0].value, "typed", window, cx);
        });
        vcx.executor().advance_clock(Duration::from_secs(2));
        vcx.run_until_parked();
        daemon.calls::<methods::HermesConnectionsProfiles>().len()
    };
    let opening = daemon.calls::<methods::HermesConnectionsProfiles>().len();
    assert_eq!(rest("https://new.example.co", vcx), opening);
    assert_eq!(rest("https://agent.example.com", vcx), opening + 1);
    on_sheet(&editor, vcx, |s, window, cx| {
        type_over(&s.url, "https://new.example.com", window, cx)
    });
    // Nor does a change of mode ask there.
    on_sheet(&editor, vcx, |s, window, cx| {
        s.choose_mode(false, window, cx);
        s.choose_mode(true, window, cx);
    });
    let unasked = daemon.calls::<methods::HermesConnectionsProfiles>().len();
    assert_eq!(unasked, opening + 1);
    on_sheet(&editor, vcx, |s, window, cx| s.load_profiles(window, cx));
    let asked = daemon.calls::<methods::HermesConnectionsProfiles>();
    assert_eq!(asked.len(), opening + 2);
    assert_eq!(asked[opening + 1]["baseUrl"], "https://new.example.com");
}

#[gpui_kit::test]
fn a_direct_form_names_what_another_server_does_not_get(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let summary: DirectConnectionSummary = serde_json::from_value(json!({
        "id": "c1", "name": "Lab models", "kind": "openai",
        "baseUrl": "https://models.example.com/v1", "hasApiKey": true,
        "customHeaderNames": ["X-Team", "X-Gate"], "certificateLabel": "lab.pem",
        "privateKeyLabel": "lab.key",
    }))
    .unwrap();
    let (view, vcx) =
        cx.add_window_view(move |window, cx| DirectView::editing(stores, summary, window, cx));
    let key = vcx.update(|_, cx| cx.l10n().desktop_api_key());
    let certificate = vcx.update(|_, cx| cx.l10n().mutual_tls_certificate_ready());
    let private_key = vcx.update(|_, cx| cx.l10n().desktop_private_key());
    let (certificate, private_key) = (certificate.as_str(), private_key.as_str());
    view.update_in(vcx, |v, window, cx| {
        fn go(v: &DirectView, url: &'static str, window: &mut Window, cx: &mut App) {
            v.base_url.update(cx, |i, cx| i.set_value(url, window, cx));
        }
        go(v, "https://models.example.com/v2", window, cx);
        assert!(v.not_sent(cx).is_empty());
        go(v, "https://new.example.com/v1", window, cx);
        assert_eq!(
            v.not_sent(cx),
            [key.as_str(), "X-Team", "X-Gate", certificate, private_key]
        );
        // A new key takes no saved header along: they are still named.
        v.api_key
            .update(cx, |i, cx| i.set_value("typed-key", window, cx));
        v.add_header(window, cx);
        let row = &v.headers[0];
        row.name
            .update(cx, |i, cx| i.set_value("x-team", window, cx));
        row.value
            .update(cx, |i, cx| i.set_value("typed", window, cx));
        assert_eq!(v.not_sent(cx), ["X-Gate", certificate, private_key]);
        v.clear_headers = true;
        assert_eq!(v.not_sent(cx), [certificate, private_key]);
        // A file picked for the new server goes there; one cleared is meant
        // to go.
        v.certificate = Some(PemFile {
            label: "new.pem".into(),
            pem: "synthetic".into(),
        });
        assert_eq!(v.not_sent(cx), [private_key]);
        assert_eq!(v.edit(cx).unwrap().certificate_label.unwrap(), "new.pem");
        v.clear_private_key = true;
        assert!(v.not_sent(cx).is_empty());
        v.clear_headers = false;
        go(v, "https://models.example.com/v1", window, cx);
        assert!(v.not_sent(cx).is_empty());
    });
    // A header typed redraws the form, which names what is left.
    let drawn = Rc::new(Cell::new(0));
    let counted = drawn.clone();
    vcx.update(|_, cx| cx.observe(&view, move |_, _| counted.set(counted.get() + 1)))
        .detach();
    vcx.run_until_parked();
    let before = drawn.get();
    view.update_in(vcx, |v, window, cx| {
        let value = v.headers[0].value.clone();
        type_over(&value, "", window, cx);
    });
    vcx.run_until_parked();
    assert!(drawn.get() > before, "typing a header redraws the form");
}

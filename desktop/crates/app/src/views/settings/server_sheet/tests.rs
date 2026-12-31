use super::*;
use std::cell::Cell;

use gpui_kit::VisualTestContext;
use serde_json::json;

use crate::views::sheet::bench::bench;

/// Seed lab's two addresses, the first in use.
fn seed_lab() -> ServerAddresses {
    serde_json::from_value(json!({
        "serverId": "srv",
        "name": "Seed lab",
        "addresses": [
            {"id": "e1", "url": "http://127.0.0.1:20531", "inUse": true},
            {"id": "e2", "url": "http://127.0.0.1:20532"},
        ],
        "removable": true,
    }))
    .unwrap()
}

fn on_sheet<V: SheetBody>(
    vcx: &mut VisualTestContext,
    f: impl FnOnce(&mut V, &mut Window, &mut Context<V>),
) {
    vcx.update(|_, cx| {
        let body = sheet::current::<V>(cx).expect("the sheet is down");
        let window = sheet::current_window(cx).expect("the sheet's window");
        let _ = window.update(cx, |_, window, cx| {
            body.update(cx, |s, cx| f(s, window, cx))
        });
    });
}

fn open_seed_lab(stores: &Stores, vcx: &mut VisualTestContext) {
    let s = stores.clone();
    vcx.update(|window, cx| open(&s, "srv", window, cx));
    vcx.run_until_parked();
    assert!(
        vcx.update(|_, cx| sheet::current::<ServerSheet>(cx))
            .is_some()
    );
}

fn rename(vcx: &mut VisualTestContext, name: &str) {
    let name = name.to_string();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| {
        s.name.update(cx, |i, cx| i.set_value(name, w, cx))
    });
}

fn quit_counted(vcx: &mut VisualTestContext) -> Rc<Cell<u32>> {
    let quits = Rc::new(Cell::new(0));
    let counted = quits.clone();
    vcx.update(|_, cx| sheet::quit_with(cx, Rc::new(move |_| counted.set(counted.get() + 1))));
    for _ in 0..2 {
        vcx.run_until_parked();
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(5));
    }
    vcx.run_until_parked();
    quits
}

fn beeps(vcx: &mut VisualTestContext) -> u32 {
    vcx.update(|_, cx| cx.global::<crate::shell::sheet::Beeps>().0)
}

fn sheet_up(vcx: &mut VisualTestContext) -> bool {
    vcx.update(|_, cx| sheet::current::<ServerSheet>(cx))
        .is_some()
}

/// A new name typed and not saved: Quit asks first, and so does Add
/// Account on This Server. "Keep editing" (the bench's answer) keeps
/// the sheet and its name, and adds nothing; Discard adds the account.
#[gpui_kit::test]
fn quit_and_add_account_ask_before_dropping_a_typed_name(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    open_seed_lab(&stores, vcx);
    rename(vcx, "Seed lab annex");
    let quits = quit_counted(vcx);
    assert_eq!(quits.get(), 0, "Quit dropped the typed name");
    assert!(sheet_up(vcx));
    assert_eq!(beeps(vcx), 0);

    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.add_account(w, cx));
    vcx.run_until_parked();
    assert!(sheet_up(vcx), "Add Account dropped the typed name");
    assert!(daemon.calls::<methods::AccountsAdd>().is_empty());
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.add_account(w, cx));
    vcx.run_until_parked();
    assert!(!sheet_up(vcx));
    assert_eq!(daemon.calls::<methods::AccountsAdd>().len(), 1);
}

/// Add Account on This Server while a reply is being written: the
/// sheet is gone by the time the daemon says so, and the question comes
/// up on the window it hung on.
#[gpui_kit::test]
fn add_account_asks_about_a_running_reply_once_the_sheet_is_gone(
    cx: &mut gpui_kit::TestAppContext,
) {
    use crate::stores::accounts::tests::{account, list};
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    daemon.returns::<methods::AccountsAdd>(conduit_protocol::AccountChangeResult {
        outcome: conduit_protocol::AccountChangeOutcome::BlockedByActiveReply,
        accounts: list(vec![account("a", "Avery", true, true)]),
        leaving: None,
    });
    open_seed_lab(&stores, vcx);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.add_account(w, cx));
    vcx.run_until_parked();
    assert!(!sheet_up(vcx));
    let asked = vcx.update(|_, cx| {
        cx.try_global::<crate::shell::sheet::AutoAnswered>()
            .map(|a| a.0.clone())
            .unwrap_or_default()
    });
    assert_eq!(
        asked,
        [crate::l10n::L10n::new("en").desktop_reply_in_progress()],
        "the running reply was never asked about"
    );
}

/// Quit while Done's rename is out queues nothing: a beep, no quit,
/// and the sheet stays until the rename lands.
#[gpui_kit::test]
fn quit_during_a_rename_beeps_and_stays(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    open_seed_lab(&stores, vcx);
    rename(vcx, "Seed lab annex");
    let held = daemon.hold::<methods::ServersUpdate>();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.done(w, cx));
    vcx.run_until_parked();
    let quits = quit_counted(vcx);
    assert_eq!(beeps(vcx), 1, "Quit during the rename did not beep");
    assert_eq!(quits.get(), 0);
    assert!(sheet_up(vcx));
    drop(held);
    vcx.run_until_parked();
}

/// The name takes no typing until it is read, nor while Done saves it:
/// what Done saves is what the field shows, and the read never writes
/// over what was typed.
#[gpui_kit::test]
fn the_name_takes_no_typing_until_read_or_while_saved(cx: &mut gpui_kit::TestAppContext) {
    let app = cx.clone();
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    // The first read (the name's) is held; a refresh of the addresses,
    // asked as another window changes the server, lands first.
    let reading = daemon.hold_one::<methods::ServersAddressesList>(0);
    let s = stores.clone();
    vcx.update(|window, cx| open(&s, "srv", window, cx));
    vcx.run_until_parked();
    on_sheet::<ServerSheet>(vcx, |s, _, cx| s.refresh(cx));
    vcx.run_until_parked();
    let type_into_name = |text: &str, vcx: &mut VisualTestContext| {
        on_sheet::<ServerSheet>(vcx, |s, w, cx| s.name.update(cx, |i, cx| i.focus(w, cx)));
        vcx.update(|_, cx| {
            if let Some(handle) = sheet::current_window(cx) {
                let _ = handle.update(cx, |_, window, cx| window.draw(cx).clear(cx));
            }
        });
        vcx.run_until_parked();
        let window = vcx
            .update(|_, cx| sheet::current_window(cx))
            .expect("the sheet's window");
        let mut sheet_cx = VisualTestContext::from_window(window, &app);
        sheet_cx.simulate_input(text);
        vcx.run_until_parked();
    };
    let name = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            let body = sheet::current::<ServerSheet>(cx).expect("the sheet is down");
            forms::text(&body.read(cx).name, cx)
        })
    };
    type_into_name("Kiln", vcx);
    assert_eq!(name(vcx), "", "typing went in before the name was read");
    drop(reading);
    vcx.run_until_parked();
    assert_eq!(name(vcx), "Seed lab");
    rename(vcx, "Seed lab annex");
    let held = daemon.hold::<methods::ServersUpdate>();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.done(w, cx));
    vcx.run_until_parked();
    type_into_name(" East", vcx);
    assert_eq!(
        name(vcx),
        "Seed lab annex",
        "typing went in while Done saved"
    );
    drop(held);
    vcx.run_until_parked();
}

/// A removal the user confirmed is on its way: Quit beeps and waits
/// for nothing.
#[gpui_kit::test]
fn quit_during_a_removal_beeps_and_stays(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    open_seed_lab(&stores, vcx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    let held = daemon.hold::<methods::ServersAddressesRemove>();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.remove("e2", w, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ServersAddressesRemove>().len(), 1);
    let quits = quit_counted(vcx);
    assert_eq!(beeps(vcx), 1, "Quit during the removal did not beep");
    assert_eq!(quits.get(), 0);
    assert!(sheet_up(vcx));
    drop(held);
    vcx.run_until_parked();
}

/// An address's Save is on its way in the editor: Quit beeps.
#[gpui_kit::test]
fn quit_during_an_address_save_beeps_and_stays(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    open_seed_lab(&stores, vcx);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.edit(None, w, cx));
    vcx.run_until_parked();
    let held = daemon.hold::<methods::ServersAddressesCheck>();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| {
        let editor = s.editor.clone().expect("the editor is open");
        editor.update(cx, |e, cx| {
            e.url
                .update(cx, |i, cx| i.set_value("http://127.0.0.1:20533", w, cx));
            e.save(w, cx);
        });
    });
    vcx.run_until_parked();
    let quits = quit_counted(vcx);
    assert_eq!(beeps(vcx), 1, "Quit during the address save did not beep");
    assert_eq!(quits.get(), 0);
    assert!(sheet_up(vcx));
    drop(held);
    vcx.run_until_parked();
}

/// While an address's Save is out the editor takes no typing: Save
/// saves the form as it found it, and closes, so nothing typed after
/// may be closed over.
#[gpui_kit::test]
fn an_address_save_out_takes_no_typing(cx: &mut gpui_kit::TestAppContext) {
    let app = cx.clone();
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    open_seed_lab(&stores, vcx);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.edit(None, w, cx));
    vcx.run_until_parked();
    let editor = Rc::new(std::cell::RefCell::new(None));
    let kept = editor.clone();
    // The name field has the caret, as when the user is typing in it.
    on_sheet::<ServerSheet>(vcx, |s, w, cx| {
        let e = s.editor.clone().expect("the editor is open");
        e.update(cx, |e, cx| {
            e.url
                .update(cx, |i, cx| i.set_value("http://127.0.0.1:20533", w, cx));
            e.label.update(cx, |i, cx| {
                i.set_value("Office", w, cx);
                i.focus(w, cx);
            });
        });
        *kept.borrow_mut() = Some(e);
    });
    let editor = editor.borrow().clone().expect("the editor");
    let draw = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            if let Some(handle) = sheet::current_window(cx) {
                let _ = handle.update(cx, |_, window, cx| window.draw(cx).clear(cx));
            }
        });
        vcx.run_until_parked();
    };
    draw(vcx);
    let held = daemon.hold::<methods::ServersAddressesCheck>();
    on_sheet::<ServerSheet>(vcx, |_, w, cx| editor.update(cx, |e, cx| e.save(w, cx)));
    vcx.run_until_parked();
    draw(vcx);
    let window = vcx
        .update(|_, cx| sheet::current_window(cx))
        .expect("the sheet's window");
    let mut sheet_cx = VisualTestContext::from_window(window, &app);
    sheet_cx.simulate_input(" East");
    vcx.run_until_parked();
    let label = vcx.update(|_, cx| forms::text(&editor.read(cx).label, cx));
    drop(held);
    vcx.run_until_parked();
    assert_eq!(label, "Office", "typing went in while Save was out");
}

#[gpui_kit::test]
fn an_address_keeps_and_sends_its_tailscale_routing(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    // Another window's setting won the check, behind a proxy; its window
    // asks for the Tailscale rule first, and gets no further here.
    daemon.returns::<methods::ServersAddressesCheck>(
        serde_json::from_value(json!({"outcome": "behindProxy", "checkId": "c1",
            "url": "http://127.0.0.1:20532", "tailscaleRouting": "auto"}))
        .unwrap(),
    );
    let _held = daemon.hold::<methods::TailscaleWebviewProxy>();
    vcx.update(|_, cx| {
        cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
        crate::install_state_for_test(stores.clone(), cx);
    });
    let mut addresses = seed_lab();
    addresses.addresses[1].tailscale_routing = "always".into();
    daemon.returns::<methods::ServersAddressesList>(addresses);
    open_seed_lab(&stores, vcx);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.edit(Some("e2"), w, cx));
    vcx.run_until_parked();
    on_sheet::<ServerSheet>(vcx, |s, w, cx| {
        let editor = s.editor.clone().expect("the editor is open");
        editor.update(cx, |e, cx| {
            assert!(!e.is_dirty(cx), "opening changed nothing");
            assert_eq!(e.form(cx).tailscale_routing, "always");
            e.adv.tailscale_routing = "never".into();
            assert!(e.is_dirty(cx), "a routing change is a change");
            assert_eq!(e.form(cx).tailscale_routing, "never");
            e.save(w, cx);
        });
    });
    vcx.run_until_parked();
    // With the form as it opened, to tell what was changed here.
    let sent = &daemon.calls::<methods::ServersAddressesCheck>()[0];
    assert_eq!(sent["form"]["tailscaleRouting"], "never");
    assert_eq!(sent["filledWith"]["tailscaleRouting"], "always");
    // Only the Mac has a sign-in window, and so a rule for one.
    #[cfg(target_os = "macos")]
    {
        let rule = &daemon.calls::<methods::TailscaleWebviewProxy>()[0];
        assert_eq!(rule["routing"], "auto", "not the one the check used");
    }
}

/// Where a sign-in proxy's page has no window, Save says what gets through, and
/// opens the fields for it.
#[gpui_kit::test]
fn an_address_behind_a_proxy_without_its_window_asks_for_a_header(
    cx: &mut gpui_kit::TestAppContext,
) {
    use crate::shell::sso::proxy_sign_in::SignInOs;
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesCheck>(
        serde_json::from_value(json!({"outcome": "behindProxy", "checkId": "c1",
            "url": "http://127.0.0.1:20532"}))
        .unwrap(),
    );
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    vcx.update(|_, cx| cx.set_global(SignInOs(crate::keymap::KeyOs::Windows)));
    open_seed_lab(&stores, vcx);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.edit(Some("e2"), w, cx));
    vcx.run_until_parked();
    let mut editor = None;
    on_sheet::<ServerSheet>(vcx, |s, w, cx| {
        let open = s.editor.clone().expect("the editor is open");
        open.update(cx, |e, cx| e.save(w, cx));
        editor = Some(open);
    });
    vcx.run_until_parked();
    let editor = editor.unwrap();
    let words = vcx.update(|_, cx| cx.l10n().desktop_proxy_needs_header());
    editor.read_with(vcx, |e, _| {
        assert_eq!(e.error, Some(words));
        assert!(e.advanced_open && !e.busy);
    });
    assert!(daemon.calls::<methods::ServersAddressesSave>().is_empty());
}

fn ids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

#[test]
fn a_dragged_address_lands_where_it_was_dropped() {
    let all = ids(&["a", "b", "c"]);
    assert_eq!(moved(&all, 0, 2), ids(&["b", "c", "a"]));
    assert_eq!(moved(&all, 2, 0), ids(&["c", "a", "b"]));
    assert_eq!(moved(&all, 1, 1), all);
    assert_eq!(moved(&all, 5, 0), all, "a row no longer there");
}

#[test]
fn an_address_is_called_by_its_name_else_its_host() {
    let mut a = ServerAddressDto {
        id: "e".into(),
        url: "http://lab.example.net:8080".into(),
        label: Some("  ".into()),
        in_use: false,
        allow_self_signed_certificates: false,
        tailscale_routing: "auto".into(),
        custom_header_names: vec![],
        has_mutual_tls_credentials: false,
        mtls_certificate_label: None,
        mtls_private_key_label: None,
        has_private_key_password: false,
    };
    assert_eq!(address_title(&a), "lab.example.net");
    a.label = Some("Home network".into());
    assert_eq!(address_title(&a), "Home network");
}

/// An `http` address that is sent on to `https`: Save asks before the check
/// takes the redirect for a sign-in proxy, and the sheet offers what is saved,
/// asked for again while nothing is known of it, as the connection comes back.
#[gpui_kit::test]
fn an_http_address_is_offered_its_https_one(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let mut addresses = seed_lab();
    addresses.addresses[1].url = "http://chat.example".into();
    daemon.returns::<methods::ServersAddressesList>(addresses);
    // One not reached, one whose question fails.
    daemon.on::<methods::ServersHttpsOffer>(|asked| match asked["endpointId"].as_str() {
        Some("e1") => Ok(json!({})),
        _ => Err(conduit_daemon::protocol::error("rpc.internal", "no answer")),
    });
    daemon.on::<methods::ServersAddressesCheck>(|_| {
        Ok(json!({"outcome": "unusable", "problem": "unreachable"}))
    });
    open_seed_lab(&stores, vcx);
    let asked = daemon.calls::<methods::ServersHttpsOffer>();
    assert_eq!(asked.len(), 2);
    assert_eq!(asked[1]["serverId"], "srv");
    assert_eq!(asked[1]["endpointId"], "e2");

    daemon.on::<methods::ServersHttpsOffer>(|asked| {
        let there = asked["url"] == "http://chat.example" || asked["url"] == "chat.example:80";
        Ok(json!({"address": there.then_some("https://chat.example")}))
    });
    for _ in 0..2 {
        stores.connection.update(vcx, |c, cx| {
            c.set_online(false, cx);
            c.set_online(true, cx);
        });
        vcx.run_until_parked();
    }
    let of = |id: &str| {
        let asked = daemon.calls::<methods::ServersHttpsOffer>();
        asked.iter().filter(|a| a["endpointId"] == id).count()
    };
    assert_eq!(
        (of("e1"), of("e2")),
        (3, 2),
        "what is known isn't asked again"
    );

    // The connection comes back while it is asked: once more after a no.
    let out = daemon.hold::<methods::ServersHttpsOffer>();
    for _ in 0..2 {
        stores.connection.update(vcx, |c, cx| {
            c.set_online(false, cx);
            c.set_online(true, cx);
        });
        vcx.run_until_parked();
    }
    assert_eq!(of("e1"), 4, "asked while it is still out");
    out.release();
    vcx.run_until_parked();
    assert_eq!((of("e1"), of("e2")), (5, 2), "asked once more, and no more");
    let checked = || -> Vec<String> {
        let calls = daemon.calls::<methods::ServersAddressesCheck>();
        let url = |c: &serde_json::Value| c["form"]["url"].as_str().unwrap().to_string();
        calls.iter().map(url).collect()
    };

    // From the sheet: nothing more to ask.
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.use_https("e1", w, cx));
    vcx.run_until_parked();
    assert!(checked().is_empty(), "nothing is offered for that one");
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.use_https("e2", w, cx));
    vcx.run_until_parked();
    assert_eq!(checked(), ["https://chat.example"]);

    // Typed in the editor.
    for (typed, yes, url) in [
        ("http://chat.example", false, "http://chat.example"),
        ("http://chat.example", true, "https://chat.example"),
        ("chat.example:80", true, "https://chat.example"),
    ] {
        let before = checked().len();
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(yes))));
        on_sheet::<ServerSheet>(vcx, |s, w, cx| {
            s.edit(None, w, cx);
            let editor = s.editor.clone().unwrap();
            editor.update(cx, |e, cx| {
                e.url.update(cx, |i, cx| i.set_value(typed, w, cx));
                e.save(w, cx);
            });
        });
        vcx.run_until_parked();
        assert_eq!(checked()[before..], [url], "{typed}, {yes}");
    }
}

/// The connection comes back while the first question is still out, which then
/// fails: it is asked once more, and what that gives is offered.
#[gpui_kit::test]
fn https_is_asked_once_more_when_the_connection_came_back_meanwhile(
    cx: &mut gpui_kit::TestAppContext,
) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    daemon.once::<methods::ServersHttpsOffer>(Err(conduit_daemon::protocol::error(
        "rpc.internal",
        "no answer",
    )));
    daemon.on::<methods::ServersHttpsOffer>(|_| Ok(json!({"address": "https://chat.example"})));
    daemon.on::<methods::ServersAddressesCheck>(|_| {
        Ok(json!({"outcome": "unusable", "problem": "unreachable"}))
    });
    let out = daemon.hold::<methods::ServersHttpsOffer>();
    open_seed_lab(&stores, vcx);
    stores.connection.update(vcx, |c, cx| {
        c.set_online(false, cx);
        c.set_online(true, cx);
    });
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ServersHttpsOffer>().len(), 2);
    out.release();
    vcx.run_until_parked();
    let asked: Vec<_> = daemon.calls::<methods::ServersHttpsOffer>();
    let asked: Vec<_> = asked.iter().map(|a| a["endpointId"].as_str()).collect();
    assert_eq!(asked, [Some("e1"), Some("e2"), Some("e1")]);
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.use_https("e1", w, cx));
    vcx.run_until_parked();
    let checked = daemon.calls::<methods::ServersAddressesCheck>();
    assert_eq!(checked[0]["form"]["url"], "https://chat.example");
}

/// A reply runs through the address, and another one by the time of the yes:
/// the removal asks for each, and the address is gone after.
#[gpui_kit::test]
fn a_removal_asks_again_for_a_reply_that_began_meanwhile(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ServersAddressesList>(seed_lab());
    let asks: ServerAddressEditResult = serde_json::from_value(json!({
        "outcome": "needsConfirmation",
        "confirmation": "replyInProgress",
        "addresses": seed_lab(),
    }))
    .unwrap();
    for _ in 0..2 {
        daemon.once::<methods::ServersAddressesRemove>(Ok(asks.clone()));
    }
    let mut left = seed_lab();
    left.addresses.remove(0);
    daemon.returns::<methods::ServersAddressesRemove>(
        serde_json::from_value(json!({"outcome": "done", "addresses": left})).unwrap(),
    );
    open_seed_lab(&stores, vcx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    on_sheet::<ServerSheet>(vcx, |s, w, cx| s.remove("e1", w, cx));
    vcx.run_until_parked();
    let agreed: Vec<bool> = daemon
        .calls::<methods::ServersAddressesRemove>()
        .iter()
        .map(|call| call["stopReplies"] == true)
        .collect();
    assert_eq!(agreed, [false, true, true]);
    on_sheet::<ServerSheet>(vcx, |s, _, _| {
        let ids: Vec<_> = s.addresses.iter().flat_map(|a| &a.addresses).collect();
        assert_eq!(ids.len(), 1);
        assert_eq!(ids[0].id, "e2");
    });
}

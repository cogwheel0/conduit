use conduit_protocol::{AuthSnapshot, methods};
use gpui_kit::TestAppContext;
use serde_json::{Value, json};

use super::is_http;
use crate::shell::sheet::AutoAnswer;
use crate::stores::Stores;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::server_form::ServerForm;
use crate::views::sign_in::{Method, SignInView};

const HTTP: &str = "http://chat.example";
const HTTPS: &str = "https://chat.example";

fn stores(daemon: &FakeDaemon, cx: &mut TestAppContext) -> (Stores, impl Drop + use<>) {
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    (stores, temp)
}

#[test]
fn only_an_http_address_has_one_to_offer() {
    for (url, http) in [
        (HTTP, true),
        (" HTTP://chat.example", true),
        (HTTPS, false),
        ("chat.example", false),
        ("", false),
    ] {
        assert_eq!(is_http(url), http, "{url}");
    }
}

/// Connect asks first: Use https moves what is saved there and adds the
/// account at it, Keep http adds it as typed, and a move that failed or was
/// left adds nothing.
#[gpui_kit::test]
fn a_server_typed_with_http_is_offered_its_https_address(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ServersHttpsOffer>(|_| Ok(json!({"address": HTTPS})));
    let (stores, _temp) = stores(&daemon, cx);
    let (form, vcx) = cx.add_window_view(move |window, cx| ServerForm::new(stores, window, cx));
    let done = json!({"outcome": "done"});
    let failed = json!({"outcome": "notSaved", "problem": "unreachable"});
    let elsewhere = json!({
        "outcome": "notSaved",
        "problem": "savedOnAnotherServer",
        "savedAs": "Home Lab",
    });
    let left = json!({"outcome": "notSaved"});
    for (yes, moved, added, error) in [
        (false, &done, Some(HTTP), false),
        (true, &failed, None, true),
        (true, &elsewhere, None, true),
        (true, &left, None, false),
        (true, &done, Some(HTTPS), false),
    ] {
        let (moves, adds) = (
            daemon.calls::<methods::ServersUseHttps>().len(),
            daemon.calls::<methods::AccountsAdd>().len(),
        );
        daemon.returns::<methods::ServersUseHttps>(serde_json::from_value(moved.clone()).unwrap());
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(yes))));
        form.update_in(vcx, |f, window, cx| {
            f.reset(true, window, cx);
            f.url.update(cx, |i, cx| i.set_value(HTTP, window, cx));
            f.submit(window, cx);
        });
        vcx.run_until_parked();
        let asked = &daemon.calls::<methods::ServersUseHttps>()[moves..];
        assert_eq!(asked.len(), usize::from(yes));
        if let Some(asked) = asked.first() {
            assert_eq!(asked["server"]["url"], HTTP);
            assert_eq!(asked["address"], HTTPS);
        }
        let sent = &daemon.calls::<methods::AccountsAdd>()[adds..];
        assert_eq!(
            sent.first().map(|s| &s["server"]["url"]),
            added.map(Value::from).as_ref()
        );
        form.read_with(vcx, |f, cx| {
            assert!(!f.busy);
            if added.is_none() {
                assert_eq!(f.error.is_some(), error);
                // The server it is saved on is named.
                let named = f.error.as_ref().is_some_and(|e| e.contains("Home Lab"));
                assert_eq!(named, moved == &elsewhere);
            } else {
                assert_eq!(Some(f.url.read(cx).value().as_ref()), added);
            }
        });
    }
}

/// A password's fields give way to the notice for the way of signing in it is
/// about, asked for again once a sign-in failed or the connection is back, and
/// are back at https.
#[gpui_kit::test]
fn a_password_is_only_asked_for_where_it_can_be_used(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ServersSignInHttps>(|_| Ok(json!({})));
    let (stores, _temp) = stores(&daemon, cx);
    let at = |url: &str| {
        let mut accounts = list(vec![account("a", "Avery", true, false)]);
        accounts.accounts[0].connection.url = url.into();
        accounts
    };
    stores.accounts.update(cx, |a, cx| a.adopt(at(HTTP), cx));
    let s = stores.clone();
    let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
    vcx.run_until_parked();
    let needed = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| v.https_needed(cx))
    };
    assert_eq!(needed(vcx), None);
    view.update(vcx, |_, cx| cx.notify());
    assert_eq!(needed(vcx), None);
    let asked = daemon.calls::<methods::ServersSignInHttps>();
    assert_eq!(asked.len(), 1, "asked with each frame");
    assert_eq!(asked[0]["accountId"], "a");

    daemon.on::<methods::ServersSignInHttps>(|asked| {
        let ldap = asked["ldap"] == true;
        Ok(json!({"address": (!ldap).then_some(HTTPS)}))
    });
    daemon.returns::<methods::AuthLoginWithPassword>(
        serde_json::from_value::<AuthSnapshot>(json!({
            "phase": "error", "isAuthenticated": false, "isLoading": false,
            "errorCode": "net.serverRedirect",
        }))
        .unwrap(),
    );
    let sign_in = |vcx: &mut gpui_kit::VisualTestContext| {
        view.update_in(vcx, |v, window, cx| {
            v.email.update(cx, |i, cx| i.set_value("avery", window, cx));
            v.password
                .update(cx, |i, cx| i.set_value("synthetic-word", window, cx));
            assert!(v.ready(cx));
            v.submit(window, cx);
        });
    };
    sign_in(vcx);
    assert_eq!(needed(vcx).as_deref(), Some(HTTPS));
    let asked = || daemon.calls::<methods::ServersSignInHttps>().len();
    let known = asked();
    stores.connection.update(vcx, |c, cx| {
        c.set_online(false, cx);
        c.set_online(true, cx);
    });
    assert_eq!(needed(vcx).as_deref(), Some(HTTPS));
    assert_eq!(asked(), known, "what is known isn't asked again");
    view.read_with(vcx, |v, cx| assert!(!v.ready(cx)));
    view.update(vcx, |v, cx| v.set_method(Method::Ldap, cx));
    assert_eq!(needed(vcx), None);
    view.update(vcx, |v, cx| v.set_method(Method::Password, cx));
    assert_eq!(needed(vcx).as_deref(), Some(HTTPS));

    // A reply arrives: asked about, and the answer sent along.
    daemon.on::<methods::ServersUseHttps>(|asked| {
        Ok(
            if asked["stopReplies"] == true && asked["confirmationId"] == "asked-1" {
                json!({"outcome": "done"})
            } else {
                json!({
                    "outcome": "needsConfirmation",
                    "confirmation": "replyInProgress",
                    "confirmationId": "asked-1",
                })
            },
        )
    });
    daemon.returns::<methods::AccountsList>(at(HTTPS));
    vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(false))));
    view.update_in(vcx, |v, window, cx| v.use_https(window, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ServersUseHttps>().len(), 1);
    view.read_with(vcx, |v, _| assert!(!v.busy && v.error.is_none()));
    vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
    stores.accounts.update(vcx, |a, cx| a.adopt(at(HTTP), cx));
    view.update_in(vcx, |v, window, cx| v.use_https(window, cx));
    assert_eq!(needed(vcx), None);
    let moves = daemon.calls::<methods::ServersUseHttps>();
    assert_eq!(moves.len(), 3);
    assert_eq!(moves[2]["accountId"], "a");
    assert_eq!(moves[2]["address"], HTTPS);
    view.read_with(vcx, |v, _| assert!(!v.busy && v.error.is_none()));
}

/// A server that couldn't be reached as the page opened is asked again once the
/// connection is back, by the way of signing in shown.
#[gpui_kit::test]
fn where_a_password_goes_is_asked_again_with_the_connection_back(cx: &mut TestAppContext) {
    for failed in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ServersSignInHttps>(move |_| match failed {
            true => Err(conduit_daemon::protocol::error("rpc.internal", "no answer")),
            false => Ok(json!({})),
        });
        let (stores, _temp) = stores(&daemon, cx);
        let mut accounts = list(vec![account("a", "Avery", true, false)]);
        accounts.accounts[0].connection.url = HTTP.into();
        stores.accounts.update(cx, |a, cx| a.adopt(accounts, cx));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| SignInView::new(s, window, cx));
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, cx| v.https_needed(cx)), None);

        daemon.on::<methods::ServersSignInHttps>(|_| Ok(json!({"address": HTTPS})));
        stores.connection.update(vcx, |c, cx| {
            c.set_online(false, cx);
            c.set_online(true, cx);
        });
        vcx.run_until_parked();
        let needed = view.read_with(vcx, |v, cx| v.https_needed(cx));
        assert_eq!(needed.as_deref(), Some(HTTPS), "failed: {failed}");
        assert_eq!(daemon.calls::<methods::ServersSignInHttps>().len(), 2);
    }
}

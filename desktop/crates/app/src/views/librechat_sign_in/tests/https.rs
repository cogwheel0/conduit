//! Going on at the `https` address a server's `http` one leads to.

use serde_json::json;

use super::*;
use crate::shell::sheet::AutoAnswer;

const HTTP: &str = "http://tide.example.org:3080";
const HTTPS: &str = "https://tide.example.org:3443";

fn probes(daemon: &FakeDaemon) -> Vec<String> {
    daemon
        .calls::<methods::LibrechatProbe>()
        .iter()
        .map(|asked| asked["url"].as_str().unwrap_or_default().to_string())
        .collect()
}

/// The address check asks, and only a yes goes there.
#[gpui_kit::test]
fn an_address_that_leads_to_https_is_offered_there(cx: &mut TestAppContext) {
    for yes in [false, true] {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(yes))));
        daemon.on::<methods::LibrechatProbe>(|asked| {
            Ok(if asked["url"] == HTTPS {
                json!({"outcome": "found",
                    "server": {"baseUrl": HTTPS, "title": "Tide", "passwordSignIn": true}})
            } else {
                json!({"outcome": "needsHttps", "httpsAddress": HTTPS})
            })
        });
        let view =
            vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores, window, cx)));
        view.update_in(vcx, |v, window, cx| v.start_at(HTTP, None, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert!(!v.busy);
            assert_eq!(v.step == Step::Methods, yes);
            assert_eq!(v.error.is_none(), yes);
            let shown = if yes { HTTPS } else { HTTP };
            assert_eq!(forms::text(&v.address, cx), shown);
        });
        let asked: &[&str] = if yes { &[HTTP, HTTPS] } else { &[HTTP] };
        assert_eq!(probes(&daemon), asked);
    }
}

/// A sign-in held back, at the password or at the code, offers the address in
/// place of the fields; what was typed is still there once it is taken.
#[gpui_kit::test]
fn a_password_held_back_goes_on_at_https(cx: &mut TestAppContext) {
    for step in [Step::Methods, Step::TwoFactor] {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.on::<methods::LibrechatProbe>(|asked| {
            Ok(json!({"outcome": "found",
                "server": {"baseUrl": asked["url"], "title": "Tide", "passwordSignIn": true}}))
        });
        let view =
            vcx.update(|window, cx| cx.new(|cx| LibreChatSignInView::new(stores, window, cx)));
        view.update_in(vcx, |v, window, cx| v.start_at(HTTP, None, window, cx));
        vcx.run_until_parked();
        let held: LibreChatSignInResult =
            serde_json::from_value(json!({"outcome": "needsHttps", "httpsAddress": HTTPS}))
                .unwrap();
        view.update_in(vcx, |v, window, cx| {
            v.email
                .update(cx, |i, cx| i.set_value("wren@example.com", window, cx));
            v.password
                .update(cx, |i, cx| i.set_value("sample-password", window, cx));
            v.step = step;
            v.finish(Ok(held), window, cx);
            assert_eq!(v.step, Step::Methods);
            assert_eq!(v.https.as_deref(), Some(HTTPS));
            assert!(v.error.is_none());
            assert!(!v.ready(cx));
            v.use_https(HTTPS.into(), window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.https, None);
            assert_eq!(v.server.as_ref().unwrap().base_url, HTTPS);
            assert!(v.ready(cx), "what was typed is gone");
        });
        assert_eq!(probes(&daemon), [HTTP, HTTPS]);
    }
}

/// Its address is drawn as any other host is: under a stand-in name in
/// screenshots, checked or signed in to.
#[gpui_kit::test]
fn the_https_address_is_masked_in_screenshots(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let address = "https://chat.harbour.test:3443";
    daemon.returns::<methods::LibrechatProbe>(conduit_protocol::LibreChatProbeResult {
        outcome: LibreChatProbeOutcome::NeedsHttps,
        server: None,
        https_address: Some(address.into()),
    });
    let view = vcx.update(|window, cx| {
        cx.set_global(privacy::Redact(true));
        cx.new(|cx| LibreChatSignInView::new(stores, window, cx))
    });
    view.update_in(vcx, |v, window, cx| {
        v.start_at("http://chat.harbour.test:3080", None, window, cx)
    });
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        let l10n = L10n::new("en");
        let checked = v.error.clone().expect("where to sign in");
        let held = needs_https(Some(address.into()), &l10n, cx);
        for said in [&checked, &held] {
            assert!(!said.contains("harbour"), "{said}");
            assert!(said.contains("example"), "{said}");
        }
    });

    vcx.update(|_, cx| cx.set_global(privacy::Redact(false)));
    view.read_with(vcx, |_, cx| {
        let l10n = L10n::new("en");
        let said = needs_https(Some(address.into()), &l10n, cx);
        assert!(said.contains(address), "{said}");
    });
}

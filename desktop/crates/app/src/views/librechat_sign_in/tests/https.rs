//! A server that is to be signed in to at its https address.

use super::*;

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
    let shown = |v: &LibreChatSignInView| v.error.clone().expect("where to sign in");
    let checked = view.read_with(vcx, |v, _| shown(v));
    let held: LibreChatSignInResult = serde_json::from_value(serde_json::json!({
        "outcome": "needsHttps",
        "serverMessage": format!("Sign in at {address}"),
        "httpsAddress": address,
    }))
    .unwrap();
    view.update_in(vcx, |v, window, cx| v.finish(Ok(held), window, cx));
    let signed_in = view.read_with(vcx, |v, _| shown(v));
    for said in [&checked, &signed_in] {
        assert!(!said.contains("harbour"), "{said}");
        assert!(said.contains("example"), "{said}");
    }

    vcx.update(|_, cx| cx.set_global(privacy::Redact(false)));
    view.read_with(vcx, |_, cx| {
        let l10n = L10n::new("en");
        let said = needs_https(Some(address.into()), &l10n, cx);
        assert!(said.contains(address), "{said}");
    });
}

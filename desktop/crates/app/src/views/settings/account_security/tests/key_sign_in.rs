//! The API key section's line for a sign-in too old.

use super::*;

/// #1916: Create API Key refused for a sign-in too old says so in the
/// key's section, with Sign In Again, here in Settings (which draws no
/// toasts); a later answer, or signing in again, takes it away. A Sign In
/// Again that fails is told beside it.
#[gpui_kit::test]
fn a_key_refused_for_an_old_sign_in_says_so_in_the_section(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    let too_old = || Err(conduit_daemon::protocol::error("auth.signInTooOld", "old"));
    daemon.once::<methods::ProfileApiKeyCreate>(too_old());
    daemon.once::<methods::ProfileApiKeyCreate>(Ok(ApiKeyCreated::default()));
    daemon.once::<methods::ProfileApiKeyCreate>(too_old());
    daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
    let (stores, view, vcx) = pane(&daemon, cx);
    let flagged = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.key_sign_in_first);
    let toasts = |vcx: &mut VisualTestContext| vcx.read(|cx| stores.toasts.read(cx).toasts.len());
    let failure = |vcx: &mut VisualTestContext| vcx.debug_bounds("key-sign-in-failed").is_some();
    let lost = || conduit_daemon::protocol::error("rpc.timeout", "lost");

    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(flagged(vcx), "told only where Settings can't show it");
    assert_eq!(toasts(vcx), 0);
    // Made the next time: the line goes.
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(!flagged(vcx));
    // Refused again, then Sign In Again: the line goes.
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    daemon.once::<methods::ProfileSignInAgain>(Err(lost()));
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    assert!(flagged(vcx) && failure(vcx), "the failure went unseen");
    let held = daemon.hold_one::<methods::ProfileSignInAgain>(0);
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    assert!(flagged(vcx) && !failure(vcx), "kept through the retry");
    held.release();
    vcx.run_until_parked();
    assert!(!flagged(vcx) && !failure(vcx));
}

fn shown(vcx: &mut VisualTestContext, what: &'static str) -> bool {
    vcx.debug_bounds(what).is_some()
}

/// The status is read back after the refusal. A read that fails leaves the
/// line with Sign In Again, and no key controls that may be out of date;
/// one that finds a key made elsewhere (in the browser, as the line says)
/// shows its controls instead. A key that was there all along is no reason
/// to drop the line: its replacement is what was refused.
#[gpui_kit::test]
fn the_read_after_an_old_sign_in_refusal_keeps_the_line_or_shows_the_key(cx: &mut TestAppContext) {
    let refused = || conduit_daemon::protocol::error("auth.signInTooOld", "old");
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.on::<methods::ProfileApiKeyCreate>(move |_| Err(refused()));
    let (_stores, view, vcx) = pane(&daemon, cx);
    assert!(shown(vcx, "api-key-row") && !shown(vcx, "api-key-held"));

    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "rpc.timeout",
        "lost",
    )));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(!shown(vcx, "api-key-row"), "stale key controls");
    assert!(shown(vcx, "key-sign-in-first"), "the line went");

    // Try Again: still no key, so the line stays beside the controls.
    view.update(vcx, |v, cx| v.retry(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-row") && shown(vcx, "key-sign-in-first"));

    // Made in the browser meanwhile.
    daemon.returns::<methods::ProfileSecurity>(security(true));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-held"), "the new key's controls");
    assert!(!shown(vcx, "key-sign-in-first"));

    // Create New Key, refused with the same key still there.
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-held") && shown(vcx, "key-sign-in-first"));
}

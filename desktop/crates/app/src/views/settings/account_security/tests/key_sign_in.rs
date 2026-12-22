//! What the API key's section says for itself: a sign-in too old, what an
//! action came to, and a status that could not be read.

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
    view.update(vcx, |v, cx| v.read_key_status(cx));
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

/// A key made in the browser, where the line sends for one, shows once
/// Settings is in front again. Sign In Again waits for that read.
#[gpui_kit::test]
fn back_from_the_browser_the_key_made_there_shows(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.on::<methods::ProfileApiKeyCreate>(|_| {
        Err(conduit_daemon::protocol::error("auth.signInTooOld", "old"))
    });
    daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let reads = || daemon.calls::<methods::ProfileSecurity>().len();
    let before = reads();
    let away_and_back = |vcx: &mut VisualTestContext| {
        vcx.deactivate_window();
        vcx.run_until_parked();
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
    };
    away_and_back(vcx);
    assert_eq!(reads(), before, "read with no line showing");

    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    let held = daemon.hold::<methods::ProfileSecurity>();
    away_and_back(vcx);
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-held") && !shown(vcx, "key-sign-in-first"));
    assert!(
        daemon.calls::<methods::ProfileSignInAgain>().is_empty(),
        "signed out although a key was found"
    );
}

/// Sign In Again never drops an authenticator replacement under way.
#[gpui_kit::test]
fn sign_in_again_waits_for_an_open_replacement(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.replacing));
    let asked = || daemon.calls::<methods::ProfileSignInAgain>().len();
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    assert_eq!(asked(), 0, "the new authenticator's step was dropped");
    view.update_in(vcx, |v, window, cx| {
        v.cancel_replace_clicked(window, cx);
        v.sign_in_again(cx);
    });
    vcx.run_until_parked();
    assert_eq!(asked(), 1);
}

/// What an action came to is told here, not as a toast (Settings draws
/// none), until the next one. A read that fails after it takes only the
/// key's controls: two-step verification stays, with the form open in it.
#[gpui_kit::test]
fn a_key_action_is_told_here_and_its_failed_read_takes_only_the_key(cx: &mut TestAppContext) {
    let failed = || conduit_daemon::protocol::error("net.serverError", "down");
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(true, required(true)));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated::default());
    let (stores, view, vcx) = pane(&daemon, cx);
    let note = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.key_note);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "4242");

    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(note(vcx), Some(KeyNote::Created));

    daemon.once::<methods::ProfileApiKeyCreate>(Err(failed()));
    daemon.once::<methods::ProfileSecurity>(Err(failed()));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(note(vcx), Some(KeyNote::Failed));
    assert!(shown(vcx, "api-key-unread") && !shown(vcx, "api-key-row"));
    assert!(
        two_step_shown(vcx),
        "two-step verification went with the key"
    );
    view.read_with(vcx, |v, cx| {
        assert!(v.manage_open);
        assert_eq!(forms::text(&v.code, cx), "4242");
    });

    view.update(vcx, |v, cx| v.read_key_status(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-held") && !shown(vcx, "api-key-unread"));
    assert_eq!(vcx.read(|cx| stores.toasts.read(cx).toasts.len()), 0);
}

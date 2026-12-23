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

/// Back while the read after the refusal is still out: that one can be older
/// than the key, so it is read again, and the older answer changes nothing.
#[gpui_kit::test]
fn back_from_the_browser_an_older_read_is_not_the_last_word(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.on::<methods::ProfileApiKeyCreate>(|_| {
        Err(conduit_daemon::protocol::error("auth.signInTooOld", "old"))
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let older = daemon.hold_one::<methods::ProfileSecurity>(0);
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    vcx.deactivate_window();
    vcx.run_until_parked();
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-held") && !shown(vcx, "key-sign-in-first"));
    daemon.returns::<methods::ProfileSecurity>(security(false));
    older.release();
    vcx.run_until_parked();
    assert!(
        shown(vcx, "api-key-held"),
        "the older read took the key away"
    );
    assert!(!view.read_with(vcx, |v, _| v.key_busy()));
}

/// A create whose answer was lost, on a server that then offers no keys: the
/// warning stays without the controls.
#[gpui_kit::test]
fn an_unknown_outcome_is_told_where_keys_are_no_longer_offered(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.once::<methods::ProfileApiKeyCreate>(Err(conduit_daemon::protocol::error(
        "rpc.timeout",
        "lost",
    )));
    let (_stores, view, vcx) = pane(&daemon, cx);
    let mut gone = security(false);
    gone.api_key_offered = false;
    daemon.returns::<methods::ProfileSecurity>(gone);
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-outcome") && !shown(vcx, "api-key-row"));
}

/// Two notes at once are each heard once, however often the pane redraws.
#[gpui_kit::test]
fn each_key_note_is_heard_once(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated {
        key: Some("demo-key-made".into()),
        shown_once: true,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
    view.update(vcx, |v, cx| v.create_key(cx));
    for _ in 0..3 {
        vcx.run_until_parked();
        vcx.update(|window, _| window.refresh());
    }
    vcx.run_until_parked();
    let (heard, made, once) = vcx.update(|_, cx| {
        let l = cx.l10n();
        (
            conduit_components::announce::AnnouncementLog::texts(cx),
            l.desktop_account_api_key_created(),
            l.desktop_account_api_key_shown_once(),
        )
    });
    for note in [made, once] {
        assert_eq!(heard.iter().filter(|t| **t == *note).count(), 1, "{note}");
    }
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

/// Show under way as the window goes away and comes back: its end leaves the
/// status check begun meanwhile running, and what waits for that locked.
#[gpui_kit::test]
fn the_end_of_show_does_not_free_what_a_status_check_holds(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.on::<methods::ProfileApiKeyCreate>(|_| {
        Err(conduit_daemon::protocol::error("auth.signInTooOld", "old"))
    });
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();

    let show = daemon.hold::<methods::ProfileApiKeyGet>();
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.deactivate_window();
    vcx.run_until_parked();
    let check = daemon.hold_one::<methods::ProfileSecurity>(0);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    show.release();
    vcx.run_until_parked();
    let creates = || daemon.calls::<methods::ProfileApiKeyCreate>().len();
    let again = || daemon.calls::<methods::ProfileSignInAgain>().len();
    view.update(vcx, |v, cx| {
        v.sign_in_again(cx);
        v.create_key(cx);
    });
    vcx.run_until_parked();
    assert_eq!((again(), creates()), (0, 1), "freed while the check runs");

    check.release();
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    assert_eq!(again(), 1);
}

/// Each copy of a key that is shown is heard, and a redraw is not.
#[gpui_kit::test]
fn each_copy_is_heard(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    for copies in 1..=3 {
        view.update(vcx, |v, cx| v.copy_key(cx));
        for _ in 0..2 {
            vcx.run_until_parked();
            vcx.update(|window, _| window.refresh());
        }
        vcx.run_until_parked();
        let heard = vcx.update(|_, cx| {
            let copied = cx.l10n().desktop_copied();
            conduit_components::announce::AnnouncementLog::texts(cx)
                .iter()
                .filter(|t| **t == *copied)
                .count()
        });
        assert_eq!(heard, copies);
    }
}

/// Once the check after an unknown outcome has answered, Show leaves the
/// section where it is while it reads the key.
#[gpui_kit::test]
fn show_after_an_unknown_outcome_keeps_the_section(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.once::<methods::ProfileApiKeyCreate>(Err(conduit_daemon::protocol::error(
        "rpc.timeout",
        "lost",
    )));
    let (_stores, view, vcx) = pane(&daemon, cx);
    let check = daemon.hold_one::<methods::ProfileSecurity>(0);
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(!shown(vcx, "api-key-row"), "the old state shown as current");
    check.release();
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-row"));

    let _show = daemon.hold::<methods::ProfileApiKeyGet>();
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    assert!(shown(vcx, "api-key-row"), "Show hid the section");
}

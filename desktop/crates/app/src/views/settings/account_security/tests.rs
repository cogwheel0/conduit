//! Tests of the account security pane (`super`).

use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::*;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::FakeDaemon;

fn security(has_api_key: bool) -> AccountSecurityDto {
    with_two_step(has_api_key, serde_json::json!({}))
}

/// `two_step` merged into the answer: `twoStep`, `twoStepUnread`.
fn with_two_step(has_api_key: bool, two_step: serde_json::Value) -> AccountSecurityDto {
    let mut answer = serde_json::json!({
        "apiKeyOffered": true, "hasApiKey": has_api_key
    });
    answer
        .as_object_mut()
        .unwrap()
        .extend(two_step.as_object().unwrap().clone());
    serde_json::from_value(answer).unwrap()
}

fn required(enabled: bool) -> serde_json::Value {
    serde_json::json!({"twoStep": {
        "enabled": enabled, "required": true, "recoveryCodesRemaining": 7
    }})
}

fn two_step_shown(vcx: &mut VisualTestContext) -> bool {
    vcx.debug_bounds("account-two-step").is_some()
}

/// As the web's Settings: the row while the server requires two-step
/// verification, set up or not, or when its status could not be read;
/// none when it is not required or the session cannot manage it.
#[gpui_kit::test]
fn two_step_shows_only_while_required_or_unread(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    let (_stores, view, vcx) = pane(&daemon, cx);
    for (answer, shown) in [
        (required(true), true),
        (required(false), true),
        (serde_json::json!({"twoStepUnread": true}), true),
        (
            serde_json::json!({"twoStep": {"enabled": true, "required": false}}),
            false,
        ),
        (serde_json::json!({}), false),
    ] {
        daemon.returns::<methods::ProfileSecurity>(with_two_step(true, answer.clone()));
        view.update(vcx, |v, cx| v.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(two_step_shown(vcx), shown, "{answer}");
    }
}

/// A status that could not be read is told on its own row, with its own
/// Try Again; the key section stays shown and usable meanwhile. Each
/// section takes only its own reads: a key made while the row's Try
/// Again is out stays made when that answer lands, a key's read-back
/// keeps the row as last read, and a Try Again that fails as a whole
/// hides nothing.
#[gpui_kit::test]
fn a_failed_two_step_read_retries_its_row_alone(cx: &mut TestAppContext) {
    let unread = || serde_json::json!({"twoStepUnread": true});
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, unread()));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated::default());
    let (_stores, view, vcx) = pane(&daemon, cx);
    let state = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        view.read_with(vcx, |v, _| {
            let s = v.security.clone().expect("a state shown");
            assert!(!v.load_failed, "the key section was hidden");
            (
                s.has_api_key,
                s.two_step_unread,
                s.two_step.is_some(),
                v.key_busy,
            )
        })
    };
    assert!(two_step_shown(vcx));
    assert_eq!(state(&view, vcx), (false, true, false, false));

    // Try Again held, its answer read before the key is made.
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    let held = daemon.hold_one::<methods::ProfileSecurity>(0);
    view.update(vcx, |v, cx| v.retry_two_step(cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.two_step_busy));
    assert!(
        !view.read_with(vcx, |v, _| v.key_busy),
        "the row's Try Again locked the key"
    );
    daemon.returns::<methods::ProfileSecurity>(with_two_step(true, unread()));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(state(&view, vcx), (true, true, false, false));
    held.release();
    vcx.run_until_parked();
    assert_eq!(
        state(&view, vcx),
        (true, false, true, false),
        "the late Try Again undid the key, or its status was not shown"
    );
    assert!(!view.read_with(vcx, |v, _| v.two_step_busy));
    assert!(two_step_shown(vcx));

    // A key's read-back keeps the status the row just read.
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(
        state(&view, vcx),
        (true, false, true, false),
        "the read-back wiped the row"
    );

    // A Try Again that fails as a whole leaves both sections as they are.
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "transport.disconnected",
        "dropped",
    )));
    view.update(vcx, |v, cx| v.retry_two_step(cx));
    vcx.run_until_parked();
    assert_eq!(state(&view, vcx), (true, false, true, false));
    assert!(!view.read_with(vcx, |v, _| v.two_step_busy));

    // A key read for Show Key keeps its buttons off until it lands, even
    // when the row's Try Again lands first.
    vcx.update(|window, _| window.activate_window());
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let retry = daemon.hold_one::<methods::ProfileSecurity>(0);
    let reading = daemon.hold::<methods::ProfileApiKeyGet>();
    view.update(vcx, |v, cx| {
        v.retry_two_step(cx);
        v.toggle_key(cx);
    });
    vcx.run_until_parked();
    retry.release();
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.key_busy),
        "the row freed a key read still out"
    );
    reading.release();
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| !v.key_busy && v.key.is_some()));

    // The pane's own read landing while the row's Try Again is out takes
    // what it read, but neither frees the row nor lets a second one go.
    daemon.returns::<methods::ProfileSecurity>(with_two_step(true, unread()));
    let retry = daemon.hold_one::<methods::ProfileSecurity>(0);
    view.update(vcx, |v, cx| v.retry_two_step(cx));
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.refresh(cx));
    vcx.run_until_parked();
    assert_eq!(state(&view, vcx), (true, true, false, false));
    let asked = daemon.calls::<methods::ProfileSecurity>().len();
    view.update(vcx, |v, cx| v.retry_two_step(cx));
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.two_step_busy),
        "the pane's read freed the row"
    );
    assert_eq!(
        daemon.calls::<methods::ProfileSecurity>().len(),
        asked,
        "a second Try Again went out"
    );
    retry.release();
    vcx.run_until_parked();
    assert!(!view.read_with(vcx, |v, _| v.two_step_busy));
}

/// Types into the field shown: the new app's while replacing, the
/// current code's otherwise.
fn type_code(view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext, code: &str) {
    view.update_in(vcx, |v, window, cx| {
        let field = if v.replacing { &v.new_code } else { &v.code };
        field
            .clone()
            .update(cx, |i, cx| i.set_value(code, window, cx));
    });
}

/// Generate Recovery Codes sends the code typed, once, for the account
/// in charge, and drops it from the field; nothing is sent without one.
/// Each refusal is told under the field; "sign in again first" stays
/// through an edit, until Sign In Again ends the session.
#[gpui_kit::test]
fn generate_sends_its_code_for_its_account_and_tells_each_refusal(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileSignInAgain>(conduit_protocol::OkResult { ok: true });
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| {
        v.toggle_manage(window, cx);
        v.regenerate(window, cx);
    });
    vcx.run_until_parked();
    assert!(
        daemon
            .calls::<methods::ProfileTwoStepRegenerate>()
            .is_empty(),
        "sent blank"
    );

    let state = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        view.read_with(vcx, |v, cx| {
            assert!(!v.regen_busy);
            assert!(forms::text(&v.code, cx).is_empty(), "the code stayed typed");
            (v.regen_note, v.sign_in_first)
        })
    };
    for (code, told) in [
        (
            "auth.twoStepInvalidCode",
            (Some(RegenNote::InvalidCode), false),
        ),
        (
            "auth.twoStepTooManyAttempts",
            (Some(RegenNote::TooManyAttempts), false),
        ),
        ("net.serverError", (Some(RegenNote::Failed), false)),
        ("rpc.timeout", (Some(RegenNote::NotKnown), false)),
        ("transport.disconnected", (Some(RegenNote::NotKnown), false)),
        ("auth.twoStepSignInFirst", (None, true)),
    ] {
        daemon.once::<methods::ProfileTwoStepRegenerate>(Err(conduit_daemon::protocol::error(
            code, "refused",
        )));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
        vcx.run_until_parked();
        assert_eq!(state(&view, vcx), told, "{code}");
    }
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepRegenerate>(),
        vec![serde_json::json!({"accountId": "a", "code": "424242", "recovery": false}); 6]
    );

    // Not known: nothing says what the server has until the row has been
    // read again; a read that fails leaves the row "not read".
    let timeout = || Err(conduit_daemon::protocol::error("rpc.timeout", "timed out"));
    daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
    let reading = daemon.hold_one::<methods::ProfileSecurity>(0);
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(
            v.regen_note, None,
            "told what the server has before reading it"
        );
        assert!(v.regen_busy, "Generate free while its outcome is read");
    });
    reading.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.regen_note, Some(RegenNote::NotKnown));
        assert!(!v.regen_busy);
    });
    // The read answers, but could not get the two-step status: that is
    // no read of it either, and the row says so where it can be seen.
    daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
    daemon.once::<methods::ProfileSecurity>(Ok(with_two_step(
        false,
        serde_json::json!({"twoStepUnread": true}),
    )));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(
            v.regen_note,
            Some(RegenNote::NotKnownUnread),
            "an unread status told as what the server has"
        );
        assert!(v.security.as_ref().is_some_and(|s| s.two_step_unread));
        assert!(!v.regen_busy);
    });
    daemon.once::<methods::ProfileTwoStepRegenerate>(timeout());
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "net.serverError",
        "down",
    )));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.regen_note, Some(RegenNote::NotKnownUnread));
        assert!(
            v.security.as_ref().is_some_and(|s| s.two_step_unread),
            "row not 'not read'"
        );
        assert!(!v.regen_busy);
    });
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepRegenerate>().len(),
        9,
        "resent"
    );

    view.update_in(vcx, |v, window, cx| v.toggle_recovery(window, cx));
    assert!(
        view.read_with(vcx, |v, _| v.sign_in_first),
        "an edit dropped Sign In Again"
    );
    view.update(vcx, |v, cx| v.sign_in_again(cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileSignInAgain>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
    assert!(!view.read_with(vcx, |v, _| v.sign_in_first));

    daemon.once::<methods::ProfileTwoStepRegenerate>(Ok(conduit_protocol::OkResult { ok: true }));
    type_code(&view, vcx, "demo-recovery-1");
    view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepRegenerate>().last(),
        Some(&serde_json::json!({
            "accountId": "a", "code": "demo-recovery-1", "recovery": true
        }))
    );
}

/// Only Generate's own answer frees it: the pane's read landing meanwhile
/// neither frees it nor lets a second one go, nor closes Manage. An answer
/// that lands after another account took charge shows nothing.
#[gpui_kit::test]
fn generate_owns_its_busy_state_and_a_late_answer_shows_nothing(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(true, required(true)));
    let (stores, view, vcx) = pane(&daemon, cx);
    daemon.once::<methods::ProfileTwoStepRegenerate>(Err(conduit_daemon::protocol::error(
        "auth.twoStepInvalidCode",
        "refused",
    )));
    let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.refresh(cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| {
        v.regenerate(window, cx);
        v.toggle_manage(window, cx);
    });
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(v.regen_busy, "the pane's read freed Generate");
        assert!(v.manage_open, "Manage closed while Generate was out");
    });
    assert_eq!(daemon.calls::<methods::ProfileTwoStepRegenerate>().len(), 1);

    blake_takes_charge(&stores, vcx);
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert_eq!(v.regen_note, None, "A's answer shown under B");
        assert!(!v.regen_busy && !v.manage_open);
        assert!(forms::text(&v.code, cx).is_empty(), "A's code kept under B");
    });
}

fn new_key(key: &str) -> TwoStepSetup {
    TwoStepSetup {
        manual_key: key.into(),
        qr_svg: None,
        authenticator_uri: format!("otpauth://totp/demo?secret={key}"),
    }
}

/// Replace Authenticator sends the current code for the account in
/// charge; nothing changes until the new authenticator's step, whose key
/// is read for that account, is confirmed with a code from it. A wrong
/// code keeps the step; an expired one goes back to a current code.
#[gpui_kit::test]
fn replace_shows_the_new_key_and_confirms_with_a_code_from_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| {
        v.toggle_manage(window, cx);
        v.replace(window, cx);
    });
    vcx.run_until_parked();
    assert!(
        daemon.calls::<methods::ProfileTwoStepReplace>().is_empty(),
        "sent blank"
    );

    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepReplace>(),
        vec![serde_json::json!({"accountId": "a", "code": "424242", "recovery": false})]
    );
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepSetup>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
    view.read_with(vcx, |v, cx| {
        assert!(v.replacing && !v.regen_busy);
        assert_eq!(
            v.setup.as_ref().map(|s| s.manual_key.as_str()),
            Some("DEMOKEYAAAA")
        );
        assert!(
            forms::text(&v.code, cx).is_empty(),
            "the current code stayed typed"
        );
    });

    daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
        "auth.twoStepInvalidCode",
        "refused",
    )));
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.regen_note, Some(RegenNote::InvalidCode));
        assert!(
            v.replacing && v.setup.is_some(),
            "a wrong code ended the step"
        );
    });

    daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
        "auth.twoStepExpired",
        "expired",
    )));
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.regen_note, Some(RegenNote::Expired));
        assert!(!v.replacing && v.setup.is_none(), "an expired step kept");
        assert!(v.manage_open, "back to a current code, not out of Manage");
    });

    daemon.once::<methods::ProfileTwoStepConfirm>(Ok(conduit_protocol::OkResult { ok: true }));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "636363");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepConfirm>().last(),
        Some(&serde_json::json!({"accountId": "a", "code": "636363", "recovery": false}))
    );
    view.read_with(vcx, |v, _| assert!(!v.replacing && !v.regen_busy));
    // Spent at the daemon: nothing was cancelled along the way.
    assert!(daemon.calls::<methods::ProfileTwoStepCancel>().is_empty());
}

/// Leaving cancels at the daemon exactly when a replacement may be
/// there: started, or started with an answer that was lost; never after
/// a start the daemon refused.
#[gpui_kit::test]
fn leaving_cancels_whatever_start_may_have_been_kept(cx: &mut TestAppContext) {
    for (start, cancels) in [
        (Ok(conduit_protocol::OkResult { ok: true }), 1),
        (
            Err(conduit_daemon::protocol::error(
                "auth.twoStepInvalidCode",
                "refused",
            )),
            0,
        ),
        (
            Err(conduit_daemon::protocol::error("rpc.timeout", "lost")),
            1,
        ),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
        let label = format!("{:?}", start.as_ref().map_err(|e| e.code.clone()));
        daemon.once::<methods::ProfileTwoStepReplace>(start);
        let (_stores, view, vcx) = pane(&daemon, cx);
        view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.replace(window, cx));
        vcx.run_until_parked();
        // Leaving: Manage closed.
        view.update_in(vcx, |v, window, cx| {
            if v.manage_open {
                v.toggle_manage(window, cx);
            }
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepCancel>().len(),
            cancels,
            "{label}"
        );
        assert!(!view.read_with(vcx, |v, _| v.manage_open), "{label}");
    }
}

/// A late answer changes nothing it was not asked about: a start, or a
/// confirm, whose step was cancelled (here by hiding the window) and
/// begun again leaves the new one alone.
#[gpui_kit::test]
fn an_answer_for_a_cancelled_step_leaves_the_next_one_alone(cx: &mut TestAppContext) {
    // A start cancelled while out, then a second start: the first one's
    // answer, refused as superseded or made, lands first.
    for first in [
        Err(conduit_daemon::protocol::error(
            "auth.twoStepExpired",
            "superseded",
        )),
        Ok(conduit_protocol::OkResult { ok: true }),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
        daemon.once::<methods::ProfileTwoStepReplace>(first);
        daemon.once::<methods::ProfileTwoStepReplace>(Ok(conduit_protocol::OkResult { ok: true }));
        let starts = daemon.hold::<methods::ProfileTwoStepReplace>();
        let (_stores, view, vcx) = pane(&daemon, cx);
        view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.replace(window, cx));
        vcx.run_until_parked();
        vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
        vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Visible);
        vcx.run_until_parked();
        type_code(&view, vcx, "535353");
        view.update_in(vcx, |v, window, cx| v.replace(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ProfileTwoStepReplace>().len(), 2);
        starts.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.replacing, "the first start's answer ended the second");
            assert_eq!(
                v.setup.as_ref().map(|s| s.manual_key.as_str()),
                Some("DEMOKEYAAAA")
            );
            assert_eq!(v.regen_note, None, "the first start's refusal was shown");
        });
        let cancels = daemon.calls::<methods::ProfileTwoStepCancel>().len();
        view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepCancel>().len(),
            cancels + 1,
            "the second start's replacement was not cancelled on leaving"
        );
    }

    // A confirm out when the step is cancelled: its late refusal says
    // nothing, and marks nothing as held at the daemon.
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
        "auth.twoStepInvalidCode",
        "refused",
    )));
    let confirm = daemon.hold::<methods::ProfileTwoStepConfirm>();
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
    vcx.run_until_parked();
    confirm.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.regen_note, None, "a cancelled step's refusal was shown");
        assert!(!v.regen_busy);
        assert!(!v.daemon_may_hold, "a cancelled step marked as held");
    });
}

/// A confirm whose answer was lost may have left the step at the daemon:
/// leaving still cancels it. One the daemon dropped (the session refused,
/// a sign-in too old) takes the new key off the screen.
#[gpui_kit::test]
fn a_confirm_drops_the_key_exactly_when_the_daemon_dropped_the_step(cx: &mut TestAppContext) {
    for (code, dropped, note, cancels_on_leaving) in [
        ("rpc.timeout", true, None, 1),
        ("auth.sessionExpired", true, Some(RegenNote::Failed), 0),
        ("auth.twoStepSignInFirst", true, None, 0),
        (
            "auth.twoStepInvalidCode",
            false,
            Some(RegenNote::InvalidCode),
            1,
        ),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
        daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
        daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
        daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
            code, "refused",
        )));
        let (_stores, view, vcx) = pane(&daemon, cx);
        view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
        type_code(&view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.replace(window, cx));
        vcx.run_until_parked();
        type_code(&view, vcx, "535353");
        view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert_eq!(v.setup.is_none(), dropped, "{code}: key on screen");
            if code != "rpc.timeout" {
                assert_eq!(v.regen_note, note, "{code}");
            }
            if code == "auth.twoStepSignInFirst" {
                assert!(v.sign_in_first);
            }
        });
        view.update_in(vcx, |v, window, cx| {
            if v.manage_open {
                v.toggle_manage(window, cx);
            }
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ProfileTwoStepCancel>().len(),
            cancels_on_leaving,
            "{code}"
        );
    }
}

/// A code typed for the new app never reaches Generate: it has its own
/// field, emptied when the window is hidden and when a step begins.
#[gpui_kit::test]
fn a_new_apps_code_never_reaches_generate(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "535353");
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Visible);
    vcx.run_until_parked();
    view.update_in(vcx, |v, window, cx| {
        assert!(!v.replacing);
        assert!(
            forms::text(&v.new_code, cx).is_empty(),
            "the new app's code stayed"
        );
        v.regenerate(window, cx);
    });
    vcx.run_until_parked();
    assert!(
        daemon
            .calls::<methods::ProfileTwoStepRegenerate>()
            .is_empty(),
        "a new app's code went to Generate"
    );
}

/// Enter, like Continue, sends nothing until the new key is shown.
#[gpui_kit::test]
fn enter_confirms_only_once_the_new_key_is_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    daemon.returns::<methods::ProfileTwoStepConfirm>(conduit_protocol::OkResult { ok: true });
    let loading = daemon.hold::<methods::ProfileTwoStepSetup>();
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| {
        assert!(v.replacing && v.setup.is_none());
        assert!(!v.can_confirm(cx), "Continue enabled with no key shown");
        v.new_code.update(cx, |i, cx| {
            i.focus(window, cx);
        });
    });
    vcx.simulate_keystrokes("enter");
    vcx.run_until_parked();
    assert!(
        daemon.calls::<methods::ProfileTwoStepConfirm>().is_empty(),
        "Enter sent a code before the key was shown"
    );
    loading.release();
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, cx| v.can_confirm(cx)));
    vcx.simulate_keystrokes("enter");
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ProfileTwoStepConfirm>().len(), 1);
}

/// Cancel goes back to an empty field for a current code, with no
/// refusal under it: a code from the new app is never left for Generate.
#[gpui_kit::test]
fn cancel_clears_the_new_apps_code_and_its_refusal(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
        "auth.twoStepInvalidCode",
        "refused",
    )));
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    type_code(&view, vcx, "636363");
    view.update_in(vcx, |v, window, cx| v.cancel_replace_clicked(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert!(!v.replacing && v.manage_open);
        assert!(
            forms::text(&v.code, cx).is_empty(),
            "the new app's code stayed"
        );
        assert_eq!(v.regen_note, None, "the new step's refusal stayed");
    });
    assert_eq!(daemon.calls::<methods::ProfileTwoStepCancel>().len(), 1);
}

/// A start still out when the pane goes (Settings closed: no account
/// changes) is cancelled at the daemon, for its account.
#[gpui_kit::test]
fn leaving_while_a_start_is_out_cancels_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    let _held = daemon.hold::<methods::ProfileTwoStepReplace>();
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::ProfileTwoStepCancel>().is_empty());
    vcx.update(|window, _| window.remove_window());
    drop(view);
    // Released at the next update: its release hook sends the Cancel.
    cx.update(|_| {});
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepCancel>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
}

/// Another account taking charge mid-replacement cancels the one the
/// pane's account had, by that account's id; the pane shows none of it.
#[gpui_kit::test]
fn another_account_cancels_the_replacement_of_the_one_before(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    let (stores, view, vcx) = pane(&daemon, cx);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.replacing));
    blake_takes_charge(&stores, vcx);
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepCancel>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
    view.read_with(vcx, |v, _| assert!(!v.replacing && v.setup.is_none()));
}

/// Add to Authenticator App opens the link only for the step that asked:
/// one that expired and was begun again during the lookup has its own
/// key, even with the same link.
#[gpui_kit::test]
fn the_authenticator_link_opens_only_for_its_step(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(new_key("DEMOKEYAAAA"));
    let (_stores, view, vcx) = pane(&daemon, cx);
    let start = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        type_code(view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.replace(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            (
                (v.key_asked(cx), v.setup_round),
                v.setup.as_ref().unwrap().authenticator_uri.clone(),
            )
        })
    };
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    let (asked, uri) = start(&view, vcx);
    // The step expires and is begun again, with the same link.
    daemon.once::<methods::ProfileTwoStepConfirm>(Err(conduit_daemon::protocol::error(
        "auth.twoStepExpired",
        "expired",
    )));
    type_code(&view, vcx, "535353");
    view.update_in(vcx, |v, window, cx| v.confirm(window, cx));
    vcx.run_until_parked();
    let (again, same_uri) = start(&view, vcx);
    assert_eq!(uri, same_uri);
    view.update(vcx, |v, cx| {
        v.authenticator_answered(&asked, &uri, Some(true), cx)
    });
    assert_eq!(vcx.opened_url(), None, "an expired step's link opened");
    view.update(vcx, |v, cx| {
        v.authenticator_answered(&again, &uri, Some(true), cx)
    });
    assert_eq!(vcx.opened_url(), Some(uri));
}

fn pane<'a>(
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (
    Stores,
    Entity<AccountSecurityPane>,
    &'a mut VisualTestContext,
) {
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.accounts.update(cx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", true, false),
                account("b", "Blake", false, false),
            ]),
            cx,
        )
    });
    let s = stores.clone();
    let (view, vcx) = cx.add_window_view(move |window, cx| AccountSecurityPane::new(s, window, cx));
    vcx.run_until_parked();
    (stores, view, vcx)
}

/// Codes the server made (or may have made) that went to no sign-in, as
/// the session was no longer the one Generate was asked from: told on
/// that account's pane, whether it never left or came back to it, and
/// never on another account's.
#[gpui_kit::test]
fn lost_codes_are_told_only_on_their_accounts_pane(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(false, required(true)));
    let (stores, view, vcx) = pane(&daemon, cx);
    let lost = || {
        let mut e = conduit_daemon::protocol::error("auth.sessionExpired", "taken over");
        e.args.insert("reason".into(), "codesNotShown".into());
        Err(e)
    };
    let generate = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        view.update_in(vcx, |v, window, cx| {
            if !v.manage_open {
                v.toggle_manage(window, cx);
            }
        });
        type_code(view, vcx, "424242");
        view.update_in(vcx, |v, window, cx| v.regenerate(window, cx));
    };
    let told = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        view.read_with(vcx, |v, _| v.codes_lost)
    };

    daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
    generate(&view, vcx);
    vcx.run_until_parked();
    assert!(told(&view, vcx), "not told on its own pane");

    // A → B: B's pane is told nothing.
    daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
    let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
    generate(&view, vcx);
    vcx.run_until_parked();
    blake_takes_charge(&stores, vcx);
    held.release();
    vcx.run_until_parked();
    assert!(!told(&view, vcx), "A's codes told on B's pane");

    // B → A → B → A, with Generate asked on A and answered back on A.
    avery_takes_charge(&stores, vcx);
    daemon.once::<methods::ProfileTwoStepRegenerate>(lost());
    let held = daemon.hold::<methods::ProfileTwoStepRegenerate>();
    generate(&view, vcx);
    vcx.run_until_parked();
    blake_takes_charge(&stores, vcx);
    avery_takes_charge(&stores, vcx);
    held.release();
    vcx.run_until_parked();
    assert!(told(&view, vcx), "not told on A's pane after A came back");
}

fn avery_takes_charge(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", true, false),
                account("b", "Blake", false, false),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
}

fn blake_takes_charge(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, false),
                account("b", "Blake", true, false),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
}

fn shown_key(view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext) -> Option<String> {
    view.read_with(vcx, |v, _| v.key.clone())
}

#[gpui_kit::test]
fn a_key_read_for_one_account_is_never_shown_under_the_next(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let held = daemon.hold::<methods::ProfileApiKeyGet>();
    let (stores, view, vcx) = pane(&daemon, cx);
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    blake_takes_charge(&stores, vcx);
    held.release();
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "A's key shown under B");
}

#[gpui_kit::test]
fn a_shown_key_is_hidden_once_the_window_is_not_in_front(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    assert!(shown_key(&view, vcx).is_some());
    vcx.deactivate_window();
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "the key stayed in memory");
}

/// Minimised, hidden with the app or on another Space, the window shows
/// nothing; the platform says so without the window losing focus first.
#[gpui_kit::test]
fn a_shown_key_is_hidden_once_the_window_leaves_the_screen(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    assert!(shown_key(&view, vcx).is_some());
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "the key stayed in memory");

    // A replacement's new key too: cancelled for its account, and an app
    // lookup still out for it opens nothing.
    daemon.returns::<methods::ProfileTwoStepReplace>(conduit_protocol::OkResult { ok: true });
    daemon.returns::<methods::ProfileTwoStepSetup>(TwoStepSetup {
        // An invented drawing, not a code.
        qr_svg: Some(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\">\
             <rect width=\"8\" height=\"8\"/></svg>"
                .into(),
        ),
        ..new_key("DEMOKEYAAAA")
    });
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Visible);
    view.update_in(vcx, |v, window, cx| v.toggle_manage(window, cx));
    type_code(&view, vcx, "424242");
    view.update_in(vcx, |v, window, cx| v.replace(window, cx));
    vcx.run_until_parked();
    let (asked, uri) = view.read_with(vcx, |v, cx| {
        assert!(v.qr.is_some(), "no QR code drawn to clear");
        (
            (v.key_asked(cx), v.setup_round),
            v.setup.as_ref().unwrap().authenticator_uri.clone(),
        )
    });
    vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(
            v.setup.is_none() && v.qr.is_none() && !v.replacing,
            "the new key stayed"
        );
    });
    assert_eq!(
        daemon.calls::<methods::ProfileTwoStepCancel>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
    view.update(vcx, |v, cx| {
        v.authenticator_answered(&asked, &uri, Some(true), cx)
    });
    assert_eq!(
        vcx.opened_url(),
        None,
        "a link opened after the window was hidden"
    );
}

/// A Show Key still being read when the window goes to the back shows
/// nothing when its answer comes, then or later, and frees the buttons.
#[gpui_kit::test]
fn a_reveal_asked_before_the_window_went_to_the_back_shows_nothing(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "demo-key-avery".into(),
        hint: false,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let held = daemon.hold::<methods::ProfileApiKeyGet>();
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    vcx.deactivate_window();
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "a late answer showed the key");
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "the key came back on return");
    assert!(
        !view.read_with(vcx, |v, _| v.key_busy),
        "the buttons stayed off"
    );
}

/// Create's buttons stay off until the new key has been read back, so a
/// second Create cannot replace the key just made.
#[gpui_kit::test]
fn a_made_key_is_read_back_before_its_buttons_come_back(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated::default());
    let (_stores, view, vcx) = pane(&daemon, cx);
    let held = daemon.hold::<methods::ProfileSecurity>();
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.key_busy),
        "Create came back before the read"
    );
    held.release();
    vcx.run_until_parked();
    assert!(!view.read_with(vcx, |v, _| v.key_busy));
    assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
}

fn clipboard(vcx: &mut VisualTestContext) -> Option<String> {
    vcx.read_from_clipboard().and_then(|c| c.text())
}

/// A key made is shown from the answer that made it, with Copy API Key,
/// and nothing reads it: one a server shows once is told so, and goes for
/// good with Done; one made while the window left the front is not shown.
#[gpui_kit::test]
fn a_made_key_is_shown_from_its_answer_and_copied_from_there(cx: &mut TestAppContext) {
    let made = |shown_once| ApiKeyCreated {
        key: Some("demo-key-made".into()),
        shown_once,
    };
    let once = || with_two_step(true, serde_json::json!({"apiKeyShownOnce": true}));
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.returns::<methods::ProfileApiKeyCreate>(made(false));
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    let state = |view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext| {
        view.read_with(vcx, |v, _| (v.key.clone(), v.key_is, v.can_copy()))
    };

    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(
        state(&view, vcx),
        (Some("demo-key-made".into()), Shown::Key, true)
    );

    daemon.returns::<methods::ProfileSecurity>(once());
    daemon.returns::<methods::ProfileApiKeyCreate>(made(true));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(
        state(&view, vcx),
        (Some("demo-key-made".into()), Shown::NewOnce, true)
    );
    view.update(vcx, |v, cx| v.copy_key(cx));
    assert_eq!(clipboard(vcx).as_deref(), Some("demo-key-made"));
    // Done.
    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(v.key.is_none() && !v.can_copy(), "Copy offered for a hint");
    });
    assert!(
        daemon.calls::<methods::ProfileApiKeyGet>().is_empty(),
        "a key in the answer was read back"
    );

    let held = daemon.hold::<methods::ProfileApiKeyCreate>();
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    vcx.deactivate_window();
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert_eq!(shown_key(&view, vcx), None, "a late answer showed the key");
}

/// A key a server shows once outlives a failed read after it: that read
/// was the pane's own, and nothing would give the key again.
#[gpui_kit::test]
fn a_key_shown_once_stays_when_the_read_after_it_fails(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(
        false,
        serde_json::json!({"apiKeyShownOnce": true}),
    ));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated {
        key: Some("demo-key-made".into()),
        shown_once: true,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "net.serverError",
        "down",
    )));

    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();

    view.read_with(vcx, |v, _| {
        assert!(!v.load_failed, "the section with the key was taken away");
        assert_eq!(v.key.as_deref(), Some("demo-key-made"));
        assert!(v.can_copy() && !v.key_busy);
        assert!(v.security.as_ref().is_some_and(|s| s.has_api_key));
    });
}

/// What a server that shows a key once (or may be one) answers a read
/// with is a hint: shown as one, and never copied, shown or not, whatever
/// the section said when Copy was asked.
#[gpui_kit::test]
fn a_hint_is_shown_as_a_hint_and_never_copied(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(
        true,
        serde_json::json!({"apiKeyShownOnce": true}),
    ));
    daemon.returns::<methods::ProfileApiKeyGet>(conduit_protocol::ApiKeyValue {
        key: "sk-…demo".into(),
        hint: true,
    });
    let (_stores, view, vcx) = pane(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();

    assert!(!view.read_with(vcx, |v, _| v.can_copy()));
    view.update(vcx, |v, cx| v.copy_key(cx));
    vcx.run_until_parked();
    assert!(
        daemon.calls::<methods::ProfileApiKeyGet>().is_empty(),
        "a hint was read to copy it"
    );

    view.update(vcx, |v, cx| v.toggle_key(cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.key.as_deref(), Some("sk-…demo"));
        assert_eq!(v.key_is, Shown::Hint);
        assert!(!v.can_copy(), "Copy offered for a hint");
    });
    view.update(vcx, |v, cx| v.copy_key(cx));
    assert_eq!(clipboard(vcx), None, "a shown hint was copied");

    // The section last said the server answers the key, and the read
    // answers a hint: not copied, and the section is read again.
    view.update(vcx, |v, cx| v.toggle_key(cx));
    view.update(vcx, |v, _| {
        v.security.as_mut().unwrap().api_key_shown_once = false;
    });
    let reads = daemon.calls::<methods::ProfileSecurity>().len();
    view.update(vcx, |v, cx| v.copy_key(cx));
    vcx.run_until_parked();
    assert_eq!(clipboard(vcx), None, "a hint was copied as the key");
    assert_eq!(daemon.calls::<methods::ProfileSecurity>().len(), reads + 1);
    assert!(!view.read_with(vcx, |v, _| v.can_copy() || v.key_busy));
}

/// #1916: Create API Key refused for a sign-in too old says so in the
/// key's section, with Sign In Again, here in Settings (which draws no
/// toasts), and needs no read to stay; a later answer, or signing in
/// again, takes it away. A Sign In Again that fails is told beside it.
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

    daemon.on::<methods::ProfileSecurity>(move |_| Err(lost()));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(flagged(vcx), "told only where Settings can't show it");
    assert!(view.read_with(vcx, |v, _| !v.load_failed && !v.key_busy));
    assert_eq!(toasts(vcx), 0);
    daemon.returns::<methods::ProfileSecurity>(security(false));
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

/// A change whose reply this window lost (the daemon dropped) is not
/// known, not failed; and when the read after it fails too, nothing is
/// shown as current.
#[gpui_kit::test]
fn a_change_lost_with_the_daemon_is_not_known_and_unverified_if_unread(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    daemon.once::<methods::ProfileApiKeyCreate>(Err(conduit_daemon::protocol::error(
        "transport.disconnected",
        "dropped",
    )));
    let (_stores, view, vcx) = pane(&daemon, cx);
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "transport.disconnected",
        "dropped",
    )));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(v.unknown, "told as failed");
        assert!(v.load_failed, "the old state shown as current");
    });
    assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
}

/// A failed read leaves the section out with Try Again, which reads it
/// again; it never just vanishes.
#[gpui_kit::test]
fn a_failed_read_offers_try_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "net.serverError",
        "down",
    )));
    daemon.returns::<methods::ProfileSecurity>(security(true));
    let (_stores, view, vcx) = pane(&daemon, cx);
    assert!(
        view.read_with(vcx, |v, _| v.load_failed),
        "the failure was not shown"
    );
    view.update(vcx, |v, cx| v.retry(cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert!(!v.load_failed);
        assert!(v.security.is_some(), "Try Again read nothing");
    });
}

/// Each change names the account it was asked for.
#[gpui_kit::test]
fn a_change_names_the_account_it_was_asked_for(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated::default());
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::ProfileApiKeyCreate>(),
        vec![serde_json::json!({"accountId": "a"})]
    );
}

/// A key made whose answer was lost is read back, and never made again.
#[gpui_kit::test]
fn a_key_made_whose_answer_was_lost_is_read_again_and_not_made_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    let mut lost = RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
    lost.args.insert("reason".into(), "outcomeUnknown".into());
    daemon.once::<methods::ProfileApiKeyCreate>(Err(lost));
    let (_stores, view, vcx) = pane(&daemon, cx);
    let reads = daemon.calls::<methods::ProfileSecurity>().len();
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.unknown));
    assert_eq!(daemon.calls::<methods::ProfileSecurity>().len(), reads + 1);
    assert_eq!(daemon.calls::<methods::ProfileApiKeyCreate>().len(), 1);
}

fn signed_in(yes: bool) -> conduit_protocol::AuthSnapshot {
    serde_json::from_value(serde_json::json!({
        "phase": if yes { "authenticated" } else { "unauthenticated" },
        "isAuthenticated": yes, "hasToken": yes, "isLoading": false
    }))
    .unwrap()
}

/// Signing back in to the same account reads the key section again.
#[gpui_kit::test]
fn signing_back_in_reads_the_sections_again(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    let (stores, view, vcx) = pane(&daemon, cx);
    stores
        .session
        .update(vcx, |s, cx| s.adopt_auth(signed_in(true), cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.security.is_some()));
    stores
        .session
        .update(vcx, |s, cx| s.adopt_auth(signed_in(false), cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.security.is_none()));
    stores
        .session
        .update(vcx, |s, cx| s.adopt_auth(signed_in(true), cx));
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.security.is_some()),
        "the sections stay empty after signing back in"
    );
}

/// Another account in charge: the last one's state is not shown, and no
/// control acts, until this one's read lands.
#[gpui_kit::test]
fn another_account_shows_nothing_until_its_own_read(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(with_two_step(true, required(true)));
    let (stores, view, vcx) = pane(&daemon, cx);
    assert!(view.read_with(vcx, |v, _| v.security.is_some()));
    assert!(two_step_shown(vcx));
    let held = daemon.hold::<methods::ProfileSecurity>();
    blake_takes_charge(&stores, vcx);
    view.read_with(vcx, |v, _| {
        assert!(v.security.is_none(), "A's state shown under B");
        assert!(v.key_busy, "controls acting before B's read");
    });
    assert!(!two_step_shown(vcx), "A's two-step status shown under B");
    held.release();
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| assert!(v.security.is_some() && !v.key_busy));
}

/// A status read that lands while a key change is still out never frees
/// its buttons: only the change's own read-back does.
#[gpui_kit::test]
fn a_status_read_never_frees_a_key_change_still_out(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(false));
    daemon.returns::<methods::ProfileApiKeyCreate>(ApiKeyCreated::default());
    let (_stores, view, vcx) = pane(&daemon, cx);
    let held = daemon.hold::<methods::ProfileApiKeyCreate>();
    view.update(vcx, |v, cx| {
        v.create_key(cx);
        v.refresh(cx);
    });
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.key_busy),
        "freed while Create was out"
    );
    held.release();
    vcx.run_until_parked();
    assert!(!view.read_with(vcx, |v, _| v.key_busy));
}

/// While a change's outcome is not known and its read is out, and after
/// that read failed until Try Again's lands, nothing is shown as current.
#[gpui_kit::test]
fn an_unknown_change_shows_no_state_until_a_read_succeeds(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ProfileSecurity>(security(true));
    let (_stores, view, vcx) = pane(&daemon, cx);
    let mut lost = RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
    lost.args.insert("reason".into(), "outcomeUnknown".into());
    daemon.once::<methods::ProfileApiKeyCreate>(Err(lost));
    daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
        "net.serverError",
        "down",
    )));
    view.update(vcx, |v, cx| v.create_key(cx));
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, _| v.load_failed));
    let held = daemon.hold::<methods::ProfileSecurity>();
    view.update(vcx, |v, cx| v.retry(cx));
    vcx.run_until_parked();
    assert!(
        view.read_with(vcx, |v, _| v.load_failed),
        "the old state came back before Try Again's read"
    );
    held.release();
    vcx.run_until_parked();
    assert!(!view.read_with(vcx, |v, _| v.load_failed));
}

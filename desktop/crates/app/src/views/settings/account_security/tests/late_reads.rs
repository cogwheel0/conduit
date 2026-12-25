//! A read of all the pane shows that is answered after a newer read.

use super::*;

/// What the pane shows: a key, two-step verification, and that it could not
/// be read.
fn shown(view: &Entity<AccountSecurityPane>, vcx: &mut VisualTestContext) -> (bool, bool, bool) {
    view.read_with(vcx, |v, _| {
        let s = v.security.as_ref().expect("a state shown");
        (s.has_api_key, s.two_step.is_some(), v.load_failed)
    })
}

/// The pane's first read is slow, and the key's own read is answered before
/// it: it brings two-step verification and leaves the key as it is. One that
/// fails changes nothing.
#[gpui_kit::test]
fn a_slow_first_read_leaves_the_key_as_a_newer_one_found_it(cx: &mut TestAppContext) {
    for fails in [false, true] {
        let daemon = FakeDaemon::new();
        if fails {
            daemon.once::<methods::ProfileSecurity>(Err(conduit_daemon::protocol::error(
                "transport.disconnected",
                "dropped",
            )));
        } else {
            daemon.once::<methods::ProfileSecurity>(Ok(with_two_step(false, required(true))));
        }
        let first = daemon.hold_one::<methods::ProfileSecurity>(0);
        let (_stores, view, vcx) = pane(&daemon, cx);
        daemon.returns::<methods::ProfileSecurity>(security(true));
        view.update(vcx, |v, cx| v.read_key_status(cx));
        vcx.run_until_parked();
        assert_eq!(shown(&view, vcx), (true, false, false));

        first.release();
        vcx.run_until_parked();
        assert_eq!(shown(&view, vcx), (true, !fails, false), "fails: {fails}");
        assert!(!view.read_with(vcx, |v, _| v.key_busy()));
    }
}

/// Of two reads of everything, the newer one's answer stays, two-step
/// verification too.
#[gpui_kit::test]
fn an_older_read_of_everything_puts_nothing_back(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.once::<methods::ProfileSecurity>(Ok(with_two_step(false, required(true))));
    let first = daemon.hold_one::<methods::ProfileSecurity>(0);
    let (_stores, view, vcx) = pane(&daemon, cx);
    daemon.returns::<methods::ProfileSecurity>(security(true));
    view.update(vcx, |v, cx| v.refresh(cx));
    vcx.run_until_parked();
    assert_eq!(shown(&view, vcx), (true, false, false));
    first.release();
    vcx.run_until_parked();
    assert_eq!(shown(&view, vcx), (true, false, false));
}

/// Two reads of everything, and the key's own answered before both.
#[gpui_kit::test]
fn a_key_read_in_between_lets_no_older_two_step_back(cx: &mut TestAppContext) {
    the_newest_two_step_stays(false, cx);
}

/// The same when the newer one is the two-step row's own.
#[gpui_kit::test]
fn the_two_step_rows_own_read_is_not_undone_by_an_older_one(cx: &mut TestAppContext) {
    the_newest_two_step_stays(true, cx);
}

fn the_newest_two_step_stays(by_the_row: bool, cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let held = daemon.hold::<methods::ProfileSecurity>();
    daemon.once::<methods::ProfileSecurity>(Ok(security(false)));
    daemon.once::<methods::ProfileSecurity>(Ok(with_two_step(true, required(true))));
    daemon.once::<methods::ProfileSecurity>(Ok(security(true)));
    let (_stores, view, vcx) = pane(&daemon, cx);
    view.update(vcx, |v, cx| {
        if by_the_row {
            v.retry_two_step(cx);
        } else {
            v.refresh(cx);
        }
        v.read_key_status(cx);
    });
    assert_eq!(daemon.calls::<methods::ProfileSecurity>().len(), 3);
    let mut answered = |two_step: bool| {
        held.release_newest();
        vcx.run_until_parked();
        assert_eq!(shown(&view, vcx), (true, two_step, false));
    };
    answered(false);
    answered(true);
    answered(true);
    assert!(!view.read_with(vcx, |v, _| v.key_busy() || v.two_step_busy));
}

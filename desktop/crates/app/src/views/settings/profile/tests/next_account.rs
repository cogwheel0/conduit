//! What was asked of a profile, answered once another account is in charge.

use super::*;
use crate::views::sheet::bench::{bench, switch_account};

/// A new password is the asking account's: another one chosen meanwhile isn't told that
/// its own was changed.
#[gpui_kit::test]
fn a_new_password_is_told_to_its_own_account_alone(cx: &mut TestAppContext) {
    for switched in [false, true] {
        let (daemon, stores, vcx) = bench(cx);
        let done = PasswordChangeResult { failure: None };
        daemon.returns::<methods::ProfileChangePassword>(done);
        let answer = daemon.hold::<methods::ProfileChangePassword>();
        let s = stores.clone();
        let view = vcx.update(|window, cx| cx.new(|cx| ProfilePane::new(s, window, cx)));
        view.update_in(vcx, |p, window, cx| {
            for input in [&p.current_password, &p.new_password, &p.confirm_password] {
                input.update(cx, |i, cx| i.set_value("new-secret", window, cx));
            }
            p.change_password(window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ProfileChangePassword>().len(), 1);
        if switched {
            switch_account(&stores, vcx);
        }
        drop(answer);
        vcx.run_until_parked();
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, usize::from(!switched), "switched {switched}");
    }
}

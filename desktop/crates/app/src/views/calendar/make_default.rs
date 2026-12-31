//! Make Default in a calendar's menu.

use conduit_protocol::{CalendarRef, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp};

use super::format;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;

/// Makes calendar `id` the account's default. The daemon shows it at once, and the one
/// before it again when the server refuses, which is told.
pub(super) fn send(stores: Stores, id: String, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let generation = stores.calendar.read(cx).generation();
    let call = rpc.call::<methods::CalendarMakeDefault>(&CalendarRef { calendar_id: id });
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            // Another account's by now.
            _ if stores.calendar.read(cx).generation() != generation => {}
            Ok(agenda) => stores.calendar.update(cx, |c, cx| c.adopt(agenda, cx)),
            Err(e) => {
                let l = cx.l10n().clone();
                let text = format::failure_text(&e, l.calendar_make_default_failed(), &l);
                stores
                    .toasts
                    .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::super::tests::make_active;
    use super::*;
    use crate::views::sheet::bench::bench;

    #[gpui_kit::test]
    fn a_refused_default_is_told_to_the_account_that_chose_it(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|_, cx| crate::stores::calendar::wire(&stores, cx));
        make_active(&stores, "a", vcx);
        daemon.on::<methods::CalendarMakeDefault>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "no"))
        });
        for (next, told) in [("a", 1), ("b", 0)] {
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            let held = daemon.hold::<methods::CalendarMakeDefault>();
            let s = stores.clone();
            vcx.update(|_, cx| send(s, "garden".into(), cx));
            vcx.run_until_parked();
            make_active(&stores, next, vcx);
            drop(held);
            vcx.run_until_parked();
            assert_eq!(stores.toasts.read_with(vcx, |t, _| t.toasts.len()), told);
        }
        assert_eq!(daemon.calls::<methods::CalendarMakeDefault>().len(), 2);
    }
}

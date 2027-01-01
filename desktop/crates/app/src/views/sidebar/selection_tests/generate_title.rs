//! Generate Title.

use conduit_protocol::methods;

use super::*;

/// It is said while the server's model writes one, and is one. Of a title asked for
/// under one account the next one hears nothing, not that it failed either.
#[gpui_kit::test]
fn a_title_being_written_is_said(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ChatsGenerateTitle>(|_| {
        Ok(serde_json::json!({"outcome": "saved", "title": "Tide tables"}))
    });
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let said = |ms: u64, vcx: &mut VisualTestContext| -> Vec<String> {
        vcx.executor()
            .advance_clock(std::time::Duration::from_millis(ms));
        vcx.run_until_parked();
        let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
        toasts.into_iter().map(|t| t.message).collect()
    };
    let writing = crate::l10n::L10n::new("en").desktop_note_generating_title();
    let held = daemon.hold::<methods::ChatsGenerateTitle>();
    view.update(vcx, |s, cx| {
        s.generate_title("chat-a", cx);
        s.generate_title("chat-a", cx);
    });
    assert!(said(200, vcx).is_empty());
    assert_eq!(said(1000, vcx), std::slice::from_ref(&writing));
    assert_eq!(daemon.calls::<methods::ChatsGenerateTitle>().len(), 1);
    held.release();
    assert!(said(0, vcx).is_empty());

    daemon.on::<methods::ChatsGenerateTitle>(|_| {
        Err(conduit_daemon::protocol::error("net.connectionFailed", "x"))
    });
    let held = daemon.hold::<methods::ChatsGenerateTitle>();
    view.update(vcx, |s, cx| s.generate_title("chat-a", cx));
    assert_eq!(said(1000, vcx), [writing]);
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            cx,
        )
    });
    assert!(said(0, vcx).is_empty());
    held.release();
    assert!(said(1000, vcx).is_empty());
}

//! Retry Without Reasoning Effort on a queued answer.

use super::*;

/// The views hear that the saved effort could not be cleared, only when the
/// daemon says so.
#[gpui_kit::test]
fn a_retry_that_could_not_clear_the_effort_is_told(cx: &mut TestAppContext) {
    for effort_cleared in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(queued_in(failed()));
        daemon.returns::<methods::TurnsRetryQueued>(RetryQueuedResult { effort_cleared });
        let (store, _) = queued_store(&daemon, cx);
        let told: Rc<RefCell<usize>> = Rc::default();
        let heard = told.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                if matches!(e, ChatStoreEvent::EffortNotCleared) {
                    *heard.borrow_mut() += 1;
                }
            })
            .detach()
        });
        store.update(cx, |s, cx| s.retry_queued("a1", true, cx));
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            usize::from(!effort_cleared),
            "cleared: {effort_cleared}"
        );
    }
}

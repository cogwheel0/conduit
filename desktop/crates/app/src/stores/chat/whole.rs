//! The daemon can end before it has stored the answer that is on the page, and come back
//! with the beginning of it, until it has the server's copy.

use super::stale::only_begins;
use super::*;

impl ChatStore {
    /// Keeps the last answer as it is shown where `detail` has only its beginning, and
    /// says so: the chat is asked for again then. After a few times the stored copy wins.
    pub(super) fn keep_whole(&mut self, detail: &mut ChatDetail) -> bool {
        let tries = std::mem::take(&mut self.whole_tries);
        let shown = self.messages().last().filter(|m| m.role == "assistant");
        let Some(shown) = shown.filter(|_| tries > 0) else {
            return false;
        };
        let stored = detail.messages.iter_mut().find(|m| m.id == shown.id);
        let Some(stored) = stored.filter(|m| only_begins(m, &shown.content, &shown.blocks)) else {
            return false;
        };
        *stored = shown.clone();
        self.whole_tries = tries - 1;
        true
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::super::tests::{chat, message, open};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn an_answer_stays_whole_while_the_daemon_that_came_back_has_half_of_it(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let stores = |answer: &str| {
            let messages = vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", answer),
            ];
            daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        };
        stores("High at six, low at noon.");
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        let shown = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            store.read_with(cx, |s, _| s.messages()[1].content.clone())
        };
        let comes_back = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.on_reconnected(cx));
        };

        stores("High at six,");
        comes_back(cx);
        assert_eq!(shown(cx), "High at six, low at noon.");
        stores("High at six, low at noon. Then again.");
        cx.executor().advance_clock(BEHIND_RETRY);
        assert_eq!(shown(cx), "High at six, low at noon. Then again.");

        // It stays so short: that is the answer then.
        stores("High at six,");
        comes_back(cx);
        for _ in 0..BEHIND_TRIES {
            assert_eq!(shown(cx), "High at six, low at noon. Then again.");
            cx.executor().advance_clock(BEHIND_RETRY);
        }
        assert_eq!(shown(cx), "High at six,");

        // Without a daemon that came back, the stored copy is right.
        stores("High");
        store.update(cx, |s, cx| s.on_gap(cx));
        assert_eq!(shown(cx), "High");
    }
}

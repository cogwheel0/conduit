//! The daemon can end before it has stored the answer that is on the page, and come back
//! with the beginning of it, until it has the server's copy.

use std::time::Duration;

use super::stale::only_begins;
use super::*;

/// How long that may take.
const WHOLE_FOR: Duration = Duration::from_secs(5);

impl ChatStore {
    /// The daemon came back.
    pub(super) fn may_be_half(&mut self, cx: &App) {
        self.whole_until = Some(cx.background_executor().now() + WHOLE_FOR);
        self.failure_told = false;
    }

    /// Whether a read that failed is made again: the answer on the page may be older than the
    /// one there is, and nothing else may have it read.
    pub(super) fn still_comes_back(&self, cx: &App) -> bool {
        let now = cx.background_executor().now();
        self.whole_until.is_some_and(|until| now < until)
            && self
                .messages()
                .last()
                .is_some_and(|m| m.role == "assistant")
    }

    /// Keeps the last answer as it is shown where `detail` has only its beginning, and
    /// says so: the chat is asked for again then. The first copy that has more ends this,
    /// and so does the time.
    pub(super) fn keep_whole(&mut self, detail: &mut ChatDetail, cx: &App) -> bool {
        let until = self.whole_until.take();
        let may = until.is_some_and(|until| cx.background_executor().now() < until);
        let shown = self.messages().last().filter(|m| m.role == "assistant");
        let Some(shown) = shown.filter(|_| may) else {
            return false;
        };
        let stored = detail.messages.iter_mut().find(|m| m.id == shown.id);
        let Some(stored) = stored.filter(|m| only_begins(m, &shown.content, &shown.blocks)) else {
            return false;
        };
        *stored = shown.clone();
        self.whole_until = until;
        true
    }

    /// The stored copy lacks some of what is shown: fetch again shortly. `behind`: of the
    /// answer that has just ended, whose tries are counted.
    pub(super) fn fetch_again(&mut self, behind: bool, cx: &mut Context<Self>) {
        if let Some(live) = self.live.as_mut().filter(|_| behind) {
            live.behind += 1;
        }
        self._refetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(BEHIND_RETRY).await;
                let _ = this.update(cx, |s, cx| s.fetch(cx));
            }),
        );
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::super::tests::{blocks, chat, message, open, text_block};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn stores(daemon: &FakeDaemon, answer: &str) {
        let messages = vec![
            message("u1", "user", "hi"),
            message("a1", "assistant", answer),
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
    }

    #[gpui_kit::test]
    fn an_answer_stays_whole_while_the_daemon_that_came_back_has_half_of_it(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let stores = |answer: &str| stores(&daemon, answer);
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

        // That was all of it: one shortened after that is right.
        let read_again = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.on_gap(cx));
        };
        stores("High at six,");
        read_again(cx);
        assert_eq!(shown(cx), "High at six,");
        stores("High at six, low at noon. Then again.");
        read_again(cx);
        assert_eq!(shown(cx), "High at six, low at noon. Then again.");

        // It stays so short: that is the answer then.
        stores("High at six,");
        comes_back(cx);
        for _ in 0..WHOLE_FOR.as_millis() / BEHIND_RETRY.as_millis() {
            assert_eq!(shown(cx), "High at six, low at noon. Then again.");
            cx.executor().advance_clock(BEHIND_RETRY);
        }
        assert_eq!(shown(cx), "High at six,");

        // Without a daemon that came back, the stored copy is right.
        stores("High");
        read_again(cx);
        assert_eq!(shown(cx), "High");
    }

    /// The stored one has no words: another answer, of thoughts or tools alone, is taken
    /// at once; the beginning of this one, which had its thoughts first, is not.
    #[gpui_kit::test]
    fn an_answer_without_words_is_taken_unless_it_is_the_beginning(cx: &mut TestAppContext) {
        let answer = |body: &str, words: Option<&str>| {
            let thought = MessageBlockDto {
                body: Some(body.into()),
                ..empty_block(MessageBlockKind::Reasoning)
            };
            let content = format!("<think>{body}</think>{}", words.unwrap_or_default());
            let mut answer = message("a1", "assistant", &content);
            answer.blocks = [thought].into_iter().chain(words.map(text_block)).collect();
            chat("c1", vec![message("u1", "user", "hi"), answer])
        };
        for (body, stays) in [("The moon", true), ("No tide table here.", false)] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(answer("The moon pulls.", Some("High at six.")));
            let (store, _) = open(&daemon, "c1", cx);
            cx.run_until_parked();
            daemon.returns::<methods::ChatsGet>(answer(body, None));
            store.update(cx, |s, cx| s.on_reconnected(cx));
            cx.run_until_parked();
            let blocks = store.read_with(cx, |s, _| s.messages()[1].blocks.len());
            assert_eq!(blocks, if stays { 2 } else { 1 }, "{body}");
        }

        // Nor has the one on the page any words yet. The same again is no beginning.
        let thinks = |body: &str| answer(body, None).chat.unwrap().messages.remove(1);
        let shown = thinks("The moon pulls.");
        for (body, begins) in [
            ("The moon", true),
            ("The moon pulls.", false),
            ("The moon pulls. The sea follows.", false),
            ("No tide", false),
        ] {
            let is = only_begins(&thinks(body), &shown.content, &shown.blocks);
            assert_eq!(is, begins, "{body}");
        }
    }

    /// An answer written meanwhile has its own tries for its own stored copy.
    #[gpui_kit::test]
    fn an_answer_kept_whole_takes_no_try_from_the_next(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let stores = |answer: &str| stores(&daemon, answer);
        stores("High at six, low at noon.");
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        stores("High at six,");
        store.update(cx, |s, cx| {
            s.on_reconnected(cx);
            s.on_event(&blocks("c1", "a2", vec![text_block("Then")]), cx);
        });
        for _ in 0..3 {
            cx.run_until_parked();
            cx.executor().advance_clock(BEHIND_RETRY);
        }
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.messages()[1].content, "High at six, low at noon.");
            assert_eq!(s.live.as_ref().map(|l| l.behind), Some(0));
        });
    }

    /// A read that fails in that time is no answer: the chat is read again, without a word
    /// more about it, until the time is over.
    #[gpui_kit::test]
    fn a_read_that_fails_as_the_daemon_comes_back_is_tried_again(cx: &mut TestAppContext) {
        for first in [false, true] {
            let daemon = FakeDaemon::new();
            let stores = |answer: &str| stores(&daemon, answer);
            let fails = || {
                daemon.on::<methods::ChatsGet>(|_| Err(RpcError::internal("starting")));
            };
            let whole = "High at six, low at noon.";
            stores(whole);
            let (store, _) = open(&daemon, "c1", cx);
            cx.run_until_parked();
            let told = std::rc::Rc::new(std::cell::Cell::new(0));
            let _telling = cx.update(|cx| {
                let told = told.clone();
                cx.subscribe(&store, move |_, event: &ChatStoreEvent, _| {
                    if matches!(event, ChatStoreEvent::Failed { .. }) {
                        told.set(told.get() + 1);
                    }
                })
            });
            let shown = |cx: &mut TestAppContext| {
                cx.run_until_parked();
                store.read_with(cx, |s, _| s.messages()[1].content.clone())
            };
            // Half of it comes first, or nothing.
            if !first {
                stores("High at six,");
            } else {
                fails();
            }
            store.update(cx, |s, cx| s.on_reconnected(cx));
            assert_eq!(shown(cx), whole);
            fails();
            for _ in 0..3 {
                cx.executor().advance_clock(BEHIND_RETRY);
                assert_eq!(shown(cx), whole);
            }
            assert_eq!(told.get(), 1, "{first}");
            stores("High at six, low at noon. Then again.");
            cx.executor().advance_clock(BEHIND_RETRY);
            assert_eq!(shown(cx), "High at six, low at noon. Then again.");

            // Not for good: once the time is over nobody asks any more.
            fails();
            store.update(cx, |s, cx| s.on_reconnected(cx));
            let asked = |cx: &mut TestAppContext| {
                cx.run_until_parked();
                daemon.calls::<methods::ChatsGet>().len()
            };
            for _ in 0..WHOLE_FOR.as_millis() / BEHIND_RETRY.as_millis() + 1 {
                asked(cx);
                cx.executor().advance_clock(BEHIND_RETRY);
            }
            let before = asked(cx);
            cx.executor().advance_clock(WHOLE_FOR);
            assert_eq!(asked(cx), before, "{first}");
        }
    }

    /// The return is over after its time, also where nothing answered in it.
    #[gpui_kit::test]
    fn an_answer_shortened_later_is_taken_though_the_return_had_no_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let stores = |answer: &str| stores(&daemon, answer);
        stores("High at six, low at noon.");
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        daemon.once::<methods::ChatsGet>(Err(RpcError::internal("starting")));
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        cx.executor().advance_clock(WHOLE_FOR);
        stores("High at six,");
        store.update(cx, |s, cx| s.on_gap(cx));
        cx.run_until_parked();
        let shown = store.read_with(cx, |s, _| s.messages()[1].content.clone());
        assert_eq!(shown, "High at six,");
    }

    /// A copy with half of the answer between two reads that fail tells nothing new. Once
    /// the daemon comes back again, a failure is told again.
    #[gpui_kit::test]
    fn a_failure_is_told_once_as_the_daemon_comes_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        stores(&daemon, "High at six, low at noon.");
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        let told = std::rc::Rc::new(std::cell::Cell::new(0));
        cx.update(|cx| {
            let told = told.clone();
            cx.subscribe(&store, move |_, event: &ChatStoreEvent, _| {
                if matches!(event, ChatStoreEvent::Failed { .. }) {
                    told.set(told.get() + 1);
                }
            })
            .detach();
        });
        let fails = || Err(RpcError::new(conduit_protocol::ErrorCode::ServerError));
        for back in 1..=2 {
            stores(&daemon, "High at six,");
            daemon.once::<methods::ChatsGet>(fails());
            store.update(cx, |s, cx| s.on_reconnected(cx));
            cx.run_until_parked();
            assert_eq!(told.get(), back);
            let asked = daemon.calls::<methods::ChatsGet>().len();
            cx.executor().advance_clock(BEHIND_RETRY);
            cx.run_until_parked();
            daemon.once::<methods::ChatsGet>(fails());
            cx.executor().advance_clock(BEHIND_RETRY);
            cx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChatsGet>().len(), asked + 2);
            assert_eq!(told.get(), back, "told again after half a copy");
        }
    }
}

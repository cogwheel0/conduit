//! Whether the message that the channel's next one answers is gone. The daemon says so,
//! by the core's rule, once it knows which one that is.

use conduit_protocol::{ChannelAnswerChanged, ChannelAnswering};

use super::*;

impl ChannelStore {
    /// The next message was to answer one that is gone: it answers none.
    pub fn answers_gone(&self) -> bool {
        self.replying_to.is_some() && self.answer_gone == self.replying_to
    }

    /// The channel is shown again over words that answer `chosen`, which was `kept` then.
    /// As it was left, the daemon was told of none.
    pub fn answers_again(
        &mut self,
        kept: Option<DraftAnswerDto>,
        chosen: Option<String>,
        cx: &mut Context<Self>,
    ) {
        (self.kept_answer, self.replying_to) = (kept, chosen);
        if self.replying_to.is_some() {
            self.says_answer(self.replying_to.clone(), cx);
        }
    }

    /// Tells the daemon what the next message answers now. It says at once where that is
    /// gone already.
    pub(super) fn says_answer(&mut self, answer: Option<String>, cx: &mut Context<Self>) {
        self.answer_gone = None;
        let call = self
            .rpc
            .call::<methods::ChannelsAnswering>(&ChannelAnswering {
                channel_id: self.channel_id.clone(),
                message_id: answer,
            });
        // A new connection is told again.
        cx.background_spawn(async move {
            let _ = call.await;
        })
        .detach();
    }

    pub(super) fn answer_told(&mut self, told: &ChannelAnswerChanged, cx: &mut Context<Self>) {
        let id = Some(&told.message_id);
        if told.gone {
            self.answers_none(&told.message_id);
        }
        if self.replying_to.as_ref() == id && self.answers_gone() != told.gone {
            self.answer_gone = id.filter(|_| told.gone).cloned();
            self.changed(cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use conduit_protocol::OkResult;
    use gpui_kit::{Entity, TestAppContext};

    use super::super::tests::{details, message, page};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    type Alone = Rc<RefCell<usize>>;

    fn replying(daemon: &FakeDaemon, cx: &mut TestAppContext) -> (Entity<ChannelStore>, Alone) {
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 10, "a")], true));
        daemon.returns::<methods::ChannelsTyping>(OkResult { ok: true });
        daemon.returns::<methods::ChannelsAnswering>(OkResult { ok: true });
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        let alone = Alone::default();
        let heard = alone.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, event, _| {
                *heard.borrow_mut() += usize::from(*event == ChannelStoreEvent::SentAlone);
            })
            .detach();
        });
        store.update(cx, |s, cx| s.reply_to(Some("m1".into()), cx));
        cx.run_until_parked();
        (store, alone)
    }

    fn told(
        store: &Entity<ChannelStore>,
        channel: &str,
        id: &str,
        gone: bool,
        cx: &mut TestAppContext,
    ) {
        let told = ChannelAnswerChanged {
            channel_id: channel.into(),
            message_id: id.into(),
            gone,
        };
        let event = Event::ChannelsAnswerGone(told);
        // The daemon sends a window only what it asked for.
        assert!(CHANNEL_EVENTS.contains(&event.name()));
        store.update(cx, |s, cx| s.on_event(&event, cx));
        cx.run_until_parked();
    }

    fn said(daemon: &FakeDaemon) -> Vec<Option<String>> {
        let calls = daemon.calls::<methods::ChannelsAnswering>();
        (calls.iter())
            .map(|c| c["messageId"].as_str().map(Into::into))
            .collect()
    }

    fn posts(store: &Entity<ChannelStore>, cx: &mut TestAppContext) {
        store.update(cx, |s, cx| {
            drop(s.post(sending::tests::written("hello", None), "Robin".into(), cx));
            assert!(s.replying_to.is_none() && !s.answers_gone());
        });
    }

    #[gpui_kit::test]
    fn the_daemon_says_whether_it_is_gone(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (store, alone) = replying(&daemon, cx);
        for (channel, id, gone, is) in [
            ("c1", "m2", true, false),
            ("c2", "m1", true, false),
            ("c1", "m1", true, true),
            ("c1", "m2", false, true),
            ("c1", "m1", false, false),
            ("c1", "m1", true, true),
        ] {
            told(&store, channel, id, gone, cx);
            store.read_with(cx, |s, _| {
                assert_eq!(s.answers_gone(), is, "{channel} {id}")
            });
        }
        daemon.returns::<methods::ChannelsPost>(message("m9", 90, "hello"));
        posts(&store, cx);
        cx.run_until_parked();
        let posted = daemon.calls::<methods::ChannelsPost>();
        assert!(posted[0]["replyToId"].is_null());
        // The line over the box had said it.
        assert_eq!(*alone.borrow(), 0);
    }

    /// It is known as long as it is the one: after a new connection, and no longer once it
    /// was sent, taken back, or the channel is left.
    #[gpui_kit::test]
    fn the_daemon_knows_what_is_answered(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (store, _) = replying(&daemon, cx);
        let (m1, m2) = (Some("m1".to_string()), Some("m2".to_string()));
        assert_eq!(said(&daemon), [Some("m1".to_string())]);
        told(&store, "c1", "m1", true, cx);
        store.update(cx, |s, cx| {
            s.on_reconnected(cx);
            // It says so again, if it is.
            assert!(!s.answers_gone());
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.reply_to(m2.clone(), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.reply_to(None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        assert_eq!(said(&daemon), [m1.clone(), m1.clone(), m2, None]);

        store.update(cx, |s, cx| s.reply_to(m1.clone(), cx));
        cx.run_until_parked();
        daemon.returns::<methods::ChannelsPost>(message("m9", 90, "hello"));
        posts(&store, cx);
        cx.run_until_parked();
        assert_eq!(said(&daemon)[4..], [m1.clone(), None]);

        store.update(cx, |s, cx| s.reply_to(m1.clone(), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.close(cx);
            // For the words that are kept.
            assert_eq!(s.replying_to, m1);
        });
        cx.run_until_parked();
        assert_eq!(said(&daemon)[6..], [m1, None]);
    }

    /// It turns out to be gone as the message goes out, which is said once that is sent.
    #[gpui_kit::test]
    fn one_that_answers_none_after_all_is_told(cx: &mut TestAppContext) {
        for (gone, kept, is_told) in [(true, false, 1), (true, true, 0), (false, false, 0)] {
            let daemon = FakeDaemon::new();
            let (store, alone) = replying(&daemon, cx);
            let mut answer = message("m9", 90, "hello");
            answer.reply_to_id = kept.then(|| "m1".into());
            daemon.returns::<methods::ChannelsPost>(answer);
            let held = daemon.hold::<methods::ChannelsPost>();
            posts(&store, cx);
            cx.run_until_parked();
            told(&store, "c1", "m1", gone, cx);
            assert_eq!(*alone.borrow(), 0);
            held.release();
            cx.run_until_parked();
            assert_eq!(*alone.borrow(), is_told, "gone: {gone}, kept: {kept}");
        }
    }

    /// Its post failed, and the server has it: that is said once its message is there, which
    /// the daemon tells of before or after.
    #[gpui_kit::test]
    fn one_found_after_all_is_told(cx: &mut TestAppContext) {
        for named in [true, false] {
            for (gone, kept, comes, is_told) in [
                (true, false, true, 1),
                (true, true, true, 0),
                (false, false, true, 0),
                // Let go of in another window.
                (true, false, false, 0),
            ] {
                let daemon = FakeDaemon::new();
                let (store, alone) = replying(&daemon, cx);
                let mut lost = conduit_daemon::protocol::error("net.connectionFailed", "away");
                if named {
                    lost.args.insert("sendId".into(), "s1".into());
                }
                daemon.once::<methods::ChannelsPost>(Err(lost));
                posts(&store, cx);
                cx.run_until_parked();

                let heard = |upserts: Vec<ChannelMessageDto>, removed: &[&str]| {
                    Event::ChannelsMessage(ChannelMessagesChanged {
                        channel_id: "c1".into(),
                        parent_id: None,
                        upserts,
                        removed: removed.iter().map(|id| id.to_string()).collect(),
                        full: false,
                        has_older: None,
                    })
                };
                let mut its = message("m9", 90, "hello");
                its.mine = true;
                its.reply_to_id = kept.then(|| "m1".into());
                told(&store, "c1", "m1", gone, cx);
                store.update(cx, |s, cx| {
                    s.on_event(&heard(vec![], &["m1", "s1"]), cx);
                    if comes {
                        s.on_event(&heard(vec![its.clone()], &[]), cx);
                        s.on_event(&heard(vec![its], &[]), cx);
                    }
                });
                cx.run_until_parked();
                let case = format!("named: {named}, gone: {gone}, kept: {kept}, comes: {comes}");
                assert_eq!(*alone.borrow(), is_told, "{case}");
                store.read_with(cx, |s, _| {
                    assert_eq!(s.sending.is_empty(), named || comes, "{case}")
                });
            }
        }
    }
}

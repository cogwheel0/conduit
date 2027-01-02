//! The message that the channel's next one answers, and whether it is gone: deleted
//! here, or no longer on the server once the channel's list is without it.

use std::collections::HashSet;

use conduit_protocol::ChannelLinkRef;

use super::*;

#[derive(Default)]
pub(super) struct AnswerGone {
    /// The server's address, which a message is asked for at.
    server: Option<String>,
    /// Deleted here, also while the server is still to say so.
    deleted: HashSet<String>,
    /// The one asked about last, and whether it is gone.
    asked: Option<(String, bool)>,
    /// The one answered was in the list.
    listed: Option<String>,
    _ask: Option<Task<()>>,
}

impl ChannelStore {
    pub fn on_server(&mut self, server: Option<String>, cx: &mut Context<Self>) {
        self.answer_gone.server = server;
        self.follow_answer(cx);
    }

    /// The next message was to answer one that is gone: it answers none.
    pub fn answers_gone(&self) -> bool {
        let gone = &self.answer_gone;
        self.replying_to.as_ref().is_some_and(|id| {
            gone.deleted.contains(id)
                || gone
                    .asked
                    .as_ref()
                    .is_some_and(|(asked, is)| asked == id && *is)
        })
    }

    pub(super) fn deletes(&mut self, id: &str, deleted: bool, cx: &mut Context<Self>) {
        let ids = &mut self.answer_gone.deleted;
        if deleted {
            ids.insert(id.to_string());
        } else {
            ids.remove(id);
        }
        if self.replying_to.as_deref() == Some(id) {
            cx.notify();
        }
    }

    /// Asks for the message answered once the list is without it: it can also be
    /// further up than what was read. Where the server can't say, it is there.
    pub(super) fn follow_answer(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.replying_to.clone().filter(|_| self.loaded) else {
            return;
        };
        let gone = &mut self.answer_gone;
        if self.list.get(&id).is_some() {
            gone.asked = None;
            gone.listed = Some(id);
            return;
        }
        let was_listed = gone.listed.take().as_ref() == Some(&id);
        let asked = gone.asked.as_ref().is_some_and(|(asked, _)| *asked == id);
        if gone.deleted.contains(&id) || asked && !was_listed {
            return;
        }
        let Some(server) = &gone.server else { return };
        let url = format!(
            "{}/channels/{}?thread={id}",
            server.trim_end_matches('/'),
            self.channel_id
        );
        gone.asked = Some((id.clone(), false));
        let call = self
            .rpc
            .call::<methods::ChannelsResolveLink>(&ChannelLinkRef { url });
        gone._ask = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let gone = matches!(call.await, Err(e) if e.code == ErrorCode::NotFound);
                let _ = this.update(cx, |s, cx| {
                    let asked = s.answer_gone.asked.as_mut();
                    if let Some((_, is)) = asked.filter(|(asked, _)| gone && *asked == id) {
                        *is = true;
                        cx.notify();
                    }
                });
            }),
        );
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::OkResult;
    use gpui_kit::{Entity, TestAppContext};

    use super::super::tests::{change, details, message, page};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn replying(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ChannelStore> {
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 10, "a")], true));
        daemon.returns::<methods::ChannelsTyping>(OkResult { ok: true });
        daemon.returns::<methods::ChannelsPost>(message("m9", 90, "hello"));
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_server(Some("https://garden.example.test/".into()), cx);
            s.reply_to(Some("m1".into()), cx);
        });
        store
    }

    fn posts(store: &Entity<ChannelStore>, daemon: &FakeDaemon, cx: &mut TestAppContext) -> String {
        store.update(cx, |s, cx| {
            drop(s.post(sending::tests::written("hello", None), "Robin".into(), cx));
            assert!(s.replying_to.is_none() && !s.answers_gone());
        });
        cx.run_until_parked();
        daemon.calls::<methods::ChannelsPost>()[0]["replyToId"].to_string()
    }

    #[gpui_kit::test]
    fn one_gone_from_the_list_is_asked_for_once(cx: &mut TestAppContext) {
        for (answer, gone) in [
            (Err(RpcError::new(ErrorCode::NotFound)), true),
            (Err(RpcError::new(ErrorCode::ConnectionFailed)), false),
            (Ok(Default::default()), false),
        ] {
            let daemon = FakeDaemon::new();
            let store = replying(&daemon, cx);
            assert!(daemon.calls::<methods::ChannelsResolveLink>().is_empty());
            daemon.once::<methods::ChannelsResolveLink>(answer);
            for other in ["m2", "m3"] {
                let event = change(vec![message(other, 20, "b")], &["m1"]);
                store.update(cx, |s, cx| s.on_event(&Event::ChannelsMessage(event), cx));
                cx.run_until_parked();
            }
            let asked = daemon.calls::<methods::ChannelsResolveLink>();
            assert_eq!(asked.len(), 1);
            assert_eq!(
                asked[0]["url"],
                "https://garden.example.test/channels/c1?thread=m1"
            );
            store.read_with(cx, |s, _| assert_eq!(s.answers_gone(), gone));
            let expected = if gone { "null" } else { "\"m1\"" };
            assert_eq!(posts(&store, &daemon, cx), expected);
        }
    }

    #[gpui_kit::test]
    fn one_deleted_here_is_gone_unless_that_is_refused(cx: &mut TestAppContext) {
        for refused in [false, true] {
            let daemon = FakeDaemon::new();
            let store = replying(&daemon, cx);
            daemon.returns::<methods::ChannelsDeleteMessage>(OkResult { ok: true });
            if refused {
                let error = RpcError::new(ErrorCode::Internal);
                daemon.once::<methods::ChannelsDeleteMessage>(Err(error));
            }
            store.update(cx, |s, cx| {
                s.delete("m1", cx);
                assert!(s.answers_gone());
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(s.answers_gone(), !refused));
            assert!(daemon.calls::<methods::ChannelsResolveLink>().is_empty());
            let expected = if refused { "\"m1\"" } else { "null" };
            assert_eq!(posts(&store, &daemon, cx), expected);
        }
    }
}

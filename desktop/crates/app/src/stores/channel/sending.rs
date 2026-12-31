//! Messages the user sends, on the screen from the press on.
//!
//! The window keeps one itself until `channels.post` answers: the daemon tells
//! no window of the server's copy before that. One that failed stays where it
//! was sent, for Retry, and goes by itself when the daemon finds it on the
//! server after all: the refusal names the id it is then told as gone under.

use std::time::Duration;

use conduit_protocol::{ChannelReplyPreview, ChannelSenderKind, ChannelUser};

use super::*;
use crate::stores::composer::OneShot;

/// The daemon answers a post within its own limits, one after the other: given
/// up on here first, it could be sent and shown as not sent.
const ANSWER: Duration = Duration::from_secs(600);

/// A message written here: what its box held.
#[derive(Clone, Debug)]
pub struct Written {
    pub text: String,
    pub mentions: Vec<ComposerMentionDto>,
    pub files: Vec<conduit_protocol::ChannelFileDto>,
    /// The thread it is for.
    pub parent_id: Option<String>,
    pub used: OneShot,
}

/// A message that wasn't sent, for its box again.
#[derive(Clone, Debug)]
pub struct Unsent {
    pub written: Written,
    /// The message it answered, and how many choices of one there had been
    /// ([`ChannelStore::reply_choices`]).
    pub answers: Option<String>,
    pub choices: u64,
}

#[derive(Clone, Debug)]
pub struct Sending {
    /// As it is shown; its id is this window's.
    pub message: ChannelMessageDto,
    pub failed: bool,
    unsent: Unsent,
    /// The newest message there was as it was written, 0 where there was none: known
    /// at the latest with the first page read.
    there_ms: Option<i64>,
    /// What the daemon calls it, once it failed.
    send_id: Option<String>,
    version: u64,
}

impl Sending {
    /// Where it stands among the messages' times: at the end while it is on its
    /// way, and as long as it isn't known what was there as it was written.
    fn place(&self) -> i64 {
        self.there_ms.filter(|_| self.failed).unwrap_or(i64::MAX)
    }
}

impl ChannelStore {
    /// `channels.post`: shown at the end at once, in the thread of its parent
    /// when it has one, else as an answer to the message being replied to, if
    /// any. The answer is the message where it wasn't sent and this channel is
    /// closed by then: nothing shows it here any more.
    pub fn post(
        &mut self,
        written: Written,
        me: String,
        cx: &mut Context<Self>,
    ) -> futures::channel::oneshot::Receiver<Option<Unsent>> {
        if let Some(stop) = self.pace.sent() {
            self.say_typing(stop, cx);
        }
        let answers = if written.parent_id.is_none() {
            self.replying_to.take()
        } else {
            None
        };
        self.sent_count += 1;
        let id = format!("sending-{}", self.sent_count);
        let mine = (self.list.messages().iter().rev())
            .find(|m| m.mine && m.sender_kind == ChannelSenderKind::User);
        let message = ChannelMessageDto {
            id: id.clone(),
            channel_id: self.channel_id.clone(),
            user: mine.and_then(|m| m.user.clone()).or(Some(ChannelUser {
                id: String::new(),
                name: me,
            })),
            content: written.text.clone(),
            parent_id: written.parent_id.clone(),
            pinned: false,
            reply_count: 0,
            created_at_ms: chrono::Utc::now().timestamp_millis(),
            edited_at_ms: None,
            reactions: vec![],
            mine: true,
            sender_key: mine.map(|m| m.sender_key.clone()).unwrap_or_default(),
            sender_kind: ChannelSenderKind::User,
            display: written.text.clone(),
            files: written.files.clone(),
            app: None,
            reply_to_id: answers.clone(),
            reply_to: answers
                .as_ref()
                .and_then(|a| self.message(a))
                .map(|m| ChannelReplyPreview {
                    name: m.user.as_ref().map(|u| u.name.clone()).unwrap_or_default(),
                    text: m.content.clone(),
                }),
            latest_reply_at_ms: None,
        };
        let there_ms = self.newest(written.parent_id.as_ref());
        self.sending.push(Sending {
            message,
            failed: false,
            unsent: Unsent {
                written,
                answers,
                choices: self.reply_choices,
            },
            there_ms,
            send_id: None,
            version: 0,
        });
        self.send(id, cx)
    }

    /// Retry on message `id`, which wasn't sent: it goes to the end. The daemon
    /// knows it by its words, and asks the server for it first.
    pub fn send_again(
        &mut self,
        id: &str,
        cx: &mut Context<Self>,
    ) -> Option<futures::channel::oneshot::Receiver<Option<Unsent>>> {
        let at = (self.sending.iter()).position(|s| s.message.id == id && s.failed)?;
        let mut again = self.sending.remove(at);
        again.failed = false;
        again.send_id = None;
        self.sending.push(again);
        Some(self.send(id.to_string(), cx))
    }

    fn send(
        &mut self,
        id: String,
        cx: &mut Context<Self>,
    ) -> futures::channel::oneshot::Receiver<Option<Unsent>> {
        let (back, unsent) = futures::channel::oneshot::channel();
        let Some(sending) = self.sending.iter().find(|s| s.message.id == id) else {
            return unsent;
        };
        let Unsent {
            written, answers, ..
        } = sending.unsent.clone();
        let call = self.rpc.call_with_timeout::<methods::ChannelsPost>(
            &ChannelPost {
                channel_id: self.channel_id.clone(),
                content: written.text,
                parent_id: written.parent_id,
                mentions: written.mentions,
                files: written.files,
                reply_to_id: answers,
            },
            ANSWER,
        );
        let task = cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                let _ = back.send(s.answered(&id, result, cx));
            });
        });
        self.keep(task);
        self.touch(cx);
        cx.emit(ChannelStoreEvent::Posted);
        unsent
    }

    fn answered(
        &mut self,
        id: &str,
        result: Result<ChannelMessageDto, RpcError>,
        cx: &mut Context<Self>,
    ) -> Option<Unsent> {
        let at = self.sending.iter().position(|s| s.message.id == id)?;
        let unsent = match result {
            Ok(message) => {
                let sent = self.sending.remove(at);
                // In the same step, so that it is there once.
                match &sent.unsent.written.parent_id {
                    None => self.list.upsert(message),
                    Some(parent) => {
                        if let Some(t) = self.thread.as_mut().filter(|t| &t.parent_id == parent) {
                            t.list.upsert(message);
                        }
                    }
                }
                None
            }
            Err(e) => {
                log::warn!("channels.post: {e}");
                if self.closed {
                    Some(self.sending.remove(at).unsent)
                } else {
                    self.sending[at].failed = true;
                    self.sending[at].send_id = e.args.get("sendId").cloned();
                    None
                }
            }
        };
        self.touch(cx);
        unsent
    }

    /// The first page of the channel, or of the thread `parent`, is there, and nothing
    /// heard since: what was written before it stands behind its newest message, and
    /// what is written later behind that.
    pub(super) fn place_unsent(&mut self, parent: Option<&String>) {
        let newest = self.newest(parent).unwrap_or(0);
        for s in &mut self.sending {
            if s.unsent.written.parent_id.as_ref() == parent {
                s.there_ms.get_or_insert(newest);
            }
        }
    }

    /// Lets go of message `id`, which wasn't sent.
    pub fn drop_unsent(&mut self, id: &str, cx: &mut Context<Self>) {
        self.sending.retain(|s| s.message.id != id || !s.failed);
        self.touch(cx);
    }

    /// The channel closes: those that weren't sent go back to their boxes.
    pub(super) fn take_unsent(&mut self) -> Vec<Unsent> {
        let (failed, out) = (self.sending.drain(..)).partition(|s: &Sending| s.failed);
        self.sending = out;
        failed.into_iter().map(|s: Sending| s.unsent).collect()
    }

    /// The daemon says that messages went: one that wasn't sent is there after
    /// all, under its own id.
    pub(super) fn found(&mut self, change: &ChannelMessagesChanged) {
        self.sending
            .retain(|s| (s.send_id.as_ref()).is_none_or(|id| !change.removed.contains(id)));
    }

    /// The message shown under `id` while the server doesn't have it.
    pub fn sending(&self, id: &str) -> Option<&Sending> {
        self.sending.iter().find(|s| s.message.id == id)
    }

    /// The messages of the channel, or of the open thread `parent`, with those on
    /// their way at the end, and those that weren't sent where they were.
    pub fn shown(&self, parent: Option<&String>) -> Vec<ChannelMessageDto> {
        let mut all = match (parent, &self.thread) {
            (None, _) => self.list.messages().to_vec(),
            (Some(p), Some(t)) if &t.parent_id == p => t.list.messages().to_vec(),
            _ => vec![],
        };
        let held = all.len();
        for s in &self.sending {
            if s.unsent.written.parent_id.as_ref() != parent {
                continue;
            }
            // Behind the ones it was sent after, its own included.
            let behind = |m: &ChannelMessageDto| {
                self.sending(&m.id).map_or(m.created_at_ms, Sending::place) <= s.place()
            };
            let at = all.iter().position(|m| !behind(m)).unwrap_or(all.len());
            all.insert(at, s.message.clone());
        }
        debug_assert!(all.len() >= held);
        all
    }

    /// The version of the message shown under `id`.
    pub fn version_of(&self, id: &str, parent: Option<&String>) -> u64 {
        match (self.sending(id), parent, &self.thread) {
            (Some(s), ..) => s.version,
            (None, None, _) => self.list.version(id),
            (None, Some(_), Some(t)) => t.list.version(id),
            (None, Some(_), None) => 0,
        }
    }

    /// The time of the newest message of the channel, or of the thread `parent`: 0
    /// where there is none, and `None` before that is known.
    fn newest(&self, parent: Option<&String>) -> Option<i64> {
        let (list, read) = match parent {
            None => (&self.list, self.loaded && self.failed.is_none()),
            Some(p) => {
                let t = (self.thread.as_ref()).filter(|t| &t.parent_id == p)?;
                (&t.list, !t.loading && t.failed.is_none())
            }
        };
        let newest = list.messages().last().map(|m| m.created_at_ms);
        newest.or(read.then_some(0))
    }

    fn touch(&mut self, cx: &mut Context<Self>) {
        self.changed(cx);
        for s in &mut self.sending {
            s.version = self.revision;
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use gpui_kit::{Entity, TestAppContext};

    use super::super::tests::{details, message, page};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    pub fn written(text: &str, parent: Option<&str>) -> Written {
        Written {
            text: text.into(),
            mentions: vec![],
            files: vec![],
            parent_id: parent.map(Into::into),
            used: OneShot::default(),
        }
    }

    fn refusal(send_id: &str) -> RpcError {
        let mut e = conduit_daemon::protocol::error("net.connectionFailed", "away");
        e.args.insert("sendId".into(), send_id.into());
        e
    }

    fn told(upserts: Vec<ChannelMessageDto>, removed: &[&str]) -> Event {
        Event::ChannelsMessage(ChannelMessagesChanged {
            channel_id: "c1".into(),
            parent_id: None,
            upserts,
            removed: removed.iter().map(|id| id.to_string()).collect(),
            full: false,
            has_older: None,
        })
    }

    /// Oldest first: `…` one on its way, `!` one that wasn't sent.
    fn shown(store: &Entity<ChannelStore>, cx: &mut TestAppContext) -> Vec<String> {
        store.read_with(cx, |s, _| {
            let mark = |id: &str| match s.sending(id) {
                None => "",
                Some(s) if s.failed => "!",
                Some(_) => "…",
            };
            let all = s.shown(None);
            all.iter()
                .map(|m| format!("{}{}", m.content, mark(&m.id)))
                .collect()
        })
    }

    fn open(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ChannelStore> {
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 10, "Tide?")], false));
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        store
    }

    fn post(store: &Entity<ChannelStore>, text: &str, cx: &mut TestAppContext) {
        store.update(cx, |s, cx| {
            drop(s.post(written(text, None), "Robin".into(), cx))
        });
    }

    #[gpui_kit::test]
    fn a_message_shows_as_it_is_sent_and_once_when_it_is_there(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        daemon.returns::<methods::ChannelsPost>(message("m2", 20, "At six"));
        let answer = daemon.hold::<methods::ChannelsPost>();
        post(&store, "At six", cx);
        assert_eq!(shown(&store, cx), ["Tide?", "At six…"]);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "At six…"]);
        answer.release();
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "At six"]);
        // The daemon tells of it after its answer.
        store.update(cx, |s, cx| {
            s.on_event(&told(vec![message("m2", 20, "At six")], &[]), cx)
        });
        assert_eq!(shown(&store, cx), ["Tide?", "At six"]);
    }

    #[gpui_kit::test]
    fn one_that_was_not_sent_stays_where_it_was_until_retry(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        daemon.once::<methods::ChannelsPost>(Err(refusal("s1")));
        daemon.once::<methods::ChannelsPost>(Ok(message("m2", 20, "Two")));
        post(&store, "One", cx);
        cx.run_until_parked();
        post(&store, "Two", cx);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "One!", "Two"]);

        daemon.returns::<methods::ChannelsPost>(message("m3", 30, "One"));
        let id = store.read_with(cx, |s, _| s.shown(None)[1].id.clone());
        store.update(cx, |s, cx| drop(s.send_again(&id, cx)));
        assert_eq!(shown(&store, cx), ["Tide?", "Two", "One…"]);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "Two", "One"]);
        assert_eq!(daemon.calls::<methods::ChannelsPost>().len(), 3);
    }

    /// Written before the channel's messages were there: it stands at the end of
    /// them, not out of sight before the first.
    #[gpui_kit::test]
    fn one_not_sent_before_the_list_was_there_stands_at_its_end(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.returns::<methods::ChannelsMessages>(page(
            vec![message("m2", 20, "At six"), message("m1", 10, "Tide?")],
            false,
        ));
        let list = daemon.hold::<methods::ChannelsMessages>();
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        for id in ["s1", "s2"] {
            daemon.once::<methods::ChannelsPost>(Err(refusal(id)));
            post(&store, id, cx);
            cx.run_until_parked();
        }
        assert_eq!(shown(&store, cx), ["s1!", "s2!"]);
        list.release();
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "At six", "s1!", "s2!"]);
        // What is written from then on comes after them.
        store.update(cx, |s, cx| {
            s.on_event(&told(vec![message("m3", 30, "Later")], &[]), cx)
        });
        assert_eq!(
            shown(&store, cx),
            ["Tide?", "At six", "s1!", "s2!", "Later"]
        );
    }

    /// Written before the first page: it stands behind what that has, also when that is
    /// nothing, and before what comes later, also when that is heard during the read or
    /// before the refusal.
    #[gpui_kit::test]
    fn one_written_before_the_first_page_stands_before_what_comes_later(cx: &mut TestAppContext) {
        for first in [vec![], vec![message("m1", 10, "Tide?")]] {
            for refused_late in [false, true] {
                let daemon = FakeDaemon::new();
                daemon.returns::<methods::ChannelsOpen>(details("c1"));
                daemon.returns::<methods::ChannelsMessages>(page(first.clone(), false));
                let list = daemon.hold::<methods::ChannelsMessages>();
                let rpc = daemon.rpc();
                let store =
                    cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
                cx.run_until_parked();
                daemon.once::<methods::ChannelsPost>(Err(refusal("s1")));
                let answer = daemon.hold::<methods::ChannelsPost>();
                post(&store, "One", cx);
                cx.run_until_parked();
                let mut answer = Some(answer);
                if !refused_late {
                    drop(answer.take());
                    cx.run_until_parked();
                }
                store.update(cx, |s, cx| {
                    s.on_event(&told(vec![message("m3", 30, "Later")], &[]), cx)
                });
                list.release();
                cx.run_until_parked();
                drop(answer);
                cx.run_until_parked();
                let mut all: Vec<&str> = first.iter().map(|m| m.content.as_str()).collect();
                all.extend(["One!", "Later"]);
                assert_eq!(shown(&store, cx), all, "refused late: {refused_late}");
            }
        }
    }

    /// Its answer was lost, and the server has it: the daemon names it.
    #[gpui_kit::test]
    fn one_found_on_the_server_after_all_takes_the_place_of_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        for id in ["s1", "s2"] {
            daemon.once::<methods::ChannelsPost>(Err(refusal(id)));
            post(&store, "Same words", cx);
            cx.run_until_parked();
        }
        store.update(cx, |s, cx| {
            s.on_event(&told(vec![message("m2", 20, "Same words")], &[]), cx);
            s.on_event(&told(vec![], &["s1"]), cx);
        });
        assert_eq!(shown(&store, cx), ["Tide?", "Same words!", "Same words"]);
    }
}

//! Messages the user sends, on the screen from the press on.
//!
//! The window keeps one itself until `channels.post` answers: the daemon tells
//! no window of the server's copy before that. One that failed stays where it
//! was sent, for Retry, and goes by itself when the daemon finds it on the
//! server after all: the refusal names the id it is then told as gone under.
//!
//! The daemon stores those, and tells of them with the newest page, also after a
//! restart. One that never reached it is this window's alone, which keeps it while
//! something else is shown.

use std::time::Duration;

use conduit_protocol::{
    ChannelFileDto, ChannelMessageRef, ChannelReplyPreview, ChannelSenderKind, ChannelUnsentDto,
    ChannelUser,
};

use super::*;
use crate::stores::composer::wire_text;

/// The daemon answers a post within its own limits, one after the other: given
/// up on here first, it could be sent and shown as not sent.
const ANSWER: Duration = Duration::from_secs(600);

/// A message written here: what its box held.
#[derive(Clone, Debug)]
pub struct Written {
    pub text: String,
    pub mentions: Vec<ComposerMentionDto>,
    pub files: Vec<ChannelFileDto>,
    /// The thread it is for.
    pub parent_id: Option<String>,
}

#[derive(Clone, Debug)]
pub struct Sending {
    /// As it is shown; its id is this window's.
    pub message: ChannelMessageDto,
    pub failed: bool,
    written: Written,
    /// Its words as the daemon and the server have them, who is mentioned among them.
    sent: String,
    /// The message it answers.
    answers: Option<String>,
    /// That is gone, as the daemon said since it was written.
    answers_none: bool,
    /// The newest message there was as it was written, 0 where there was none: known
    /// at the latest with the first page read.
    there_ms: Option<i64>,
    /// What the daemon calls it, once it failed.
    send_id: Option<String>,
    /// The server can have it only as a later message than this.
    since_ms: i64,
    /// What others became: it is none of these.
    others: Vec<String>,
    version: u64,
}

impl Sending {
    /// One that the daemon keeps: nobody knows whether the server has it.
    fn kept(unsent: ChannelUnsentDto) -> Self {
        let ChannelUnsentDto { message, after_ms } = unsent;
        Self {
            sent: message.content.clone(),
            written: Written {
                // With its mentions written out.
                text: message.content.clone(),
                mentions: vec![],
                files: message.files.clone(),
                parent_id: message.parent_id.clone(),
            },
            answers: message.reply_to_id.clone(),
            answers_none: false,
            send_id: Some(message.id.clone()),
            since_ms: since(after_ms, message.created_at_ms),
            others: vec![],
            there_ms: after_ms,
            failed: true,
            version: 0,
            message,
        }
    }

    /// Whether it answers `reply_to` as the server has it: what it was written to answer,
    /// or nothing once that isn't in `list` any more, as the daemon then sends it as an
    /// ordinary message.
    fn can_answer(&self, reply_to: Option<&String>, list: &MessageList) -> bool {
        let is_gone = || (self.answers.as_ref()).is_some_and(|id| list.get(id).is_none());
        self.answers.as_ref() == reply_to || reply_to.is_none() && is_gone()
    }

    /// Whether the daemon can mean this one with `other`, which it gave no name.
    fn is(&self, other: &Sending, list: &MessageList) -> bool {
        self.failed
            && self.send_id.is_none()
            && self.message.created_at_ms <= other.message.created_at_ms
            && self.written.parent_id == other.written.parent_id
            && self.can_answer(other.answers.as_ref(), list)
            && self.says_as(&other.sent, &other.written.files)
    }

    /// Whether `sent` and `files` are its words and files. Not by what is drawn: two
    /// people can have one name.
    fn says_as(&self, sent: &str, files: &[ChannelFileDto]) -> bool {
        let own = self.written.files.iter().map(|f| &f.id);
        own.eq(files.iter().map(|f| &f.id)) && self.sent.trim() == sent.trim()
    }

    /// Whether the server's `message`, of the same place, can be this one.
    fn can_be(&self, message: &ChannelMessageDto, list: &MessageList) -> bool {
        self.can_answer(message.reply_to_id.as_ref(), list) && self.is_said_by(message)
    }

    /// The same, whatever that answers.
    fn is_said_by(&self, message: &ChannelMessageDto) -> bool {
        message.mine
            && message.sender_kind == ChannelSenderKind::User
            && message.created_at_ms > self.since_ms
            && !self.others.contains(&message.id)
            && self.says_as(&message.content, &message.files)
    }

    /// Where it stands among the messages' times: at the end while it is on its
    /// way, and as long as it isn't known what was there as it was written.
    fn place(&self) -> i64 {
        self.there_ms.filter(|_| self.failed).unwrap_or(i64::MAX)
    }
}

/// The newest message there was as one was written at `at_ms`; where that isn't known,
/// a little before it, as the server's clock can be another.
fn since(there_ms: Option<i64>, at_ms: i64) -> i64 {
    there_ms.unwrap_or_else(|| at_ms.saturating_sub(60_000))
}

impl ChannelStore {
    /// `channels.post`: shown at the end at once, in the thread of its parent
    /// when it has one, else as an answer to the message being replied to, if
    /// any. The answer is the message where it wasn't sent and this channel is
    /// closed by then: who shows the channel next has it ([`Self::take_back`]).
    pub fn post(
        &mut self,
        written: Written,
        me: String,
        cx: &mut Context<Self>,
    ) -> futures::channel::oneshot::Receiver<Option<Sending>> {
        if let Some(stop) = self.pace.sent() {
            self.say_typing(stop, cx);
        }
        let gone = self.answers_gone();
        let answered = (written.parent_id.is_none())
            .then(|| self.replying_to.take())
            .flatten();
        let replied = answered.is_some();
        let answers = answered.filter(|_| !gone);
        // From here on a message with their words can be this one.
        self.found_alone.clear();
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
                })
                .or_else(|| {
                    let kept = self.kept_answer.as_ref();
                    kept.filter(|a| Some(&a.id) == answers.as_ref())
                        .map(|a| ChannelReplyPreview {
                            name: a.name.clone(),
                            text: a.text.clone(),
                        })
                }),
            latest_reply_at_ms: None,
        };
        let there_ms = self.newest(written.parent_id.as_ref());
        self.sending.push(Sending {
            since_ms: since(there_ms, message.created_at_ms),
            others: vec![],
            message,
            failed: false,
            sent: wire_text(&written.text, &written.mentions),
            written,
            answers,
            answers_none: false,
            there_ms,
            send_id: None,
            version: 0,
        });
        let unsent = self.send(id, cx);
        if replied {
            self.says_answer(None, cx);
        }
        unsent
    }

    /// Message `id` is gone: those that were to answer it answer none.
    pub(super) fn answers_none(&mut self, id: &str) {
        for s in &mut self.sending {
            s.answers_none |= s.answers.as_deref() == Some(id);
        }
    }

    /// Retry on message `id`, which wasn't sent: it goes to the end. The daemon
    /// knows it by its words, and asks the server for it first.
    pub fn send_again(
        &mut self,
        id: &str,
        cx: &mut Context<Self>,
    ) -> Option<futures::channel::oneshot::Receiver<Option<Sending>>> {
        let at = (self.sending.iter()).position(|s| s.message.id == id && s.failed)?;
        // As in `post`.
        self.found_alone.clear();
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
    ) -> futures::channel::oneshot::Receiver<Option<Sending>> {
        let (back, unsent) = futures::channel::oneshot::channel();
        let Some(sending) = self.sending.iter().find(|s| s.message.id == id) else {
            return unsent;
        };
        let (written, answers) = (sending.written.clone(), sending.answers.clone());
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
    ) -> Option<Sending> {
        let at = self.sending.iter().position(|s| s.message.id == id)?;
        let unsent = match result {
            Ok(message) => {
                let sent = self.sending.remove(at);
                if sent.answers_none && message.reply_to_id.is_none() {
                    cx.emit(ChannelStoreEvent::SentAlone);
                }
                for other in &mut self.sending {
                    other.others.push(message.id.clone());
                }
                // In the same step, so that it is there once.
                match &sent.written.parent_id {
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
                self.sending[at].failed = true;
                self.sending[at].send_id = e.args.get("sendId").cloned();
                let closed = self.closed.then(|| self.sending.remove(at));
                self.find_unnamed();
                closed
            }
        };
        self.touch(cx);
        unsent
    }

    /// The time of the newest message of the page just read, before what was heard
    /// meanwhile comes to it.
    pub(super) fn newest_read(&self, parent: Option<&String>) -> i64 {
        self.newest(parent).unwrap_or(0)
    }

    /// The first page of the channel, or of the thread `parent`, is there, its newest
    /// message made at `newest`: what was written before it stands behind that, and what
    /// is written later behind that.
    pub(super) fn place_unsent(&mut self, parent: Option<&String>, newest: i64) {
        for s in &mut self.sending {
            if s.written.parent_id.as_ref() == parent {
                s.there_ms.get_or_insert(newest);
            }
        }
    }

    /// What the daemon keeps unsent of the channel, or of the thread `parent`. It knows
    /// best what became of those it has named; those it never heard of stay.
    pub(super) fn adopt_unsent(&mut self, parent: Option<&String>, kept: Vec<ChannelUnsentDto>) {
        let named: Vec<String> = kept.iter().map(|u| u.message.id.clone()).collect();
        self.takes_found(|s| {
            s.written.parent_id.as_ref() == parent
                && s.failed
                && (s.send_id.as_ref()).is_some_and(|id| !named.contains(id))
        });
        let mut left = vec![];
        for unsent in kept {
            let unsent = Sending::kept(unsent);
            if self.sending.iter().any(|s| s.send_id == unsent.send_id) {
                continue;
            }
            match self.sending.iter_mut().find(|s| s.is(&unsent, &self.list)) {
                Some(own) => own.send_id = unsent.send_id,
                None => left.push(unsent),
            }
        }
        self.sending.splice(0..0, left);
        self.find_unnamed();
    }

    /// One that wasn't sent, and that the daemon gave no name, goes where the messages
    /// have it: nobody will tell of it, and Retry would send it twice. Not while another
    /// with its words is on its way, whose message that can be.
    pub(super) fn find_unnamed(&mut self) {
        let out: Vec<Sending> = (self.sending.iter().filter(|s| !s.failed).cloned()).collect();
        let mut found: Vec<String> = vec![];
        let found_alone = &mut self.found_alone;
        self.sending.retain(|s| {
            if !s.failed
                || s.send_id.is_some()
                || out.iter().any(|o| s.says_as(&o.sent, &o.written.files))
            {
                return true;
            }
            let there = match (&s.written.parent_id, &self.thread) {
                (None, _) => self.list.messages(),
                (Some(p), Some(t)) if &t.parent_id == p => t.list.messages(),
                _ => return true,
            };
            let its = there
                .iter()
                .find(|m| !found.contains(&m.id) && s.can_be(m, &self.list));
            found.extend(its.map(|m| m.id.clone()));
            if its.is_some() && s.answers_none {
                found_alone.push(s.clone());
            }
            its.is_none()
        });
        // Each message is one of them, also once another could be it, too.
        for s in &mut self.sending {
            s.others.extend(found.iter().cloned());
        }
    }

    /// The channel, or its thread `parent`, can't be read: the daemon tells what it
    /// keeps unsent there.
    pub(super) fn read_unsent(&mut self, parent: Option<String>, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::ChannelsUnsent>(&ChannelMessagesQuery {
                channel_id: self.channel_id.clone(),
                parent_id: parent.clone(),
                older: false,
            });
        let task = cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                Ok(page) => {
                    s.adopt_unsent(parent.as_ref(), page.unsent);
                    s.touch(cx);
                }
                Err(e) => log::warn!("channels.unsent: {e}"),
            });
        });
        self.keep(task);
    }

    /// Lets go of message `id`, which wasn't sent. It is back where the daemon
    /// couldn't delete it.
    pub fn drop_unsent(&mut self, id: &str, cx: &mut Context<Self>) {
        let Some(at) = (self.sending.iter()).position(|s| s.message.id == id && s.failed) else {
            return;
        };
        let dropped = self.sending.remove(at);
        // It keeps one it has named, and would bring it back.
        if let Some(message_id) = dropped.send_id.clone() {
            let call = self
                .rpc
                .call::<methods::ChannelsDropUnsent>(&ChannelMessageRef {
                    channel_id: self.channel_id.clone(),
                    message_id,
                });
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let Err(e) = call.await else { return };
                log::warn!("channels.dropUnsent: {e}");
                let _ = this.update(cx, |s, cx| {
                    if !s.sending.iter().any(|s| s.send_id == dropped.send_id) {
                        s.sending.insert(at.min(s.sending.len()), dropped);
                        s.touch(cx);
                    }
                });
            })
            .detach();
        }
        self.touch(cx);
    }

    /// The channel closes: those that weren't sent, for when it is shown again.
    pub(super) fn take_unsent(&mut self) -> Vec<Sending> {
        let (failed, out) = (self.sending.drain(..)).partition(|s: &Sending| s.failed);
        self.sending = out;
        failed
    }

    /// Those that weren't sent while the channel was shown before, or since.
    pub fn take_back(&mut self, unsent: Vec<Sending>, cx: &mut Context<Self>) {
        if unsent.is_empty() {
            return;
        }
        for mut unsent in unsent {
            if unsent.send_id.is_some() && self.sending.iter().any(|s| s.send_id == unsent.send_id)
            {
                continue;
            }
            // Another store counted it.
            self.sent_count += 1;
            unsent.message.id = format!("sending-{}", self.sent_count);
            self.sending.push(unsent);
        }
        self.find_unnamed();
        self.touch(cx);
    }

    /// The daemon says that messages went: one that wasn't sent is there after
    /// all, under its own id.
    pub(super) fn found(&mut self, change: &ChannelMessagesChanged) {
        self.takes_found(|s| (s.send_id.as_ref()).is_some_and(|id| change.removed.contains(id)));
    }

    /// Takes those out that are on the server after all.
    fn takes_found(&mut self, is_found: impl Fn(&Sending) -> bool) {
        let (found, left) = self.sending.drain(..).partition(is_found);
        self.sending = left;
        let found: Vec<Sending> = found;
        self.found_alone
            .extend(found.into_iter().filter(|s| s.answers_none));
    }

    /// Says of those found that one went out as an ordinary message, once that is among
    /// the messages: the daemon tells of it after, and one let go of in another window
    /// has none.
    pub(super) fn tell_found_alone(&mut self, cx: &mut Context<Self>) {
        let mut waiting = std::mem::take(&mut self.found_alone);
        waiting.retain(|s| {
            let messages = self.list.messages();
            let its = messages.iter().find(|m| s.is_said_by(m));
            if its.is_some_and(|m| m.reply_to_id.is_none()) {
                cx.emit(ChannelStoreEvent::SentAlone);
            }
            its.is_none()
        });
        self.found_alone = waiting;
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
            if s.written.parent_id.as_ref() != parent {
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
        // By the time it answers, both have failed.
        daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
            unsent: vec![kept("s1", "s1", 50, None), kept("s2", "s2", 51, None)],
            ..page(
                vec![message("m2", 20, "At six"), message("m1", 10, "Tide?")],
                false,
            )
        });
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

    fn kept(id: &str, text: &str, at: i64, after_ms: Option<i64>) -> ChannelUnsentDto {
        let mut message = message(id, at, text);
        message.mine = true;
        ChannelUnsentDto { message, after_ms }
    }

    /// What an earlier run left stands behind what was there then. It goes out as it was
    /// written, or is let go of, and the daemon hears of that.
    #[gpui_kit::test]
    fn what_the_daemon_kept_is_there_and_can_go_out_or_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        daemon.once::<methods::ChannelsDropUnsent>(Err(conduit_daemon::protocol::error(
            "internal",
            "not deleted",
        )));
        daemon.once::<methods::ChannelsDropUnsent>(Ok(conduit_protocol::OkResult { ok: true }));
        daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
            unsent: vec![
                kept("s1", "For <@U:u2|Juniper>", 50, Some(10)),
                kept("s2", "Two", 51, Some(10)),
                kept("s3", "Nobody knew", 52, None),
            ],
            ..page(
                vec![message("m2", 20, "Six"), message("m1", 10, "Tide?")],
                false,
            )
        });
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        let all = [
            "Tide?",
            "For <@U:u2|Juniper>!",
            "Two!",
            "Six",
            // Written before anything was known: behind what the first page has.
            "Nobody knew!",
        ];
        assert_eq!(shown(&store, cx), all);
        assert!(daemon.calls::<methods::ChannelsPost>().is_empty());
        // Read once more, they are there once.
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), all);

        store.update(cx, |s, cx| s.drop_unsent("s2", cx));
        assert!(!shown(&store, cx).contains(&"Two!".to_string()));
        cx.run_until_parked();
        // The daemon couldn't.
        assert_eq!(shown(&store, cx), all);

        store.update(cx, |s, cx| s.drop_unsent("s2", cx));
        cx.run_until_parked();
        let dropped = daemon.calls::<methods::ChannelsDropUnsent>();
        assert_eq!(dropped.len(), 2);
        assert_eq!(dropped[1]["messageId"], "s2");

        daemon.returns::<methods::ChannelsPost>(message("m3", 60, "For Juniper"));
        store.update(cx, |s, cx| drop(s.send_again("s1", cx)));
        cx.run_until_parked();
        let post = daemon.calls::<methods::ChannelsPost>().pop().unwrap();
        assert_eq!(post["content"], "For <@U:u2|Juniper>");
        assert_eq!(
            shown(&store, cx),
            ["Tide?", "Six", "Nobody knew!", "For Juniper"]
        );
    }

    /// A start without a connection: what an earlier run left is there all the same, in
    /// the channel and in a thread, and once when the channel can be read.
    #[gpui_kit::test]
    fn what_was_kept_is_there_while_the_channel_cant_be_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        let away = || conduit_daemon::protocol::error("net.connectionFailed", "away");
        daemon.on::<methods::ChannelsMessages>(move |_| Err(away()));
        daemon.on::<methods::ChannelsUnsent>(|query| {
            let unsent = match query["parentId"].as_str() {
                None => kept("s1", "One", 50, Some(10)),
                Some(parent) => {
                    let mut unsent = kept("s2", "In the thread", 51, None);
                    unsent.message.parent_id = Some(parent.into());
                    unsent
                }
            };
            let page = ChannelMessages {
                unsent: vec![unsent],
                ..page(vec![], false)
            };
            Ok(serde_json::to_value(page).unwrap())
        });
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["One!"]);
        store.update(cx, |s, cx| s.open_thread(Some("m1".into()), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.failed.is_some());
            let thread = s.shown(Some(&"m1".to_string()));
            assert_eq!(thread.len(), 1);
            assert_eq!(thread[0].content, "In the thread");
        });
        daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
            unsent: vec![kept("s1", "One", 50, Some(10))],
            ..page(
                vec![message("m2", 20, "Six"), message("m1", 10, "Tide?")],
                false,
            )
        });
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "One!", "Six"]);
    }

    /// The daemon went away over a message: the window has it as its own, and the daemon,
    /// once it is there again, too. One it never heard of stays.
    #[gpui_kit::test]
    fn one_that_both_have_is_there_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        for text in ["Stored", "Never heard"] {
            daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "gone",
            )));
            post(&store, text, cx);
            cx.run_until_parked();
        }
        daemon.once::<methods::ChannelsPost>(Err(refusal("s9")));
        post(&store, "Let go of elsewhere", cx);
        cx.run_until_parked();
        daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
            unsent: vec![kept("s1", "Stored", i64::MAX, Some(10))],
            ..page(vec![message("m1", 10, "Tide?")], false)
        });
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), ["Tide?", "Stored!", "Never heard!"]);
        store.update(cx, |s, cx| {
            s.on_event(&told(vec![message("m2", 20, "Stored")], &["s1"]), cx)
        });
        assert_eq!(shown(&store, cx), ["Tide?", "Never heard!", "Stored"]);
    }

    /// The daemon went away over a message, and the server has it: it stands there once,
    /// however that comes out, and no older or other one of the same words counts.
    #[gpui_kit::test]
    fn one_without_a_name_goes_where_the_messages_have_it(cx: &mut TestAppContext) {
        let mine = |id: &str, at: i64, text: &str| {
            let mut message = message(id, at, text);
            message.mine = true;
            message
        };
        let gone = || conduit_daemon::protocol::error("rpc.timeout", "gone");
        for told_by_event in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChannelsOpen>(details("c1"));
            let first = vec![mine("m1", 10, "Yes")];
            daemon.returns::<methods::ChannelsMessages>(page(first.clone(), false));
            let rpc = daemon.rpc();
            let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
            cx.run_until_parked();
            daemon.once::<methods::ChannelsPost>(Err(gone()));
            post(&store, "Yes", cx);
            cx.run_until_parked();
            store.update(cx, |s, cx| s.fetch(cx));
            cx.run_until_parked();
            assert_eq!(shown(&store, cx), ["Yes", "Yes!"], "an older one");
            store.update(cx, |s, cx| {
                s.on_event(&told(vec![message("m2", 20, "Yes")], &[]), cx)
            });
            assert_eq!(shown(&store, cx), ["Yes", "Yes!", "Yes"], "somebody else's");

            let its = mine("m3", 30, "Yes");
            if told_by_event {
                store.update(cx, |s, cx| s.on_event(&told(vec![its], &[]), cx));
            } else {
                let now = vec![its, message("m2", 20, "Yes"), first[0].clone()];
                daemon.returns::<methods::ChannelsMessages>(page(now, false));
                store.update(cx, |s, cx| s.fetch(cx));
                cx.run_until_parked();
            }
            assert_eq!(shown(&store, cx), ["Yes", "Yes", "Yes"]);
        }
    }

    /// One that answers a message which is gone by now: the daemon sent it as an ordinary
    /// one, or keeps it as that. It stands there once, and Retry doesn't send it again.
    #[gpui_kit::test]
    fn an_answer_without_a_name_goes_where_it_is_an_ordinary_message(cx: &mut TestAppContext) {
        for way in ["a page", "events", "the daemon kept it"] {
            let daemon = FakeDaemon::new();
            let store = open(&daemon, cx);
            daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "gone",
            )));
            store.update(cx, |s, cx| s.reply_to(Some("m1".into()), cx));
            post(&store, "At six", cx);
            cx.run_until_parked();
            let asked = daemon.calls::<methods::ChannelsPost>();
            assert_eq!(asked[0]["replyToId"], "m1");

            let mut its = message("m2", 20, "At six");
            its.mine = true;
            let expected = if way == "events" {
                store.update(cx, |s, cx| s.on_event(&told(vec![its], &[]), cx));
                let both = ["Tide?", "At six!", "At six"];
                assert_eq!(shown(&store, cx), both, "what it answers is there");
                store.update(cx, |s, cx| s.on_event(&told(vec![], &["m1"]), cx));
                "At six"
            } else {
                let is_kept = way != "a page";
                daemon.returns::<methods::ChannelsMessages>(match is_kept {
                    false => page(vec![its], false),
                    true => ChannelMessages {
                        unsent: vec![kept("s1", "At six", i64::MAX, Some(10))],
                        ..page(vec![], false)
                    },
                });
                store.update(cx, |s, cx| s.fetch(cx));
                cx.run_until_parked();
                if is_kept { "At six!" } else { "At six" }
            };
            assert_eq!(shown(&store, cx), [expected], "{way}");
        }
    }

    /// An answer and an ordinary message with the same words, neither sent as far as is
    /// known: the one that the server has is the ordinary one, also once what the other
    /// answers is gone.
    #[gpui_kit::test]
    fn one_message_takes_the_place_of_one_alone(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        for answers in [Some("m1".to_string()), None] {
            daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "gone",
            )));
            store.update(cx, |s, cx| s.reply_to(answers, cx));
            post(&store, "At six", cx);
            cx.run_until_parked();
        }
        assert_eq!(shown(&store, cx), ["Tide?", "At six!", "At six!"]);
        let mut its = message("m2", 20, "At six");
        its.mine = true;
        for (event, expected) in [
            (
                told(vec![its], &[]),
                ["Tide?", "At six!", "At six"].as_slice(),
            ),
            (told(vec![], &["m1"]), &["At six!", "At six"]),
        ] {
            store.update(cx, |s, cx| s.on_event(&event, cx));
            assert_eq!(shown(&store, cx), expected);
        }
    }

    /// What was heard while the newest page was read counts before what wasn't sent is
    /// looked for in it: what that answers can be there after all, or be gone.
    #[gpui_kit::test]
    fn what_is_heard_during_a_read_counts_for_what_was_not_sent(cx: &mut TestAppContext) {
        for is_gone in [false, true] {
            let daemon = FakeDaemon::new();
            let store = open(&daemon, cx);
            daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "gone",
            )));
            store.update(cx, |s, cx| s.reply_to(Some("m1".into()), cx));
            post(&store, "At six", cx);
            cx.run_until_parked();

            let mut ordinary = message("m2", 20, "At six");
            ordinary.mine = true;
            let (answer, event, expected) = match is_gone {
                // Further up than the page goes, and edited meanwhile.
                false => (
                    page(vec![ordinary], true),
                    told(vec![message("m1", 10, "Tide, please?")], &[]),
                    ["Tide, please?", "At six!", "At six"].as_slice(),
                ),
                // Deleted since the page was read, which has the daemon's own of it.
                true => (
                    ChannelMessages {
                        unsent: vec![kept("s1", "At six", i64::MAX, Some(10))],
                        ..page(vec![message("m1", 10, "Tide?")], false)
                    },
                    told(vec![], &["m1"]),
                    ["At six!"].as_slice(),
                ),
            };
            daemon.returns::<methods::ChannelsMessages>(answer);
            let read = daemon.hold::<methods::ChannelsMessages>();
            store.update(cx, |s, cx| s.fetch(cx));
            cx.run_until_parked();
            store.update(cx, |s, cx| s.on_event(&event, cx));
            read.release();
            cx.run_until_parked();
            assert_eq!(shown(&store, cx), expected, "gone: {is_gone}");
        }
    }

    /// Two that read the same and ask different people of one name, and a model. Each is
    /// known by whom it asks, as the daemon keeps it and as the server has it.
    #[gpui_kit::test]
    fn one_with_mentions_is_known_by_whom_it_asks(cx: &mut TestAppContext) {
        let sent = |robin: &str| format!("Ask <@U:{robin}|Robin> and <@M:wren:4|Wren 4>");
        for is_kept in [false, true] {
            let daemon = FakeDaemon::new();
            let store = open(&daemon, cx);
            for robin in ["u2", "u3"] {
                daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
                    "rpc.timeout",
                    "gone",
                )));
                let picked =
                    |start, end, id: &str, label: &str, id_type: &str| ComposerMentionDto {
                        start,
                        end,
                        id: id.into(),
                        label: label.into(),
                        id_type: id_type.into(),
                        kind: conduit_protocol::MentionKind::Entity,
                    };
                let asks = Written {
                    mentions: vec![
                        picked(4, 10, robin, "Robin", "U"),
                        picked(15, 22, "wren:4", "Wren 4", "M"),
                    ],
                    ..written("Ask @Robin and @Wren 4", None)
                };
                store.update(cx, |s, cx| drop(s.post(asks, "Juniper".into(), cx)));
                cx.run_until_parked();
            }
            let first = vec![message("m1", 10, "Tide?")];
            daemon.returns::<methods::ChannelsMessages>(match is_kept {
                true => ChannelMessages {
                    unsent: vec![kept("s1", &sent("u3"), i64::MAX, Some(10))],
                    ..page(first, false)
                },
                false => {
                    let mut its = message("m2", 20, &sent("u3"));
                    its.mine = true;
                    its.display = "Ask **@Robin** and **@Wren 4**".into();
                    page(vec![its, first[0].clone()], false)
                }
            });
            store.update(cx, |s, cx| s.fetch(cx));
            cx.run_until_parked();
            let left: Vec<(String, Option<String>)> = store.read_with(cx, |s, _| {
                (s.sending.iter())
                    .map(|s| (s.sent.clone(), s.send_id.clone()))
                    .collect()
            });
            let mut expected = vec![(sent("u2"), None)];
            if is_kept {
                expected.push((sent("u3"), Some("s1".to_string())));
            }
            assert_eq!(left, expected, "the daemon kept it: {is_kept}");
        }
    }

    /// Two with the same words, of which the server took one: the other one waits.
    #[gpui_kit::test]
    fn one_without_a_name_is_not_taken_for_another_that_was_sent(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = open(&daemon, cx);
        let mut sent = message("m2", 20, "Yes");
        sent.mine = true;
        daemon.once::<methods::ChannelsPost>(Err(conduit_daemon::protocol::error(
            "rpc.timeout",
            "gone",
        )));
        daemon.once::<methods::ChannelsPost>(Ok(sent.clone()));
        let answers = daemon.hold::<methods::ChannelsPost>();
        post(&store, "Yes", cx);
        post(&store, "Yes", cx);
        cx.run_until_parked();
        answers.release();
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&told(vec![sent], &[]), cx));
        assert_eq!(shown(&store, cx), ["Tide?", "Yes!", "Yes"]);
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
                // The daemon has it among the unsent once it has failed.
                let unsent = match refused_late {
                    false => vec![kept("s1", "One", 50, None)],
                    true => vec![],
                };
                daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
                    unsent,
                    ..page(first.clone(), false)
                });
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

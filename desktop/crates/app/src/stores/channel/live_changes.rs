//! Changes the window hears while an answer with messages is on its way: the
//! two come by different roads, and the answer can be the later one.

use gpui_kit::{Entity, TestAppContext};

use super::tests::{details, message, page};
use super::*;
use crate::stores::rpc::fake::{FakeDaemon, Hold};

fn told(parent: Option<&str>, upserts: Vec<ChannelMessageDto>, removed: &[&str]) -> Event {
    Event::ChannelsMessage(ChannelMessagesChanged {
        channel_id: "c1".into(),
        parent_id: parent.map(Into::into),
        upserts,
        removed: removed.iter().map(|id| id.to_string()).collect(),
        full: false,
        has_older: Some(true),
    })
}

fn words(list: &MessageList) -> Vec<(&str, &str)> {
    (list.messages().iter())
        .map(|m| (m.id.as_str(), m.content.as_str()))
        .collect()
}

/// A channel with "Two ropes" and "A lamp", more before them.
fn open(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ChannelStore> {
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(
        vec![message("m2", 20, "A lamp"), message("m1", 10, "Two ropes")],
        true,
    ));
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    cx.run_until_parked();
    store
}

/// `ask` is answered as things are now, but only after a post, an edit and a
/// deletion were heard.
fn hear_before_the_answer(
    daemon: &FakeDaemon,
    store: &Entity<ChannelStore>,
    parent: Option<&str>,
    cx: &mut TestAppContext,
    ask: impl FnOnce(&mut ChannelStore, &mut Context<ChannelStore>),
) {
    let answer: Hold = daemon.hold::<methods::ChannelsMessages>();
    store.update(cx, ask);
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        for event in [
            told(parent, vec![message("m3", 30, "Hooks")], &[]),
            told(parent, vec![message("m3", 30, "Three hooks")], &[]),
            told(parent, vec![], &["m1"]),
        ] {
            s.on_event(&event, cx);
        }
    });
    answer.release();
    cx.run_until_parked();
}

const AFTER: [(&str, &str); 2] = [("m2", "A lamp"), ("m3", "Three hooks")];

#[gpui_kit::test]
fn what_is_heard_while_the_channel_is_read_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = open(&daemon, cx);
    hear_before_the_answer(&daemon, &store, None, cx, |s, cx| s.fetch(cx));
    store.read_with(cx, |s, _| assert_eq!(words(&s.list), AFTER));
    // Once: what the next answer says counts again.
    store.update(cx, |s, cx| s.fetch(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(words(&s.list), [("m1", "Two ropes"), ("m2", "A lamp")])
    });
}

#[gpui_kit::test]
fn what_is_heard_while_earlier_messages_load_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = open(&daemon, cx);
    daemon.returns::<methods::ChannelsMessages>(page(
        vec![
            message("m2", 20, "A lamp"),
            message("m1", 10, "Two ropes"),
            message("m0", 5, "Welcome"),
        ],
        false,
    ));
    hear_before_the_answer(&daemon, &store, None, cx, |s, cx| s.load_older(cx));
    store.read_with(cx, |s, _| {
        assert_eq!(words(&s.list), [&[("m0", "Welcome")][..], &AFTER].concat());
        assert!(!s.list.has_older, "the answer said that this is the start");
    });
}

#[gpui_kit::test]
fn what_is_heard_while_a_thread_is_read_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = open(&daemon, cx);
    daemon.returns::<methods::ChannelsMessages>(ChannelMessages {
        parent: Some(message("p", 1, "What do we need?")),
        ..page(
            vec![message("m2", 20, "A lamp"), message("m1", 10, "Two ropes")],
            true,
        )
    });
    hear_before_the_answer(&daemon, &store, Some("p"), cx, |s, cx| {
        s.open_thread(Some("p".into()), cx)
    });
    store.read_with(cx, |s, _| {
        assert_eq!(words(&s.thread.as_ref().unwrap().list), AFTER)
    });

    // The message it hangs off is changed by itself, and its earlier replies
    // come with everything held.
    let answer = daemon.hold::<methods::ChannelsMessages>();
    store.update(cx, |s, cx| s.on_reconnected(cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.on_event(
            &told(Some("p"), vec![message("p", 1, "What do we bring?")], &[]),
            cx,
        )
    });
    answer.release();
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.message("p").unwrap().content, "What do we bring?")
    });
    hear_before_the_answer(&daemon, &store, Some("p"), cx, |s, cx| {
        s.load_older_replies(cx)
    });
    store.read_with(cx, |s, _| {
        assert_eq!(words(&s.thread.as_ref().unwrap().list), AFTER)
    });
}

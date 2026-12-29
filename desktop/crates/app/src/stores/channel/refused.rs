//! A channel that the server no longer lets the user read.

use std::cell::RefCell;

use gpui_kit::TestAppContext;

use super::tests::{details, message, page};
use super::*;
use crate::stores::rpc::fake::FakeDaemon;
use conduit_daemon::RpcError;

fn all_again() -> Event {
    Event::ChannelsMessage(ChannelMessagesChanged {
        channel_id: "c1".into(),
        parent_id: None,
        upserts: vec![],
        removed: vec![],
        full: true,
        has_older: None,
    })
}

/// What was known goes as the server refuses the channel, whichever read is told
/// so, and comes back with a read that goes through. One that only failed takes
/// nothing.
#[gpui_kit::test]
fn what_was_known_of_a_refused_channel_goes(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 10, "Two ropes")], true));
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    let said = Rc::new(RefCell::new(vec![]));
    cx.update(|cx| {
        let said = said.clone();
        cx.subscribe(&store, move |_, event: &ChannelStoreEvent, _| {
            if let ChannelStoreEvent::Unavailable(gone) = event {
                said.borrow_mut().push(*gone);
            }
        })
        .detach();
    });
    cx.run_until_parked();
    let held = |cx: &mut TestAppContext| store.read_with(cx, |s, _| s.list.len());
    assert_eq!(held(cx), 1);

    for code in [ErrorCode::ServerError, ErrorCode::ConnectionFailed] {
        daemon.once::<methods::ChannelsMessages>(Err(RpcError::new(code.clone())));
        daemon.once::<methods::ChannelsOpen>(Err(RpcError::new(code.clone())));
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        assert_eq!((held(cx), said.borrow().len()), (1, 0), "{code:?}");
    }

    let refusal = || RpcError::new(ErrorCode::NotFound);
    for read in 0..3 {
        match read {
            1 => daemon.once::<methods::ChannelsOpen>(Err(refusal())),
            _ => daemon.once::<methods::ChannelsMessages>(Err(refusal())),
        };
        store.update(cx, |s, cx| match read {
            0 => s.on_event(&all_again(), cx),
            1 => s.open(cx),
            _ => s.load_older(cx),
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                s.list.is_empty() && s.details.is_none() && s.loaded,
                "read {read}"
            );
        });
        assert_eq!(said.take(), [true], "read {read}");

        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        assert_eq!(held(cx), 1);
        assert_eq!(said.take(), [false], "read {read}");
    }
}

fn opened(daemon: &FakeDaemon, cx: &mut TestAppContext) -> gpui_kit::Entity<ChannelStore> {
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 10, "Two ropes")], true));
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    cx.run_until_parked();
    store
}

/// A page asked for before the refusal is of a channel the user could read.
#[gpui_kit::test]
fn a_page_asked_for_before_the_refusal_is_not_taken(cx: &mut TestAppContext) {
    for older in [true, false] {
        let daemon = FakeDaemon::new();
        let store = opened(&daemon, cx);
        let late = daemon.hold::<methods::ChannelsMessages>();
        store.update(cx, |s, cx| match older {
            true => s.load_older(cx),
            false => s.fetch(cx),
        });
        daemon.once::<methods::ChannelsOpen>(Err(RpcError::new(ErrorCode::NotFound)));
        store.update(cx, |s, cx| s.open(cx));
        cx.run_until_parked();
        late.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.list.is_empty() && s.unavailable, "older: {older}");
            assert!(!s.fetching && !s.loading_older, "older: {older}");
        });
    }
}

/// Told that all of it changed, only its messages are asked for: its details,
/// which went with the refusal, are asked for as they are there again.
#[gpui_kit::test]
fn a_channel_that_is_back_has_its_details(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = opened(&daemon, cx);
    daemon.once::<methods::ChannelsMessages>(Err(RpcError::new(ErrorCode::NotFound)));
    store.update(cx, |s, cx| s.on_event(&all_again(), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.details.is_none()));
    store.update(cx, |s, cx| s.on_event(&all_again(), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!((s.list.len(), &s.details), (1, &Some(details("c1"))));
    });
}

/// A server that fails refuses nothing, also as the channel is first opened: its
/// page says that something went wrong, not that nobody wrote.
#[gpui_kit::test]
fn a_first_read_that_failed_is_no_refusal(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let l = L10n::new("en");
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(vec![], false));
    daemon.once::<methods::ChannelsOpen>(Err(RpcError::new(ErrorCode::ServerError)));
    daemon.once::<methods::ChannelsMessages>(Err(RpcError::new(ErrorCode::ServerError)));
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    cx.run_until_parked();
    let says =
        |cx: &mut TestAppContext| store.read_with(cx, |s, _| (s.unavailable, s.nothing_here(&l)));
    assert_eq!(says(cx), (false, l.error_message()));
    store.update(cx, |s, cx| s.on_reconnected(cx));
    cx.run_until_parked();
    assert_eq!(says(cx), (false, l.channel_no_messages()));
}

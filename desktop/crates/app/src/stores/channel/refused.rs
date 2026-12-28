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
            assert_eq!(s.refused_as, Some(details("c1").channel), "its name stays");
        });
        assert_eq!(said.take(), [true], "read {read}");

        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        assert_eq!(held(cx), 1);
        assert_eq!(said.take(), [false], "read {read}");
    }
}

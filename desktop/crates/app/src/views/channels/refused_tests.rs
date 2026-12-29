//! The page of a channel that the server refuses.

use conduit_daemon::RpcError;
use conduit_protocol::{ErrorCode, methods};
use gpui_kit::TestAppContext;

use super::*;
use crate::views::sheet::bench::bench;

/// Refused at its first opening, it was known from the sidebar alone, whose list
/// is then read without it.
#[gpui_kit::test]
fn a_refused_channel_keeps_the_name_it_had_in_the_sidebar(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let listed = |channels: Vec<ChannelSummary>, vcx: &mut gpui_kit::VisualTestContext| {
        stores.areas.update(vcx, |a, cx| {
            a.channels = Some(channels);
            cx.notify();
        });
        vcx.run_until_parked();
    };
    let channel = crate::stores::channel::tests::details("c1").channel;
    listed(vec![channel], vcx);
    daemon.returns::<methods::ChannelsOpen>(crate::stores::channel::tests::details("c1"));
    daemon.once::<methods::ChannelsOpen>(Err(RpcError::new(ErrorCode::NotFound)));
    daemon.once::<methods::ChannelsMessages>(Err(RpcError::new(ErrorCode::NotFound)));
    let held = daemon.hold::<methods::ChannelsOpen>();
    let (pane, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    held.release();
    vcx.run_until_parked();
    listed(vec![], vcx);
    pane.read_with(vcx, |p, cx| {
        assert!(p.unavailable);
        assert_eq!(p.title(cx).as_deref(), Some("garden-club"));
    });
}

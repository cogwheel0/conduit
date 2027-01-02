//! What VoiceOver gets of a channel's messages.

use conduit_protocol::methods;
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::views::sheet::bench::bench;

/// The name, as the page shows it, and not how it is stored.
#[gpui_kit::test]
fn a_mention_is_read_by_its_name(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    let said = "Ask <@U:u7|Robin> or <@M:tide|Tide Model> **today**";
    daemon.returns::<methods::ChannelsMessages>(page(vec![message("m1", 0, said)], false));
    let (_, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    vcx.run_until_parked();
    let read: Vec<_> = (crate::views::test_nodes(vcx).into_iter())
        .filter(|(role, _)| role == "Article")
        .map(|(_, label)| label)
        .collect();
    assert_eq!(read.len(), 1, "{read:?}");
    assert!(
        read[0].starts_with("Juniper, ")
            && read[0].ends_with(": Ask @Robin or @Tide Model **today**"),
        "{read:?}"
    );
}

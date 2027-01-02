//! A person's message has the lines it was typed with. A model's is Markdown, as its
//! answers are.

use conduit_protocol::{ChannelSenderKind, methods};
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::views::sheet::bench::bench;

#[gpui_kit::test]
fn a_persons_message_has_the_lines_it_was_typed_with(cx: &mut TestAppContext) {
    for (kind, kept) in [
        (ChannelSenderKind::User, true),
        (ChannelSenderKind::Model, false),
    ] {
        let mut heights = vec![];
        for text in ["Beans and peas", "Beans\nand peas"] {
            let (daemon, stores, vcx) = bench(cx);
            let mut said = message("m1", 1, text);
            said.sender_kind = kind;
            daemon.returns::<methods::ChannelsOpen>(details("c1"));
            daemon.returns::<methods::ChannelsMessages>(page(vec![said], false));
            let (_pane, vcx) = vcx.add_window_view(|window, cx| {
                ChannelPane::new(stores.clone(), "c1".into(), window, cx)
            });
            for _ in 0..3 {
                vcx.run_until_parked();
                vcx.update(|window, cx| window.draw(cx).clear(cx));
            }
            let rows = ["page-row-0", "page-row-1", "page-row-2"];
            let all = rows.iter().filter_map(|row| vcx.debug_bounds(row));
            heights.push(all.map(|b| f32::from(b.size.height)).sum::<f32>());
        }
        assert!(heights[0] > 0., "{kind:?}");
        assert_eq!(heights[1] > heights[0] + 10., kept, "{kind:?} {heights:?}");
    }
}

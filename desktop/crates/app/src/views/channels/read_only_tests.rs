//! A channel that becomes read-only while its message box holds words.

use gpui_kit::{TestAppContext, VisualTestContext};

use super::*;
use crate::stores::composer::Attachment;
use crate::views::sheet::bench::bench;

#[gpui_kit::test]
fn the_box_of_a_read_only_channel_stays_while_it_holds_words(cx: &mut TestAppContext) {
    let (_daemon, stores, vcx) = bench(cx);
    let (pane, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    let posts = |can_post: bool, vcx: &mut VisualTestContext| {
        let mut details = crate::stores::channel::tests::details("c1");
        details.channel.can_post = can_post;
        pane.update(vcx, |p, cx| {
            p.store.update(cx, |s, cx| {
                s.details = Some(details);
                cx.notify();
            })
        });
        vcx.run_until_parked();
    };
    let write = |text: &str, vcx: &mut VisualTestContext| {
        let text = text.to_string();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.set_text(&text, window, cx))
        });
        vcx.run_until_parked();
    };
    let shown = |vcx: &mut VisualTestContext| {
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        (
            vcx.debug_bounds("channel-box").is_some(),
            vcx.debug_bounds("channel-read-only").is_some(),
        )
    };

    posts(true, vcx);
    assert_eq!(shown(vcx), (true, false));
    write("Seedlings by Friday", vcx);

    let sends =
        |vcx: &mut VisualTestContext| pane.update(vcx, |p, cx| p.composer.read(cx).can_send(cx));
    assert!(sends(vcx));

    posts(false, vcx);
    assert_eq!(shown(vcx), (true, true), "the words went out of sight");
    assert!(!sends(vcx), "a post that can only be refused");
    write("", vcx);
    assert_eq!(shown(vcx), (false, true));
    // A file alone is held too, with its Remove.
    let files = |files: Vec<Attachment>, vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| {
                c.attachments = files;
                cx.notify();
            })
        });
        vcx.run_until_parked();
    };
    let file = Attachment::uploaded_for_test(7, "seedlings.pdf", "f7");
    files(vec![file], vcx);
    assert_eq!(shown(vcx), (true, true), "the file went out of sight");
    files(vec![], vcx);
    assert_eq!(shown(vcx), (false, true));
    // A post refused by now gives its words back.
    write("Seedlings by Friday", vcx);
    assert_eq!(shown(vcx), (true, true));

    posts(true, vcx);
    assert_eq!(shown(vcx), (true, false));
    assert!(sends(vcx));
}

//! The keys of a message's edit field are the field's, not its row's.

use conduit_protocol::methods;
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::views::sheet::bench::bench;

/// The caret stands before the words. Space writes a space, and Return saves: the row,
/// whose menu both open while it has the keyboard itself, takes neither.
#[gpui_kit::test]
fn a_message_is_edited_with_its_spaces(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let mut mine = message("m1", 1, "beans");
    mine.mine = true;
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(vec![mine], false));
    let (pane, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.store
            .update(cx, |s, cx| s.start_editing(Some("m1".into()), cx))
    });
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.simulate_keystrokes("a space b");
    pane.read_with(vcx, |p, cx| {
        let draft = p.store.read(cx).edit_draft.clone();
        assert_eq!(draft.as_deref(), Some("a bbeans"));
    });
    // As the window gets it. `simulate_keystrokes` would also type a line break before
    // the field has heard of the key.
    vcx.simulate_event(gpui_kit::KeyDownEvent {
        keystroke: gpui_kit::Keystroke::parse("enter").unwrap(),
        is_held: false,
        prefer_character_input: false,
    });
    vcx.run_until_parked();
    let saved = daemon.calls::<methods::ChannelsEditMessage>();
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0]["content"], "a bbeans");
}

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
            .update(cx, |s, cx| s.start_editing(Some("m1".into()), false, cx))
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

/// A thread's first message is on the page twice. Its editor opens where Edit was
/// pressed, with the words already typed, and in the channel once the thread closes.
#[gpui_kit::test]
fn a_message_in_the_channel_and_its_thread_has_one_editor(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let mut mine = message("m1", 1, "beans");
    mine.mine = true;
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.on::<methods::ChannelsMessages>(move |asked| {
        let mut answer = page(vec![mine.clone()], false);
        if asked["parentId"].is_string() {
            answer = page(vec![message("m2", 2, "And peas?")], false);
            answer.parent = Some(mine.clone());
            answer.parent_id = Some("m1".into());
        }
        Ok(serde_json::to_value(answer).unwrap())
    });
    let (pane, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
    vcx.run_until_parked();
    let edit = |in_thread: bool, vcx: &mut gpui_kit::VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| {
            let menu = MessageMenu {
                message_id: "m1".into(),
                command: MessageCommand::Edit,
                in_thread,
                position: Default::default(),
            };
            p.run_message(&menu, window, cx)
        });
    };
    // Whether the channel and the thread have an editor, once drawn.
    let editors = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        pane.read_with(vcx, |p, cx| {
            (
                p.timeline.read(cx).edit.is_some(),
                (p.thread.as_ref()).is_some_and(|t| t.read(cx).edit.is_some()),
            )
        })
    };
    edit(true, vcx);
    assert_eq!(editors(vcx), (false, true));
    vcx.simulate_keystrokes("a");
    edit(false, vcx);
    assert_eq!(editors(vcx), (true, false));
    let draft = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.store.read(cx).edit_draft.clone())
    };
    assert_eq!(draft(vcx).as_deref(), Some("abeans"));
    edit(true, vcx);
    assert_eq!(editors(vcx), (false, true));
    pane.update_in(vcx, |p, window, cx| p.close_thread(window, cx));
    assert!(editors(vcx).0, "the editor went with the thread");
    assert_eq!(draft(vcx).as_deref(), Some("abeans"));
}

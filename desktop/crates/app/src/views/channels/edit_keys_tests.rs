//! The keys of a message's edit field are the field's, not its row's.

use conduit_protocol::methods;
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::views::sheet::bench::bench;

/// The caret stands after the words. Space writes a space, and Return saves: the row,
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
    // A screen reader finds the field by its name.
    let nodes = crate::views::test_nodes(vcx);
    let named = (nodes.iter()).filter(|(_, label)| label == "Edit your message");
    assert_eq!(named.count(), 1, "{nodes:?}");
    vcx.simulate_keystrokes("a space b");
    pane.read_with(vcx, |p, cx| {
        let draft = p.store.read(cx).edit_draft.clone();
        assert_eq!(draft.as_deref(), Some("beansa b"));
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
    assert_eq!(saved[0]["content"], "beansa b");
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
    assert_eq!(draft(vcx).as_deref(), Some("beansa"));
    edit(true, vcx);
    assert_eq!(editors(vcx), (false, true));
    vcx.simulate_keystrokes("s");
    pane.update_in(vcx, |p, window, cx| p.close_thread(window, cx));
    assert!(editors(vcx).0, "the editor went with the thread");
    assert_eq!(draft(vcx).as_deref(), Some("beansas"));
}

/// A channel with an own message, `m1`, and its open thread with an own reply, `m2`.
fn with_a_thread(
    cx: &mut TestAppContext,
) -> (
    crate::stores::rpc::fake::FakeDaemon,
    gpui_kit::Entity<ChannelPane>,
    &mut gpui_kit::VisualTestContext,
) {
    let (daemon, stores, vcx) = bench(cx);
    let own = |id: &str, at, text: &str| {
        let mut mine = message(id, at, text);
        mine.mine = true;
        mine
    };
    let first = own("m1", 1, "beans");
    let reply = own("m2", 2, "And peas?");
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.on::<methods::ChannelsMessages>(move |asked| {
        let mut answer = page(vec![first.clone()], false);
        if asked["parentId"].is_string() {
            answer = page(vec![reply.clone()], false);
            answer.parent = Some(first.clone());
            answer.parent_id = Some("m1".into());
        }
        Ok(serde_json::to_value(answer).unwrap())
    });
    daemon.on::<methods::ChannelsEditMessage>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    });
    let (pane, vcx) =
        vcx.add_window_view(|window, cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
    vcx.run_until_parked();
    (daemon, pane, vcx)
}

/// The words in the channel's field and in the thread's, once drawn.
fn fields(
    pane: &gpui_kit::Entity<ChannelPane>,
    vcx: &mut gpui_kit::VisualTestContext,
) -> [Option<(String, String)>; 2] {
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    pane.read_with(vcx, |p, cx| {
        let field = |t: &gpui_kit::Entity<ChannelTimeline>| {
            let edit = t.read(cx).edit.as_ref();
            edit.map(|(id, field, _)| (id.clone(), field.read(cx).value().to_string()))
        };
        [field(&p.timeline), p.thread.as_ref().and_then(field)]
    })
}

fn at(id: &str, text: &str) -> Option<(String, String)> {
    Some((id.into(), text.into()))
}

/// Refused after another edit was begun and cancelled elsewhere, a reply's words are
/// in a field in its thread.
#[gpui_kit::test]
fn a_refused_edit_opens_where_it_was_made(cx: &mut TestAppContext) {
    let (daemon, pane, vcx) = with_a_thread(cx);
    let slow = daemon.hold::<methods::ChannelsEditMessage>();
    let store = pane.read_with(vcx, |p, _| p.store.clone());
    store.update(vcx, |s, cx| {
        s.start_editing(Some("m2".into()), true, cx);
        s.save_edit("m2", "And broad beans".into(), cx);
        s.start_editing(Some("m1".into()), false, cx);
        s.start_editing(None, false, cx);
    });
    assert_eq!(fields(&pane, vcx), [None, None]);
    slow.release();
    assert_eq!(fields(&pane, vcx), [None, at("m2", "And broad beans")]);
    // With its thread closed nothing shows them; another edit doesn't take them.
    pane.update_in(vcx, |p, window, cx| p.close_thread(window, cx));
    store.update(vcx, |s, cx| s.start_editing(Some("m1".into()), false, cx));
    assert_eq!(fields(&pane, vcx), [at("m1", "beans"), None]);
    store.update(vcx, |s, cx| s.start_editing(None, false, cx));
    assert_eq!(fields(&pane, vcx), [None, None]);
    pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
    assert_eq!(fields(&pane, vcx), [None, at("m2", "And broad beans")]);
    store.update(vcx, |s, cx| s.start_editing(None, false, cx));

    // The reply is edited again while its save is out, and the thread closed: the
    // newer words come first, whether they or the refusal were there first.
    for refused_first in [true, false] {
        let mut slow = Some(daemon.hold::<methods::ChannelsEditMessage>());
        store.update(vcx, |s, cx| {
            s.start_editing(Some("m2".into()), true, cx);
            s.save_edit("m2", "One row".into(), cx);
            s.start_editing(Some("m2".into()), true, cx);
            s.edits("m2", "Two rows".into());
        });
        vcx.run_until_parked();
        if refused_first {
            slow.take();
        }
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| p.close_thread(window, cx));
        store.update(vcx, |s, cx| s.start_editing(Some("m1".into()), false, cx));
        drop(slow);
        assert_eq!(fields(&pane, vcx), [at("m1", "beans"), None]);
        store.update(vcx, |s, cx| s.start_editing(None, false, cx));
        pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
        for words in ["Two rows", "One row"] {
            assert_eq!(
                fields(&pane, vcx),
                [None, at("m2", words)],
                "{refused_first}"
            );
            vcx.simulate_keystrokes("escape");
        }
        assert_eq!(fields(&pane, vcx), [None, None]);
    }
}

/// Refused while another message is being edited, the words wait for that to end, and
/// that one's stay in their field.
#[gpui_kit::test]
fn a_refused_edit_waits_for_the_one_that_is_open(cx: &mut TestAppContext) {
    let (daemon, pane, vcx) = with_a_thread(cx);
    let slow = daemon.hold::<methods::ChannelsEditMessage>();
    let store = pane.read_with(vcx, |p, _| p.store.clone());
    store.update(vcx, |s, cx| {
        s.start_editing(Some("m2".into()), true, cx);
        s.save_edit("m2", "And broad beans".into(), cx);
        s.start_editing(Some("m1".into()), false, cx);
    });
    assert_eq!(fields(&pane, vcx), [at("m1", "beans"), None]);
    vcx.simulate_keystrokes("a");
    slow.release();
    assert_eq!(fields(&pane, vcx), [at("m1", "beansa"), None]);
    // That one is refused as well: both are still there, one after the other.
    store.update(vcx, |s, cx| s.save_edit("m1", "beansa".into(), cx));
    assert_eq!(fields(&pane, vcx), [None, at("m2", "And broad beans")]);
    store.update(vcx, |s, cx| s.start_editing(None, false, cx));
    assert_eq!(fields(&pane, vcx), [at("m1", "beansa"), None]);
}

/// Of two saves of one message, only the later one is told of as it is refused, and
/// its words count.
#[gpui_kit::test]
fn an_edit_saved_again_does_not_come_back_with_its_old_words(cx: &mut TestAppContext) {
    let (daemon, pane, vcx) = with_a_thread(cx);
    let slow = daemon.hold::<methods::ChannelsEditMessage>();
    let store = pane.read_with(vcx, |p, _| p.store.clone());
    store.update(vcx, |s, cx| {
        for text in ["one row of beans", "two rows of beans"] {
            s.start_editing(Some("m1".into()), false, cx);
            s.save_edit("m1", text.into(), cx);
        }
    });
    let told = std::rc::Rc::new(std::cell::Cell::new(0));
    let _told = vcx.update(|_, cx| {
        let told = told.clone();
        cx.subscribe(&store, move |_, event: &ChannelStoreEvent, _| {
            if let ChannelStoreEvent::Failed(Failure::Edit) = event {
                told.set(told.get() + 1);
            }
        })
    });
    vcx.run_until_parked();
    slow.release_one();
    assert_eq!(fields(&pane, vcx), [None, None]);
    assert_eq!(told.get(), 0);
    slow.release();
    assert_eq!(fields(&pane, vcx), [at("m1", "two rows of beans"), None]);
    assert_eq!(told.get(), 1);
}

/// A row of the sidebar above the area's page.
struct UnderARow {
    row: gpui_kit::FocusHandle,
    area: gpui_kit::Entity<crate::views::panes::AreaPane>,
}

impl gpui_kit::Render for UnderARow {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let row = div()
            .id("row")
            .role(gpui_kit::Role::Button)
            .track_focus(&self.row)
            .h(px(20.));
        div()
            .size_full()
            .flex()
            .flex_col()
            .child(row)
            .child(div().flex_1().min_h_0().child(self.area.clone()))
    }
}

/// A channel left with a message being edited opens with its editor again, from a row that
/// has the keyboard. It has it until the editor takes it: a screen reader is told of one
/// of them, never of both in one frame.
#[gpui_kit::test]
fn an_editor_that_is_back_takes_the_keyboard_from_the_row(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let mut mine = message("m1", 1, "beans");
    mine.mine = true;
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    daemon.returns::<methods::ChannelsMessages>(page(vec![mine], false));
    let temp = crate::temp_dir_kept_for_test();
    let layout = vcx.new(|_| crate::stores::layout::LayoutStore::load(temp.join("layout.json")));
    let s = stores.clone();
    let (window, vcx) = vcx.add_window_view(move |window, cx| UnderARow {
        row: cx.focus_handle(),
        area: cx.new(|cx| crate::views::panes::AreaPane::new(s, layout, window, cx)),
    });
    vcx.update(|window, _| window.simulate_a11y_activation());
    let (row, area) = window.read_with(vcx, |w, _| (w.row.clone(), w.area.clone()));
    let show = super::kept_words_tests::show;
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update(vcx, |p, cx| {
        p.store
            .update(cx, |s, cx| s.start_editing(Some("m1".into()), false, cx))
    });
    vcx.run_until_parked();
    vcx.simulate_keystrokes("a");
    show(&stores, &area, None, vcx);

    vcx.update(|window, cx| window.focus(&row, cx));
    vcx.run_until_parked();
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    vcx.simulate_keystrokes("b");
    let draft = pane.read_with(vcx, |p, cx| p.store.read(cx).edit_draft.clone());
    assert_eq!(draft.as_deref(), Some("beansab"));
}

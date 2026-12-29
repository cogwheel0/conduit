//! A chat that takes long to read says that it is being read.

use super::*;

#[gpui_kit::test]
fn a_chat_says_that_it_is_being_read_until_it_is_there(cx: &mut TestAppContext) {
    // Without motion the mark must wait just as long.
    cx.update(|cx| cx.set_reduce_motion(true));
    let messages = vec![message("u1", "user", "How far is the moon?")];
    let (_, _, cx, daemon) = open_with(messages, cx);
    let read = daemon.hold::<methods::ChatsGet>();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
    cx.run_until_parked();
    draw(&transcript, cx);
    assert!(cx.debug_bounds("chat-opening").is_none(), "it flashes");
    cx.background_executor.advance_clock(OPENING_WAIT);
    cx.run_until_parked();
    draw(&transcript, cx);
    let mark = cx.debug_bounds("chat-opening").expect("an empty page");
    // Where `draw` puts the page.
    let page = Bounds::new(point(px(0.), px(0.)), size(px(800.), px(VIEWPORT)));
    assert_eq!(page.intersect(&mark), mark, "outside the page");
    let off = mark.center() - page.center();
    assert!(off.x.abs() < px(20.) && off.y.abs() < px(20.), "{off:?}");
    drop(read);
    cx.run_until_parked();
    draw(&transcript, cx);
    assert!(cx.debug_bounds("chat-opening").is_none());
}

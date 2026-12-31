//! The room's pane: its field, and its messages.

use conduit_protocol::{OkResult, methods};
use gpui_kit::{AppContext as _, Entity, Focusable as _, TestAppContext, VisualTestContext};
use serde_json::json;

use super::super::HermesRoomPane;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::channels::{MessageCommand, MessageMenu};

const G1: &str = "https://gateway-one.example#default";
const G2: &str = "https://gateway-two.example#default";

/// A new pane for r1 in the window, as navigating back to it makes.
fn again(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<HermesRoomPane> {
    let stores = stores.clone();
    let pane =
        vcx.update(|window, cx| cx.new(|cx| HermesRoomPane::new(stores, "r1".into(), window, cx)));
    vcx.run_until_parked();
    pane
}

fn key(account: &str, gateway: &str) -> crate::stores::hermes_rooms::RoomKey {
    crate::stores::hermes_rooms::RoomKey {
        account: Some(account.into()),
        gateway: Some(gateway.into()),
        room: "r1".into(),
    }
}

/// The room with the user's own messages `own` (words, what became of them).
fn room(own: &[(&str, Option<&str>)]) -> conduit_protocol::HermesRoomView {
    let items: Vec<_> = own
        .iter()
        .map(|(text, send)| {
            let mut item = json!({"kind": "message", "key": format!("message:{text}"), "seq": 1,
                                  "own": true, "text": text});
            if let Some(send) = send {
                item["send"] = json!(send);
            }
            item
        })
        .collect();
    serde_json::from_value(json!({
        "roomId": "r1", "loaded": true, "running": true,
        "room": {"id": "r1", "name": "Greenhouse crew", "members": [
            {"memberId": "fern", "profile": "fern", "handle": "fern", "name": "Fern"},
        ]},
        "items": items,
    }))
    .unwrap()
}

fn open<'a>(
    cx: &'a mut TestAppContext,
    daemon: &FakeDaemon,
) -> (Stores, Entity<HermesRoomPane>, &'a mut VisualTestContext) {
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.hermes_rooms.update(cx, |h, cx| {
        h.set_account(Some("avery".into()));
        h.set_gateway(Some(G1.into()));
        h.show(Some("r1"), cx)
    });
    // The window's root is not the pane: a pane dropped here goes, as
    // the main window's area pane lets go of a room left.
    let (_, vcx) = cx.add_window_view(|_, _| Host);
    let pane = again(&stores, vcx);
    (stores, pane, vcx)
}

struct Host;

impl gpui_kit::Render for Host {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        _: &mut gpui_kit::Context<Self>,
    ) -> impl gpui_kit::IntoElement {
        gpui_kit::div()
    }
}

/// ⌘↩ (Ctrl+Enter off the Mac) sends nothing while an input
/// method is composing, as the composer's doesn't.
#[gpui_kit::test]
fn nothing_is_sent_while_an_input_method_composes(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    daemon.returns::<methods::HermesRoomsSend>(OkResult { ok: true });
    let (_stores, pane, vcx) = open(cx, &daemon);
    use gpui_kit::EntityInputHandler as _;
    let input = pane.read_with(vcx, |p, _| p.input.clone());
    vcx.update(|window, cx| {
        let focus = input.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        input.update(cx, |s, cx| {
            s.replace_and_mark_text_in_range(None, "かな", None, window, cx)
        });
    });
    vcx.run_until_parked();
    let send = crate::keymap::to_gpui(&crate::keymap::KeyStroke::new("enter").primary());
    vcx.simulate_keystrokes(&send);
    vcx.run_until_parked();
    assert!(
        daemon.calls::<methods::HermesRoomsSend>().is_empty(),
        "sent while composing"
    );
}

#[gpui_kit::test]
fn words_typed_in_a_room_wait_for_it_while_another_shows(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    let (stores, pane, vcx) = open(cx, &daemon);
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("half a thought", window, cx)
    });
    // Another room or area shows: the pane goes; r1 opens again.
    drop(pane);
    let back = again(&stores, vcx);
    back.read_with(vcx, |p, cx| assert_eq!(p.text(cx), "half a thought"));
    // Another account's r1 never shows them.
    stores
        .hermes_rooms
        .update(vcx, |h, _| h.set_account(Some("blake".into())));
    let other = again(&stores, vcx);
    other.read_with(vcx, |p, cx| assert_eq!(p.text(cx), ""));
}

#[gpui_kit::test]
fn a_room_pane_keeps_its_words_for_the_account_it_opened_under(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    let (stores, pane, vcx) = open(cx, &daemon);
    pane.update_in(vcx, |p, window, cx| p.type_text("for avery", window, cx));
    // Another account takes charge while Avery's pane is still there
    // (the same room id in both).
    stores
        .hermes_rooms
        .update(vcx, |h, _| h.set_account(Some("blake".into())));
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("for avery, more", window, cx)
    });
    stores.hermes_rooms.read_with(vcx, |h, _| {
        assert_eq!(
            h.draft(&key("blake", G1)),
            None,
            "Avery's words went to Blake"
        );
        assert_eq!(h.draft(&key("avery", G1)), Some("for avery, more"));
    });
    let blakes = again(&stores, vcx);
    blakes.read_with(vcx, |p, cx| assert_eq!(p.text(cx), ""));
}

#[gpui_kit::test]
fn words_typed_for_a_room_stay_with_its_gateway(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    let (stores, pane, vcx) = open(cx, &daemon);
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("for the first", window, cx)
    });
    drop(pane);
    // Another gateway with a room of the same id.
    stores
        .hermes_rooms
        .update(vcx, |h, _| h.set_gateway(Some(G2.into())));
    let other = again(&stores, vcx);
    other.read_with(vcx, |p, cx| assert_eq!(p.text(cx), ""));
    drop(other);
    stores
        .hermes_rooms
        .update(vcx, |h, _| h.set_gateway(Some(G1.into())));
    let back = again(&stores, vcx);
    back.read_with(vcx, |p, cx| assert_eq!(p.text(cx), "for the first"));
}

#[gpui_kit::test]
fn words_typed_for_a_room_survive_a_reconnect_to_its_gateway(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    let (stores, pane, vcx) = open(cx, &daemon);
    pane.update_in(vcx, |p, window, cx| p.type_text("still here", window, cx));
    drop(pane);
    stores
        .hermes_rooms
        .update(vcx, |h, cx| h.connection_lost(cx));
    vcx.run_until_parked();
    let back = again(&stores, vcx);
    back.read_with(vcx, |p, cx| assert_eq!(p.text(cx), "still here"));
}

#[gpui_kit::test]
fn mention_keys_go_to_the_room_only_while_its_field_has_focus(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    let (_stores, pane, vcx) = open(cx, &daemon);
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("@fe", window, cx);
        // Focus is elsewhere (another sheet, another window): its
        // Return is its own.
        window.blur(cx);
        assert!(!p.mention_key("enter", window, cx));
        assert_eq!(p.text(cx), "@fe");
        p.input.read(cx).focus_handle(cx).focus(window, cx);
        assert!(p.mention_key("enter", window, cx));
        assert_eq!(p.text(cx), "@fern ");
    });
}

/// The field is free from the press on, and what can't be handed to the daemon comes
/// back to it, also when the room was left meanwhile.
#[gpui_kit::test]
fn a_message_leaves_the_field_at_the_press(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[]));
    daemon.returns::<methods::HermesRoomsSend>(OkResult { ok: true });
    let (stores, pane, vcx) = open(cx, &daemon);
    let held = daemon.hold::<methods::HermesRoomsSend>();
    let sent = || -> Vec<String> {
        let calls = daemon.calls::<methods::HermesRoomsSend>();
        (calls
            .iter()
            .map(|c| c["text"].as_str().unwrap().to_string()))
        .collect()
    };
    for text in ["one", "two "] {
        pane.update_in(vcx, |p, window, cx| {
            p.type_text(text, window, cx);
            p.send(window, cx);
            assert_eq!(p.text(cx), "");
        });
    }
    vcx.run_until_parked();
    assert_eq!(sent(), ["one", "two"]);
    drop(held);
    vcx.run_until_parked();
    pane.read_with(vcx, |p, cx| assert_eq!(p.text(cx), ""));

    let held = daemon.hold::<methods::HermesRoomsSend>();
    let lost = || {
        Err(conduit_protocol::RpcError::internal(
            "the connection dropped",
        ))
    };
    daemon.once::<methods::HermesRoomsSend>(lost());
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("three", window, cx);
        p.send(window, cx);
        p.type_text("four", window, cx);
    });
    drop(pane);
    let back = again(&stores, vcx);
    drop(held);
    vcx.run_until_parked();
    back.read_with(vcx, |p, cx| assert_eq!(p.text(cx), "three\nfour"));
}

/// One that wasn't sent is named by its row.
#[gpui_kit::test]
fn a_message_that_was_not_sent_goes_again_or_goes(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesRoomsWatch>(room(&[("one", Some("failed"))]));
    daemon.returns::<methods::HermesRoomsSendAgain>(OkResult { ok: true });
    daemon.returns::<methods::HermesRoomsDropUnsent>(OkResult { ok: true });
    let (_stores, pane, vcx) = open(cx, &daemon);
    for command in [MessageCommand::Retry, MessageCommand::LetGo] {
        let menu = MessageMenu {
            message_id: "message:one".into(),
            command,
            in_thread: false,
            position: Default::default(),
        };
        pane.update(vcx, |p, cx| p.run_message(&menu, cx));
    }
    vcx.run_until_parked();
    let named = serde_json::json!({"roomId": "r1", "key": "message:one"});
    assert_eq!(
        daemon.calls::<methods::HermesRoomsSendAgain>(),
        std::slice::from_ref(&named)
    );
    assert_eq!(daemon.calls::<methods::HermesRoomsDropUnsent>(), [named]);
}

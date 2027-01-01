use conduit_protocol::{CallState, methods};
use gpui_kit::{TestAppContext, VisualTestContext, point, px};
use serde_json::{Value, json};

use super::*;
use crate::shared_cases::cases;
use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

/// The end of a press by the core's cases.
#[test]
fn the_end_of_a_press_is_the_cores() {
    for case in cases("hold_to_talk.json") {
        let it = case.take(&["heldMs", "onButton", "takenAway", "end"]);
        let held = Duration::from_millis(it["heldMs"].as_u64().unwrap());
        let (on_button, taken) = (
            it["onButton"].as_bool().unwrap(),
            it["takenAway"].as_bool().unwrap(),
        );
        let end = serde_json::to_value(hold_end(held, on_button, taken)).unwrap();
        assert_eq!(end, it["end"], "{}", case.name);
    }
}

fn call(held_to_talk: bool, phase: &str) -> CallState {
    serde_json::from_value(json!({
        "phase": phase, "call": 4, "mode": "standard", "chatId": "chat-a",
        "muted": phase == "muted", "holdToTalk": held_to_talk,
    }))
    .unwrap()
}

/// The main window with a call held to talk, which rests.
fn in_a_call(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let daemon = chats();
    daemon.returns::<methods::CallsBeginTalking>(call(true, "listening"));
    daemon.returns::<methods::CallsEndTalking>(call(true, "muted"));
    daemon.returns::<methods::CallsGet>(call(true, "muted"));
    let (stores, _, vcx) = bench_on_a_chat(&daemon, cx);
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    (daemon, stores, vcx)
}

fn press(stores: &Stores, by: By, vcx: &mut VisualTestContext) -> bool {
    let call = stores.call.clone();
    let pressed = vcx.update(|window, cx| press_call(&call, by, window, cx));
    vcx.run_until_parked();
    pressed
}

fn ends(daemon: &FakeDaemon) -> Vec<Value> {
    (daemon.calls::<methods::CallsEndTalking>().iter())
        .map(|p| p["end"].clone())
        .collect()
}

fn wait(ms: u64, vcx: &mut VisualTestContext) {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.run_until_parked();
}

/// A call is held once at a time, and ends as the press did: by how long it was, and
/// where the mouse was let go.
#[gpui_kit::test]
fn a_call_listens_while_it_is_held(cx: &mut TestAppContext) {
    let at = point(px(200.), px(300.));
    let beside = point(px(200.), px(400.));
    for (by, ms, up, end) in [
        (By::Space, 100, None, "tap"),
        (By::Space, 900, None, "send"),
        (By::Button(at), 900, Some(at), "send"),
        (By::Button(at), 900, Some(beside), "discard"),
        (By::Button(at), 100, Some(beside), "undo"),
    ] {
        let (daemon, stores, vcx) = in_a_call(cx);
        assert!(press(&stores, by, vcx));
        assert!(!press(&stores, By::Space, vcx), "held twice");
        assert_eq!(daemon.calls::<methods::CallsBeginTalking>().len(), 1);
        wait(ms, vcx);
        assert!(ends(&daemon).is_empty(), "{by:?} ended by itself");
        vcx.update(|_, cx| match up {
            Some(up) => release_mouse(up, cx),
            None => release_space(cx),
        });
        vcx.run_until_parked();
        assert_eq!(ends(&daemon), [end], "{by:?} for {ms} ms, up at {up:?}");
        assert!(!vcx.update(|_, cx| is_held(cx)));
        // Nothing is left that could end it again.
        wait(1_000, vcx);
        assert_eq!(ends(&daemon).len(), 1);
    }
}

/// Another window in front takes the call from the user's hand.
#[gpui_kit::test]
fn a_held_call_is_over_when_its_window_is_left(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert!(vcx.update(|window, _| window.is_window_active()));
    assert!(press(&stores, By::Space, vcx));
    wait(900, vcx);
    vcx.deactivate_window();
    wait(200, vcx);
    assert_eq!(ends(&daemon), ["discard"]);
    assert!(!vcx.update(|_, cx| is_held(cx)));
}

/// A call that ends while it is held leaves nothing to end, and the next one isn't
/// held.
#[gpui_kit::test]
fn a_call_over_while_it_is_held_is_let_go(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    assert!(press(&stores, By::Space, vcx));
    daemon.returns::<methods::CallsGet>(call(true, "ended"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    wait(200, vcx);
    assert!(!vcx.update(|_, cx| is_held(cx)));
    vcx.update(|_, cx| release_space(cx));
    vcx.run_until_parked();
    assert!(ends(&daemon).is_empty());
}

/// A call that isn't held to talk takes no press.
#[gpui_kit::test]
fn another_call_is_not_held(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = in_a_call(cx);
    daemon.returns::<methods::CallsGet>(call(false, "listening"));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    assert!(!press(&stores, By::Space, vcx));
    assert!(daemon.calls::<methods::CallsBeginTalking>().is_empty());
}

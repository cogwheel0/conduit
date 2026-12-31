//! Stop comes where Send was: a second click meant for Send is none on it, in
//! the chat the message went out from alone.

use conduit_protocol::{Event, TurnStarted};

use super::first_message::sent;
use super::*;

/// A click on Stop, drawn as it is now; the stops asked for by then.
fn click_stop(daemon: &FakeDaemon, vcx: &mut VisualTestContext) -> usize {
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    let stop = vcx.debug_bounds("composer-stop").expect("Stop is shown");
    vcx.simulate_click(stop.center(), gpui_kit::Modifiers::none());
    vcx.run_until_parked();
    daemon.calls::<methods::TurnsStop>().len()
}

/// An answer begins in the chat shown, `id`.
fn answers(id: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        let started = TurnStarted {
            chat_id: id.into(),
            message_id: format!("{id}-answer"),
            model: "m".into(),
            companion_ids: vec![],
            over: vec![],
            display_names: Default::default(),
            queued_here: false,
        };
        let store = p.chat.as_ref().expect("a chat is shown").store.clone();
        store.update(cx, |s, cx| s.on_event(&Event::TurnStarted(started), cx));
    });
    vcx.run_until_parked();
}

/// Also once the new chat has its id.
#[gpui_kit::test]
fn a_second_click_stops_no_message_just_sent(cx: &mut TestAppContext) {
    let (daemon, _, _, held, vcx) = sent(false, cx);
    assert_eq!(click_stop(&daemon, vcx), 0);
    held.release();
    vcx.run_until_parked();
    assert_eq!(click_stop(&daemon, vcx), 0);
    vcx.executor()
        .advance_clock(std::time::Duration::from_millis(500));
    assert_eq!(click_stop(&daemon, vcx), 1);
}

/// Whether Stop was drawn for the message sent before the other chat came up,
/// or only there.
#[gpui_kit::test]
fn another_chats_answer_is_stopped_at_once(cx: &mut TestAppContext) {
    for drawn in [false, true] {
        let (daemon, stores, pane, _held, vcx) = sent(false, cx);
        if drawn {
            assert_eq!(click_stop(&daemon, vcx), 0);
        }
        stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
        vcx.run_until_parked();
        answers("c2", &pane, vcx);
        assert_eq!(click_stop(&daemon, vcx), 1, "drawn before: {drawn}");
    }
}

/// `/stop` is answered here: an answer that begins later is stopped at once.
#[gpui_kit::test]
fn a_command_sent_here_is_no_message(cx: &mut TestAppContext) {
    const CHAT: &str = "local:hermes_s1";
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::HermesCatalog>(|_| {
        Ok(serde_json::json!({"commands": [{"name": "stop", "action": "stop"}]}))
    });
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    stores.navigation.update(vcx, |n, cx| n.open(CHAT, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.set_text("/stop ", window, cx);
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
    let left = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(left, "", "the command wasn't taken");
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
    let before = daemon.calls::<methods::TurnsStop>().len();
    answers(CHAT, &pane, vcx);
    assert_eq!(click_stop(&daemon, vcx), before + 1);
}

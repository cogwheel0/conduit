//! The call store's tests.

use super::*;
use crate::stores::accounts::tests::{account, list};

/// A call that started while the refresh was out stays: the refresh's
/// older answer is not applied over it.
#[gpui_kit::test]
fn a_call_seen_after_a_refresh_was_asked_stays(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let state = |json: serde_json::Value| -> CallState { serde_json::from_value(json).unwrap() };
    daemon.returns::<methods::CallsGet>(state(serde_json::json!({"phase": "idle", "call": 4})));
    let held = daemon.hold::<methods::CallsGet>();
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    // The next call's event comes before the refresh's answer is taken.
    let on = state(serde_json::json!({
        "phase": "listening", "call": 5, "mode": "realtime", "chatId": "c1"
    }));
    stores.call.update(vcx, |c, cx| c.apply(on, cx));
    drop(held);
    vcx.run_until_parked();
    assert!(
        stores.call.read_with(vcx, |c, _| c.is_active()),
        "the refresh's older answer ended the call"
    );
}

/// Stop Work names the request it is shown for, once. It is off until that
/// is answered, but not for the next request.
#[gpui_kit::test]
fn stop_work_waits_for_its_answer(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let works = |request: i64| -> CallState {
        serde_json::from_value(serde_json::json!({
            "phase": "sending", "call": 1, "mode": "realtime",
            "canStopWork": true, "workRequest": request
        }))
        .unwrap()
    };
    let on = |vcx: &mut gpui_kit::VisualTestContext| {
        stores.call.read_with(vcx, |c, _| c.can_stop_work())
    };
    // The request goes on, as another answer would have been stopped.
    daemon.returns::<methods::CallsStopWork>(works(3));
    stores.call.update(vcx, |c, cx| c.apply(works(3), cx));
    assert!(on(vcx));
    let held = daemon.hold::<methods::CallsStopWork>();
    for _ in 0..2 {
        stores.call.update(vcx, |c, cx| c.stop_work(cx));
        vcx.run_until_parked();
        assert!(!on(vcx));
    }
    assert_eq!(
        daemon.calls::<methods::CallsStopWork>(),
        [serde_json::json!({"request": 3})]
    );
    drop(held);
    vcx.run_until_parked();
    assert!(on(vcx));
    stores.call.update(vcx, |c, cx| {
        c.stop_work(cx);
        c.apply(works(4), cx);
    });
    assert!(on(vcx), "the next request");
}

/// A restarted daemon numbers its calls from 0 again: its first answer
/// is the call now, whatever the last daemon numbered.
#[gpui_kit::test]
fn a_restarted_daemon_ends_the_last_ones_call(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let state = |json: serde_json::Value| -> CallState { serde_json::from_value(json).unwrap() };
    let on = state(serde_json::json!({
        "phase": "listening", "call": 4, "mode": "realtime", "chatId": "c1"
    }));
    stores.call.update(vcx, |c, cx| c.apply(on, cx));
    assert!(stores.call.read_with(vcx, |c, _| c.is_active()));
    daemon.returns::<methods::CallsGet>(state(serde_json::json!({"phase": "idle", "call": 0})));
    stores.call.update(vcx, |c, cx| c.refresh(cx));
    vcx.run_until_parked();
    assert!(
        !stores.call.read_with(vcx, |c, _| c.is_active()),
        "the last daemon's call stayed on"
    );
    daemon.returns::<methods::CallsStart>(state(serde_json::json!({
        "phase": "starting", "call": 1, "mode": "realtime"
    })));
    stores
        .call
        .update(vcx, |c, cx| c.start(None, None, None, false, cx));
    vcx.run_until_parked();
    assert!(
        stores.call.read_with(vcx, |c, _| c.is_active()),
        "a new call never showed"
    );
}

/// A page that says when it closed, as the WebRTC peer's page stops its
/// microphone when dropped.
struct Page(&'static str, Rc<std::cell::RefCell<Vec<&'static str>>>);

impl Drop for Page {
    fn drop(&mut self) {
        self.1.borrow_mut().push(self.0);
    }
}

/// A peer stopped (`audioStop`) or replaced while its page was still
/// opening: the page that lands closes, and the peer in use stays.
#[test]
fn a_peer_stopped_while_it_starts_is_not_kept() {
    let closed = Rc::new(std::cell::RefCell::new(Vec::new()));
    let mut slot = PeerSlot::default();
    let a = slot.begin("/calls/a");
    assert!(!slot.end(PeerOwner::Path("/calls/a")));
    let refused = slot.install(a, Page("a", closed.clone()), true);
    assert!(refused.is_err(), "a stopped start's page was kept");
    drop(refused);
    assert_eq!(*closed.borrow(), ["a"]);
    assert!(slot.get().is_none());
    // Replaced: the newer start's page is the one kept.
    let b = slot.begin("/calls/b");
    let c = slot.begin("/calls/c");
    assert!(slot.install(b, Page("b", closed.clone()), true).is_err());
    assert!(slot.install(c, Page("c", closed.clone()), true).is_ok());
    assert_eq!(*closed.borrow(), ["a", "b"]);
    assert_eq!(slot.get().map(|p| p.0), Some("c"));
    // A call over meanwhile keeps nothing either.
    let d = slot.begin("/calls/d");
    assert!(slot.install(d, Page("d", closed.clone()), false).is_err());
}

/// The link to the daemon ending (its socket closed or failed) ends
/// that peer by the one teardown: its page closes, which stops the
/// microphone. The same end for an older peer leaves a newer one alone,
/// and ending twice is nothing.
#[test]
fn a_peer_whose_link_ended_closes_its_page() {
    let (page_tx, page_rx) = mpsc::unbounded::<String>();
    let (daemon_tx, daemon_rx) = mpsc::unbounded::<String>();
    let mut events = peer_events(page_rx, daemon_rx);
    daemon_tx
        .unbounded_send(r#"{"type":"mic"}"#.into())
        .unwrap();
    drop(daemon_tx);
    // Everything ready now, the page still open (so never "all done").
    let mut heard = Vec::new();
    while let Some(Some(e)) = futures::FutureExt::now_or_never(events.next()) {
        heard.push(e);
    }
    assert_eq!(
        heard,
        [
            PeerEvent::Daemon(r#"{"type":"mic"}"#.into()),
            PeerEvent::LinkEnded
        ],
        "the link's end went unheard while the page was still open"
    );
    drop(page_tx);

    let closed = Rc::new(std::cell::RefCell::new(Vec::new()));
    let mut slot = PeerSlot::default();
    let old = slot.begin("/calls/a");
    assert!(slot.install(old, Page("a", closed.clone()), true).is_ok());
    assert!(
        slot.end(PeerOwner::Ticket(old)),
        "the ended link's page stayed open"
    );
    assert_eq!(*closed.borrow(), ["a"]);
    assert!(!slot.end(PeerOwner::Ticket(old)));
    let new = slot.begin("/calls/b");
    assert!(slot.install(new, Page("b", closed.clone()), true).is_ok());
    assert!(
        !slot.end(PeerOwner::Ticket(old)),
        "an old link's end closed the new page"
    );
    assert!(!slot.end(PeerOwner::Path("/calls/a")));
    assert_eq!(slot.get().map(|p| p.0), Some("b"));
}

/// A socket half whose close never completes (a gateway that never
/// answers the close).
struct NeverCloses;

impl futures::Sink<conduit_daemon::http::SocketMessage> for NeverCloses {
    type Error = ();

    fn poll_ready(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), ()>> {
        std::task::Poll::Ready(Ok(()))
    }

    fn start_send(
        self: std::pin::Pin<&mut Self>,
        _: conduit_daemon::http::SocketMessage,
    ) -> Result<(), ()> {
        Ok(())
    }

    fn poll_flush(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), ()>> {
        std::task::Poll::Ready(Ok(()))
    }

    fn poll_close(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), ()>> {
        std::task::Poll::Pending
    }
}

/// The daemon's socket ends but closing it never completes: the peer is
/// still torn down (its page closes, which stops the microphone) and
/// its slot freed, never waiting on the close. A later start on the same
/// call still opens.
#[test]
fn a_link_whose_close_hangs_still_ends_its_peer() {
    let (page_tx, page_rx) = mpsc::unbounded::<String>();
    let (_to_daemon_tx, to_daemon_rx) = mpsc::unbounded::<String>();
    let (daemon_tx, daemon_rx) = mpsc::unbounded::<String>();
    let ended =
        futures::stream::iter(Vec::<Result<conduit_daemon::http::SocketMessage, ()>>::new());
    let mut pool = futures::executor::LocalPool::new();
    futures::task::LocalSpawnExt::spawn_local(
        &pool.spawner(),
        peer_link(NeverCloses, ended, to_daemon_rx, daemon_tx),
    )
    .unwrap();
    // The link task is now stuck in the close, for good.
    pool.run_until_stalled();
    let mut events = peer_events(page_rx, daemon_rx);
    let mut heard = Vec::new();
    while let Some(Some(e)) = futures::FutureExt::now_or_never(events.next()) {
        heard.push(e);
    }
    assert_eq!(
        heard,
        [PeerEvent::LinkEnded],
        "the peer waited on the socket's close"
    );
    let closed = Rc::new(std::cell::RefCell::new(Vec::new()));
    let mut slot = PeerSlot::default();
    let first = slot.begin("/calls/a");
    assert!(slot.install(first, Page("a", closed.clone()), true).is_ok());
    assert!(slot.end(PeerOwner::Ticket(first)));
    assert_eq!(
        *closed.borrow(),
        ["a"],
        "the page (and microphone) stayed on"
    );
    assert!(slot.get().is_none(), "the peer's slot was not freed");
    let again = slot.begin("/calls/a");
    assert!(
        slot.install(again, Page("a2", closed.clone()), true)
            .is_ok()
    );
    assert_eq!(slot.get().map(|p| p.0), Some("a2"));
    drop(page_tx);
}

#[test]
fn the_daemon_messages_become_engine_commands() {
    use serde_json::json;
    assert_eq!(
        command_of(&json!({"type": "capture", "enabled": true})),
        Some(AudioCommand::Capture(true))
    );
    assert_eq!(
        command_of(&json!({
            "type": "enqueue", "responseId": "r", "itemId": "i",
            "contentIndex": 0, "pcm": "AQD//w=="
        })),
        Some(AudioCommand::Enqueue {
            response_id: "r".into(),
            item_id: "i".into(),
            content_index: 0,
            pcm: vec![1, -1],
        })
    );
    assert_eq!(
        command_of(&json!({"type": "clear", "clearId": 3})),
        Some(AudioCommand::Clear(3))
    );
    assert_eq!(command_of(&json!({"type": "nonsense"})), None);
    let cleared = json_of(AudioOut::Cleared {
        clear_id: 3,
        items: vec![realtime::Rendered {
            response_id: "r".into(),
            item_id: "i".into(),
            content_index: 0,
            samples: 480,
        }],
    });
    assert_eq!(cleared["items"][0]["samples"], 480);
}

#[test]
fn only_lasting_problems_end_a_listen() {
    assert_eq!(
        failure_of(&Notice::MicrophoneDenied),
        Some(CallListenFailure::MicrophoneDenied)
    );
    assert_eq!(failure_of(&Notice::TranscriptionFailed(None)), None);
    assert!(is_active(CallPhase::Paused));
    assert!(!is_active(CallPhase::Error));
}

/// A mute ends the listen, not what was said in it: its words come under its
/// own number while the next listen has begun on ears of its own.
#[gpui_kit::test]
fn a_muted_listens_words_still_come_while_the_next_one_listens(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::Phase;
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let _starting = daemon.hold::<methods::DictationStatus>();
    let state = |json: serde_json::Value| -> CallState { serde_json::from_value(json).unwrap() };
    let on = state(serde_json::json!({"phase": "listening", "call": 1, "chatId": "c1"}));
    let command = |kind: &str, listen: i64| -> CallCommand {
        serde_json::from_value(serde_json::json!({"id": listen, "kind": kind, "listen": listen}))
            .unwrap()
    };
    let accounts = stores.accounts.clone();
    accounts.update(vcx, |s, cx| {
        s.adopt(list(vec![account("a", "Avery", true, true)]), cx)
    });
    let first = stores.call.update(vcx, |c, cx| {
        c.set_input(Some(InputOverride::Denied), cx);
        c.apply(on, cx);
        c.accounts = Some(accounts);
        c.on_command(command("listen", 1), cx);
        // Its words are the account's that has the chats.
        assert_eq!(c.listen.as_ref().unwrap().account.as_deref(), Some("a"));
        // What was said is with the server.
        c.ears.update(cx, |e, _| e.phase = Phase::Transcribing);
        let first = c.ears.clone();
        c.on_command(command("finishListen", 1), cx);
        c.on_command(command("listen", 2), cx);
        first
    });
    vcx.run_until_parked();
    stores.call.read_with(vcx, |c, cx| {
        assert!(c.ears != first && c.ears.read(cx).is_active());
        assert_eq!(first.read(cx).phase, Phase::Transcribing);
    });

    first.update(vcx, |_, cx| {
        cx.emit(DictationEvent::Text {
            text: "two herons".into(),
            done: true,
        });
        cx.emit(DictationEvent::Ended { restore: false });
    });
    vcx.run_until_parked();
    let told: Vec<_> = daemon
        .calls::<methods::CallsReport>()
        .into_iter()
        .filter(|r| r["listen"] == 1)
        .map(|r| (r["kind"].clone(), r["text"].clone()))
        .collect();
    assert_eq!(
        serde_json::json!(told),
        serde_json::json!([["words", "two herons"], ["ended", null]])
    );
    stores.call.read_with(vcx, |c, _| {
        assert!(c.finishing.is_empty() && c.listen.is_some());
    });
}

/// A call that ends does not wait for what was said before a mute.
#[gpui_kit::test]
fn an_ended_call_drops_the_ears_of_a_muted_listen(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::Phase;
    let (_daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let state = |json: serde_json::Value| -> CallState { serde_json::from_value(json).unwrap() };
    let on = state(serde_json::json!({"phase": "listening", "call": 1, "chatId": "c1"}));
    let over = state(serde_json::json!({"phase": "idle", "call": 1}));
    stores.call.update(vcx, |c, cx| {
        c.set_input(Some(InputOverride::Denied), cx);
        c.apply(on, cx);
        c.listen = Some(Listen {
            listen: 1,
            continuous: false,
            model_id: None,
            account: None,
        });
        c.ears.update(cx, |e, _| e.phase = Phase::Transcribing);
        c.finish_listening(cx);
        assert_eq!(c.finishing.len(), 1);
        c.apply(over, cx);
        assert!(c.finishing.is_empty());
    });
}

/// What was said before a mute can no longer be made out: the call says why,
/// as it does for a listen that goes on.
#[gpui_kit::test]
fn a_muted_listen_that_fails_says_why(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::Phase;
    let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
    let state = |json: serde_json::Value| -> CallState { serde_json::from_value(json).unwrap() };
    let ears = stores.call.update(vcx, |c, cx| {
        c.set_input(Some(InputOverride::Denied), cx);
        c.apply(
            state(serde_json::json!({"phase": "listening", "call": 1, "chatId": "c1"})),
            cx,
        );
        c.listen = Some(Listen {
            listen: 1,
            continuous: false,
            model_id: None,
            account: None,
        });
        c.ears.update(cx, |e, _| e.phase = Phase::Transcribing);
        let ears = c.ears.clone();
        c.finish_listening(cx);
        ears
    });
    ears.update(vcx, |e, cx| {
        e.notice = Some(Notice::ServerUnavailable);
        cx.emit(DictationEvent::Ended { restore: false });
    });
    vcx.run_until_parked();
    let told = daemon.calls::<methods::CallsReport>();
    assert_eq!(told.last().unwrap()["kind"], "failed");
    stores.call.update(vcx, |c, cx| {
        c.apply(
            state(serde_json::json!({"phase": "error", "call": 1, "errorKind": "other"})),
            cx,
        );
        let l10n = cx.l10n();
        assert_eq!(
            crate::views::chat::call::error_text(c, l10n),
            l10n.desktop_server_does_not_transcribe()
        );
    });
}

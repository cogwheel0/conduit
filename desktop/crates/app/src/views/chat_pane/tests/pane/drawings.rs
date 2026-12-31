//! What a chart or diagram in the open chat asks to send.

use serde_json::json;

use super::*;
use crate::shell::sheet::{AutoAnswer, AutoAnswered, HeldAnswers};
use crate::views::chat::rows::{RowHost, RowSink};
use crate::views::chat::visualization::VisualizationView;
use crate::views::chat::visualization::tests::{FakePage, drawing};

/// `turns.send` as the daemon answers it when it takes a message.
fn taken() -> serde_json::Value {
    json!({"chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"})
}

/// The page hears of its message once the chat took it, or that it didn't: the
/// server refused it, which the person is told, or they said no to what would go
/// along.
#[gpui_kit::test]
fn a_drawing_hears_what_became_of_its_message(cx: &mut TestAppContext) {
    let refused = conduit_daemon::protocol::error("net.connectionFailed", "away");
    let mut asks = conduit_daemon::protocol::error("conflict", "not sent yet");
    for (key, value) in [
        ("reason", "earlierMessagesNotSent"),
        ("agreement", "up-to-m4"),
    ] {
        asks.args.insert(key.into(), value.into());
    }
    // What the daemon says, whether it asks about earlier messages, whether the
    // page hears that it went, and the notices.
    for (answer, asked_again, sent, notices) in [
        (Ok(taken()), false, true, 0),
        (Err(refused), false, false, 1),
        (Err(asks), true, false, 0),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        daemon.on::<methods::TurnsSend>(move |_| answer.clone());
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::Pane(pane.downgrade()),
            server_id: None,
            composer: None,
        };
        let shown = drawing("accepted", "<button>June</button>");
        let view = vcx.new(|_| VisualizationView::new("hears-v1".into(), host, shown.clone()));
        view.update(vcx, |v, cx| v.set(&shown, true, true, cx));
        let page = FakePage::open(&view, vcx);
        page.start(vcx);
        page.say(json!({"type": "initialized"}), vcx);
        page.heard();
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        let reply = |yes: bool, vcx: &mut VisualTestContext| {
            let mut asked =
                vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
            assert_eq!(asked.len(), 1, "questions up");
            let _ = asked.remove(0).send(yes);
            vcx.run_until_parked();
        };
        let sending = daemon.hold::<methods::TurnsSend>();
        page.say(
            json!({"type": "send-message", "requestId": "1", "text": "Show June"}),
            vcx,
        );
        reply(true, vcx);
        assert!(page.heard().is_empty(), "told before the chat answered");
        sending.release();
        vcx.run_until_parked();
        if asked_again {
            assert!(page.heard().is_empty(), "told before the person answered");
            reply(false, vcx);
        }
        assert_eq!(page.told.borrow().last().unwrap()["sent"], sent);
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, notices, "sent: {sent}");
    }
}

/// The person is asked each time, with the words it wants to send; a yes sends
/// them alone, and one no ends it for that drawing.
#[gpui_kit::test]
fn a_drawing_sends_only_what_the_person_agrees_to(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::TurnsSend>(|_| Ok(taken()));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::Pane(pane.downgrade()),
        server_id: None,
        composer: None,
    };
    let shown = drawing("accepted", "<button>June</button>");
    let view = vcx.new(|_| VisualizationView::new("asks-v1".into(), host, shown.clone()));
    let may = |yes: bool, vcx: &mut VisualTestContext| {
        view.update(vcx, |v, cx| v.set(&shown, true, yes, cx));
    };
    may(true, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store
            .update(cx, |c, _| c.attachments.push(uploaded("beds.pdf")));
        p.composer
            .update(cx, |c, cx| c.set_text("My own words", window, cx));
    });
    let page = FakePage::open(&view, vcx);
    page.start(vcx);
    let ask = |n: usize, text: &str, vcx: &mut VisualTestContext| {
        page.heard();
        page.say(
            json!({"type": "send-message", "requestId": format!("{n}"), "text": text}),
            vcx,
        );
        let told = page.told.borrow().clone();
        let asked = vcx.read(|cx| cx.try_global::<AutoAnswered>().map_or(0, |a| a.0.len()));
        (told.last().map(|m| m["sent"].clone()), asked)
    };
    let answer = |yes: bool, vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(yes))));
    };
    answer(true, vcx);

    // Asked while it starts: only once it has run.
    assert_eq!(ask(1, "Show June", vcx), (None, 0));
    page.say(json!({"type": "initialized"}), vcx);
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Show June");
    assert_eq!(sent[0]["model"], "k");
    let files = &sent[0]["fileIds"];
    assert!(files.is_null() || files == &json!([]), "{files}");
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer.read(cx).text(cx), "My own words");
        assert_eq!(p.composer_store.read(cx).attachments.len(), 1);
    });
    assert_eq!(page.told.borrow().last().unwrap()["sent"], true);

    // Nothing to send, or no message may go now: not even asked.
    assert_eq!(ask(2, "  ", vcx), (Some(json!(false)), 1));
    may(false, vcx);
    assert_eq!(ask(3, "Show July", vcx), (Some(json!(false)), 1));
    may(true, vcx);
    let listing = daemon.hold::<methods::ModelsList>();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    vcx.run_until_parked();
    let list_out = ask(3, "Show July", vcx);
    assert_eq!(list_out, (Some(json!(false)), 1), "asked with its list out");
    listing.release();
    vcx.run_until_parked();

    answer(false, vcx);
    assert_eq!(ask(4, "Show July", vcx), (Some(json!(false)), 2));
    answer(true, vcx);
    assert_eq!(ask(5, "Show July", vcx), (Some(json!(false)), 2));
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);

    // Another version of the answer can have another drawing in the same place.
    for (html, asked) in [
        ("<button>Next June</button>", 3),
        ("<button>June</button>", 3),
    ] {
        view.update(vcx, |v, cx| {
            v.set(&drawing("accepted", html), true, true, cx)
        });
        let page = FakePage::open(&view, vcx);
        page.start(vcx);
        page.say(json!({"type": "initialized"}), vcx);
        page.say(
            json!({"type": "send-message", "requestId": "6", "text": "Show July"}),
            vcx,
        );
        vcx.read(|cx| assert_eq!(cx.global::<AutoAnswered>().0.len(), asked, "{html}"));
    }
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2);
}

//! What a chart or diagram in the open chat asks to send.

use serde_json::json;

use super::*;
use crate::shell::sheet::{AutoAnswer, AutoAnswered};
use crate::views::chat::rows::{RowHost, RowSink};
use crate::views::chat::visualization::VisualizationView;
use crate::views::chat::visualization::tests::{FakePage, drawing};

/// The person is asked each time, with the words it wants to send; a yes sends
/// them alone, and one no ends it for that drawing.
#[gpui_kit::test]
fn a_drawing_sends_only_what_the_person_agrees_to(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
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

    answer(false, vcx);
    assert_eq!(ask(4, "Show July", vcx), (Some(json!(false)), 2));
    answer(true, vcx);
    assert_eq!(ask(5, "Show July", vcx), (Some(json!(false)), 2));
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
}

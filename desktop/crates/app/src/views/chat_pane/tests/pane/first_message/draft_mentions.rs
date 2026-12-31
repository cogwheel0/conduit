//! What is picked in the message box (`@`, `$`) and not sent yet: it is with the
//! words of its draft.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use conduit_protocol::{ComposerMentionDto, MentionKind};
use serde_json::{Value, json};

use super::*;

/// What the daemon stores of each draft.
type Stored = Arc<Mutex<BTreeMap<String, Value>>>;

fn stores_drafts(daemon: &FakeDaemon) -> Stored {
    let drafts = Stored::default();
    let of = |p: &Value| p["chatId"].as_str().unwrap_or_default().to_string();
    let read = drafts.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let draft = read.lock().unwrap().get(&of(p)).cloned();
        Ok(draft.unwrap_or_else(|| json!({"text": ""})))
    });
    let saved = drafts.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        if p["text"].is_string() {
            let draft = json!({"text": p["text"], "mentions": p["mentions"]});
            saved.lock().unwrap().insert(of(p), draft);
        }
        Ok(json!({"text": ""}))
    });
    drafts
}

const WORDS: &str = "Check $Tides now";

/// The skill picked in [`WORDS`].
fn tides() -> ComposerMentionDto {
    ComposerMentionDto {
        start: 6,
        end: 12,
        id: "tide-tables".into(),
        label: "Tides".into(),
        id_type: "M".into(),
        kind: MentionKind::Skill,
    }
}

fn pick(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.restore_with(WORDS, &[tides()], window, cx))
    });
    wait(vcx);
}

fn picked(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<ComposerMentionDto> {
    pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx))
}

fn wait(vcx: &mut VisualTestContext) {
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
}

/// A skill picked in New Chat goes with the message after a look at another chat.
/// Where its words are others by then, its name is text, as if nobody had picked it.
#[gpui_kit::test]
fn a_picked_skill_is_sent_after_a_look_at_another_chat(cx: &mut TestAppContext) {
    for (words, names) in [
        (WORDS, vec![tides()]),
        ("So check $Tides now", vec![]),
        ("Check  $Tides now", vec![]),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let drafts = stores_drafts(&daemon);
        daemon.on::<methods::ModelsList>(|_| {
            Ok(json!({"models": [{"id": "k", "name": "Kestrel"}], "selectedId": "k"}))
        });
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(json!({"chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"}))
        });
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
        });
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        pick(&pane, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        wait(vcx);
        assert_eq!(picked(&pane, vcx), []);
        drafts.lock().unwrap().get_mut("").expect("a draft")["text"] = words.into();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait(vcx);
        assert_eq!(typed(&pane, vcx), words);
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.offline = false;
                c.submit(window, cx);
            })
        });
        wait(vcx);
        let sends = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sends.len(), 1, "{words}");
        assert_eq!(sends[0]["text"], words);
        let sent: Vec<ComposerMentionDto> =
            serde_json::from_value(sends[0]["mentions"].clone()).unwrap_or_default();
        assert_eq!(sent, names, "{words}");
    }
}

/// A message refused with another chat open is in its chat's draft with what was
/// picked in it.
#[gpui_kit::test]
fn a_refused_message_keeps_its_skill_in_a_chat_that_is_not_open(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    let drafts = stores_drafts(&daemon);
    held.release();
    vcx.run_until_parked();
    pick(&pane, vcx);
    let adding = daemon.hold::<methods::QueueAdd>();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            (c.streaming, c.queue_offer) = (true, true);
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
    assert_eq!(queued(&daemon).len(), 1, "not on its way");
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    adding.release();
    wait(vcx);
    let kept = drafts.lock().unwrap()["c1"].clone();
    assert_eq!(kept["text"], WORDS);
    assert_eq!(kept["mentions"], json!([tides()]));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    wait(vcx);
    assert_eq!(typed(&pane, vcx), WORDS);
    assert_eq!(picked(&pane, vcx), [tides()]);
}

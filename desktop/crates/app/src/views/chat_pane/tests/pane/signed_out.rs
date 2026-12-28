//! The message boxes of Hermes chats when the connection in use changes: the
//! daemon has other drafts for them once the user signed out of it.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use super::*;

const OPEN: &str = "local:hermes_s1";
const LEFT: &str = "local:hermes_s2";

/// The stored drafts, by chat, as the daemon keeps them.
type Kept = Arc<Mutex<BTreeMap<String, serde_json::Value>>>;

fn keep_drafts(daemon: &FakeDaemon) -> Kept {
    let kept = Kept::default();
    let chat = |p: &serde_json::Value| p["chatId"].as_str().unwrap_or_default().to_string();
    let none = || serde_json::json!({"text": "", "items": []});
    let to = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let mut kept = to.lock().unwrap();
        let draft = kept.entry(chat(p)).or_insert_with(none);
        for part in ["text", "items"] {
            if !p[part].is_null() {
                draft[part] = p[part].clone();
            }
        }
        Ok(serde_json::json!({"text": ""}))
    });
    let from = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let draft = from.lock().unwrap().get(&chat(p)).cloned();
        Ok(draft.unwrap_or_else(none))
    });
    kept
}

/// The connection in use goes by `name` now: the daemon gives it another one
/// when its credentials change.
fn connected_as(name: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    let list = serde_json::json!({
        "enabled": true,
        "activeId": "a",
        "connection": name,
        "connections": [
            {"id": "a", "name": "Harbour", "baseUrl": "http://127.0.0.1:20401",
             "mode": "desktop", "active": true},
        ],
    });
    let list = serde_json::from_value(list).unwrap();
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(list, cx));
    vcx.run_until_parked();
}

fn open(chat: &str, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
    vcx.run_until_parked();
}

fn type_in(words: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(words);
}

fn knowledge_of(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
    pane.read_with(vcx, |p, cx| {
        let known = &p.composer_store.read(cx).knowledge;
        known.iter().map(|k| k.name.clone()).collect()
    })
}

/// `words` and a knowledge base, not sent, in each of `chats`.
fn write_in(
    chats: &[&str],
    words: &str,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) {
    for chat in chats {
        open(chat, stores, vcx);
        type_in(words, pane, vcx);
        let base = serde_json::json!({"id": "k1", "name": "Garden"});
        let base = serde_json::from_value(base).unwrap();
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |s, cx| s.add_knowledge(base, cx))
        });
        wait_past_saves(vcx);
    }
}

/// Signed out, the next one who signs in can be another person: no Hermes chat
/// shows or stores what was written before, the open one included. Any other
/// chat keeps its own.
#[gpui_kit::test]
fn a_sign_out_empties_the_boxes_of_hermes_chats(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    connected_as("run:1", &stores, vcx);
    write_in(&["c1", LEFT, OPEN], "Half a thought", &stores, &pane, vcx);
    assert_eq!(text_of(&pane, vcx), "Half a thought");
    assert_eq!(kept.lock().unwrap().len(), 3);

    kept.lock().unwrap().retain(|chat, _| chat == "c1");
    connected_as("run:2", &stores, vcx);
    assert_eq!(text_of(&pane, vcx), "");
    assert!(knowledge_of(&pane, vcx).is_empty());
    type_in("Of the next one", &pane, vcx);
    wait_past_saves(vcx);
    let draft = kept.lock().unwrap()[OPEN].clone();
    assert_eq!(draft["text"], "Of the next one");
    assert_eq!(draft["items"], serde_json::json!([]));

    open(LEFT, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
    assert!(knowledge_of(&pane, vcx).is_empty());
    open("c1", &stores, vcx);
    assert_eq!(text_of(&pane, vcx), "Half a thought");
    assert_eq!(knowledge_of(&pane, vcx), ["Garden"]);
}

/// Another key or a renewed token: the drafts are the same ones, and what was
/// typed a moment ago and is not stored yet stays.
#[gpui_kit::test]
fn another_key_leaves_the_boxes_as_they_are(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    connected_as("run:1", &stores, vcx);
    write_in(&[LEFT, OPEN], "Half a thought", &stores, &pane, vcx);
    type_in(", and more", &pane, vcx);
    connected_as("run:2", &stores, vcx);
    assert_eq!(text_of(&pane, vcx), "Half a thought, and more");
    assert_eq!(knowledge_of(&pane, vcx), ["Garden"]);
    wait_past_saves(vcx);
    let draft = kept.lock().unwrap()[OPEN].clone();
    assert_eq!(draft["text"], "Half a thought, and more");
    open(LEFT, &stores, vcx);
    assert_eq!(text_of(&pane, vcx), "Half a thought");
    assert_eq!(knowledge_of(&pane, vcx), ["Garden"]);
}

/// The chat was just opened, and its draft was asked for before the sign-out.
#[gpui_kit::test]
fn a_draft_asked_for_before_the_sign_out_is_not_shown(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    connected_as("run:1", &stores, vcx);
    write_in(&[OPEN, "c1"], "Half a thought", &stores, &pane, vcx);
    let asked = daemon.calls::<methods::DraftsGet>().len();
    let read = daemon.hold_one::<methods::DraftsGet>(asked);
    open(OPEN, &stores, vcx);
    kept.lock().unwrap().clear();
    connected_as("run:2", &stores, vcx);
    read.release();
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
    assert!(knowledge_of(&pane, vcx).is_empty());
}

/// With Hermes off, the daemon keeps no draft for its chats and has none to
/// tell: what is in the box stays.
#[gpui_kit::test]
fn a_box_stays_while_its_draft_cannot_be_told(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    connected_as("run:1", &stores, vcx);
    write_in(&[OPEN], "Half a thought", &stores, &pane, vcx);
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
    connected_as("run:2", &stores, vcx);
    assert_eq!(text_of(&pane, vcx), "Half a thought");
    assert_eq!(knowledge_of(&pane, vcx), ["Garden"]);
}

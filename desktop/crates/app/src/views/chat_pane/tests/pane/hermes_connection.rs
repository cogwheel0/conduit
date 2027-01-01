//! The message boxes of Hermes chats when the connection in use changes: the
//! daemon can have other drafts for them then, and has none after a sign-out.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use super::*;
use crate::stores::chat::BusyMode;
use crate::stores::hermes_admin::follow_pages;
use crate::stores::navigation::Selection;

const OPEN: &str = "local:hermes_s1";
const LEFT: &str = "local:hermes_s2";

/// The stored drafts, by chat, as the daemon keeps them.
type Kept = Arc<Mutex<BTreeMap<String, serde_json::Value>>>;

fn chat_of(p: &serde_json::Value) -> String {
    p["chatId"].as_str().unwrap_or_default().to_string()
}

fn keep_drafts(daemon: &FakeDaemon) -> Kept {
    let kept = Kept::default();
    let none = || serde_json::json!({"text": "", "items": []});
    let to = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let mut kept = to.lock().unwrap();
        let draft = kept.entry(chat_of(p)).or_insert_with(none);
        for part in ["text", "items"] {
            if !p[part].is_null() {
                draft[part] = p[part].clone();
            }
        }
        Ok(serde_json::json!({"text": ""}))
    });
    let from = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let draft = from.lock().unwrap().get(&chat_of(p)).cloned();
        Ok(draft.unwrap_or_else(none))
    });
    kept
}

/// The app's pages follow the connection, which goes by its first name.
fn connected(stores: &Stores, vcx: &mut VisualTestContext) {
    vcx.update(|_, cx| follow_pages(stores, cx));
    connected_as("run:1", stores, vcx);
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

/// The words in the box, and the knowledge beside them.
fn shown(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> (String, Vec<String>) {
    pane.read_with(vcx, |p, cx| {
        let known = &p.composer_store.read(cx).knowledge;
        let names = known.iter().map(|k| k.name.clone()).collect();
        (p.composer.read(cx).text(cx), names)
    })
}

fn written() -> (String, Vec<String>) {
    ("Half a thought".into(), vec!["Garden".into()])
}

/// [`written`], not sent, in each of `chats`.
fn write_in(chats: &[&str], stores: &Stores, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    for chat in chats {
        open(chat, stores, vcx);
        type_in("Half a thought", pane, vcx);
        let base = serde_json::json!({"id": "k1", "name": "Garden"});
        let base = serde_json::from_value(base).unwrap();
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |s, cx| s.add_knowledge(base, cx))
        });
        wait_past_saves(vcx);
        assert_eq!(shown(pane, vcx), written());
    }
}

/// The open Hermes chat closes, and nothing of it or of one left before is
/// stored: signed out, the next one who signs in can be another person. With
/// another key the stored drafts are still there. Any other chat keeps its own.
#[gpui_kit::test]
fn hermes_chats_start_from_what_is_stored_for_the_connection(cx: &mut TestAppContext) {
    for signed_out in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        connected(&stores, vcx);
        write_in(&["c1", LEFT, OPEN], &stores, &pane, vcx);
        type_in(", and more", &pane, vcx);
        if signed_out {
            kept.lock().unwrap().retain(|chat, _| chat == "c1");
        }
        let before = kept.lock().unwrap().clone();

        connected_as("run:2", &stores, vcx);
        wait_past_saves(vcx);
        stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(*n.selection(), Selection::New { temporary: false })
        });
        assert_eq!(shown(&pane, vcx), Default::default());
        assert_eq!(*kept.lock().unwrap(), before, "signed out: {signed_out}");

        for chat in [LEFT, OPEN, "c1"] {
            open(chat, &stores, vcx);
            wait_past_saves(vcx);
            let gone = signed_out && chat != "c1";
            let want = if gone { Default::default() } else { written() };
            assert_eq!(shown(&pane, vcx), want, "{chat}, signed out: {signed_out}");
        }
    }
}

/// What is written for a new chat stays as it is: it can go to any model.
#[gpui_kit::test]
fn a_new_chats_words_stay_over_a_sign_out(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    connected(&stores, vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    wait_past_saves(vcx);
    type_in("Half a thought", &pane, vcx);
    connected_as("run:2", &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(shown(&pane, vcx).0, "Half a thought");
}

/// The connection changes while the draft of the chat just opened is read: what
/// was in its box before comes back with the next read.
#[gpui_kit::test]
fn a_draft_being_read_as_the_connection_changes_is_not_lost(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    connected(&stores, vcx);
    write_in(&[OPEN, "c1"], &stores, &pane, vcx);
    let before = kept.lock().unwrap().clone();
    let read = daemon.hold_one::<methods::DraftsGet>(0);
    open(OPEN, &stores, vcx);
    assert!(pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_reading()));
    connected_as("run:2", &stores, vcx);
    read.release();
    wait_past_saves(vcx);
    assert_eq!(*kept.lock().unwrap(), before);
    open(OPEN, &stores, vcx);
    assert_eq!(shown(&pane, vcx), written());
}

/// A draft that could not be read is asked for again while its chat is left. The
/// answer to what was asked before a sign-out brings nothing back after it.
#[gpui_kit::test]
fn a_draft_asked_for_before_the_change_is_not_taken(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    connected(&stores, vcx);
    let base = serde_json::json!({"id": "k1", "kind": "knowledge", "name": "Garden"});
    let draft = serde_json::json!({"text": "Half a thought", "items": [{"context": base}]});
    kept.lock().unwrap().insert(LEFT.into(), draft);
    daemon.once::<methods::DraftsGet>(Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    open(LEFT, &stores, vcx);
    type_in("Below it", &pane, vcx);
    open("c1", &stores, vcx);
    let asked = daemon.calls::<methods::DraftsGet>().len();
    let read = daemon.hold_one::<methods::DraftsGet>(0);
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    vcx.run_until_parked();
    let calls = daemon.calls::<methods::DraftsGet>();
    assert_eq!(
        (calls.len(), chat_of(&calls[asked])),
        (asked + 1, LEFT.into())
    );

    kept.lock().unwrap().remove(LEFT);
    connected_as("run:2", &stores, vcx);
    read.release();
    wait_past_saves(vcx);
    open(LEFT, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(shown(&pane, vcx), Default::default());
    assert!(!kept.lock().unwrap().contains_key(LEFT));
}

/// A message on its way as the connection changes, and refused after that: the
/// daemon has put it back into the stored draft, where there still is one. The
/// window shows that once, and stores nothing of its own: opened again before
/// the message was refused, too, when nothing was stored.
#[gpui_kit::test]
fn a_message_refused_after_the_change_is_the_daemons_to_put_back(cx: &mut TestAppContext) {
    for (signed_out, opened_before, stays_open) in [
        (true, false, false),
        (false, false, false),
        (false, true, false),
        (true, true, true),
        (false, true, true),
    ] {
        let case = format!(
            "signed out: {signed_out}, opened before: {opened_before}, stays open: {stays_open}"
        );
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        // Knowledge goes with a message there.
        daemon.returns::<methods::ComposerOptions>(conduit_protocol::ComposerOptions {
            context: true,
            ..Default::default()
        });
        connected(&stores, vcx);
        write_in(&[OPEN], &stores, &pane, vcx);
        let stored = kept.lock().unwrap()[OPEN].clone();
        let taken = kept.clone();
        daemon.on::<methods::TurnsSend>(move |p| {
            assert_eq!(
                (&p["text"], &p["fromDraft"]),
                (&"Half a thought".into(), &true.into())
            );
            taken.lock().unwrap().remove(OPEN);
            Err(conduit_daemon::protocol::error("rpc.serverError", "no"))
        });
        let sent = daemon.hold::<methods::TurnsSend>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.offline = false;
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
        assert_eq!(shown(&pane, vcx), Default::default());

        connected_as("run:2", &stores, vcx);
        if opened_before {
            open(OPEN, &stores, vcx);
            wait_past_saves(vcx);
            assert_eq!(shown(&pane, vcx), Default::default(), "{case}");
            if !stays_open {
                open("c1", &stores, vcx);
            }
        }
        if !signed_out {
            kept.lock().unwrap().insert(OPEN.into(), stored);
        }
        let before = kept.lock().unwrap().clone();
        sent.release();
        wait_past_saves(vcx);
        assert_eq!(*kept.lock().unwrap(), before, "{case}");
        let want = if signed_out {
            Default::default()
        } else {
            written()
        };
        if stays_open {
            assert_eq!(shown(&pane, vcx), want, "{case}");
        }
        for _ in 0..2 {
            open(OPEN, &stores, vcx);
            wait_past_saves(vcx);
            assert_eq!(shown(&pane, vcx), want, "{case}");
            assert_eq!(*kept.lock().unwrap(), before, "{case}");
            open("c1", &stores, vcx);
        }
    }
}

/// Words typed in the chat meanwhile stay, behind those that came back.
#[gpui_kit::test]
fn words_typed_as_a_message_comes_back_stay_behind_it(cx: &mut TestAppContext) {
    for saved in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        connected(&stores, vcx);
        open(OPEN, &stores, vcx);
        type_in("Half a thought", &pane, vcx);
        wait_past_saves(vcx);
        let sent = refuse_what_is_sent(&daemon, &pane, vcx);
        kept.lock().unwrap().remove(OPEN);
        connected_as("run:2", &stores, vcx);
        open(OPEN, &stores, vcx);
        wait_past_saves(vcx);
        type_in("And more", &pane, vcx);
        if saved {
            wait_past_saves(vcx);
        }
        // As the daemon puts a message back: behind what is stored by then.
        let before = if saved { "And more\n\n" } else { "" };
        let back = serde_json::json!({"text": format!("{before}Half a thought"), "items": []});
        kept.lock().unwrap().insert(OPEN.into(), back);
        drop(sent);
        wait_past_saves(vcx);
        let all = "Half a thought\n\nAnd more";
        assert_eq!(shown(&pane, vcx).0, all, "saved: {saved}");
        assert_eq!(kept.lock().unwrap()[OPEN]["text"], all, "saved: {saved}");
    }
}

/// Sends what is in the box: the daemon is to refuse it once the hold is released.
fn refuse_what_is_sent(
    daemon: &FakeDaemon,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) -> crate::stores::rpc::fake::Hold {
    daemon.on::<methods::TurnsSend>(|_| {
        Err(conduit_daemon::protocol::error("rpc.serverError", "no"))
    });
    let sent = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
    sent
}

/// The stored draft of its chat could not be read as the message went out. Refused after
/// a sign-out, its words are not back, neither in the box nor stored.
#[gpui_kit::test]
fn a_message_sent_from_a_draft_not_read_stays_gone_after_a_sign_out(cx: &mut TestAppContext) {
    for open_again in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        connected(&stores, vcx);
        daemon.once::<methods::DraftsGet>(Err(conduit_daemon::protocol::error(
            "rpc.timeout",
            "slow",
        )));
        open(OPEN, &stores, vcx);
        type_in("Half a thought", &pane, vcx);
        let sent = refuse_what_is_sent(&daemon, &pane, vcx);
        connected_as("run:2", &stores, vcx);
        if open_again {
            open(OPEN, &stores, vcx);
        }
        drop(sent);
        wait_past_saves(vcx);
        open(OPEN, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(shown(&pane, vcx), Default::default(), "{open_again}");
        assert!(!kept.lock().unwrap().contains_key(OPEN), "{open_again}");
    }
}

/// Words that left a Hermes chat's box for something else than a message, as its
/// connection changes before the answer. They are the daemon's then, whether it says so
/// or the change is heard first: nothing of them is said, or stored from here.
#[gpui_kit::test]
fn words_cut_by_the_change_are_left_to_the_daemon_in_silence(cx: &mut TestAppContext) {
    for call in ["btw", "compress", "steer"] {
        for (says_so, heard_first) in [(true, false), (true, true), (false, true)] {
            let case = format!("{call}, says so: {says_so}, heard first: {heard_first}");
            let (daemon, stores, pane, vcx) = bench(cx);
            let kept = keep_drafts(&daemon);
            connected(&stores, vcx);
            daemon.on::<methods::HermesCatalog>(|_| {
                Ok(serde_json::json!({"commands": [
                    {"name": "btw", "action": "btw"},
                    {"name": "compress", "action": "compress"},
                ]}))
            });
            open(OPEN, &stores, vcx);
            let cut = move || {
                let code = if says_so {
                    "auth.sessionExpired"
                } else {
                    "internal"
                };
                let mut e = conduit_daemon::protocol::error(code, "Hermes gateway disconnected.");
                if says_so {
                    e.args.insert("connection".into(), "run:1".into());
                }
                Err(e)
            };
            daemon.on::<methods::HermesWorkAsk>(move |_| cut());
            daemon.on::<methods::HermesContextCompact>(move |_| cut());
            daemon.on::<methods::TurnsSteer>(move |_| cut());
            let held = (
                daemon.hold::<methods::HermesWorkAsk>(),
                daemon.hold::<methods::HermesContextCompact>(),
                daemon.hold::<methods::TurnsSteer>(),
            );
            let words = match call {
                "steer" => "And egrets?".to_string(),
                _ => format!("/{call} And egrets?"),
            };
            type_in(&words, &pane, vcx);
            pane.update_in(vcx, |p, window, cx| {
                let (text, mentions) = p.composer.update(cx, |c, cx| c.take_text(window, cx));
                match call {
                    "steer" => p.steer_text(text, mentions, BusyMode::Next, window, cx),
                    _ => p.send_text(text, mentions, window, cx),
                }
            });
            vcx.run_until_parked();
            let asked = daemon.calls::<methods::HermesWorkAsk>().len()
                + daemon.calls::<methods::HermesContextCompact>().len()
                + daemon.calls::<methods::TurnsSteer>().len();
            assert_eq!(asked, 1, "{case}");
            let typed = [
                daemon.calls::<methods::HermesWorkAsk>(),
                daemon.calls::<methods::HermesContextCompact>(),
            ]
            .concat();
            assert!(typed.iter().all(|p| p["typed"] == *words), "{case}");

            if heard_first {
                connected_as("run:2", &stores, vcx);
            }
            // As the daemon has it by then.
            let back = serde_json::json!({"text": words, "items": []});
            kept.lock().unwrap().insert(OPEN.into(), back);
            let saves = daemon.calls::<methods::DraftsSave>().len();
            drop(held);
            vcx.run_until_parked();
            if !heard_first {
                connected_as("run:2", &stores, vcx);
            }
            wait_past_saves(vcx);
            let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!(said, 0, "{case}");
            assert_eq!(shown(&pane, vcx), Default::default(), "{case}");
            let later = &daemon.calls::<methods::DraftsSave>()[saves..];
            assert!(!later.iter().any(|p| p["text"] == *words), "{case}");
            open(OPEN, &stores, vcx);
            wait_past_saves(vcx);
            assert_eq!(shown(&pane, vcx).0, words, "{case}");
            assert_eq!(kept.lock().unwrap()[OPEN]["text"], *words, "{case}");
        }
    }
}

/// The chat is opened again, and its draft asked for, before the message is refused:
/// what the daemon puts back then is asked for once that read is through.
#[gpui_kit::test]
fn a_message_that_comes_back_as_its_draft_is_read_is_not_missed(cx: &mut TestAppContext) {
    for read_fails in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        connected(&stores, vcx);
        open(OPEN, &stores, vcx);
        type_in("Half a thought", &pane, vcx);
        wait_past_saves(vcx);
        let sent = refuse_what_is_sent(&daemon, &pane, vcx);
        kept.lock().unwrap().remove(OPEN);
        connected_as("run:2", &stores, vcx);
        // What the draft says as it is asked for.
        daemon.once::<methods::DraftsGet>(match read_fails {
            true => Err(conduit_daemon::protocol::error("rpc.timeout", "slow")),
            false => {
                Ok(serde_json::from_value(serde_json::json!({"text": "", "items": []})).unwrap())
            }
        });
        let read = daemon.hold_one::<methods::DraftsGet>(0);
        open(OPEN, &stores, vcx);
        assert!(pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_reading()));
        let back = serde_json::json!({"text": "Half a thought", "items": []});
        kept.lock().unwrap().insert(OPEN.into(), back);
        drop(sent);
        vcx.run_until_parked();
        read.release();
        wait_past_saves(vcx);
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        assert_eq!(shown(&pane, vcx).0, "Half a thought", "{read_fails}");
        type_in(", and more", &pane, vcx);
        wait_past_saves(vcx);
        let all = kept.lock().unwrap()[OPEN]["text"].to_string();
        assert!(all.contains("Half a thought"), "{read_fails}: {all}");
    }
}

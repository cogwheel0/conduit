//! What is in a temporary chat's box while Save Chat is on its way.

use super::*;
use crate::stores::rpc::fake::Hold;

/// Save Chat with the daemon still making the saved chat, for `local:t1` opened
/// from elsewhere: what lets the daemon make it.
fn saving(
    daemon: &FakeDaemon,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    words: &str,
    saves: bool,
    vcx: &mut VisualTestContext,
) -> Hold {
    let kept = Arc::new(Mutex::new(std::collections::HashMap::new()));
    daemon.on::<methods::DraftsGet>({
        let kept = kept.clone();
        move |p| {
            let text: Option<serde_json::Value> =
                kept.lock().unwrap().get(&p["chatId"].to_string()).cloned();
            Ok(serde_json::json!({"text": text.unwrap_or("".into())}))
        }
    });
    daemon.on::<methods::DraftsSave>(move |p| {
        let stored = p["chatId"] != "local:t1";
        if stored {
            let text = p["text"].clone();
            kept.lock().unwrap().insert(p["chatId"].to_string(), text);
        }
        Ok(serde_json::json!({"text": p["text"], "stored": stored}))
    });
    daemon.on::<methods::ChatsGet>(|p| {
        let mut chat = chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
        ]));
        let detail = chat.chat.as_mut().unwrap();
        detail.summary.id = p["id"].as_str().unwrap().to_string();
        detail.temporary = p["id"] == "local:t1";
        Ok(serde_json::to_value(chat).unwrap())
    });
    daemon.on::<methods::ChatsSaveTemporary>(move |_| match saves {
        true => Ok(serde_json::json!({"chatId": "server-1"})),
        false => Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Timeout,
        )),
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open("local:t1", cx));
    vcx.run_until_parked();
    write(pane, words, vcx);
    let made = daemon.hold_one::<methods::ChatsSaveTemporary>(0);
    pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
    vcx.run_until_parked();
    made
}

fn write(pane: &Entity<ChatPane>, words: &str, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text(words, window, cx));
    });
    vcx.run_until_parked();
}

/// What was stored, and for which chat. The daemon keeps nothing for a temporary
/// one, whatever it is asked.
fn stored(daemon: &FakeDaemon) -> Vec<(String, String)> {
    let words = |v: &serde_json::Value| v.as_str().unwrap_or_default().to_string();
    daemon
        .calls::<methods::DraftsSave>()
        .iter()
        .map(|c| (words(&c["chatId"]), words(&c["text"])))
        .filter(|(chat, _)| !chat.starts_with("local:"))
        .collect()
}

/// Another chat opened while Save Chat is on its way: the words that were in the
/// box are the saved chat's all the same, as they were on leaving. Back in the
/// chat meanwhile, they are in the box again, and what is typed then counts,
/// even if neither the chat nor its draft has been read by the time it is saved.
#[gpui_kit::test]
fn a_chat_left_while_it_is_saved_keeps_its_words(cx: &mut TestAppContext) {
    for back in ["no", "read", "chat unread", "draft unread"] {
        for event_first in [true, false] {
            let case = format!("back: {back}, event first: {event_first}");
            let (daemon, stores, pane, vcx) = bench(cx);
            let made = saving(&daemon, &stores, &pane, "And the north", true, vcx);
            write(&pane, "And the north bed?", vcx);
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            write(&pane, "Elsewhere", vcx);
            wait_past_saves(vcx);
            let (mut words, mut shown) = ("And the north bed?", "Elsewhere");
            let unread = match back {
                "chat unread" => Some(daemon.hold_one::<methods::ChatsGet>(0)),
                "draft unread" => Some(daemon.hold_one::<methods::DraftsGet>(0)),
                _ => None,
            };
            if back != "no" {
                stores
                    .navigation
                    .update(vcx, |n, cx| n.open("local:t1", cx));
                vcx.run_until_parked();
                if back != "draft unread" {
                    assert_eq!(text_of(&pane, vcx), words, "{case}");
                    words = "And the north bed, too?";
                    write(&pane, words, vcx);
                }
                shown = words;
            }
            let elsewhere = ("c2".to_string(), "Elsewhere".to_string());
            assert_eq!(stored(&daemon), std::slice::from_ref(&elsewhere), "{case}");

            let remap = |vcx: &mut VisualTestContext| {
                vcx.update(|_, cx| stores.on_route_remap("local:t1".into(), "server-1".into(), cx));
                vcx.run_until_parked();
            };
            if event_first {
                remap(vcx);
            }
            made.release();
            vcx.run_until_parked();
            if !event_first {
                remap(vcx);
            }
            let kept = stored(&daemon);
            assert_eq!(kept.first(), Some(&elsewhere), "{case}");
            let saved = ("server-1".to_string(), words.to_string());
            assert_eq!(kept.last(), Some(&saved), "{case}");
            if let Some(unread) = unread {
                unread.release();
                vcx.run_until_parked();
            }
            assert_eq!(text_of(&pane, vcx), shown, "{case}");
        }
    }
}

/// Save Chat says that the server is at it, and is one: pressed again meanwhile, it
/// neither asks again nor lets go of the words in the box.
#[gpui_kit::test]
fn a_chat_is_said_to_be_saved_and_is_saved_once(cx: &mut TestAppContext) {
    for saves in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let made = saving(&daemon, &stores, &pane, "And the north bed?", saves, vcx);
        let offered =
            |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, cx| p.can_save_temporary(cx));
        let said = |vcx: &mut VisualTestContext| -> Vec<String> {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(1));
            vcx.run_until_parked();
            let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
            toasts.into_iter().map(|t| t.message).collect()
        };
        assert!(!offered(vcx));
        pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsSaveTemporary>().len(), 1);
        let words = vcx.update(|_, cx| cx.l10n().desktop_saving());
        assert_eq!(said(vcx), std::slice::from_ref(&words));
        if !saves {
            made.release();
            vcx.run_until_parked();
            assert!(!said(vcx).contains(&words));
            assert!(offered(vcx), "it can be tried again");
            continue;
        }
        stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
        vcx.run_until_parked();
        made.release();
        vcx.run_until_parked();
        wait_past_saves(vcx);
        let saved = ("server-1".to_string(), "And the north bed?".to_string());
        assert_eq!(stored(&daemon), [saved]);
        assert!(!said(vcx).contains(&words));
    }
}

/// Not saved, the chat is a temporary one still: its words are stored nowhere.
#[gpui_kit::test]
fn a_chat_left_while_its_save_fails_stores_nothing(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let made = saving(&daemon, &stores, &pane, "And the north bed?", false, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
    vcx.run_until_parked();
    made.release();
    vcx.run_until_parked();
    wait_past_saves(vcx);
    assert_eq!(stored(&daemon), []);
}

/// Saved while the box still waits for its draft: it goes on waiting, for the
/// saved chat's, and what is typed then is stored there.
#[gpui_kit::test]
fn a_chat_saved_before_its_draft_is_read_takes_what_is_typed(cx: &mut TestAppContext) {
    for event_first in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        drafts(&daemon);
        let read = daemon.hold_one::<methods::DraftsGet>(0);
        let made = saving(&daemon, &stores, &pane, "", true, vcx);
        let remap = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| stores.on_route_remap("local:t1".into(), "server-1".into(), cx));
            vcx.run_until_parked();
        };
        if event_first {
            remap(vcx);
        }
        made.release();
        vcx.run_until_parked();
        if !event_first {
            remap(vcx);
        }
        read.release();
        vcx.run_until_parked();
        write(&pane, "And the north bed?", vcx);
        wait_past_saves(vcx);
        let saved = ("server-1".to_string(), "And the north bed?".to_string());
        assert_eq!(stored(&daemon), [saved], "event first: {event_first}");
    }
}

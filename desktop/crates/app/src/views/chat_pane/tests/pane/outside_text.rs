//! Text from outside (a Shortcut, a link, a handoff) over an unsent draft:
//! it has the box for itself, and the draft with its files comes back.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use super::*;
use crate::views::chat::composer::ComposerMenu;
use crate::views::chat_pane::NewChatContent;

const DRAFT: &str = "Half a thought";
const SHARED: &str = "Shared note";

/// The account's stored drafts, by chat (a new chat's under ""), as the
/// daemon keeps them: the text, and the draft under it.
type Kept = Arc<Mutex<BTreeMap<String, serde_json::Value>>>;

fn keep_drafts(daemon: &FakeDaemon) -> Kept {
    let kept = Kept::default();
    let chat = |p: &serde_json::Value| p["chatId"].as_str().unwrap_or_default().to_string();
    let to = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let covered = p["covered"].as_str().unwrap_or_default();
        let draft = match (p["text"].as_str().unwrap_or_default(), covered) {
            (text, "") => serde_json::json!({"text": text}),
            ("", covered) => serde_json::json!({"text": covered}),
            (text, covered) => serde_json::json!({"text": text, "covered": covered}),
        };
        to.lock().unwrap().insert(chat(p), draft.clone());
        Ok(draft)
    });
    let from = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let kept = from.lock().unwrap().get(&chat(p)).cloned();
        Ok(kept.unwrap_or_else(|| serde_json::json!({"text": ""})))
    });
    kept
}

/// A new chat with a draft and a file, and [`SHARED`] come in over it: from
/// a Shortcut (`fresh`), or as a link brings it.
fn shared_over_a_draft(
    fresh: bool,
    temporary: bool,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    vcx: &mut VisualTestContext,
) {
    // The bench's first New Chat was read before the drafts were kept.
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat(temporary, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.set_text(DRAFT, window, cx);
        });
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("notes.md")], cx)
        });
    });
    wait_past_saves(vcx);
    share(SHARED, fresh, pane, vcx);
    assert_eq!(text_of(pane, vcx), SHARED);
    assert_eq!(attachment_names(pane, vcx), Vec::<String>::new());
}

fn share(text: &str, fresh: bool, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(fresh, None, cx));
    let content = NewChatContent {
        text: Some(text.into()),
        fresh,
        ..NewChatContent::default()
    };
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    }));
    wait_past_saves(vcx);
}

fn send(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.submit(window, cx))
    });
    wait_past_saves(vcx);
}

fn empty_by_hand(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_keystrokes("cmd-a backspace");
    wait_past_saves(vcx);
}

fn assert_draft_is_back(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    assert_eq!(text_of(pane, vcx), DRAFT);
    assert_eq!(attachment_names(pane, vcx), ["notes.md"]);
}

/// Sent, the text goes alone, into a chat of its own; the draft is New
/// Chat's still, with its file.
#[gpui_kit::test]
fn the_draft_is_back_in_new_chat_once_the_shared_text_is_sent(cx: &mut TestAppContext) {
    for fresh in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "chat-new",
                "userMessageId": "m",
                "assistantMessageId": "a",
            }))
        });
        shared_over_a_draft(fresh, false, &stores, &pane, vcx);
        send(&pane, vcx);
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["text"], SHARED);
        assert!(!sent[0].to_string().contains("notes.md"), "{:?}", sent[0]);
        assert_eq!(text_of(&pane, vcx), "", "the draft went into the chat made");

        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait_past_saves(vcx);
        assert_draft_is_back(&pane, vcx);
    }
}

#[gpui_kit::test]
fn the_draft_is_back_once_the_shared_text_is_deleted(cx: &mut TestAppContext) {
    for fresh in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        shared_over_a_draft(fresh, false, &stores, &pane, vcx);
        assert_eq!(
            kept.lock().unwrap()[""],
            serde_json::json!({"text": SHARED, "covered": DRAFT}),
            "both outlive the app"
        );
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
        assert_eq!(kept.lock().unwrap()[""], serde_json::json!({"text": DRAFT}));
    }
}

/// Kept as a note, the text makes no chat: the draft is back at once.
#[gpui_kit::test]
fn the_draft_is_back_once_the_shared_text_is_a_note(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    daemon.on::<methods::NotesSave>(|_| {
        let summary = serde_json::json!({"id": "n1", "title": SHARED, "updatedAtMs": 1});
        Ok(serde_json::json!({"summary": summary}))
    });
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.on_menu(&ComposerMenu::SaveAsNote, window, cx))
    });
    wait_past_saves(vcx);
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    assert_draft_is_back(&pane, vcx);
}

/// A picture has no text: the draft is back once its chip is removed.
#[gpui_kit::test]
fn the_draft_is_back_once_a_shared_file_is_removed(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(true, None, cx));
    let content = NewChatContent {
        fresh: true,
        ..late_files("Photo.txt")
    };
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    }));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
    assert_eq!(attachment_names(&pane, vcx), ["Photo.txt"]);
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| {
            let id = s.attachments[0].local_id;
            s.remove_attachment(id, cx)
        })
    });
    wait_past_saves(vcx);
    assert_draft_is_back(&pane, vcx);
}

/// A handoff's prompt has the box for itself too.
#[gpui_kit::test]
fn the_draft_is_back_once_a_handoffs_prompt_is_deleted(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.open_handoff(None, Some("Carry on from here".into()), window, cx)
    });
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Carry on from here");
    empty_by_hand(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
}

/// A refused send brings the shared text back over the draft, not into it.
#[gpui_kit::test]
fn a_refused_shared_text_is_back_alone_over_the_draft(cx: &mut TestAppContext) {
    for temporary in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            ))
        });
        shared_over_a_draft(true, temporary, &stores, &pane, vcx);
        send(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), SHARED);
        assert_eq!(attachment_names(&pane, vcx), Vec::<String>::new());
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
    }
}

/// A second text takes the place of the first, untouched one; one edited
/// since is a draft too, and is kept with the other.
#[gpui_kit::test]
fn a_second_shared_text_keeps_the_draft_and_what_was_edited(cx: &mut TestAppContext) {
    for (edit, back) in [
        ("", DRAFT.to_string()),
        (" edited", format!("{DRAFT}\n\n{SHARED} edited")),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(edit);
        share("A second note", true, &pane, vcx);
        assert_eq!(text_of(&pane, vcx), "A second note");
        empty_by_hand(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), back);
        assert_eq!(attachment_names(&pane, vcx), ["notes.md"]);
    }
}

/// Read back after a restart, and read only after the text came in, as when
/// the Shortcut starts the app.
#[gpui_kit::test]
fn a_stored_draft_is_back_whenever_it_was_read(cx: &mut TestAppContext) {
    for late in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        let row = if late {
            serde_json::json!({"text": DRAFT})
        } else {
            serde_json::json!({"text": SHARED, "covered": DRAFT})
        };
        kept.lock().unwrap().insert(String::new(), row);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let read = late.then(|| daemon.hold::<methods::DraftsGet>());
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        if let Some(read) = read {
            share(SHARED, true, &pane, vcx);
            read.release();
        }
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), SHARED);
        assert_eq!(
            kept.lock().unwrap()[""],
            serde_json::json!({"text": SHARED, "covered": DRAFT})
        );
        empty_by_hand(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), DRAFT);
    }
}

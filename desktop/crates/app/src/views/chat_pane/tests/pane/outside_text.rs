//! Text from outside (a Shortcut, a link, a handoff) over an unsent draft:
//! it has the box for itself, and the draft with its files comes back.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use super::*;
use crate::views::chat::composer::{ComposerMenu, Given};
use crate::views::chat_pane::NewChatContent;

const DRAFT: &str = "Half a thought";
const SHARED: &str = "Shared note";

/// The account's stored drafts, by chat (a new chat's under ""), as the
/// daemon keeps them.
pub(super) type Kept = Arc<Mutex<BTreeMap<String, String>>>;

pub(super) fn keep_drafts(daemon: &FakeDaemon) -> Kept {
    let kept = Kept::default();
    let chat = |p: &serde_json::Value| p["chatId"].as_str().unwrap_or_default().to_string();
    let to = kept.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        // Without words it saves the model alone.
        if let Some(text) = p["text"].as_str() {
            to.lock().unwrap().insert(chat(p), text.to_string());
        }
        Ok(serde_json::json!({"text": p["text"].as_str().unwrap_or_default()}))
    });
    let from = kept.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let kept = from.lock().unwrap().get(&chat(p)).cloned();
        Ok(serde_json::json!({"text": kept.unwrap_or_default()}))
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

pub(super) fn share(text: &str, fresh: bool, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(fresh, None, cx));
    let content = NewChatContent {
        text: Some(text.into()),
        ..NewChatContent::default()
    };
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    }));
    wait_past_saves(vcx);
}

fn send(daemon: &FakeDaemon, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    let before = daemon.calls::<methods::TurnsSend>().len();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.submit(window, cx))
    });
    wait_past_saves(vcx);
    let sent = daemon.calls::<methods::TurnsSend>().len();
    assert_eq!(sent, before + 1, "nothing was sent");
}

pub(super) fn empty_by_hand(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_keystrokes("secondary-a backspace");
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
        send(&daemon, &pane, vcx);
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
        assert_eq!(kept.lock().unwrap()[""], DRAFT, "the stored draft changed");
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
        assert_eq!(kept.lock().unwrap()[""], DRAFT);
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

/// A picture has no text: it goes beside an earlier one's words, and the draft
/// is back once those and its chip are gone.
#[gpui_kit::test]
fn the_draft_is_back_once_a_shared_file_is_removed(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(true, None, cx));
    let content = NewChatContent {
        ..late_files("Photo.txt")
    };
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, content, window, cx)
    }));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), SHARED);
    assert_eq!(attachment_names(&pane, vcx), ["Photo.txt"]);
    empty_by_hand(&pane, vcx);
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
        let kept = keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            ))
        });
        shared_over_a_draft(true, temporary, &stores, &pane, vcx);
        send(&daemon, &pane, vcx);
        assert_eq!(text_of(&pane, vcx), SHARED);
        // A temporary chat keeps neither.
        let stored = kept.lock().unwrap().get("").cloned().unwrap_or_default();
        assert_eq!(stored, if temporary { "" } else { DRAFT });
        assert_eq!(attachment_names(&pane, vcx), Vec::<String>::new());
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
    }
}

/// A second text goes below the first one while that is not sent, edited since
/// or not; the same words are there once.
#[gpui_kit::test]
fn a_second_shared_text_keeps_the_draft_and_what_was_edited(cx: &mut TestAppContext) {
    for (edit, second, both) in [
        ("", "A second note", format!("{SHARED}\n\nA second note")),
        (
            " edited",
            "A second note",
            format!("{SHARED} edited\n\nA second note"),
        ),
        ("", SHARED, SHARED.to_string()),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(edit);
        share(second, true, &pane, vcx);
        assert_eq!(text_of(&pane, vcx), both);
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
    }
}

/// The text that came last is there once, whatever was put beside it since, or
/// changed before it came; one further up can be meant again.
#[gpui_kit::test]
fn the_last_shared_text_again_is_there_once(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    let photo = |pane: &Entity<ChatPane>, name: &str, vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |s, cx| s.adopt_attachments(vec![uploaded(name)], cx))
        });
        wait_past_saves(vcx);
    };
    photo(&pane, "photo.png", vcx);
    share(SHARED, true, &pane, vcx);
    assert_eq!(text_of(&pane, vcx), SHARED);
    assert_eq!(attachment_names(&pane, vcx), ["photo.png"]);

    let both = format!("{SHARED}\n\nA second note");
    share("A second note", true, &pane, vcx);
    share("A second note", true, &pane, vcx);
    assert_eq!(text_of(&pane, vcx), both);
    share(SHARED, true, &pane, vcx);
    let three = format!("{both}\n\n{SHARED}");
    assert_eq!(text_of(&pane, vcx), three);

    // Changed since, it is another request.
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("!");
    let changed = text_of(&pane, vcx);
    share(SHARED, true, &pane, vcx);
    assert_eq!(text_of(&pane, vcx), format!("{changed}\n\n{SHARED}"));
}

/// The request opens New Chat, where the first text still is: that one stays,
/// and New Chat asked for by the user then brings the draft back, as for one.
#[gpui_kit::test]
fn the_second_request_opens_new_chat_over_the_first_text(cx: &mut TestAppContext) {
    for handoff in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        if handoff {
            pane.update_in(vcx, |p, window, cx| {
                p.open_handoff(None, Some("A second note".into()), window, cx)
            });
            wait_past_saves(vcx);
        } else {
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_from_outside(cx));
            share("A second note", true, &pane, vcx);
        }
        assert_eq!(text_of(&pane, vcx), format!("{SHARED}\n\nA second note"));
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait_past_saves(vcx);
        assert_draft_is_back(&pane, vcx);
    }
}

/// The text came in before the draft was read, as when the Shortcut starts the
/// app: the draft is back all the same, and stays stored.
#[gpui_kit::test]
fn a_draft_not_read_yet_is_back_too(cx: &mut TestAppContext) {
    for answered_before_the_end in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        kept.lock().unwrap().insert(String::new(), DRAFT.into());
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let read = daemon.hold::<methods::DraftsGet>();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        share(SHARED, true, &pane, vcx);
        if answered_before_the_end {
            read.release();
            wait_past_saves(vcx);
            assert_eq!(text_of(&pane, vcx), SHARED);
            assert_eq!(kept.lock().unwrap()[""], DRAFT);
            empty_by_hand(&pane, vcx);
        } else {
            empty_by_hand(&pane, vcx);
            read.release();
            wait_past_saves(vcx);
        }
        assert_eq!(text_of(&pane, vcx), DRAFT);
        assert_eq!(kept.lock().unwrap()[""], DRAFT);
    }
}

/// Changed before the draft was read, the words are stored once it is.
#[gpui_kit::test]
fn words_changed_before_the_draft_was_read_are_stored_with_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    kept.lock().unwrap().insert(String::new(), DRAFT.into());
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    share(SHARED, true, &pane, vcx);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(" and mine");
    wait_past_saves(vcx);
    assert_eq!(kept.lock().unwrap()[""], DRAFT);
    read.release();
    wait_past_saves(vcx);
    let both = format!("{SHARED} and mine\n\n{DRAFT}");
    assert_eq!(kept.lock().unwrap()[""], both);
}

/// Words from outside that the user changed are the user's: they outlive the
/// app, in front of the draft, until they are sent or gone.
#[gpui_kit::test]
fn changed_words_from_outside_are_stored_before_the_draft(cx: &mut TestAppContext) {
    for end in ["sent", "emptied", "left"] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "chat-new", "userMessageId": "m", "assistantMessageId": "a"
            }))
        });
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(" and mine");
        let both = format!("{SHARED} and mine\n\n{DRAFT}");
        if end == "left" {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert_eq!(kept.lock().unwrap()[""], both);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            wait_past_saves(vcx);
            assert_eq!(text_of(&pane, vcx), format!("{SHARED} and mine"));
            continue;
        }
        wait_past_saves(vcx);
        assert_eq!(kept.lock().unwrap()[""], both);
        if end == "sent" {
            send(&daemon, &pane, vcx);
        } else {
            empty_by_hand(&pane, vcx);
            assert_draft_is_back(&pane, vcx);
        }
        assert_eq!(kept.lock().unwrap()[""], DRAFT, "{end}");
    }
}

/// The draft could not be read as the text came in over what was typed: it is
/// asked for again, and what the user wrote is stored with it then; in a temporary
/// chat only what was typed before the text came in.
#[gpui_kit::test]
fn changed_words_from_outside_are_stored_once_a_draft_that_failed_is_read(cx: &mut TestAppContext) {
    for temporary in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        kept.lock().unwrap().insert(String::new(), "Beans".into());
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let away = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let (fails, from) = (away.clone(), kept.clone());
        daemon.on::<methods::DraftsGet>(move |_| {
            if fails.load(std::sync::atomic::Ordering::SeqCst) {
                return Err(conduit_daemon::protocol::error("rpc.timeout", "not yet"));
            }
            Ok(serde_json::json!({"text": from.lock().unwrap()[""]}))
        });
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(DRAFT);
        share(SHARED, true, &pane, vcx);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(" and mine");
        if temporary {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
        }
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(20));
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), format!("{SHARED} and mine"));
        assert_eq!(kept.lock().unwrap()[""], "Beans", "written over unread");

        away.store(false, std::sync::atomic::Ordering::SeqCst);
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(20));
        wait_past_saves(vcx);
        let draft = format!("Beans\n\n{DRAFT}");
        if temporary {
            assert_eq!(kept.lock().unwrap()[""], draft);
            continue;
        }
        let all = format!("{SHARED} and mine\n\n{draft}");
        assert_eq!(kept.lock().unwrap()[""], all);
        empty_by_hand(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), draft);
    }
}

/// The account is left before the draft could be read: a text from outside is below it
/// once the account is back, if it was changed and not in a temporary chat. What was
/// typed before it is New Chat's draft all the same.
#[gpui_kit::test]
fn a_text_from_outside_over_an_unread_draft_comes_back_with_the_account(cx: &mut TestAppContext) {
    use super::draft_read::{has_the_chats, two_accounts};
    for (changed, temporary) in [(true, false), (true, true), (false, false)] {
        let at = format!("changed: {changed}, temporary: {temporary}");
        let (daemon, stores, pane, vcx) = bench(cx);
        let accounts = two_accounts(&daemon);
        accounts.lock().unwrap().settling = true;
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input("Peas first");
        share("Shared note", true, &pane, vcx);
        assert_eq!(text_of(&pane, vcx), "Shared note", "{at}");
        if changed {
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(" and mine");
        }
        if temporary {
            pane.update(vcx, |p, cx| p.toggle_temporary(cx));
            vcx.run_until_parked();
            pane.read_with(vcx, |p, cx| {
                assert!(p.composer_store.read(cx).is_temporary(), "{at}")
            });
            assert_eq!(text_of(&pane, vcx), "Shared note and mine", "{at}");
        }
        wait_past_saves(vcx);
        assert!(accounts.lock().unwrap().drafts.is_empty(), "{at}");
        accounts.lock().unwrap().settling = false;
        has_the_chats("b", &accounts, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), "", "{at}");
        (accounts.lock().unwrap().drafts).insert("a".into(), "Beans".into());
        has_the_chats("a", &accounts, &stores, vcx);
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait_past_saves(vcx);
        let all = match changed && !temporary {
            true => "Beans\n\nShared note and mine\n\nPeas first",
            false => "Beans\n\nPeas first",
        };
        assert_eq!(accounts.lock().unwrap().drafts["a"], all, "{at}");
    }
}

/// New Chat leaves an untouched text from outside for the draft. One that was
/// changed stays.
#[gpui_kit::test]
fn new_chat_brings_the_draft_back(cx: &mut TestAppContext) {
    for changed in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        if changed {
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(" and mine");
        }
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait_past_saves(vcx);
        if changed {
            assert_eq!(text_of(&pane, vcx), format!("{SHARED} and mine"));
        } else {
            assert_draft_is_back(&pane, vcx);
        }
    }
}

/// Files shared without a word have a composition of their own as well.
#[gpui_kit::test]
fn shared_files_do_not_go_out_with_the_draft(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
    let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(false, None, cx));
    assert!(pane.update_in(vcx, |p, window, cx| {
        p.compose_new_chat(&ticket, late_files("Photo.txt"), window, cx)
    }));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "");
    assert_eq!(attachment_names(&pane, vcx), ["Photo.txt"]);
    remove_last_file(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
}

/// The draft's message is on its way as a text comes in: that text is not taken
/// for what was typed while it waited, and a refused message is a draft again.
#[gpui_kit::test]
fn a_first_message_on_its_way_and_a_text_from_outside_stay_apart(cx: &mut TestAppContext) {
    for refused in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(move |_| match refused {
            true => Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            )),
            false => Ok(serde_json::json!({
                "chatId": "chat-new", "userMessageId": "m", "assistantMessageId": "a"
            })),
        });
        shared_over_a_draft(false, false, &stores, &pane, vcx);
        empty_by_hand(&pane, vcx);
        let sent = daemon.hold::<methods::TurnsSend>();
        send(&daemon, &pane, vcx);
        share(SHARED, false, &pane, vcx);
        sent.release();
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), SHARED);
        assert!(!kept.lock().unwrap().contains_key("chat-new"));
        empty_by_hand(&pane, vcx);
        if refused {
            assert_draft_is_back(&pane, vcx);
        } else {
            assert_eq!(text_of(&pane, vcx), "");
        }
    }
}

/// A handoff's model is for its message: the draft has its own back.
#[gpui_kit::test]
fn a_handoffs_model_is_not_new_chats(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(serde_json::json!({
            "models": [{"id": "wren", "name": "Wren"}, {"id": "owl", "name": "Owl"}],
            "selectedId": "wren",
        }))
    });
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    let shown = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let model = p.composer_store.read(cx).selected_model();
            model.map(|m| m.id.clone())
        })
    };
    pane.update_in(vcx, |p, window, cx| {
        p.open_handoff(Some("owl".into()), Some("Go on".into()), window, cx)
    });
    wait_past_saves(vcx);
    assert_eq!(shown(vcx).as_deref(), Some("owl"));
    empty_by_hand(&pane, vcx);
    assert_eq!(shown(vcx).as_deref(), Some("wren"));
    assert!(daemon.calls::<methods::ModelsSelect>().is_empty());
}

/// Away to another chat and back, the text from outside is still over the
/// draft, whatever either holds: words, a file, or both.
#[gpui_kit::test]
fn the_draft_stays_covered_over_a_visit_to_another_chat(cx: &mut TestAppContext) {
    for (draft, words) in [("", SHARED), (DRAFT, SHARED), (DRAFT, ""), ("", "")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| c.set_text(draft, window, cx));
            p.composer_store.update(cx, |s, cx| {
                s.adopt_attachments(vec![uploaded("notes.md")], cx)
            });
        });
        wait_past_saves(vcx);
        let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(true, None, cx));
        let content = NewChatContent {
            text: Some(words.into()),
            carried: if words.is_empty() {
                vec![uploaded("photo.jpg")]
            } else {
                vec![]
            },
            ..NewChatContent::default()
        };
        assert!(pane.update_in(vcx, |p, window, cx| {
            p.compose_new_chat(&ticket, content, window, cx)
        }));
        wait_past_saves(vcx);
        let files: &[&str] = if words.is_empty() {
            &["photo.jpg"]
        } else {
            &[]
        };
        assert_eq!(attachment_names(&pane, vcx), files);

        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        wait_past_saves(vcx);
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), words, "over {draft:?}");
        assert_eq!(attachment_names(&pane, vcx), files, "over {draft:?}");

        if words.is_empty() {
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |s, cx| {
                    let id = s.attachments[0].local_id;
                    s.remove_attachment(id, cx)
                })
            });
            wait_past_saves(vcx);
        } else {
            empty_by_hand(&pane, vcx);
        }
        assert_eq!(text_of(&pane, vcx), draft);
        assert_eq!(attachment_names(&pane, vcx), ["notes.md"]);
    }
}

fn attach(name: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |s, cx| s.adopt_attachments(vec![uploaded(name)], cx))
    });
    vcx.run_until_parked();
}

fn remove_last_file(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| {
            let id = s.attachments.last().unwrap().local_id;
            s.remove_attachment(id, cx)
        })
    });
    wait_past_saves(vcx);
}

/// A model named with `@`, and one to compare with.
fn choose_models(id: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    let model: conduit_protocol::ModelSummary =
        serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| {
            s.set_mention(Some(model.clone()), cx);
            s.compare_with = vec![model];
        })
    });
    vcx.run_until_parked();
}

fn models_chosen(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
    pane.read_with(vcx, |p, cx| {
        let s = p.composer_store.read(cx);
        s.mention
            .iter()
            .chain(&s.compare_with)
            .map(|m| m.id.clone())
            .collect()
    })
}

/// A text from outside stays when a second one comes, with what came with it
/// and what was added to it.
#[gpui_kit::test]
fn what_is_beside_the_first_text_outlives_the_second(cx: &mut TestAppContext) {
    for (added, models) in [(true, false), (false, true), (false, false)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(true, None, cx));
        let content = NewChatContent {
            text: Some(SHARED.into()),
            carried: vec![uploaded("photo.jpg")],
            ..NewChatContent::default()
        };
        assert!(pane.update_in(vcx, |p, window, cx| {
            p.compose_new_chat(&ticket, content, window, cx)
        }));
        wait_past_saves(vcx);
        if added {
            attach("plan.md", &pane, vcx);
        }
        if models {
            choose_models("owl", &pane, vcx);
        }
        share("A second note", true, &pane, vcx);
        assert_eq!(text_of(&pane, vcx), format!("{SHARED}\n\nA second note"));
        let mut files = vec!["photo.jpg"];
        files.extend(added.then_some("plan.md"));
        assert_eq!(attachment_names(&pane, vcx), files);
        let chosen: &[&str] = if models { &["owl", "owl"] } else { &[] };
        assert_eq!(models_chosen(&pane, vcx), chosen);
    }
}

/// A note that could not be saved is back in the box with the file that was
/// added to it, and none of it in the draft under it.
#[gpui_kit::test]
fn a_failed_note_keeps_its_file_to_itself(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::NotesSave>(|_| {
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::ServerError,
        ))
    });
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    attach("plan.md", &pane, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.on_menu(&ComposerMenu::SaveAsNote, window, cx))
    });
    wait_past_saves(vcx);
    let notes = daemon.calls::<methods::NotesSave>();
    assert_eq!(notes.len(), 1);
    assert!(notes[0].to_string().contains(SHARED));
    assert_eq!(text_of(&pane, vcx), SHARED);
    assert_eq!(attachment_names(&pane, vcx), ["plan.md"]);
    empty_by_hand(&pane, vcx);
    remove_last_file(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
}

/// Models chosen for a text from outside go with it; the draft's come back.
#[gpui_kit::test]
fn models_chosen_for_one_text_are_not_the_others(cx: &mut TestAppContext) {
    for own in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        empty_by_hand(&pane, vcx);
        if own {
            choose_models("wren", &pane, vcx);
        }
        share(SHARED, true, &pane, vcx);
        assert_eq!(models_chosen(&pane, vcx), Vec::<String>::new());
        choose_models("owl", &pane, vcx);
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
        let chosen: &[&str] = if own { &["wren", "wren"] } else { &[] };
        assert_eq!(models_chosen(&pane, vcx), chosen);
    }
}

/// The account may only have temporary chats, from now on or no longer, while
/// a text from outside is in the box: it stays there alone, and the draft
/// comes back.
#[gpui_kit::test]
fn a_new_chat_that_changes_its_kind_keeps_the_two_apart(cx: &mut TestAppContext) {
    for changed in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        let only_temporary = |on: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(conduit_protocol::Capabilities {
                    temporary_chats_only: on,
                    ..Default::default()
                });
                cx.notify();
            });
            wait_past_saves(vcx);
        };
        shared_over_a_draft(true, false, &stores, &pane, vcx);
        let mut text = SHARED.to_string();
        if changed {
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(" and mine");
            wait_past_saves(vcx);
            text += " and mine";
        }
        for on in [true, false, true, false] {
            only_temporary(on, vcx);
            // Begun under the rule, it stays temporary as the rule ends.
            assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
            assert_eq!(text_of(&pane, vcx), text);
            let stored = match changed {
                true => format!("{text}\n\n{DRAFT}"),
                false => DRAFT.to_string(),
            };
            assert_eq!(kept.lock().unwrap()[""], stored);
        }
        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        wait_past_saves(vcx);
        empty_by_hand(&pane, vcx);
        assert_draft_is_back(&pane, vcx);
        assert_eq!(kept.lock().unwrap()[""], DRAFT);
    }
}

/// A visit to another chat takes neither the model a handoff suggested nor the
/// mentions of its text.
#[gpui_kit::test]
fn a_visit_keeps_the_handoffs_model_and_mentions(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(serde_json::json!({
            "models": [{"id": "wren", "name": "Wren"}, {"id": "owl", "name": "Owl"}],
            "selectedId": "wren",
        }))
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    pane.update_in(vcx, |p, window, cx| {
        p.open_handoff(Some("owl".into()), Some("Go on".into()), window, cx)
    });
    wait_past_saves(vcx);
    let mention = conduit_protocol::ComposerMentionDto {
        start: 4,
        end: 10,
        id: "skill-1".into(),
        label: "Sowing".into(),
        id_type: "S".into(),
        kind: conduit_protocol::MentionKind::Skill,
    };
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.set_text("", window, cx);
            c.restore_with("Use $sowing", &[mention], window, cx)
        })
    });
    for chat in ["c1", "c2"] {
        stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
        wait_past_saves(vcx);
    }
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    wait_past_saves(vcx);
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer.read(cx).text(cx), "Use $sowing");
        assert_eq!(p.composer.read(cx).mentions(cx).len(), 1);
        let model = p.composer_store.read(cx).selected_model();
        assert_eq!(model.map(|m| m.id.as_str()), Some("owl"));
    });
}

/// What was asked for in the draft and arrives while a text from outside has
/// the box is the draft's: words wait for it, and nothing goes to the other.
#[gpui_kit::test]
fn what_arrives_for_the_draft_waits_for_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    let asked = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).ticket());
    share(SHARED, false, &pane, vcx);
    let holds = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).holds(asked));
    assert!(!holds, "a file picked for the draft would go to the other");
    pane.update_in(vcx, |p, window, cx| {
        p.take_given_text(asked, " and more", window, cx);
        let picked = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml");
        let picked = Given::Files(vec![picked.into()]);
        p.composer
            .update(cx, |c, cx| c.give_for(asked, picked, window, cx));
    });
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), SHARED);
    assert_eq!(attachment_names(&pane, vcx), Vec::<String>::new());
    empty_by_hand(&pane, vcx);
    assert_eq!(text_of(&pane, vcx), format!("{DRAFT} and more"));
    assert_eq!(attachment_names(&pane, vcx), ["notes.md", "Cargo.toml"]);
    let holds = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).holds(asked));
    assert!(holds, "the draft is the one it was asked for");
}

/// New Chat is pressed while the draft's own message is still on its way: if
/// that is refused, its words are back.
#[gpui_kit::test]
fn a_refused_message_is_back_after_new_chat(cx: &mut TestAppContext) {
    for fresh in [true, false] {
        for visit in [true, false] {
            let (daemon, stores, pane, vcx) = bench(cx);
            keep_drafts(&daemon);
            daemon.on::<methods::TurnsSend>(|_| {
                Err(conduit_daemon::RpcError::new(
                    conduit_protocol::ErrorCode::ServerError,
                ))
            });
            shared_over_a_draft(false, false, &stores, &pane, vcx);
            empty_by_hand(&pane, vcx);
            let sent = daemon.hold::<methods::TurnsSend>();
            send(&daemon, &pane, vcx);
            share(SHARED, fresh, &pane, vcx);
            if visit {
                stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
                wait_past_saves(vcx);
            }
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            wait_past_saves(vcx);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            wait_past_saves(vcx);
            assert_eq!(text_of(&pane, vcx), "");
            sent.release();
            wait_past_saves(vcx);
            assert_draft_is_back(&pane, vcx);
        }
    }
}

/// Another chat is visited before the draft was read: what is typed into the
/// text from outside afterwards is stored, before the draft.
#[gpui_kit::test]
fn a_draft_not_read_before_a_visit_is_read_after_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    kept.lock().unwrap().insert(String::new(), DRAFT.into());
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let read = daemon.hold::<methods::DraftsGet>();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    share(SHARED, true, &pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    read.release();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    wait_past_saves(vcx);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(" and mine");
    wait_past_saves(vcx);
    let both = format!("{SHARED} and mine\n\n{DRAFT}");
    assert_eq!(kept.lock().unwrap()[""], both);
}

/// Words the app gives New Chat wait for its stored draft, also when a text
/// from outside comes in first.
#[gpui_kit::test]
fn given_words_wait_for_a_draft_not_read_yet(cx: &mut TestAppContext) {
    for visit in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        kept.lock().unwrap().insert(String::new(), DRAFT.into());
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let read = daemon.hold::<methods::DraftsGet>();
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            p.composer
                .update(cx, |c, cx| c.give_text(" with this", window, cx))
        });
        share(SHARED, false, &pane, vcx);
        read.release();
        wait_past_saves(vcx);
        if visit {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            wait_past_saves(vcx);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            wait_past_saves(vcx);
        }
        assert_eq!(text_of(&pane, vcx), SHARED);
        empty_by_hand(&pane, vcx);
        assert_eq!(text_of(&pane, vcx), format!("{DRAFT} with this"));
    }
}

/// A text from outside came into a new chat that was temporary then, by the
/// account's rule or as it was opened. Once it no longer is and the text is
/// gone, New Chat's words are stored as ever, behind a draft stored before.
#[gpui_kit::test]
fn a_draft_is_stored_again_after_a_text_in_a_temporary_chat(cx: &mut TestAppContext) {
    for by_rule in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let kept = keep_drafts(&daemon);
        kept.lock().unwrap().insert(String::new(), DRAFT.into());
        let only_temporary = |on: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(conduit_protocol::Capabilities {
                    temporary_chats_only: on,
                    ..Default::default()
                });
                cx.notify();
            });
            wait_past_saves(vcx);
        };
        only_temporary(by_rule, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        stores
            .navigation
            .update(vcx, |n, cx| n.new_chat(!by_rule, cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input("Typed there");
        share(SHARED, false, &pane, vcx);
        assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
        if by_rule {
            only_temporary(false, vcx);
        }
        pane.update(vcx, |p, cx| p.toggle_temporary(cx));
        wait_past_saves(vcx);
        empty_by_hand(&pane, vcx);
        let words = match by_rule {
            true => format!("{DRAFT}Typed there"),
            false => format!("{DRAFT}\n\nTyped there"),
        };
        assert_eq!(text_of(&pane, vcx), words);
        assert_eq!(kept.lock().unwrap()[""], words);
        pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
        vcx.simulate_input(", and more");
        wait_past_saves(vcx);
        assert_eq!(kept.lock().unwrap()[""], format!("{words}, and more"));
    }
}

/// A handoff's model answers for its message alone: once it goes, the files
/// and Send of the draft go by the draft's model again. So too when it goes
/// before the server has said what its model takes. A plain text that joins it
/// goes to its model.
#[gpui_kit::test]
fn what_a_handoffs_model_takes_goes_with_it(cx: &mut TestAppContext) {
    for (joined, answered) in [(false, true), (true, true), (false, false), (true, false)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        daemon.on::<methods::ModelsList>(|_| {
            Ok(serde_json::json!({
                "models": [{"id": "wren", "name": "Wren"}, {"id": "owl", "name": "Owl"}],
                "selectedId": "wren",
            }))
        });
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(serde_json::json!({
                "context": true,
                "attachmentRoute": {"destination": "openWebUi"},
            }))
        });
        shared_over_a_draft(false, false, &stores, &pane, vcx);
        empty_by_hand(&pane, vcx);
        let answer = (!answered).then(|| daemon.hold::<methods::ComposerOptions>());
        pane.update_in(vcx, |p, window, cx| {
            p.open_handoff(Some("owl".into()), Some("Go on".into()), window, cx)
        });
        wait_past_saves(vcx);
        if joined {
            share(SHARED, false, &pane, vcx);
        } else {
            empty_by_hand(&pane, vcx);
            assert_draft_is_back(&pane, vcx);
        }
        if let Some(answer) = answer {
            answer.release();
            wait_past_saves(vcx);
        }
        pane.read_with(vcx, |p, cx| {
            let s = p.composer_store.read(cx);
            let model = if joined { "owl" } else { "wren" };
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some(model));
            assert!(s.route().is_some(), "Send waits for the model's answer");
            assert_eq!(s.takes_context(), Some(true));
        });
    }
}

/// A text from outside is on its way, the next words are typed, and another
/// text comes in: neither goes to the chat the first one makes.
#[gpui_kit::test]
fn a_later_text_does_not_follow_the_one_being_sent(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "chat-new", "userMessageId": "m", "assistantMessageId": "a"
        }))
    });
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    let sent = daemon.hold::<methods::TurnsSend>();
    send(&daemon, &pane, vcx);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("Typed since");
    share("A second note", false, &pane, vcx);
    sent.release();
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "Typed since\n\nA second note");
    assert!(!kept.lock().unwrap().contains_key("chat-new"));
    empty_by_hand(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
}

/// Two notes are saved at once. The first one brings the draft back, and the
/// words of the second, refused, are not lost.
#[gpui_kit::test]
fn a_second_note_that_fails_is_back(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::NotesSave>(|p| {
        if p.to_string().contains("The second") {
            return Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            ));
        }
        let summary = serde_json::json!({"id": "n1", "title": SHARED, "updatedAtMs": 1});
        Ok(serde_json::json!({"summary": summary}))
    });
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    let save = |vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| {
            p.composer
                .update(cx, |c, cx| c.on_menu(&ComposerMenu::SaveAsNote, window, cx))
        });
        vcx.run_until_parked();
    };
    let answers = daemon.hold::<methods::NotesSave>();
    save(vcx);
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input("The second");
    save(vcx);
    answers.release();
    wait_past_saves(vcx);
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 2);
    assert_eq!(text_of(&pane, vcx), format!("The second\n\n{DRAFT}"));
    assert_eq!(attachment_names(&pane, vcx), ["notes.md"]);
}

/// A refused message from outside whose place is taken goes to the draft with
/// all it had added, but the draft's models stay its own.
#[gpui_kit::test]
fn a_refused_message_leaves_the_drafts_models_alone(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::TurnsSend>(|_| {
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::ServerError,
        ))
    });
    daemon.on::<methods::ModelsList>(|_| {
        Ok(serde_json::json!({
            "models": [{"id": "wren", "name": "Wren"}, {"id": "owl", "name": "Owl"}],
            "selectedId": "wren",
        }))
    });
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "compareModels": true,
            "comparedAnswer": true,
            "context": true,
            "attachmentRoute": {"destination": "openWebUi"},
        }))
    });
    let know = |name: &str, vcx: &mut VisualTestContext| {
        let item = serde_json::from_value(serde_json::json!({"id": name, "name": name})).unwrap();
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |s, cx| s.add_knowledge(item, cx))
        });
    };
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    know("Garden", vcx);
    share(SHARED, false, &pane, vcx);
    know("Harbour", vcx);
    attach("plan.md", &pane, vcx);
    choose_models("owl", &pane, vcx);
    let sent = daemon.hold::<methods::TurnsSend>();
    send(&daemon, &pane, vcx);
    share("A second note", false, &pane, vcx);
    sent.release();
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "A second note");
    empty_by_hand(&pane, vcx);
    assert_eq!(text_of(&pane, vcx), format!("{SHARED}\n\n{DRAFT}"));
    assert_eq!(attachment_names(&pane, vcx), ["plan.md", "notes.md"]);
    let known = pane.read_with(vcx, |p, cx| {
        let known = &p.composer_store.read(cx).knowledge;
        known.iter().map(|k| k.name.clone()).collect::<Vec<_>>()
    });
    assert_eq!(known, ["Garden", "Harbour"]);
    assert_eq!(models_chosen(&pane, vcx), Vec::<String>::new());
}

/// Chat Settings saved on the draft are the draft's: a message from outside goes
/// without them, and they are there with the draft, sent or not.
#[gpui_kit::test]
fn the_drafts_settings_stay_with_it(cx: &mut TestAppContext) {
    for sent in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keep_drafts(&daemon);
        daemon.on::<methods::TurnsSend>(|_| {
            Ok(serde_json::json!({
                "chatId": "chat-new", "userMessageId": "m", "assistantMessageId": "a"
            }))
        });
        shared_over_a_draft(false, false, &stores, &pane, vcx);
        empty_by_hand(&pane, vcx);
        let settings = serde_json::json!({"temperature": 0.3});
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |s, cx| s.set_draft_params(settings.clone(), cx))
        });
        share(SHARED, false, &pane, vcx);
        if sent {
            send(&daemon, &pane, vcx);
            let sent = daemon.calls::<methods::TurnsSend>();
            assert!(sent[0]["chatParams"].is_null(), "{:?}", sent[0]);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            wait_past_saves(vcx);
        } else {
            empty_by_hand(&pane, vcx);
        }
        assert_draft_is_back(&pane, vcx);
        let back = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_params());
        assert_eq!(back, settings);
    }
}

/// What Chat Settings saved for a text from outside goes with it, also after a
/// stored chat was looked at in between.
#[gpui_kit::test]
fn a_shared_text_is_sent_with_the_settings_saved_for_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "chat-new",
            "userMessageId": "m",
            "assistantMessageId": "a",
        }))
    });
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    let settings = serde_json::json!({"temperature": 0.3});
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |s, cx| s.set_draft_params(settings.clone(), cx))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    wait_past_saves(vcx);
    let read = daemon.calls::<methods::ModelsOptions>().len();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), SHARED);
    let asked = daemon.calls::<methods::ModelsOptions>();
    assert!(asked.len() > read);
    assert_eq!(asked.last().unwrap()["draft"], settings);
    send(&daemon, &pane, vcx);
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent[0]["chatParams"], settings);
}

/// The draft put aside goes with its account, and the daemon lets go of the
/// files it holds for it.
#[gpui_kit::test]
fn a_draft_put_aside_lets_go_of_its_files_with_its_account(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = bench(cx);
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, _| {
            s.attachments
                .push(crate::stores::composer::Attachment::held_for_test(
                    7,
                    "Tide table.txt",
                    "direct-local:held-7",
                ))
        })
    });
    share(SHARED, false, &pane, vcx);
    assert!(daemon.calls::<methods::FilesReleaseHeld>().is_empty());
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |s, cx| s.reset(cx))
    });
    vcx.run_until_parked();
    let released = daemon.calls::<methods::FilesReleaseHeld>();
    assert!(!released.is_empty(), "the file stays held");
    assert!(released[0].to_string().contains("direct-local:held-7"));
}

/// A shared file is still looked at as a link comes in. The link's text stays
/// when the older share lands after it, and the file is beside it; the draft
/// is under both.
#[gpui_kit::test]
fn a_share_that_lands_late_leaves_the_newer_text(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    empty_by_hand(&pane, vcx);
    let mut request = || {
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        pane.update(vcx, |p, cx| p.take_new_chat_ticket(false, None, cx))
    };
    let (share_ticket, link_ticket) = (request(), request());
    let link = NewChatContent {
        text: Some("From the link".into()),
        ..NewChatContent::default()
    };
    let shared = NewChatContent {
        text: Some(SHARED.into()),
        ..late_files("Photo.txt")
    };
    for (ticket, content) in [(link_ticket, link), (share_ticket, shared)] {
        assert!(pane.update_in(vcx, |p, window, cx| {
            p.compose_new_chat(&ticket, content, window, cx)
        }));
        wait_past_saves(vcx);
    }
    let both = format!("From the link\n\n{SHARED}");
    assert_eq!(text_of(&pane, vcx), both);
    assert_eq!(attachment_names(&pane, vcx), ["Photo.txt"]);
    empty_by_hand(&pane, vcx);
    remove_last_file(&pane, vcx);
    assert_draft_is_back(&pane, vcx);
}

/// What was recorded for the draft stays with it when a text from outside is
/// sent over it; what was recorded since goes with that text.
#[gpui_kit::test]
fn the_draft_keeps_its_recordings_when_the_shared_text_is_sent(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "chat-new",
            "userMessageId": "m",
            "assistantMessageId": "a",
        }))
    });
    let far = i64::MAX / 2;
    daemon.on::<methods::RecordingsList>(move |_| {
        Ok(serde_json::json!({"stored": true, "recordings": [
            {"id": "drafts", "createdAt": 1, "byteCount": 64000, "durationMs": 2000},
            {"id": "shareds", "createdAt": far, "byteCount": 64000, "durationMs": 2000},
        ]}))
    });
    daemon.on::<methods::RecordingsDiscard>(|_| {
        Ok(serde_json::json!({"stored": true, "recordings": []}))
    });
    shared_over_a_draft(true, false, &stores, &pane, vcx);
    pane.update(vcx, |p, cx| {
        let dictation = p.composer.read(cx).dictation.clone().unwrap();
        dictation.update(cx, |d, cx| d.refresh_recordings(cx))
    });
    vcx.run_until_parked();
    send(&daemon, &pane, vcx);
    let gone: Vec<_> = daemon
        .calls::<methods::RecordingsDiscard>()
        .iter()
        .map(|call| call["id"].clone())
        .collect();
    assert_eq!(gone, ["shareds"]);
}

/// The setting turned the switch on; the user turning it off is not New Chat
/// pressed again, which a text from outside gives way to.
#[gpui_kit::test]
fn the_switch_of_the_setting_keeps_a_text_from_outside(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    keep_drafts(&daemon);
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |c, _| c.prefs.temporary_by_default = true)
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
    share(SHARED, false, &pane, vcx);
    assert_eq!(text_of(&pane, vcx), SHARED);
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    wait_past_saves(vcx);
    assert!(!pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
    assert_eq!(text_of(&pane, vcx), SHARED);
}

/// Temporary switched on under a text from outside: that one is not stored, and
/// the draft put aside for it, which is not on screen, stays New Chat's.
#[gpui_kit::test]
fn the_switch_leaves_the_draft_behind_a_text_from_outside(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let kept = keep_drafts(&daemon);
    shared_over_a_draft(false, false, &stores, &pane, vcx);
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    wait_past_saves(vcx);
    assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
    assert_eq!(text_of(&pane, vcx), SHARED);
    assert_eq!(kept.lock().unwrap()[""], DRAFT);
}

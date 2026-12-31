//! Words that a chat did not take, with another chat open by then: where they are
//! back, and what is stored of them.

use super::*;
use crate::stores::chat::BusyMode;

/// Words that were stored as they were typed, and are refused by the queue with
/// another chat open, are in their chat's draft once, and in no other: also those that
/// waited behind the first message of a new chat, whether that is shown then, or
/// another, or New Chat again.
#[gpui_kit::test]
fn refused_words_that_were_stored_before_are_back_once(cx: &mut TestAppContext) {
    for (made, then) in [
        (true, "elsewhere"),
        (false, "elsewhere"),
        (false, "stays"),
        (false, "new chat"),
    ] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let wait = |vcx: &mut VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
        };
        let mut held = Some(held);
        if made {
            held.take().unwrap().release();
            vcx.run_until_parked();
        }
        type_text("And egrets?", &pane, vcx);
        wait(vcx);
        let saves = daemon.calls::<methods::DraftsSave>();
        let stored = saves.last().expect("not stored");
        assert_eq!(stored["text"], "And egrets?");
        assert_eq!(stored["chatId"] == "c1", made);
        let adding = daemon.hold::<methods::QueueAdd>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                (c.streaming, c.queue_offer) = (true, true);
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| match then {
            "elsewhere" => n.open("c9", cx),
            "new chat" => n.new_chat(false, cx),
            _ => {}
        });
        vcx.run_until_parked();
        if let Some(held) = held {
            held.release();
            vcx.run_until_parked();
        }
        let words = |text: &str| ("c1".to_string(), text.to_string());
        assert_eq!(queued(&daemon), [words("And egrets?")]);
        adding.release();
        vcx.run_until_parked();
        wait(vcx);
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "And egrets?", "{made} {then}");
        wait(vcx);
        let drafts = drafts.lock().unwrap();
        assert_eq!(drafts["c1"], "And egrets?", "{made} {then}");
        let new_chats = drafts.get("").map_or("", String::as_str);
        assert_eq!(new_chats, "", "{made} {then}");
    }
}

/// The new chat that a message waited for is deleted before its queue refuses it:
/// the words, and what went with them, are in New Chat again, where they were
/// written, also when something newer was written there since.
#[gpui_kit::test]
fn refused_words_of_a_deleted_chat_are_back_in_new_chat(cx: &mut TestAppContext) {
    for newer in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let wait = |vcx: &mut VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
        };
        type_text("And egrets?", &pane, vcx);
        wait(vcx);
        let adding = daemon.hold::<methods::QueueAdd>();
        waits_with_knowledge(&pane, vcx);
        if newer {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            type_text("Or a grebe?", &pane, vcx);
            let chosen = serde_json::json!({"id": "k2", "name": "Reeds"});
            let chosen = serde_json::from_value(chosen).unwrap();
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.add_knowledge(chosen, cx))
            });
            wait(vcx);
        }
        stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert_eq!(queued(&daemon).len(), 1, "not on its way");
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.chat_deleted("c1", cx))
        });
        adding.release();
        vcx.run_until_parked();
        wait(vcx);
        let words = match newer {
            true => "Or a grebe?\n\nAnd egrets?",
            false => "And egrets?",
        };
        assert_eq!(drafts.lock().unwrap()[""], words);
        assert!(!drafts.lock().unwrap().contains_key("c1"));
        stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), words);
        // What was chosen there since is not replaced.
        let chosen = if newer { "k2" } else { "k1" };
        assert_eq!(knowledge(&pane, vcx), [chosen]);
        assert_eq!(notices(&stores, vcx), 0, "nothing is lost");
    }
}

/// An account that may only have temporary chats: nothing of a message that its
/// deleted chat did not take is stored. It is back in New Chat's box where that is
/// shown, as another temporary one, and else said to be lost.
#[gpui_kit::test]
fn refused_words_of_a_deleted_temporary_chat_are_never_stored(cx: &mut TestAppContext) {
    for shown in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        keeps_drafts(&daemon);
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                temporary_chats_only: true,
                ..Default::default()
            });
            cx.notify();
        });
        // New Chat's draft is read.
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        let held = sends_first(false, false, &daemon, &stores, &pane, vcx);
        assert_eq!(daemon.calls::<methods::TurnsSend>()[0]["temporary"], true);
        daemon.on::<methods::QueueAdd>(|_| {
            Err(conduit_daemon::protocol::error("internal", "refused"))
        });
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(serde_json::json!({
                "context": true, "attachmentRoute": {"destination": "openWebUi"}
            }))
        });
        let adding = daemon.hold::<methods::QueueAdd>();
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| {
                c.refresh_options(cx);
                c.attachments.push(uploaded("beds.pdf"))
            })
        });
        vcx.run_until_parked();
        waits_with_knowledge(&pane, vcx);
        let open = |chat: Option<&str>, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| match chat {
                Some(chat) => n.open(chat, cx),
                None => n.new_chat(false, cx),
            });
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(3));
            vcx.run_until_parked();
        };
        open(Some("c9"), vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(queued(&daemon).len(), 1, "not on its way");
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.chat_deleted("c1", cx))
        });
        if shown {
            open(None, vcx);
        }
        adding.release();
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
        let nothing_is_stored = || {
            let saves = daemon.calls::<methods::DraftsSave>();
            let has = |what: &str| saves.iter().any(|save| save.to_string().contains(what));
            assert!(!has("egrets") && !has("beds"), "shown: {shown}, {saves:?}");
        };
        nothing_is_stored();
        assert_eq!(notices(&stores, vcx), usize::from(!shown), "{shown}");
        let words = if shown { "And egrets?" } else { "" };
        assert_eq!(typed(&pane, vcx), words);
        let files = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, cx| p.composer_store.read(cx).attachments.len())
        };
        assert_eq!(files(vcx), usize::from(shown));
        // Left and opened again, nothing of it is there.
        open(Some("c9"), vcx);
        open(None, vcx);
        assert_eq!((typed(&pane, vcx).as_str(), files(vcx)), ("", 0));
        nothing_is_stored();
    }
}

/// The daemon puts the words of a first message it refuses back into New Chat's
/// draft: with another chat open, they are there once.
#[gpui_kit::test]
fn a_refused_first_message_put_back_by_the_daemon_is_there_once(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(true, cx);
    let drafts = keeps_drafts(&daemon);
    let wait = |vcx: &mut VisualTestContext| {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(3));
        vcx.run_until_parked();
    };
    // Refused in place once, and its draft is read by then.
    held.release();
    vcx.run_until_parked();
    wait(vcx);
    let sending = daemon.hold::<methods::TurnsSend>();
    type_and_send("Which heron?", &pane, vcx);
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2, "not sent");
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    let put_back = "Which heron?".to_string();
    drafts.lock().unwrap().insert(String::new(), put_back);
    sending.release();
    vcx.run_until_parked();
    wait(vcx);
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "Which heron?");
}

/// "And egrets?", stored in New Chat as it was typed, waits behind that new chat's
/// first message, and `c9` is open by the time the chat is made. Its queue's answer
/// is held.
fn waits_for_a_chat_left(
    daemon: &FakeDaemon,
    stores: &Stores,
    pane: &Entity<ChatPane>,
    held: Hold,
    vcx: &mut VisualTestContext,
) -> Hold {
    type_text("And egrets?", pane, vcx);
    seconds(3, vcx);
    let adding = daemon.hold::<methods::QueueAdd>();
    type_and_send("And egrets?", pane, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    held.release();
    vcx.run_until_parked();
    assert_eq!(queued(daemon).len(), 1, "not on its way");
    adding
}

fn seconds(seconds: u32, vcx: &mut VisualTestContext) {
    for _ in 0..seconds {
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(1));
        vcx.run_until_parked();
    }
}

/// Refused words are stored somewhere at every moment: where they were written until
/// their chat has them, and there alone after that.
#[gpui_kit::test]
fn refused_words_are_stored_whenever_conduit_quits(cx: &mut TestAppContext) {
    for quits_after in [0, 1, 2, 3, 8] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
        adding.release();
        vcx.run_until_parked();
        seconds(quits_after, vcx);
        let saves = pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| c.save_on_quit("", cx))
        });
        vcx.executor()
            .spawn(futures::future::join_all(saves))
            .detach();
        vcx.run_until_parked();
        let drafts = drafts.lock().unwrap().clone();
        let has = |chat: &str| drafts.get(chat).is_some_and(|text| text == "And egrets?");
        assert!(has("") || has("c1"), "after {quits_after} s: {drafts:?}");
        if quits_after == 8 {
            assert!(has("c1") && !has(""), "{drafts:?}");
        }
    }
}

/// Their chat is opened, and left again while its draft is read: the box never got
/// them, and they are stored with it all the same, also when it got its server's id
/// meanwhile.
#[gpui_kit::test]
fn refused_words_are_stored_though_their_chat_is_left_as_it_is_read(cx: &mut TestAppContext) {
    for id in ["c1", "of-the-server"] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
        let reading = daemon.hold::<methods::DraftsGet>();
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        adding.release();
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "", "not waiting for the draft");
        if id != "c1" {
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.rekey_chat("c1", id, cx))
            });
        }
        stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        vcx.run_until_parked();
        reading.release();
        seconds(8, vcx);
        let stored = drafts.lock().unwrap().clone();
        assert_eq!(stored.get(id).map(String::as_str), Some("And egrets?"));
        assert_eq!(stored.get("").map_or("", String::as_str), "");
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "And egrets?");
    }
}

/// Their chat is deleted before it has them: they are where they were written,
/// also in New Chat's box if that is shown,
/// or once the deleted chat is left, whose box waited for its draft.
#[gpui_kit::test]
fn refused_words_stay_where_they_were_if_their_chat_is_deleted_meanwhile(cx: &mut TestAppContext) {
    for then in ["elsewhere", "new chat", "its chat"] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
        let reading = (then == "its chat").then(|| {
            let reading = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            reading
        });
        adding.release();
        vcx.run_until_parked();
        let new_chat = |vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
        };
        if then == "new chat" {
            new_chat(vcx);
            assert_eq!(typed(&pane, vcx), "", "on their way");
        }
        pane.update(vcx, |p, cx| {
            p.composer_store
                .update(cx, |c, cx| c.chat_deleted("c1", cx))
        });
        if let Some(reading) = reading {
            stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
            vcx.run_until_parked();
            reading.release();
        }
        seconds(8, vcx);
        assert_eq!(drafts.lock().unwrap()[""], "And egrets?");
        if then != "new chat" {
            new_chat(vcx);
        }
        assert_eq!(typed(&pane, vcx), "And egrets?", "{then}");
    }
}

/// A chat's own message, stored as it was typed or not, is refused as the chat is read
/// again, and that is left before: its words are in the chat's draft, once.
#[gpui_kit::test]
fn a_chats_own_words_are_stored_though_it_is_left_as_it_is_read(cx: &mut TestAppContext) {
    for stored_before in [false, true] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        held.release();
        vcx.run_until_parked();
        type_text("And egrets?", &pane, vcx);
        if stored_before {
            seconds(3, vcx);
        }
        let adding = daemon.hold::<methods::QueueAdd>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                (c.streaming, c.queue_offer) = (true, true);
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(queued(&daemon).len(), 1, "not on its way");
        assert_eq!(drafts.lock().unwrap().contains_key("c1"), stored_before);
        let open = |chat: &str, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
            vcx.run_until_parked();
        };
        open("c9", vcx);
        let reading = daemon.hold::<methods::DraftsGet>();
        open("c1", vcx);
        adding.release();
        vcx.run_until_parked();
        open("c9", vcx);
        reading.release();
        seconds(8, vcx);
        let stored = drafts.lock().unwrap().get("c1").cloned();
        assert_eq!(stored.as_deref(), Some("And egrets?"), "{stored_before}");
    }
}

/// The chat's draft can't be read at first: its box has the words, and they are where
/// they were written until it is stored with them, and there alone after that.
#[gpui_kit::test]
fn refused_words_leave_once_a_draft_that_could_not_be_read_has_them(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    let drafts = keeps_drafts(&daemon);
    let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
    daemon.on::<methods::DraftsGet>(|_| {
        Err(conduit_daemon::protocol::error("internal", "unreadable"))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    adding.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "And egrets?");
    seconds(3, vcx);
    let new_chats = |drafts: &Drafts| drafts.lock().unwrap()[""].clone();
    assert_eq!(new_chats(&drafts), "And egrets?", "let go too soon");
    daemon.returns::<methods::DraftsGet>(Default::default());
    seconds(12, vcx);
    assert_eq!(drafts.lock().unwrap()["c1"], "And egrets?");
    assert_eq!(new_chats(&drafts), "");
}

/// What was typed in their chat is still being stored as they are refused: that save
/// has not the words, and they stand where they were written after it, too.
#[gpui_kit::test]
fn an_older_save_of_their_chat_does_not_let_refused_words_go(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    let drafts = keeps_drafts(&daemon);
    let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let saving = daemon.hold::<methods::DraftsSave>();
    type_text("Low tide?", &pane, vcx);
    seconds(1, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
    vcx.run_until_parked();
    adding.release();
    vcx.run_until_parked();
    saving.release();
    vcx.run_until_parked();
    let stored = |chat: &str| drafts.lock().unwrap().get(chat).cloned();
    assert_eq!(stored("c1").as_deref(), Some("Low tide?"));
    assert_eq!(
        stored("").as_deref(),
        Some("And egrets?"),
        "let go too soon"
    );
    seconds(8, vcx);
    assert_eq!(stored("c1").as_deref(), Some("Low tide?\n\nAnd egrets?"));
    assert_eq!(stored("").as_deref(), Some(""));
}

/// A line typed in their chat could not be stored, and is asked for once more after
/// they were refused. That it is stored now says nothing of the words, also if it has
/// them in it: they wait for the chat's draft, or are in its box, that couldn't be
/// read. They stand where they were written until they are stored with it.
#[gpui_kit::test]
fn a_save_without_the_refused_words_does_not_let_them_go(cx: &mut TestAppContext) {
    for (in_box, line) in [
        (false, "Low tide?"),
        (false, "Ask And egrets? again"),
        (true, "Low tide?"),
    ] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        refuse_the_queue(&daemon);
        let drafts = keeps_drafts(&daemon);
        let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
        let open = |chat: &str, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
            vcx.run_until_parked();
        };
        let failed = || Err(conduit_daemon::protocol::error("internal", "not now"));
        open("c1", vcx);
        daemon.once::<methods::DraftsSave>(failed());
        type_text(line, &pane, vcx);
        seconds(1, vcx);
        open("c9", vcx);
        let stored = |chat: &str| drafts.lock().unwrap().get(chat).cloned();
        assert_eq!(stored("c1"), None, "stored at once");
        let reading = if in_box {
            daemon.once::<methods::DraftsSave>(failed());
            daemon.once::<methods::DraftsGet>(failed());
            open("c1", vcx);
            None
        } else {
            Some(daemon.hold::<methods::DraftsGet>())
        };
        adding.release();
        vcx.run_until_parked();
        let words = |text: String| text.split("\n\n").any(|line| line == "And egrets?");
        assert_eq!(words(typed(&pane, vcx)), in_box);
        let mut reading = reading;
        for tenth in 0..100 {
            if tenth == 30
                && let Some(reading) = reading.take()
            {
                assert_eq!(stored("c1").as_deref(), Some(line), "not asked again");
                reading.release();
            }
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(100));
            vcx.run_until_parked();
            let has = |chat| stored(chat).is_some_and(words);
            assert!(
                has("") || has("c1"),
                "nowhere after {tenth} tenths, in the box: {in_box}"
            );
        }
        let chats = stored("c1").unwrap_or_default();
        assert!(chats.contains(line) && words(chats.clone()), "{chats}");
        assert_eq!(stored("").as_deref(), Some(""), "{in_box}");
    }
}

/// The words are in their chat's box, could not be stored there yet, and are sent once
/// more: taken now, they are in no draft any more.
#[gpui_kit::test]
fn refused_words_that_are_sent_from_their_box_leave_where_they_were(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    refuse_the_queue(&daemon);
    let drafts = keeps_drafts(&daemon);
    let adding = waits_for_a_chat_left(&daemon, &stores, &pane, held, vcx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    daemon.once::<methods::DraftsSave>(Err(conduit_daemon::protocol::error("internal", "not now")));
    adding.release();
    vcx.run_until_parked();
    assert_eq!(typed(&pane, vcx), "And egrets?");
    let stored = |chat: &str| drafts.lock().unwrap().get(chat).cloned();
    assert_eq!(stored("c1"), None, "stored at once");
    assert_eq!(stored("").as_deref(), Some("And egrets?"));
    daemon.returns::<methods::QueueAdd>(crate::stores::chat::empty_queue("c1".into()));
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            (c.streaming, c.queue_offer) = (true, true);
            c.submit(window, cx)
        })
    });
    seconds(3, vcx);
    assert_eq!(queued(&daemon).len(), 2, "not sent again");
    assert_eq!(typed(&pane, vcx), "");
    assert_eq!(stored("").as_deref(), Some(""));
    assert_eq!(stored("c1").unwrap_or_default(), "");
}

/// Words that left the box with another call than a send, stored as they were typed
/// or not, with another chat open by its answer. One that failed leaves them in the
/// draft they were written in, and there alone; one that did not, in none.
#[gpui_kit::test]
fn words_that_left_with_a_call_are_lost_only_to_it(cx: &mut TestAppContext) {
    for (home, call, words) in [
        ("", "notes.save", "And egrets?"),
        ("c1", "notes.save", "And egrets?"),
        ("c1", "messages.addPair", "And egrets?"),
        ("local:hermes_s1", "turns.steer", "And egrets?"),
        ("local:hermes_s1", "hermes.work.ask", "/btw And egrets?"),
        (
            "local:hermes_s1",
            "hermes.context.compact",
            "/compress egrets",
        ),
    ] {
        for (stored_before, done) in [(true, false), (false, false), (true, true)] {
            let row = format!("{call} {home:?} {stored_before} {done}");
            let (daemon, stores, pane, held, vcx) = sent(false, cx);
            let drafts = keeps_drafts(&daemon);
            daemon.on::<methods::HermesCatalog>(|_| {
                Ok(serde_json::json!({"commands": [
                    {"name": "btw", "action": "btw"},
                    {"name": "compress", "action": "compress"},
                ]}))
            });
            daemon.on::<methods::ChatsGet>(|p| {
                Ok(serde_json::json!({"chat": {
                    "summary": {"id": p["id"], "title": "Marsh", "updatedAtMs": 1,
                        "pinned": false, "archived": false, "tags": [], "shared": false,
                        "readOnly": false},
                    "messages": [],
                    "readOnly": false,
                    "abilities": {"branch": true},
                }}))
            });
            let answer = move |answer: serde_json::Value| match done {
                true => Ok(answer),
                false => Err(conduit_daemon::protocol::error("internal", "refused")),
            };
            daemon.on::<methods::NotesSave>(move |_| {
                answer(serde_json::json!({
                    "summary": {"id": "n1", "title": "Egrets", "updatedAtMs": 1}
                }))
            });
            daemon.on::<methods::MessagesAddPair>(move |_| {
                answer(serde_json::json!({"questionId": "u2", "answerId": "a2"}))
            });
            daemon
                .on::<methods::TurnsSteer>(move |_| answer(serde_json::json!({"accepted": true})));
            daemon.on::<methods::HermesWorkAsk>(move |p| {
                answer(serde_json::json!({"id": "b1", "kind": p["kind"], "prompt": p["text"]}))
            });
            daemon.on::<methods::HermesContextCompact>(move |_| {
                answer(serde_json::json!({"outcome": "compacted"}))
            });
            held.release();
            vcx.run_until_parked();
            let open = |chat: &str, vcx: &mut VisualTestContext| {
                stores.navigation.update(vcx, |n, cx| match chat {
                    "" => n.new_chat(false, cx),
                    chat => n.open(chat, cx),
                });
                seconds(3, vcx);
            };
            // The rig's chat has its answer: it can be branched again.
            open("c9", vcx);
            open(home, vcx);
            type_text(words, &pane, vcx);
            if stored_before {
                seconds(3, vcx);
            }
            let stored = |chat: &str| drafts.lock().unwrap().get(chat).cloned();
            assert_eq!(stored(home).is_some_and(|t| !t.is_empty()), stored_before);
            let holds = (
                daemon.hold::<methods::NotesSave>(),
                daemon.hold::<methods::MessagesAddPair>(),
                daemon.hold::<methods::TurnsSteer>(),
                daemon.hold::<methods::HermesWorkAsk>(),
                daemon.hold::<methods::HermesContextCompact>(),
            );
            pane.update_in(vcx, |p, window, cx| match call {
                "notes.save" => p.save_as_note(words.into(), window, cx),
                "messages.addPair" => p.add_message_pair(words.into(), window, cx),
                _ => {
                    let (text, mentions) = p.composer.update(cx, |c, cx| c.take_text(window, cx));
                    if call == "turns.steer" {
                        p.steer_text(text, mentions, BusyMode::Next, window, cx)
                    } else {
                        p.send_text(text, mentions, window, cx)
                    }
                }
            });
            vcx.run_until_parked();
            let asked = daemon.calls::<methods::NotesSave>().len()
                + daemon.calls::<methods::MessagesAddPair>().len()
                + daemon.calls::<methods::TurnsSteer>().len()
                + daemon.calls::<methods::HermesWorkAsk>().len()
                + daemon.calls::<methods::HermesContextCompact>().len();
            assert_eq!(asked, 1, "{row}");
            assert_eq!(typed(&pane, vcx), "", "{row}");
            open("c9", vcx);
            holds.0.release();
            holds.1.release();
            holds.2.release();
            holds.3.release();
            holds.4.release();
            vcx.run_until_parked();
            assert_eq!(notices(&stores, vcx), 0, "{row}");
            seconds(8, vcx);
            assert_eq!(typed(&pane, vcx), "", "{row}");
            let left = if done { "" } else { words };
            assert_eq!(stored(home).unwrap_or_default(), left, "{row}");
            assert_eq!(stored("c9").unwrap_or_default(), "", "{row}");
            open(home, vcx);
            assert_eq!(typed(&pane, vcx), left, "{row}");
        }
    }
}

/// Another account is in charge by the time a note is refused: its words are in no
/// box, and their draft is the last account's still.
#[gpui_kit::test]
fn the_words_of_a_last_accounts_note_are_nobody_elses(cx: &mut TestAppContext) {
    let (daemon, stores, pane, held, vcx) = sent(false, cx);
    let drafts = keeps_drafts(&daemon);
    held.release();
    vcx.run_until_parked();
    type_text("And egrets?", &pane, vcx);
    seconds(3, vcx);
    daemon
        .on::<methods::NotesSave>(|_| Err(conduit_daemon::protocol::error("internal", "refused")));
    let saving = daemon.hold::<methods::NotesSave>();
    pane.update_in(vcx, |p, window, cx| {
        p.save_as_note("And egrets?".into(), window, cx)
    });
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    switch_account(&stores, vcx);
    let before = daemon.calls::<methods::DraftsSave>().len();
    saving.release();
    vcx.run_until_parked();
    assert_eq!(notices(&stores, vcx), 1);
    let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(said, 1, "told twice");
    seconds(8, vcx);
    assert_eq!(typed(&pane, vcx), "");
    let saves = daemon.calls::<methods::DraftsSave>();
    let later = &saves[before..];
    assert!(
        !later.iter().any(|s| s.to_string().contains("egrets")),
        "{later:?}"
    );
    assert_eq!(drafts.lock().unwrap()["c1"], "And egrets?");
}

/// A temporary chat that was left and opened again is one still: with another chat
/// open, what it did not take has no draft to go to, and is said to be lost, once.
#[gpui_kit::test]
fn words_of_a_temporary_chat_opened_again_are_said_to_be_lost(cx: &mut TestAppContext) {
    for how in ["note", "message", "queue"] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        daemon.on::<methods::ChatsGet>(|_| Ok(serde_json::json!({"chat": null})));
        held.release();
        vcx.run_until_parked();
        daemon.returns::<methods::DraftsSave>(conduit_protocol::Draft {
            kept_in: None,
            stored: false,
            ..Default::default()
        });
        daemon.on::<methods::ChatsGet>(|p| {
            Ok(serde_json::json!({"chat": {
                "summary": {"id": p["id"], "title": "Marsh", "updatedAtMs": 1,
                    "pinned": false, "archived": false, "tags": [], "shared": false,
                    "readOnly": false},
                "messages": [],
                "readOnly": false,
                "abilities": {},
                "temporary": p["id"] == "local:t1",
            }}))
        });
        let refused = || Err(conduit_daemon::protocol::error("internal", "refused"));
        daemon.on::<methods::NotesSave>(move |_| refused());
        daemon.on::<methods::TurnsSend>(move |_| refused());
        daemon.on::<methods::QueueAdd>(move |_| refused());
        let open = |chat: &str, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
            seconds(3, vcx);
        };
        open("local:t1", vcx);
        type_text("And egrets?", &pane, vcx);
        let calls = || {
            daemon.calls::<methods::NotesSave>().len()
                + daemon.calls::<methods::TurnsSend>().len()
                + daemon.calls::<methods::QueueAdd>().len()
        };
        let before = calls();
        let holds = (
            daemon.hold::<methods::NotesSave>(),
            daemon.hold::<methods::TurnsSend>(),
            daemon.hold::<methods::QueueAdd>(),
        );
        pane.update_in(vcx, |p, window, cx| {
            if how == "note" {
                return p.save_as_note("And egrets?".into(), window, cx);
            }
            p.composer.update(cx, |c, cx| {
                (c.streaming, c.queue_offer) = (how == "queue", how == "queue");
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(calls(), before + 1, "{how}");
        open("c9", vcx);
        holds.0.release();
        holds.1.release();
        holds.2.release();
        vcx.run_until_parked();
        assert_eq!(typed(&pane, vcx), "", "{how}");
        assert_eq!(notices(&stores, vcx), 1, "{how}");
        if how == "note" {
            let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!(said, 1, "told twice");
        }
    }
}

/// A note that failed is back as it was typed, with the spaces it starts with: in the
/// box, where its mention is one still, and in the draft with another chat open.
#[gpui_kit::test]
fn a_note_that_failed_is_back_as_it_was_typed(cx: &mut TestAppContext) {
    for shown in [true, false] {
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        keeps_drafts(&daemon);
        held.release();
        vcx.run_until_parked();
        daemon.on::<methods::NotesSave>(|_| {
            Err(conduit_daemon::protocol::error("internal", "refused"))
        });
        let words = "    \u{1F426} @Kestrel, and egrets?\n";
        let mention = conduit_protocol::ComposerMentionDto {
            start: 7,
            end: 15,
            id: "k".into(),
            label: "Kestrel".into(),
            id_type: "M".into(),
            kind: conduit_protocol::MentionKind::Entity,
        };
        let mentions = |vcx: &mut VisualTestContext| {
            pane.read_with(vcx, |p, cx| p.composer.read(cx).mentions(cx))
        };
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.restore_with(words, std::slice::from_ref(&mention), window, cx)
            })
        });
        seconds(3, vcx);
        assert_eq!(mentions(vcx), std::slice::from_ref(&mention));
        let saving = daemon.hold::<methods::NotesSave>();
        pane.update_in(vcx, |p, window, cx| {
            p.save_as_note(words.into(), window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
        assert_eq!(typed(&pane, vcx), "");
        if !shown {
            stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
        }
        saving.release();
        seconds(8, vcx);
        if !shown {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            seconds(3, vcx);
        }
        assert_eq!(typed(&pane, vcx), words, "{shown}");
        if shown {
            assert_eq!(mentions(vcx), [mention]);
        }
    }
}

/// Save Chat made a temporary chat a stored one, before its words left the box or
/// while they were on their way: refused, they are in its box or its draft, also when
/// the chat could not be read since.
#[gpui_kit::test]
fn words_of_a_temporary_chat_that_was_saved_are_kept(cx: &mut TestAppContext) {
    let ways = ["note", "message", "queue"];
    let rows = ways.iter().flat_map(|how| {
        [(true, true), (false, true), (false, false)].map(|(before, left)| (*how, before, left))
    });
    for (how, saved_before, left) in rows {
        let row = format!("{how} {saved_before} {left}");
        let (daemon, stores, pane, held, vcx) = sent(false, cx);
        held.release();
        vcx.run_until_parked();
        let drafts = keeps_drafts(&daemon);
        let refused = || Err(conduit_daemon::protocol::error("internal", "refused"));
        daemon.on::<methods::ChatsGet>(move |p| {
            if p["id"] == "server-1" {
                return refused();
            }
            Ok(serde_json::json!({"chat": {
                "summary": {"id": p["id"], "title": "Marsh", "updatedAtMs": 1},
                "temporary": p["id"] == "local:t1",
            }}))
        });
        daemon.on::<methods::ChatsSaveTemporary>(|_| Ok(serde_json::json!({"chatId": "server-1"})));
        daemon.on::<methods::NotesSave>(move |_| refused());
        daemon.on::<methods::TurnsSend>(move |_| refused());
        daemon.on::<methods::QueueAdd>(move |_| refused());
        let save = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.save_temporary(window, cx));
            seconds(3, vcx);
            assert_eq!(daemon.calls::<methods::ChatsSaveTemporary>().len(), 1);
            let id = pane.read_with(vcx, |p, cx| p.open_chat_id(cx));
            assert_eq!(id.as_deref(), Some("server-1"));
            assert!(!pane.read_with(vcx, |p, cx| p.home_here(cx).temporary));
        };
        stores
            .navigation
            .update(vcx, |n, cx| n.open("local:t1", cx));
        seconds(3, vcx);
        assert!(pane.read_with(vcx, |p, cx| p.home_here(cx).temporary));
        if saved_before {
            save(vcx);
        }
        type_text("And egrets?", &pane, vcx);
        let calls = || {
            daemon.calls::<methods::NotesSave>().len()
                + daemon.calls::<methods::TurnsSend>().len()
                + daemon.calls::<methods::QueueAdd>().len()
        };
        let before = calls();
        let holds = (
            daemon.hold::<methods::NotesSave>(),
            daemon.hold::<methods::TurnsSend>(),
            daemon.hold::<methods::QueueAdd>(),
        );
        pane.update_in(vcx, |p, window, cx| {
            if how == "note" {
                return p.save_as_note("And egrets?".into(), window, cx);
            }
            p.composer.update(cx, |c, cx| {
                (c.streaming, c.queue_offer) = (how == "queue", how == "queue");
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(calls(), before + 1, "{row}");
        if !saved_before {
            save(vcx);
        }
        let open = |chat: &str, vcx: &mut VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
            seconds(3, vcx);
        };
        if left {
            open("c9", vcx);
        }
        holds.0.release();
        holds.1.release();
        holds.2.release();
        vcx.run_until_parked();
        assert_eq!(notices(&stores, vcx), 0, "{row}");
        seconds(8, vcx);
        let stored = drafts.lock().unwrap().get("server-1").cloned();
        assert_eq!(stored.as_deref(), Some("And egrets?"), "{row}");
        if left {
            assert_eq!(typed(&pane, vcx), "", "{row}");
            open("server-1", vcx);
        }
        assert_eq!(typed(&pane, vcx), "And egrets?", "{row}");
    }
}

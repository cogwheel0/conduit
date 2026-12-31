//! A chat that is deleted, and one whose server refuses that.

use super::*;

/// The words and files of a deleted chat are stored no more: not those typed
/// last, nor what comes back unsent. One a refused delete brings back stores
/// them again.
#[gpui_kit::test]
fn nothing_of_a_deleted_chat_is_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "a.txt", cx);
    store.update(cx, |s, cx| s.draft_changed("Half a th", vec![], cx));
    let saves = |daemon: &FakeDaemon| {
        let saves = daemon.calls::<methods::DraftsSave>();
        saves.iter().filter(|c| c["chatId"] == "a").count()
    };
    let before = saves(&daemon);
    // The daemon deletes what it stored with the chat.
    disk.drafts.lock().unwrap().remove("a");
    store.update(cx, |s, cx| s.chat_deleted("a", cx));
    cx.executor().advance_clock(Duration::from_secs(1));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.switch_draft(chat("b"), "Half a thought", cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        let used = OneShot {
            scope: s.scope,
            attachments: vec![Attachment::uploaded_for_test(99, "sent.txt", "f99")],
            ..OneShot::default()
        };
        s.keep_unsent(chat("a").unwrap(), "Unsent", used, cx);
    });
    cx.executor().advance_clock(Duration::from_secs(30));
    cx.run_until_parked();
    assert_eq!(saves(&daemon), before);

    show(&store, chat("a"), cx);
    assert!(names(&store, cx).is_empty());
    store.update(cx, |s, cx| s.save_typed("Back", cx));
    cx.run_until_parked();
    assert!(saves(&daemon) > before);
}

/// A chat that stays open while it is deleted keeps what its box holds, unstored,
/// until the server has answered: refused, it is all there, and stored again with
/// what is added then.
#[gpui_kit::test]
fn a_refused_delete_leaves_the_open_chats_files(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "a.txt", cx);
    let named =
        |chat: &str| -> Vec<String> { (disk.files(chat).into_iter().map(|file| file.0)).collect() };
    assert_eq!(named("a"), ["a.txt"]);

    store.update(cx, |s, cx| {
        s.chat_deleted("a", cx);
        s.chat_missing("a", cx);
    });
    cx.run_until_parked();
    assert_eq!(names(&store, cx), ["a.txt"]);
    add(&store, "b.txt", cx);
    assert_eq!(named("a"), ["a.txt"], "stored for a deleted chat");
    assert!(daemon.calls::<methods::FilesReleaseHeld>().is_empty());

    store.update(cx, |s, cx| s.chat_is_there("a", "Two coats", cx));
    cx.run_until_parked();
    assert_eq!(names(&store, cx), ["a.txt", "b.txt"]);
    assert_eq!(named("a"), ["a.txt", "b.txt"]);
    add(&store, "c.txt", cx);
    assert_eq!(named("a"), ["a.txt", "b.txt", "c.txt"]);
}

/// A deleted chat that was left before the server has answered, or was not shown at
/// all: refused, its files are there once it is opened again, as after a restart. The
/// daemon keeps their copies for as long as the chat's draft names them.
#[gpui_kit::test]
fn a_refused_delete_leaves_a_left_chats_files(cx: &mut TestAppContext) {
    for shown in [true, false] {
        let disk = Disk::default();
        let (daemon, store, _slow) = disk.run(chat("a"), cx);
        add(&store, "a.txt", cx);
        if !shown {
            show(&store, chat("b"), cx);
        }
        store.update(cx, |s, cx| s.chat_deleted("a", cx));
        cx.run_until_parked();
        show(&store, chat("b"), cx);
        cx.executor().advance_clock(Duration::from_secs(30));
        cx.run_until_parked();
        assert!(names(&store, cx).is_empty());
        assert!(daemon.calls::<methods::FilesReleaseHeld>().is_empty());

        show(&store, chat("a"), cx);
        assert_eq!(names(&store, cx), ["a.txt"], "shown: {shown}");
        add(&store, "c.txt", cx);
        let stored = disk.files("a").into_iter().map(|file| (file.0, file.1));
        let both = [("a.txt".to_string(), true), ("c.txt".to_string(), true)];
        assert_eq!(stored.collect::<Vec<_>>(), both, "shown: {shown}");
    }
}

/// Emptied right before its chat is deleted, the box stays empty after a refusal:
/// what was stored before is not back.
#[gpui_kit::test]
fn a_box_emptied_before_a_refused_delete_stays_empty(cx: &mut TestAppContext) {
    for (left, stored) in [
        ("", Some("")),
        ("Two coats", None),
        ("One coat", Some("One coat")),
    ] {
        let disk = Disk::default();
        let (daemon, store, _slow) = disk.run(chat("a"), cx);
        store.update(cx, |s, cx| s.save_typed("Two coats", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.draft_changed(left, vec![], cx);
            s.chat_deleted("a", cx);
        });
        cx.executor().advance_clock(Duration::from_secs(1));
        cx.run_until_parked();
        let before = daemon.calls::<methods::DraftsSave>().len();

        store.update(cx, |s, cx| s.chat_is_there("a", left, cx));
        cx.run_until_parked();
        let saves = daemon.calls::<methods::DraftsSave>().split_off(before);
        let texts: Vec<_> = saves
            .iter()
            .filter_map(|save| save["text"].as_str())
            .collect();
        assert_eq!(texts, stored.into_iter().collect::<Vec<_>>(), "{left:?}");
    }
}

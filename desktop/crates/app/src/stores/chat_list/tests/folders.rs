//! The open folders' contents (moved whole from `chat_list.rs`).

use conduit_protocol::FolderContents;

use super::*;

#[gpui_kit::test]
fn folders_open_as_the_account_left_them_and_load_past_the_page(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(list(
        vec![chat("a", Some("work"))],
        vec![folder("work", true), folder("home", false)],
    ));
    daemon.on::<methods::ChatsFolder>(|p| {
        let id = p["folderId"].as_str().unwrap().to_string();
        Ok(serde_json::to_value(FolderContents {
            folder: folder(&id, true),
            chats: vec![chat("a", Some(&id)), chat(&format!("{id}-2"), Some(&id))],
        })
        .unwrap())
    });
    let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(s.is_expanded("work"));
        assert!(!s.is_expanded("home"));
        let ids: Vec<String> = s
            .merged()
            .unwrap()
            .chats
            .into_iter()
            .map(|c| c.id)
            .collect();
        assert_eq!(ids, ["a", "work-2"]);
    });
    assert_eq!(
        daemon.calls::<methods::ChatsFolder>(),
        vec![json!({"folderId": "work"})]
    );

    // Seeded once: a later list does not reopen what the user closed.
    store.update(cx, |s, cx| s.toggle_folder("work", cx));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(!s.is_expanded("work"));
        assert_eq!(s.merged().unwrap().chats.len(), 1);
    });

    store.update(cx, |s, cx| s.toggle_folder("home", cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ChatsFolder>().len(), 2);
    store.read_with(cx, |s, _| assert!(s.is_expanded("home")));

    // Another account starts over.
    store.update(cx, |s, cx| s.reset(cx));
    store.read_with(cx, |s, _| {
        assert!(s.list.is_none());
        assert!(!s.is_expanded("home"));
    });
}

/// A folder that answered with no chat, then fails to answer again,
/// stops claiming to be empty (nothing says what it holds now); one that
/// answered with chats keeps them, readable as before.
#[gpui_kit::test]
fn a_failed_refetch_forgets_an_empty_answer_but_keeps_chats(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(list(
        vec![],
        vec![folder("empty", true), folder("full", true)],
    ));
    daemon.on::<methods::ChatsFolder>(|p| {
        let id = p["folderId"].as_str().unwrap().to_string();
        let chats = if id == "full" {
            vec![chat("x", Some("full"))]
        } else {
            vec![]
        };
        Ok(serde_json::to_value(FolderContents {
            folder: folder(&id, true),
            chats,
        })
        .unwrap())
    });
    let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.folder_contents().get("empty").map(Vec::len), Some(0));
    });

    daemon
        .on::<methods::ChatsFolder>(|_| Err(conduit_daemon::protocol::error("rpc.internal", "no")));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.folder_contents().get("empty"), None);
        assert_eq!(s.folder_contents().get("full").map(Vec::len), Some(1));
    });
}

#[gpui_kit::test]
fn a_refused_folder_delete_leaves_it_open(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(list(vec![], vec![folder("f1", true)]));
    daemon.on::<methods::ChatsFolder>(|_| Ok(json!({"chats": []})));
    daemon
        .once::<methods::FoldersDelete>(Err(conduit_daemon::protocol::error("rpc.internal", "no")));
    let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    assert!(store.read_with(cx, |s, _| s.expanded().contains("f1")));
    let task = store.update(cx, |s, cx| s.delete_folder("f1", cx));
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(task).is_err());
    assert!(store.read_with(cx, |s, _| s.expanded().contains("f1")));

    // Refused after another account's list came: that list is left alone.
    let held = daemon.hold::<methods::FoldersDelete>();
    daemon
        .once::<methods::FoldersDelete>(Err(conduit_daemon::protocol::error("rpc.internal", "no")));
    let task = store.update(cx, |s, cx| s.delete_folder("f1", cx));
    store.update(cx, |s, cx| {
        s.reset(cx);
        s.refresh(cx);
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| s.toggle_folder("f1", cx));
    let open_after_reset = store.read_with(cx, |s, _| s.expanded().contains("f1"));
    held.release();
    cx.run_until_parked();
    assert!(cx.foreground_executor().block_test(task).is_err());
    assert_eq!(
        store.read_with(cx, |s, _| s.expanded().contains("f1")),
        open_after_reset
    );
}

/// A delete that goes through only by its Try Again says so, too, and once.
#[gpui_kit::test]
fn a_chat_deleted_by_try_again_is_gone(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let mut refused = conduit_daemon::protocol::error("rpc.internal", "no");
    refused.retryable = true;
    daemon.once::<methods::ChatsDelete>(Err(refused));
    daemon.returns::<methods::ChatsDelete>(list(vec![], vec![]));
    daemon.returns::<methods::ChatsList>(list(vec![], vec![]));
    let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
    let gone = gone_for_test(&store, cx);
    let retry = std::rc::Rc::new(std::cell::RefCell::new(None));
    cx.update(|cx| {
        let retry = retry.clone();
        cx.subscribe(&store, move |_, e: &ChatListEvent, _| {
            if let ChatListEvent::Failed { retry: again, .. } = e {
                *retry.borrow_mut() = again.clone();
            }
        })
        .detach();
    });
    store.update(cx, |s, cx| s.delete("c1", cx).detach());
    cx.run_until_parked();
    assert!(gone.borrow().is_empty());
    let again = retry.borrow_mut().take().unwrap();
    cx.update(|cx| (again.0)(cx));
    cx.run_until_parked();
    assert_eq!(*gone.borrow(), ["c1"]);
}

/// A press on a folder is kept for the account: at once on screen, and quick presses as
/// the last one alone. Neither its answer nor a refusal changes what is shown.
#[gpui_kit::test]
fn a_press_on_a_folder_is_kept_for_the_account(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let listed = list(vec![], vec![folder("work", true), folder("home", false)]);
    daemon.returns::<methods::ChatsList>(listed.clone());
    daemon.on::<methods::ChatsFolder>(|_| Ok(json!({"chats": []})));
    // Its answer is a list from before the presses.
    daemon.returns::<methods::FoldersSetExpanded>(listed);
    let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    let failed = std::rc::Rc::new(std::cell::Cell::new(false));
    cx.update(|cx| {
        let failed = failed.clone();
        cx.subscribe(&store, move |_, event: &ChatListEvent, _| {
            failed.set(failed.get() | matches!(event, ChatListEvent::Failed { .. }))
        })
        .detach();
    });
    let press = |id: &str, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| {
            let was = s.is_expanded(id);
            s.toggle_folder(id, cx);
            assert_eq!(s.is_expanded(id), !was, "at once");
        });
        cx.run_until_parked();
    };
    let kept = || daemon.calls::<methods::FoldersSetExpanded>();

    let held = daemon.hold::<methods::FoldersSetExpanded>();
    for _ in 0..4 {
        press("work", cx);
    }
    press("home", cx);
    assert_eq!(
        kept(),
        [
            json!({"id": "work", "expanded": false}),
            json!({"id": "home", "expanded": true}),
        ],
        "one at a time for each folder"
    );
    held.release();
    cx.run_until_parked();
    assert_eq!(kept()[2..], [json!({"id": "work", "expanded": true})]);
    assert!(store.read_with(cx, |s, _| s.is_expanded("work") && s.is_expanded("home")));

    daemon.once::<methods::FoldersSetExpanded>(Err(conduit_daemon::protocol::error(
        "rpc.internal",
        "no",
    )));
    press("work", cx);
    assert_eq!(kept().len(), 4);
    assert!(!store.read_with(cx, |s, _| s.is_expanded("work")));
    assert!(!failed.get(), "a refusal is said to nobody");

    // Opened on the way to a chat, it is this window's alone.
    store.update(cx, |s, cx| s.reveal_folders(&["work".into()], cx));
    cx.run_until_parked();
    assert_eq!(kept().len(), 4);
}

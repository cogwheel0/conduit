//! What a chat's box holds waits with its chat while another is shown.

use super::*;

fn chat(id: &str) -> Option<DraftKey> {
    Some(DraftKey {
        chat_id: Some(id.into()),
        folder_id: None,
    })
}

fn new_chat(folder: Option<&str>) -> Option<DraftKey> {
    Some(DraftKey {
        chat_id: None,
        folder_id: folder.map(Into::into),
    })
}

/// A composer on chat `a`. A file whose name starts with "Slow" is uploaded
/// once the sender answers.
fn on_chat_a(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Entity<ComposerStore>,
    futures::channel::oneshot::Sender<Result<UploadedFile, UploadError>>,
) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
    let (tx, rx) = futures::channel::oneshot::channel();
    let slow = std::sync::Mutex::new(Some(rx));
    let upload: Uploader = Arc::new(move |req: UploadRequest| {
        if req.name.starts_with("Slow") {
            let rx = slow.lock().unwrap().take().unwrap();
            return Box::pin(async move { rx.await.unwrap() });
        }
        let id = format!("id of {}", req.name);
        Box::pin(async move { uploaded(&id) })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
    models_by_chat(
        &daemon,
        &[
            ("", &["kestrel"]),
            ("a", &["kestrel"]),
            ("a-on-the-server", &["kestrel"]),
            ("b", &["kestrel"]),
            ("c", &["kestrel"]),
        ],
    );
    show(&store, chat("a"), cx);
    (daemon, store, tx)
}

fn show(store: &Entity<ComposerStore>, key: Option<DraftKey>, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.switch_draft(key, "", cx));
    cx.run_until_parked();
}

fn add(store: &Entity<ComposerStore>, name: &str, cx: &mut TestAppContext) {
    let path = a_file(name);
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&path), cx));
    cx.run_until_parked();
}

fn names(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Vec<String> {
    store.read_with(cx, |s, _| {
        s.attachments.iter().map(|a| a.name.clone()).collect()
    })
}

/// The files of the last chat stayed in the box of the next one.
#[gpui_kit::test]
fn each_chat_keeps_its_files_and_a_new_chat_its_own(cx: &mut TestAppContext) {
    let (_daemon, store, _slow) = on_chat_a(cx);
    add(&store, "a.txt", cx);
    show(&store, chat("b"), cx);
    assert!(names(&store, cx).is_empty());
    add(&store, "b.txt", cx);
    show(&store, new_chat(None), cx);
    assert!(names(&store, cx).is_empty());
    add(&store, "new.txt", cx);
    show(&store, new_chat(Some("garden")), cx);
    assert!(names(&store, cx).is_empty());

    for (key, name) in [
        (chat("a"), "a.txt"),
        (chat("b"), "b.txt"),
        (new_chat(None), "new.txt"),
    ] {
        show(&store, key, cx);
        assert_eq!(names(&store, cx), [name]);
        store.read_with(cx, |s, _| assert!(!s.send_blocked()));
    }
}

#[gpui_kit::test]
fn what_was_chosen_beside_the_words_stays_too(cx: &mut TestAppContext) {
    let (_daemon, store, _slow) = on_chat_a(cx);
    let page = serde_json::json!({"id": "page", "kind": "web", "name": "Tides"});
    let page: ContextAttachmentDto = serde_json::from_value(page).unwrap();
    store.update(cx, |s, cx| s.add_context(page, cx));
    show(&store, chat("b"), cx);
    store.read_with(cx, |s, _| assert!(s.context.is_empty()));
    show(&store, chat("a"), cx);
    store.read_with(cx, |s, _| assert_eq!(s.context[0].id, "page"));
}

/// An upload that ends while its chat is not shown is that chat's.
#[gpui_kit::test]
fn an_upload_goes_on_for_a_chat_that_was_left(cx: &mut TestAppContext) {
    let (_daemon, store, slow) = on_chat_a(cx);
    add(&store, "Slow.txt", cx);
    show(&store, chat("b"), cx);
    slow.send(uploaded("done")).unwrap();
    cx.run_until_parked();
    assert!(names(&store, cx).is_empty());
    show(&store, chat("a"), cx);
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.attachments[0].state,
            UploadState::Done {
                file_id: "done".into()
            }
        )
    });
}

#[gpui_kit::test]
fn files_follow_their_chat_to_its_new_id(cx: &mut TestAppContext) {
    let (_daemon, store, _slow) = on_chat_a(cx);
    add(&store, "a.txt", cx);
    show(&store, chat("b"), cx);
    store.update(cx, |s, cx| s.rekey_chat("a", "a-on-the-server", cx));
    show(&store, chat("a-on-the-server"), cx);
    assert_eq!(names(&store, cx), ["a.txt"]);
}

/// A deleted chat's files go, an upload still on its way too; so do the
/// last account's.
#[gpui_kit::test]
fn files_go_with_their_chat_and_their_account(cx: &mut TestAppContext) {
    let (_daemon, store, slow) = on_chat_a(cx);
    add(&store, "Slow.txt", cx);
    show(&store, chat("b"), cx);
    add(&store, "b.txt", cx);
    show(&store, chat("c"), cx);
    store.update(cx, |s, cx| s.chat_deleted("a", cx));
    slow.send(uploaded("done")).unwrap();
    cx.run_until_parked();
    show(&store, chat("a"), cx);
    assert!(names(&store, cx).is_empty());

    // Deleted while it is shown: once it is left.
    add(&store, "a.txt", cx);
    store.update(cx, |s, cx| s.chat_deleted("a", cx));
    show(&store, chat("c"), cx);
    show(&store, chat("a"), cx);
    assert!(names(&store, cx).is_empty());

    store.update(cx, |s, cx| s.reset(cx));
    cx.run_until_parked();
    show(&store, chat("b"), cx);
    assert!(names(&store, cx).is_empty());
}

/// A chat opened as temporary keeps nothing once it is left, unless it is being
/// saved: its files wait for the saved chat then, or go if it isn't saved.
#[gpui_kit::test]
fn files_of_a_temporary_chat_go_to_the_saved_one(cx: &mut TestAppContext) {
    let (_daemon, store, _slow) = on_chat_a(cx);
    let open = |cx: &mut TestAppContext| {
        show(&store, None, cx);
        store.update(cx, |s, cx| s.follow_chat(Some("local:t".into()), cx));
        cx.run_until_parked();
    };
    open(cx);
    add(&store, "lost.txt", cx);
    show(&store, chat("b"), cx);
    open(cx);
    assert!(names(&store, cx).is_empty());

    for saved in [false, true] {
        add(&store, "t.txt", cx);
        store.update(cx, |s, _| s.saving("local:t", ""));
        show(&store, chat("b"), cx);
        assert!(names(&store, cx).is_empty());
        if saved {
            store.update(cx, |s, cx| s.rekey_chat("local:t", "c", cx));
            show(&store, chat("c"), cx);
            assert_eq!(names(&store, cx), ["t.txt"]);
        } else {
            store.update(cx, |s, cx| s.not_saved("local:t", cx));
            open(cx);
            assert!(names(&store, cx).is_empty());
        }
    }

    // Left and opened again before it is saved.
    open(cx);
    add(&store, "u.txt", cx);
    store.update(cx, |s, _| s.saving("local:t", ""));
    show(&store, chat("b"), cx);
    open(cx);
    store.update(cx, |s, cx| s.saved_as("local:t", "a", "", cx));
    cx.run_until_parked();
    assert_eq!(names(&store, cx), ["u.txt"]);
}

/// A message that was not sent after its chat was left joins what waits there.
#[gpui_kit::test]
fn an_unsent_message_joins_what_was_left(cx: &mut TestAppContext) {
    let (_daemon, store, _slow) = on_chat_a(cx);
    add(&store, "a.txt", cx);
    show(&store, chat("b"), cx);
    store.update(cx, |s, cx| {
        let used = OneShot {
            scope: s.scope,
            attachments: vec![Attachment::uploaded_for_test(99, "sent.txt", "f99")],
            ..OneShot::default()
        };
        s.keep_unsent(chat("a").unwrap(), "Low tide?", used, cx);
    });
    assert!(names(&store, cx).is_empty());
    show(&store, chat("a"), cx);
    assert_eq!(names(&store, cx), ["a.txt", "sent.txt"]);
}

/// A new chat is of any model: after a sign-out of Hermes its words stay, and a file
/// that was held for an agent there is held again for the next connection. In the main
/// window, and in Quick Ask, which keeps no draft.
#[gpui_kit::test]
fn a_new_chats_file_is_held_again_after_a_hermes_sign_out(cx: &mut TestAppContext) {
    for key in [new_chat(None), None] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
        models_by_chat(&daemon, &[("", &["hermes:agent:default"])]);
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let (rpc, upload) = (daemon.rpc(), routed_uploader(asked.clone()));
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        if key.is_some() {
            show(&store, key.clone(), cx);
        }
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        add(&store, "Tide table.txt", cx);
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 1, "{key:?}");
        let seen = events(&store, cx);

        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        assert_eq!(names(&store, cx), ["Tide table.txt"], "{key:?}");
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 2, "{key:?}");
        store.read_with(cx, |s, _| {
            assert_eq!(s.file_ids(), ["hermes-local:held-Tide table.txt"]);
        });
        let emptied = (seen.lock().unwrap()).contains(&ComposerEvent::DraftSwitched);
        assert!(!emptied, "{key:?}");
    }
}

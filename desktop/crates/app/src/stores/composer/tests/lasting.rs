//! What an unsent message holds is there again after a restart.

use std::collections::HashMap;

use conduit_protocol::{DraftItemDto, KnowledgeSummary};

use super::super::lasting::{Copies, NoCopy};
use super::*;

mod typed_on;

type Reply = futures::channel::oneshot::Receiver<Result<UploadedFile, UploadError>>;

/// What the daemon has on the disk: the items of each chat's draft (`new` for
/// New Chat's), and the copies.
#[derive(Clone, Default)]
pub(super) struct Disk {
    drafts: Arc<Mutex<HashMap<String, serde_json::Value>>>,
    pub(super) kept: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    /// Takes no copy, as a full disk.
    full: Arc<std::sync::atomic::AtomicBool>,
    /// The daemon doesn't answer who asks for a copy.
    silent: Arc<std::sync::atomic::AtomicBool>,
    uploads: Arc<Mutex<Vec<String>>>,
}

fn at(p: &serde_json::Value) -> String {
    p["chatId"].as_str().unwrap_or("new").to_string()
}

impl Disk {
    pub(super) fn items(&self, chat: &str) -> Vec<DraftItemDto> {
        let drafts = self.drafts.lock().unwrap();
        let items = drafts.get(chat).cloned().unwrap_or_default();
        serde_json::from_value(items).unwrap_or_default()
    }

    /// The files of `chat`'s draft: each one's name, whether a copy is kept, the
    /// server's id, and whether it failed.
    fn files(&self, chat: &str) -> Vec<(String, bool, Option<String>, bool)> {
        let files = self.items(chat).into_iter().filter_map(|item| item.file);
        files
            .map(|f| (f.name, f.kept.is_some(), f.file_id, f.failed))
            .collect()
    }

    pub(super) fn answer_drafts(&self, daemon: &FakeDaemon) {
        daemon.on::<methods::DraftsGet>({
            let drafts = self.drafts.clone();
            move |p| {
                let items = drafts.lock().unwrap().get(&at(p)).cloned();
                Ok(serde_json::json!({"text": "", "items": items.unwrap_or(serde_json::json!([]))}))
            }
        });
        daemon.on::<methods::DraftsSave>({
            let drafts = self.drafts.clone();
            move |p| {
                if !p["items"].is_null() {
                    drafts.lock().unwrap().insert(at(p), p["items"].clone());
                }
                Ok(serde_json::json!({"text": ""}))
            }
        });
    }

    pub(super) fn copies(&self) -> Copies {
        let (copies, full, read) = (self.kept.clone(), self.full.clone(), self.kept.clone());
        let silent = self.silent.clone();
        Copies {
            keep: Box::new(move |_, name, bytes| {
                let mut copies = copies.lock().unwrap();
                let kept = format!("{}-{name}", copies.len());
                let full = full.load(std::sync::atomic::Ordering::SeqCst);
                if !full {
                    copies.insert(kept.clone(), bytes.to_vec());
                }
                Box::pin(async move { (!full).then_some(kept) })
            }),
            read: Box::new(move |_, name| {
                let bytes = read.lock().unwrap().get(&name).cloned();
                let silent = silent.load(std::sync::atomic::Ordering::SeqCst);
                let read = match bytes {
                    _ if silent => Err(NoCopy::NotNow),
                    Some(bytes) => Ok(bytes),
                    None => Err(NoCopy::Gone),
                };
                Box::pin(async move { read })
            }),
        }
    }

    /// A run of the app over it, on `chat`. A file whose name starts with "Slow"
    /// is uploaded once the sender answers.
    fn run(
        &self,
        key: Option<DraftKey>,
        cx: &mut TestAppContext,
    ) -> (
        FakeDaemon,
        Entity<ComposerStore>,
        futures::channel::oneshot::Sender<Result<UploadedFile, UploadError>>,
    ) {
        let daemon = FakeDaemon::new();
        self.answer_drafts(&daemon);
        let (tx, rx) = futures::channel::oneshot::channel();
        let slow: Mutex<Option<Reply>> = Mutex::new(Some(rx));
        let asked = self.uploads.clone();
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            asked.lock().unwrap().push(req.name.clone());
            if req.name.starts_with("Slow") {
                let rx = slow.lock().unwrap().take().unwrap();
                return Box::pin(async move {
                    let ended = |_| Err(UploadError::manual("the run ended"));
                    rx.await.unwrap_or_else(ended)
                });
            }
            let id = format!("id of {}", req.name);
            Box::pin(async move { uploaded(&id) })
        });
        let copies = self.copies();
        let rpc = daemon.rpc();
        let store = cx.new(|cx| {
            let mut s = ComposerStore::new(rpc, Some(upload)).with_converter(None);
            s.keep_items(copies, cx);
            s
        });
        models_by_chat(
            &daemon,
            &[("", &["kestrel"]), ("a", &["kestrel"]), ("b", &["kestrel"])],
        );
        show(&store, key, cx);
        (daemon, store, tx)
    }
}

/// A file added as the account's session is gone, which is not known yet: neither its
/// copy nor its name is taken. Both are, once the same drafts are there again.
#[gpui_kit::test]
fn a_file_refused_without_a_session_is_stored_once_there_is_one(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let new_chat = Some(DraftKey {
        chat_id: None,
        folder_id: None,
    });
    let (daemon, store, _tx) = disk.run(None, cx);
    let there = |daemon: &FakeDaemon| {
        disk.answer_drafts(daemon);
        let drafts = disk.drafts.clone();
        daemon.on::<methods::DraftsGet>(move |p| {
            let items = drafts.lock().unwrap().get(&at(p)).cloned();
            let items = items.unwrap_or(serde_json::json!([]));
            Ok(serde_json::json!({"text": "", "items": items, "keptIn": "1"}))
        });
    };
    there(&daemon);
    store.update(cx, |s, _| s.accounts.in_charge = Some("a".into()));
    show(&store, new_chat, cx);

    disk.full.store(true, std::sync::atomic::Ordering::SeqCst);
    let refused = || Err(RpcError::new(conduit_protocol::ErrorCode::SessionExpired));
    daemon.on::<methods::DraftsSave>(move |_| refused());
    daemon.on::<methods::DraftsGet>(move |_| refused());
    add(&store, "Slow.md", cx);
    store.update(cx, |s, cx| s.session_ended("a", cx));
    cx.run_until_parked();
    assert_eq!(disk.files("new"), []);

    disk.full.store(false, std::sync::atomic::Ordering::SeqCst);
    there(&daemon);
    store.update(cx, |s, cx| s.sessions_are(&[], cx));
    cx.run_until_parked();
    // With its copy; it was still on its way to the server.
    assert_eq!(disk.files("new"), [("Slow.md".into(), true, None, true)]);
}

fn chat(id: &str) -> Option<DraftKey> {
    Some(DraftKey {
        chat_id: Some(id.into()),
        folder_id: None,
    })
}

fn new_chat() -> Option<DraftKey> {
    Some(DraftKey {
        chat_id: None,
        folder_id: None,
    })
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

/// Each file's name, and its state: its id, or whether it can be tried again.
fn files(
    store: &Entity<ComposerStore>,
    cx: &mut TestAppContext,
) -> Vec<(String, Result<String, bool>)> {
    let state = |a: &Attachment| match &a.state {
        UploadState::Done { file_id } => Ok(file_id.clone()),
        UploadState::Failed { retry, .. } => Err(*retry),
        other => panic!("{other:?}"),
    };
    store.read_with(cx, |s, _| {
        s.attachments
            .iter()
            .map(|a| (a.name.clone(), state(a)))
            .collect()
    })
}

fn done(name: &str) -> (String, Result<String, bool>) {
    (name.into(), Ok(format!("id of {name}")))
}

/// What went with a message from New Chat that its own chat, not opened yet, did not
/// take is stored with that chat, and no longer with New Chat.
#[gpui_kit::test]
fn what_a_refused_message_held_is_stored_with_its_chat(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(new_chat(), cx);
    add(&store, "tides.txt", cx);
    let stored = |chat: &str| -> Vec<String> {
        let files = disk.files(chat).into_iter();
        files.map(|(name, ..)| name).collect()
    };
    assert_eq!(stored("new"), ["tides.txt"]);
    let mut used = store.update(cx, |s, cx| {
        let used = s.one_shot();
        assert!(s.take_turn(vec![], cx).is_some(), "not sent");
        used.with_along(s.clear_draft(cx))
    });
    show(&store, chat("b"), cx);
    let home = chat("a").unwrap();
    store.update(cx, |s, cx| {
        let way = s.way_home(&home, "Look", &mut used.along);
        s.let_go_once_stored(way, cx);
        s.keep_unsent(home, "Look", used, cx);
    });
    // Its chat's draft is read first.
    for _ in 0..5 {
        cx.executor()
            .advance_clock(std::time::Duration::from_secs(1));
        cx.run_until_parked();
    }
    assert_eq!(stored("a"), ["tides.txt"]);
    assert!(stored("new").is_empty());
}

/// A message on its way to a chat ends there with one that is sent from that chat after
/// it, which has it; not with one that was sent before.
#[gpui_kit::test]
fn only_a_later_message_takes_refused_words_along(cx: &mut TestAppContext) {
    for later in [false, true] {
        let disk = Disk::default();
        let (_daemon, store, _slow) = disk.run(new_chat(), cx);
        let mut refused = store.update(cx, |s, cx| s.clear_draft(cx));
        show(&store, chat("a"), cx);
        let home = chat("a").unwrap();
        store.update(cx, |s, cx| {
            let before = s.clear_draft(cx);
            let way = s.way_home(&home, "Look", &mut refused);
            s.let_go_once_stored(way, cx);
            let taken = if later { s.clear_draft(cx) } else { before };
            s.draft_settled(&taken, true, cx);
            let stands = s.owed.sending.contains_key(&new_chat().unwrap());
            assert_eq!(stands, !later);
        });
        cx.run_until_parked();
    }
}

#[gpui_kit::test]
fn what_each_draft_holds_is_back(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    let page =
        serde_json::json!({"id": "page", "kind": "web", "name": "Tides", "content": "High."});
    let page: ContextAttachmentDto = serde_json::from_value(page).unwrap();
    let base = KnowledgeSummary {
        id: "base".into(),
        name: "Harbour".into(),
        description: None,
    };
    add(&store, "a.txt", cx);
    store.update(cx, |s, cx| {
        s.add_context(page.clone(), cx);
        s.add_knowledge(base.clone(), cx);
    });
    show(&store, chat("b"), cx);
    add(&store, "b.txt", cx);

    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    assert_eq!(files(&store, cx), [done("a.txt")]);
    store.read_with(cx, |s, _| {
        assert_eq!(s.context, [page]);
        assert_eq!(s.knowledge, [base]);
    });
    show(&store, chat("b"), cx);
    assert_eq!(files(&store, cx), [done("b.txt")]);
    // Shown again in the same run, it is there once.
    show(&store, chat("a"), cx);
    assert_eq!(files(&store, cx), [done("a.txt")]);
    assert_eq!(
        *disk.uploads.lock().unwrap(),
        ["a.txt", "b.txt"],
        "sent once each"
    );
}

/// A file whose upload the app's end cut short may be on the server: only Try
/// Again sends it. One that had not started goes up by itself.
#[gpui_kit::test]
fn a_file_goes_on_from_where_it_was(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "Slow.txt", cx);
    assert_eq!(disk.files("a"), [("Slow.txt".into(), true, None, true)]);

    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    assert_eq!(files(&store, cx), [("Slow.txt".into(), Err(true))]);
    let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
    assert_eq!(disk.uploads.lock().unwrap().len(), 1);
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    assert_eq!(disk.uploads.lock().unwrap().len(), 2);

    let mut waiting = disk.items("a");
    let file = waiting[0].file.as_mut().unwrap();
    (file.name, file.failed) = ("Waiting.txt".into(), false);
    let waiting = serde_json::to_value(waiting).unwrap();
    disk.drafts.lock().unwrap().insert("b".into(), waiting);
    show(&store, chat("b"), cx);
    assert_eq!(files(&store, cx), [done("Waiting.txt")]);
}

#[gpui_kit::test]
fn what_is_sent_or_taken_out_is_not_back(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "a.txt", cx);
    add(&store, "b.txt", cx);
    store.update(cx, |s, cx| {
        s.remove_attachment(s.attachments[0].local_id, cx)
    });
    cx.run_until_parked();
    let b = ("b.txt".into(), true, Some("id of b.txt".into()), false);
    assert_eq!(disk.files("a"), std::slice::from_ref(&b));

    let used = store.update(cx, |s, cx| {
        let used = s.one_shot();
        s.take_turn(vec![], cx).unwrap();
        used
    });
    cx.run_until_parked();
    assert!(disk.items("a").is_empty());
    // It was not sent after all.
    store.update(cx, |s, cx| s.give_back(used, cx));
    cx.run_until_parked();
    let (name, _, id, failed) = b;
    assert_eq!(disk.files("a"), [(name, false, id, failed)]);
}

#[gpui_kit::test]
fn nothing_of_a_temporary_chat_is_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(new_chat(), cx);
    add(&store, "before.txt", cx);
    assert_eq!(disk.files("new").len(), 1);
    store.update(cx, |s, _| s.temporary = true);
    add(&store, "secret.txt", cx);
    assert_eq!(disk.files("new").len(), 1);
    assert_eq!(disk.kept.lock().unwrap().len(), 1);
    store.update(cx, |s, cx| s.clear_message(cx));
    cx.run_until_parked();
    assert!(disk.items("new").is_empty(), "sent with the temporary chat");
}

/// The user turns Temporary Chat on: what the box holds stays there, and goes
/// from the disk. Off again, it is stored again.
#[gpui_kit::test]
fn what_goes_to_a_temporary_chat_is_stored_no_more(cx: &mut TestAppContext) {
    // One is on the server; the other still goes there, so that only the copy
    // can bring it back.
    for (name, uploaded) in [("map.txt", true), ("Slow.txt", false)] {
        let disk = Disk::default();
        let (_daemon, store, _slow) = disk.run(new_chat(), cx);
        add(&store, name, cx);
        let turn = |on: bool, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.ask_temporary(on);
                s.set_temporary(on, cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(s.attachments.len(), 1));
            disk.files("new")
        };
        assert_eq!(disk.files("new").len(), 1);
        assert_eq!(turn(true, cx), []);
        let back = turn(false, cx);
        assert_eq!(back.len(), 1);
        let (_, copied, on_server, _) = &back[0];
        assert_eq!(on_server.is_some(), uploaded);
        assert!(*copied || uploaded, "nothing brings {name} back");
    }
}

/// Save Chat stores what the box holds with the chat it makes, open or left.
#[gpui_kit::test]
fn what_a_temporary_chat_holds_is_stored_once_it_is_saved(cx: &mut TestAppContext) {
    for left in [false, true] {
        let disk = Disk::default();
        let (_daemon, store, _slow) = disk.run(None, cx);
        store.update(cx, |s, cx| {
            s.temporary = true;
            s.follow_chat(Some("local:t".into()), cx);
        });
        add(&store, "t.txt", cx);
        assert!(disk.kept.lock().unwrap().is_empty());
        store.update(cx, |s, _| s.saving("local:t", ""));
        if left {
            show(&store, chat("b"), cx);
            store.update(cx, |s, cx| s.rekey_chat("local:t", "a", cx));
        } else {
            store.update(cx, |s, cx| s.saved_as("local:t", "a", "", cx));
        }
        cx.run_until_parked();
        assert!(disk.items("local:t").is_empty());
        // It waited for its chat's model: left, it goes up once that is shown.
        let id = (!left).then(|| "id of t.txt".into());
        let file = ("t.txt".into(), true, id, false);
        assert_eq!(disk.files("a"), [file], "left: {left}");
    }
}

/// Without a copy a file is used as ever, and the next start says that it is
/// gone, unless the server has it by then.
#[gpui_kit::test]
fn a_full_disk_takes_no_file_away(cx: &mut TestAppContext) {
    let disk = Disk::default();
    disk.full.store(true, std::sync::atomic::Ordering::SeqCst);
    let (_daemon, store, slow) = disk.run(chat("a"), cx);
    add(&store, "Slow.txt", cx);
    assert_eq!(disk.files("a"), [("Slow.txt".into(), false, None, true)]);
    slow.send(uploaded("f1")).unwrap();
    cx.run_until_parked();
    assert_eq!(files(&store, cx), [("Slow.txt".into(), Ok("f1".into()))]);
    assert_eq!(
        disk.files("a"),
        [("Slow.txt".into(), false, Some("f1".into()), false)]
    );
}

#[gpui_kit::test]
fn a_file_whose_copy_is_gone_says_so(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "Slow.txt", cx);
    disk.kept.lock().unwrap().clear();
    // For every start, until it is taken out.
    for _ in 0..3 {
        let (_daemon, store, _slow) = disk.run(chat("a"), cx);
        assert_eq!(files(&store, cx), [("Slow.txt".into(), Err(false))]);
    }
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    store.update(cx, |s, cx| {
        s.remove_attachment(s.attachments[0].local_id, cx)
    });
    cx.run_until_parked();
    assert!(disk.items("a").is_empty());
}

/// A finished file comes back so that its message can be sent, wherever the
/// model takes its files. LibreChat's server deletes it within the hour: it is
/// sent there again, from the copy.
#[gpui_kit::test]
fn a_finished_file_can_be_sent_after_a_restart(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[
        ("c-owui", &["kestrel"]),
        ("c-direct", &[DIRECT]),
        ("c-apple", &[APPLE]),
        ("c-librechat", &[LIBRECHAT]),
        ("local:hermes_tides", &["hermes:agent:default"]),
    ];
    for (id, _) in LISTS {
        let disk = Disk::default();
        let run = |cx: &mut TestAppContext| {
            let (daemon, store, asked) = routed_store(LISTS, true, cx);
            disk.answer_drafts(&daemon);
            store.update(cx, |s, cx| s.keep_items(disk.copies(), cx));
            show(&store, chat(id), cx);
            (daemon, store, asked)
        };
        let (_daemon, store, asked) = run(cx);
        add(&store, "tides.txt", cx);
        assert_eq!(asked.lock().unwrap().len(), 1, "{id}");
        assert!(files(&store, cx)[0].1.is_ok(), "{id}");

        for restart in 1..=2 {
            let (_daemon, store, asked) = run(cx);
            let state = files(&store, cx)[0].1.clone();
            let sent = asked.lock().unwrap().len();
            match *id {
                "c-owui" => assert_eq!((state, sent), (Ok("owui-tides.txt".into()), 0)),
                // There again, or held on this computer again.
                _ => assert!(state.is_ok() && sent == 1, "{id} {restart}: {state:?}"),
            }
            store.update(cx, |s, cx| {
                assert!(!s.send_blocked() && !s.uploading(), "{id} {restart}");
                if restart == 2 {
                    assert!(s.take_turn(vec![], cx).is_some(), "{id}");
                }
            });
        }
    }
}

/// A file for LibreChat goes up again once after a restart, also one that an
/// earlier version stored as cut short. What the server says of it stays.
#[gpui_kit::test]
fn a_librechat_file_goes_up_again_until_a_try_fails(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let run = |outcome: Result<UploadedFile, UploadError>, cx: &mut TestAppContext| {
        let (daemon, store, _) = routed_store(&[("a", &[LIBRECHAT])], true, cx);
        disk.answer_drafts(&daemon);
        let asked = disk.uploads.clone();
        let outcome = Mutex::new(Some(outcome));
        store.update(cx, |s, cx| {
            s.upload_with_for_test(Arc::new(move |req: UploadRequest| {
                asked.lock().unwrap().push(req.name.clone());
                let outcome = outcome.lock().unwrap().take().expect("asked once");
                Box::pin(async move { outcome })
            }));
            s.keep_items(disk.copies(), cx);
        });
        show(&store, chat("a"), cx);
        (daemon, store, disk.uploads.lock().unwrap().len())
    };
    let (_daemon, store, _) = run(uploaded("first"), cx);
    add(&store, "tides.txt", cx);
    assert_eq!(
        files(&store, cx),
        [("tides.txt".into(), Ok("first".into()))]
    );
    let mut earlier = disk.items("a");
    let file = earlier[0].file.as_mut().unwrap();
    assert_eq!((file.failed, &file.file_id), (false, &None));
    (file.failed, file.error) = (true, Some("the app ended while it was sent".into()));
    let earlier = serde_json::to_value(earlier).unwrap();
    disk.drafts.lock().unwrap().insert("a".into(), earlier);

    let refused = || Err(UploadError::manual("the server said no"));
    let (_daemon, store, sent) = run(refused(), cx);
    assert_eq!(files(&store, cx), [("tides.txt".into(), Err(true))]);
    assert_eq!(sent, 2, "once by itself");
    let (_daemon, store, sent) = run(refused(), cx);
    assert_eq!(files(&store, cx), [("tides.txt".into(), Err(true))]);
    assert_eq!(sent, 2, "a try that failed waits for Try Again");
}

/// A restart can bring a chat back on another model than its files are for: they
/// are left out as that, however often the app starts, and go along again once
/// such a model is picked. No server gets them.
#[gpui_kit::test]
fn a_file_for_a_direct_model_waits_for_one_after_a_restart(cx: &mut TestAppContext) {
    const HERMES: &str = "hermes:agent:default";
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT, HERMES])];
    let disk = Disk::default();
    let run = |cx: &mut TestAppContext| {
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        disk.answer_drafts(&daemon);
        daemon.on::<methods::ModelsSelect>(|p| {
            let models = LISTS[0].1.iter().map(|id| json!({"id": id, "name": id}));
            Ok(json!({"models": models.collect::<Vec<_>>(), "selectedId": p["id"]}))
        });
        store.update(cx, |s, cx| s.keep_items(disk.copies(), cx));
        show(&store, chat("c-owui"), cx);
        (daemon, store, asked)
    };
    let pick = |store: &Entity<ComposerStore>, id: &str, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| s.select_model(id, cx));
        cx.run_until_parked();
    };
    let on_device = |store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| s.attachments[0].on_device())
    };
    let left_out = |store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let file = &s.attachments[0];
            file.can_retry() && file.refusal() == Some(Refusal::NotYetForModel)
        })
    };
    let (_daemon, store, _) = run(cx);
    pick(&store, DIRECT, cx);
    add(&store, "tides.txt", cx);
    assert!(on_device(&store, cx));

    let (_daemon, store, _) = run(cx);
    assert!(left_out(&store, cx), "said to be a failure");
    let (_daemon, store, asked) = run(cx);
    assert!(left_out(&store, cx), "a failure at the second start");
    for _ in 0..2 {
        pick(&store, DIRECT, cx);
        assert!(on_device(&store, cx), "not held again");
        pick(&store, "kestrel", cx);
        assert!(left_out(&store, cx));
    }
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());

    // Tried again for an agent that takes none here: it no longer comes along by
    // itself, wherever the message goes at the next start.
    pick(&store, HERMES, cx);
    let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    let failed = disk.items("c-owui").remove(0).file.unwrap().failed;
    assert!(failed, "sent by itself at the next start");
}

/// So it is whoever the chat is back on: a Hermes agent that takes no files
/// there, LibreChat, or a model the core refuses files for.
#[gpui_kit::test]
fn a_file_for_a_direct_model_waits_whoever_the_chat_is_back_on(cx: &mut TestAppContext) {
    const REFUSING: &str = "no-files";
    const LISTS: &[(&str, &[&str])] = &[
        ("c-owui", &["kestrel", DIRECT]),
        ("c-hermes", &["hermes:agent:default", DIRECT]),
        ("c-librechat", &[LIBRECHAT, DIRECT]),
        ("c-refused", &[REFUSING, DIRECT]),
    ];
    for (id, models) in LISTS {
        let disk = Disk::default();
        let run = |cx: &mut TestAppContext| {
            let (daemon, store, asked) = routed_store(LISTS, true, cx);
            disk.answer_drafts(&daemon);
            let known = verdicts_with(ComposerOptions::default());
            daemon.on::<methods::ComposerOptions>(move |p| {
                if p["modelId"] == REFUSING {
                    return Ok(json!({"attachmentRoute": {"destination": "refused"}}));
                }
                known(p)
            });
            daemon.on::<methods::ModelsSelect>(move |p| {
                let models = models.iter().map(|id| json!({"id": id, "name": id}));
                Ok(json!({"models": models.collect::<Vec<_>>(), "selectedId": p["id"]}))
            });
            store.update(cx, |s, cx| s.keep_items(disk.copies(), cx));
            show(&store, chat(id), cx);
            (daemon, store, asked)
        };
        let direct = |store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.select_model(DIRECT, cx));
            cx.run_until_parked();
        };
        let (_daemon, store, _) = run(cx);
        direct(&store, cx);
        add(&store, "tides.txt", cx);
        for start in 1..=2 {
            let (_daemon, store, asked) = run(cx);
            store.read_with(cx, |s, _| {
                let refusal = s.attachments[0].refusal();
                assert_eq!(refusal, Some(Refusal::NotYetForModel), "{id} {start}");
            });
            assert!(!disk.items(id)[0].file.as_ref().unwrap().failed, "{id}");
            assert_eq!(asked.lock().unwrap().len(), 0, "{id} {start}: sent");
            direct(&store, cx);
            let ready = store.read_with(cx, |s, _| s.attachments[0].on_device());
            assert!(ready, "{id} {start}: not held again");
        }
    }
}

/// Taken out before its copy was made: the copy is let go of.
#[gpui_kit::test]
fn a_copy_that_comes_too_late_goes(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    let path = a_file("a.txt");
    let (tx, rx) = futures::channel::oneshot::channel::<Option<String>>();
    let copy = Mutex::new(Some(rx));
    store.update(cx, |s, cx| {
        s.keep_items(
            Copies {
                keep: Box::new(move |_, _, _| {
                    let rx = copy.lock().unwrap().take().unwrap();
                    Box::pin(async move { rx.await.unwrap() })
                }),
                read: Box::new(|_, _| Box::pin(async { Err(NoCopy::Gone) })),
            },
            cx,
        );
        s.add_paths(std::slice::from_ref(&path), cx);
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.remove_attachment(s.attachments[0].local_id, cx)
    });
    cx.run_until_parked();
    tx.send(Some("late-a.txt".into())).unwrap();
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::FilesReleaseHeld>(),
        [serde_json::json!({"ids": ["late-a.txt"]})]
    );
    assert!(disk.items("a").is_empty());
}

/// The chat that New Chat becomes names what was added meanwhile before New
/// Chat's draft lets go of it: a copy that no draft names is deleted.
#[gpui_kit::test]
fn a_file_moves_with_new_chat_to_its_chat(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(new_chat(), cx);
    add(&store, "a.txt", cx);
    let before = daemon.calls::<methods::DraftsSave>().len();
    store.update(cx, |s, cx| s.adopt_draft(chat("a").unwrap(), "", cx));
    cx.run_until_parked();
    let saves = daemon.calls::<methods::DraftsSave>();
    let saved: Vec<_> = saves[before..].iter().map(at).collect();
    assert_eq!(saved, ["a", "new"]);
    assert_eq!(disk.files("a").len(), 1);
    assert!(disk.items("new").is_empty());
}

#[gpui_kit::test]
fn nothing_is_stored_for_another_account(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "a.txt", cx);
    let saves = daemon.calls::<methods::DraftsSave>().len();
    store.update(cx, |s, cx| s.reset(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::DraftsSave>().len(), saves);
    assert_eq!(disk.files("a").len(), 1, "it waits for its account");
}

/// The kept copies' names, without their numbers.
fn kept(disk: &Disk) -> Vec<String> {
    let mut names: Vec<String> = (disk.kept.lock().unwrap().keys())
        .map(|name| name.split_once('-').unwrap().1.to_string())
        .collect();
    names.sort();
    names
}

fn names(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Vec<String> {
    let names = |s: &ComposerStore, _: &gpui_kit::App| {
        s.attachments.iter().map(|a| a.name.clone()).collect()
    };
    store.read_with(cx, names)
}

fn show_new_chat(
    store: &Entity<ComposerStore>,
    (asked, temporary): (bool, bool),
    text: &str,
    cx: &mut TestAppContext,
) {
    store.update(cx, |s, cx| {
        s.switch_new_chat(None, asked, temporary, text, cx)
    });
    cx.run_until_parked();
}

/// A new chat that the account's rule makes temporary keeps, once left, what was
/// stored before, as its words are; nothing put into it since.
#[gpui_kit::test]
fn a_new_chat_temporary_by_rule_keeps_only_what_was_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    show_new_chat(&store, (false, false), "", cx);
    add(&store, "before.txt", cx);
    store.update(cx, |s, cx| s.set_temporary(true, cx));
    add(&store, "secret.txt", cx);
    assert_eq!(names(&store, cx), ["before.txt", "secret.txt"]);

    show(&store, chat("b"), cx);
    show_new_chat(&store, (false, true), "", cx);
    assert_eq!(names(&store, cx), ["before.txt"]);
    show(&store, chat("b"), cx);
    show_new_chat(&store, (false, false), "", cx);
    assert_eq!(names(&store, cx), ["before.txt"]);
    assert_eq!(disk.files("new").len(), 1);
    assert_eq!(kept(&disk), ["before.txt"]);
}

/// What came from outside into a new chat opened as temporary waits for New
/// Chat with its words, and is never stored.
#[gpui_kit::test]
fn files_from_outside_wait_unstored_when_a_temporary_chat_is_left(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    show_new_chat(&store, (true, true), "", cx);
    store.update(cx, |s, cx| assert!(s.begin_outside("", vec![], cx)));
    add(&store, "shared.txt", cx);
    store.update(cx, |s, cx| s.switch_draft(chat("b"), "From outside", cx));
    cx.run_until_parked();
    assert!(names(&store, cx).is_empty());
    assert!(disk.items("new").is_empty() && kept(&disk).is_empty());

    show_new_chat(&store, (true, true), "", cx);
    assert_eq!(names(&store, cx), ["shared.txt"]);
    assert!(disk.items("new").is_empty() && kept(&disk).is_empty());
}

/// The draft of such a chat, put aside for what came from outside, isn't stored
/// either: not while that is shown, nor while another chat is.
#[gpui_kit::test]
fn a_temporary_chats_draft_put_aside_is_not_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(new_chat(), cx);
    show(&store, chat("a"), cx);
    show_new_chat(&store, (false, true), "", cx);
    add(&store, "secret.txt", cx);
    store.update(cx, |s, cx| {
        assert!(s.begin_outside("Typed", vec![], cx));
    });
    add(&store, "shared.txt", cx);
    store.update(cx, |s, cx| s.switch_draft(chat("b"), "From outside", cx));
    cx.run_until_parked();
    add(&store, "b.txt", cx);
    assert!(disk.items("new").is_empty());
    assert_eq!(kept(&disk), ["b.txt"]);
}

/// Temporary Chat is turned on for what came from outside: its words and files
/// go from the disk, and the draft put aside stays there.
#[gpui_kit::test]
fn what_came_from_outside_is_stored_no_more_in_a_temporary_chat(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    show_new_chat(&store, (false, false), "", cx);
    add(&store, "mine.txt", cx);
    store.update(cx, |s, cx| assert!(s.begin_outside("Mine", vec![], cx)));
    add(&store, "shared.txt", cx);
    store.update(cx, |s, cx| s.save_typed("Changed", cx));
    cx.run_until_parked();
    let words = |daemon: &FakeDaemon| {
        let saves = daemon.calls::<methods::DraftsSave>();
        let mut words = saves.iter().filter_map(|c| c["text"].as_str());
        words.next_back().map(str::to_string)
    };
    let stored =
        |disk: &Disk| -> Vec<String> { disk.files("new").into_iter().map(|file| file.0).collect() };
    assert_eq!(words(&daemon).as_deref(), Some("Changed\n\nMine"));
    assert_eq!(stored(&disk), ["shared.txt", "mine.txt"]);

    store.update(cx, |s, cx| {
        s.ask_temporary(true);
        s.set_temporary(true, cx);
    });
    cx.run_until_parked();
    assert_eq!(names(&store, cx), ["shared.txt"]);
    assert_eq!(words(&daemon).as_deref(), Some("Mine"));
    assert_eq!(stored(&disk), ["mine.txt"]);
}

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

/// The daemon refuses to store a chat's draft: the one its file comes from goes
/// on naming the copy, which is deleted once no draft does.
#[gpui_kit::test]
fn a_file_stays_where_it_was_until_its_new_place_is_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(new_chat(), cx);
    add(&store, "a.txt", cx);
    let named = disk.files("new");
    assert!(named[0].1);
    let refuses = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let (drafts, refused) = (disk.drafts.clone(), refuses.clone());
    daemon.on::<methods::DraftsSave>(move |p| {
        if p["chatId"] == "a" && refused.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
        }
        if !p["items"].is_null() {
            drafts.lock().unwrap().insert(at(p), p["items"].clone());
        }
        Ok(serde_json::json!({"text": ""}))
    });
    store.update(cx, |s, cx| s.adopt_draft(chat("a").unwrap(), "", cx));
    cx.run_until_parked();
    assert_eq!(disk.files("new"), named, "nothing names the copy now");

    refuses.store(false, std::sync::atomic::Ordering::SeqCst);
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(disk.files("a"), named);
    assert!(disk.items("new").is_empty());
}

/// The app quits while a file's copy is still made: the quit waits for it, and
/// the file is back at the next start. One it could not wait for is told of
/// there.
#[gpui_kit::test]
fn a_quit_stores_a_file_with_the_copy_it_waits_for(cx: &mut TestAppContext) {
    for made in [true, false] {
        let disk = Disk::default();
        let (_daemon, store, _slow) = disk.run(chat("a"), cx);
        let (tx, rx) = futures::channel::oneshot::channel::<Option<String>>();
        let copy = Mutex::new(Some(rx));
        store.update(cx, |s, cx| {
            let read = disk.copies().read;
            let keep = Box::new(
                move |_, _, _| -> std::pin::Pin<Box<dyn Future<Output = _> + Send>> {
                    let rx = copy.lock().unwrap().take().unwrap();
                    Box::pin(async move { rx.await.ok().flatten() })
                },
            );
            s.keep_items(Copies { keep, read }, cx);
        });
        let path = a_file("Slow.txt");
        let quit = store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&path), cx);
            s.save_on_quit("", cx)
        });
        cx.run_until_parked();
        let quit = store.update(cx, |s, cx| {
            drop(quit);
            s.save_on_quit("", cx)
        });
        let ended = cx.background_spawn(futures::future::join_all(quit));
        cx.run_until_parked();
        assert_eq!(disk.files("a"), [("Slow.txt".into(), false, None, true)]);
        if made {
            disk.kept
                .lock()
                .unwrap()
                .insert("0-Slow.txt".into(), b"High".to_vec());
            tx.send(Some("0-Slow.txt".into())).unwrap();
            for saved in cx.foreground_executor().block_test(ended) {
                saved.unwrap();
            }
            assert!(disk.files("a")[0].1, "stored without its copy");
        } else {
            drop(ended);
        }
        let (_daemon, store, _slow) = disk.run(chat("a"), cx);
        assert_eq!(files(&store, cx), [("Slow.txt".into(), Err(made))]);
    }
}

/// A copy the daemon can't give just now is no copy that is gone: it is asked
/// for again by Try Again, and once the daemon is back.
#[gpui_kit::test]
fn a_copy_that_cannot_be_read_now_is_asked_for_again(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "Slow.txt", cx);
    let stored = disk.items("a");
    for by_hand in [true, false] {
        disk.silent.store(true, std::sync::atomic::Ordering::SeqCst);
        let (_daemon, store, _slow) = disk.run(chat("a"), cx);
        assert_eq!(files(&store, cx), [("Slow.txt".into(), Err(true))]);
        assert_eq!(disk.items("a"), stored, "stored as if it were gone");
        disk.silent
            .store(false, std::sync::atomic::Ordering::SeqCst);
        store.update(cx, |s, cx| match by_hand {
            true => s.retry_attachment(s.attachments[0].local_id, cx),
            false => s.reconnected(cx),
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.attachments[0].bytes.is_some()));
        assert_eq!(disk.items("a"), stored);
    }
}

/// What was refused once is stored when it is held again after something else
/// was stored.
#[gpui_kit::test]
fn a_list_refused_once_is_stored_later(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    let page = |id: &str| -> ContextAttachmentDto {
        let page = serde_json::json!({"id": id, "kind": "web", "name": id, "content": "High."});
        serde_json::from_value(page).unwrap()
    };
    daemon.once::<methods::DraftsSave>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
    let set = |pages: &[&str], cx: &mut TestAppContext| {
        store.update(cx, |s, cx| {
            s.context = pages.iter().map(|id| page(id)).collect();
            cx.notify();
        });
        cx.run_until_parked();
        disk.items("a").len()
    };
    assert_eq!(set(&["tides"], cx), 0);
    assert_eq!(set(&["tides", "moon"], cx), 2);
    assert_eq!(set(&["tides"], cx), 1);
}

/// A new chat that was temporary by a rule has a draft of its own. Left while
/// Save Chat is on its way for it, what it holds waits for the saved chat.
#[gpui_kit::test]
fn what_is_being_saved_is_not_let_go(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("local:t"), cx);
    store.update(cx, |s, _| s.temporary = true);
    add(&store, "t.txt", cx);
    store.update(cx, |s, _| s.saving("local:t", ""));
    show(&store, chat("b"), cx);
    store.update(cx, |s, cx| s.rekey_chat("local:t", "a", cx));
    show(&store, chat("a"), cx);
    assert_eq!(names(&store, cx), ["t.txt"]);
    assert_eq!(disk.files("a").len(), 1);
}

/// Words and files alike are saved for the account they were written under.
#[gpui_kit::test]
fn a_draft_says_whose_it_is(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    store.update(cx, |s, _| s.accounts.in_charge = Some("reef".into()));
    add(&store, "a.txt", cx);
    let quit = store.update(cx, |s, cx| {
        s.save_typed("High tide?", cx);
        s.save_on_quit("High tide?", cx)
    });
    cx.run_until_parked();
    drop(quit);
    let saves = daemon.calls::<methods::DraftsSave>();
    assert!(saves.iter().any(|save| save["text"] == "High tide?"));
    for save in &saves {
        assert_eq!(save["account"], "reef", "{save}");
    }
}

/// A picture on its server already, whose copy can't be read just now, is there
/// all the same: it is not sent again as the copy is read later, and what is
/// stored of it stays.
#[gpui_kit::test]
fn an_uploaded_picture_is_not_sent_again_for_its_copy(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("a"), cx);
    add(&store, "kite.png", cx);
    let stored = disk.items("a");
    assert_eq!(disk.uploads.lock().unwrap().len(), 1);
    for gone in [false, true] {
        disk.silent.store(true, std::sync::atomic::Ordering::SeqCst);
        let (_daemon, store, _slow) = disk.run(chat("a"), cx);
        assert_eq!(files(&store, cx), [done("kite.png")]);
        store.read_with(cx, |s, _| assert!(s.attachments[0].image.is_none()));
        disk.silent
            .store(false, std::sync::atomic::Ordering::SeqCst);
        if gone {
            disk.kept.lock().unwrap().clear();
        }
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(files(&store, cx), [done("kite.png")], "gone: {gone}");
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments[0].image.is_some(), !gone)
        });
        assert_eq!(disk.uploads.lock().unwrap().len(), 1, "sent again");
        let ids = |items: &[DraftItemDto]| {
            let files = items.iter().map(|item| item.file.clone().unwrap().file_id);
            files.collect::<Vec<_>>()
        };
        assert_eq!(ids(&disk.items("a")), ids(&stored));
    }
}

/// A new daemon puts what waited in the last one's queues into the stored drafts:
/// the words come into the box that is open, once, with their files and beside
/// those that are there. A chat opened later has them, too.
#[gpui_kit::test]
fn what_waited_is_in_the_box_after_a_new_daemon(cx: &mut TestAppContext) {
    let skill = |start| conduit_protocol::ComposerMentionDto {
        start,
        end: start + 6,
        id: "tide-tables".into(),
        label: "Tides".into(),
        id_type: "M".into(),
        kind: conduit_protocol::MentionKind::Skill,
    };
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("b"), cx);
    show(&store, chat("a"), cx);
    add(&store, "own.txt", cx);
    let seen = events(&store, cx);
    let words = |seen: &Arc<Mutex<Vec<ComposerEvent>>>| -> Vec<DraftWords> {
        let seen = seen.lock().unwrap();
        let loaded = seen.iter().filter_map(|event| match event {
            ComposerEvent::DraftLoaded { words, .. } => Some(words.clone()),
            _ => None,
        });
        loaded.collect()
    };
    store.update(cx, |s, cx| s.save_typed("Half a thought", cx));
    cx.run_until_parked();

    // The same daemon: nothing is new.
    let answers = |text: &'static str, more: bool| {
        let own = serde_json::to_value(disk.items("a")).unwrap();
        move |p: &serde_json::Value| {
            let mut items = match at(p).as_str() {
                "a" => own.as_array().unwrap().clone(),
                _ => vec![],
            };
            if more {
                items.push(serde_json::json!({"file": {
                    "name": "waited.txt", "size": 4, "fileId": "up-1",
                    "destination": "openWebUi",
                }}));
            }
            let mut draft = serde_json::json!({"text": text, "items": items});
            if more {
                draft["mentions"] = serde_json::json!([skill(20)]);
            }
            Ok(draft)
        }
    };
    daemon.on::<methods::DraftsGet>(answers("Half a thought", false));
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert!(words(&seen).is_empty());

    // Nor in a chat that stores none, whose words come back another way.
    daemon.on::<methods::DraftsGet>(|_| {
        Ok(serde_json::json!({
            "text": "Half a thought\n\nAnd a jug", "items": [], "stored": false,
        }))
    });
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert!(words(&seen).is_empty());

    daemon.on::<methods::DraftsGet>(answers("Half a thought\n\nAnd $Tides?", true));
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(words(&seen), [DraftWords::new("And $Tides?", &[skill(4)])]);
    let held = |cx: &mut TestAppContext| -> Vec<String> {
        store.read_with(cx, |s, _| {
            s.attachments.iter().map(|a| a.name.clone()).collect()
        })
    };
    assert_eq!(held(cx), ["waited.txt", "own.txt"]);

    // Read before in this run, without the file.
    show(&store, chat("b"), cx);
    assert_eq!(held(cx), ["waited.txt"]);
    assert_eq!(words(&seen).len(), 2);
}

/// Words that are still being stored are stored first: after the read they would
/// take the place of what that found.
#[gpui_kit::test]
fn the_draft_is_read_after_a_new_daemon_once_it_is_stored(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    let saving = daemon.hold::<methods::DraftsSave>();
    store.update(cx, |s, cx| s.save_typed("Half a thought", cx));
    cx.run_until_parked();
    let before = daemon.calls::<methods::DraftsGet>().len();
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::DraftsGet>().len(), before);
    saving.release();
    cx.executor()
        .advance_clock(std::time::Duration::from_secs(3));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::DraftsGet>().len(), before + 1);
}

/// A daemon that keeps a message for chat `a`, beside its draft, until a save names
/// it ([`Draft::returned`](conduit_protocol::Draft)).
#[derive(Clone, Default)]
struct Keeps(Arc<Mutex<(HashMap<String, String>, bool)>>);

const WAITED: &str = "And a jug?";

impl Keeps {
    /// The draft of `chat` as it is read now.
    fn shown(&self, chat: &str) -> String {
        let kept = self.0.lock().unwrap();
        let text = kept.0.get(chat).cloned().unwrap_or_default();
        match kept.1 && chat == "a" {
            true => format!("{text}\n\n{WAITED}"),
            false => text,
        }
    }

    fn answer(&self, daemon: &FakeDaemon, disk: &Disk) {
        let (there, items) = (self.clone(), disk.drafts.clone());
        daemon.on::<methods::DraftsGet>(move |p| {
            let kept = there.0.lock().unwrap().1 && at(p) == "a";
            let mut items = items.lock().unwrap().get(&at(p)).cloned();
            let items = items.get_or_insert(serde_json::json!([]));
            if kept {
                items
                    .as_array_mut()
                    .unwrap()
                    .push(serde_json::json!({"file": {
                        "name": "waited.txt", "size": 4, "fileId": "up-1",
                        "destination": "openWebUi",
                    }}));
            }
            let mut draft = serde_json::json!({"text": there.shown(&at(p)), "items": items});
            if kept {
                draft["returned"] = serde_json::json!(["m1"]);
            }
            Ok(draft)
        });
        let (there, items) = (self.clone(), disk.drafts.clone());
        daemon.on::<methods::DraftsSave>(move |p| {
            if p["returned"] == serde_json::json!(["m1"]) {
                let shown = there.shown("a");
                let mut kept = there.0.lock().unwrap();
                kept.0.insert("a".into(), shown);
                kept.1 = false;
            }
            if let Some(text) = p["text"].as_str() {
                let mut kept = there.0.lock().unwrap();
                kept.0.insert(at(p), text.to_string());
            }
            if !p["items"].is_null() {
                items.lock().unwrap().insert(at(p), p["items"].clone());
            }
            Ok(serde_json::json!({"text": ""}))
        });
    }
}

/// How often what waited came into the box of chat `a`.
fn came_in(seen: &Arc<Mutex<Vec<ComposerEvent>>>) -> usize {
    let seen = seen.lock().unwrap();
    let loaded = seen.iter().filter_map(|event| match event {
        ComposerEvent::DraftLoaded { key, words } if key.chat_id.as_deref() == Some("a") => {
            Some(words.matches(WAITED).count())
        }
        _ => None,
    });
    loaded.sum()
}

/// The read after a new daemon is late, and its chat was left meanwhile, or opened
/// again: what waited is there once, also where other words were stored since.
#[gpui_kit::test]
fn what_waited_is_there_once_however_late_it_is_read(cx: &mut TestAppContext) {
    let own = "Half a thought";
    for (over, again) in [(false, false), (false, true), (true, false), (true, true)] {
        let disk = Disk::default();
        let (daemon, store, _slow) = disk.run(chat("a"), cx);
        let keeps = Keeps::default();
        keeps.answer(&daemon, &disk);
        let seen = events(&store, cx);
        let type_words = |words: &str, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.save_typed(words, cx));
            cx.run_until_parked();
        };
        let open = |id: &str, left: &str, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.switch_draft(chat(id), left, cx));
            cx.run_until_parked();
        };
        type_words(own, cx);

        keeps.0.lock().unwrap().1 = true;
        let read = daemon.hold_one::<methods::DraftsGet>(0);
        let asked = daemon.calls::<methods::DraftsGet>().len();
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::DraftsGet>().len(), asked + 1);
        let mut words = own.to_string();
        if over {
            words.push_str(", or more");
            type_words(&words, cx);
        }
        open("b", &words, cx);
        type_words("A kettle", cx);
        if again {
            open("a", "A kettle", cx);
        }
        read.release();
        cx.run_until_parked();
        cx.executor().advance_clock(Duration::from_secs(30));
        cx.run_until_parked();
        let case = format!("stored over: {over}, opened again: {again}");
        assert_eq!(came_in(&seen), usize::from(again), "in the box, {case}");
        assert_eq!(keeps.shown("a"), format!("{words}\n\n{WAITED}"), "{case}");
        // Kept until it is seen, and no longer.
        assert_eq!(keeps.0.lock().unwrap().1, !again, "{case}");
    }
}

/// The answer to the read after a new daemon is lost, and other words are stored
/// before it is asked for again: what waited is in the box all the same.
#[gpui_kit::test]
fn what_waited_outlasts_a_lost_answer(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    let keeps = Keeps::default();
    keeps.answer(&daemon, &disk);
    let seen = events(&store, cx);
    store.update(cx, |s, cx| s.save_typed("Half a thought", cx));
    cx.run_until_parked();
    keeps.0.lock().unwrap().1 = true;
    let asked = daemon.calls::<methods::DraftsGet>().len();
    daemon.once::<methods::DraftsGet>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(daemon.calls::<methods::DraftsGet>().len(), asked + 1);
    store.update(cx, |s, cx| s.save_typed("Half a thought, or", cx));
    cx.run_until_parked();
    assert_eq!(came_in(&seen), 0);

    cx.executor().advance_clock(Duration::from_secs(3));
    cx.run_until_parked();
    assert_eq!(came_in(&seen), 1);
    assert_eq!(keeps.shown("a"), format!("Half a thought, or\n\n{WAITED}"));
    assert_eq!(names(&store, cx), ["waited.txt"]);
}

/// A file is taken out of the box while the read after a new daemon is out, and the
/// chat is left: the file that waited is there once it is opened again.
#[gpui_kit::test]
fn a_file_taken_out_takes_none_that_waited_along(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, _slow) = disk.run(chat("a"), cx);
    let keeps = Keeps::default();
    keeps.answer(&daemon, &disk);
    add(&store, "own.txt", cx);
    assert_eq!(disk.files("a").len(), 1);
    keeps.0.lock().unwrap().1 = true;
    let read = daemon.hold_one::<methods::DraftsGet>(0);
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        let own = s.attachments[0].local_id;
        s.remove_attachment(own, cx)
    });
    cx.run_until_parked();
    assert!(disk.items("a").is_empty());
    show(&store, chat("b"), cx);
    read.release();
    cx.run_until_parked();
    show(&store, chat("a"), cx);
    assert_eq!(names(&store, cx), ["waited.txt"]);
}

/// The daemon has not heard that the box has what waited, and the file of it is taken
/// out: the save of the files says it too, as the app quits as well, and the file stays
/// out.
#[gpui_kit::test]
fn a_file_that_waited_and_is_taken_out_stays_out(cx: &mut TestAppContext) {
    for quits in [false, true] {
        let disk = Disk::default();
        let (daemon, store, _slow) = disk.run(chat("a"), cx);
        let keeps = Keeps::default();
        keeps.answer(&daemon, &disk);
        store.update(cx, |s, cx| s.save_typed("Half a thought", cx));
        cx.run_until_parked();
        keeps.0.lock().unwrap().1 = true;
        let lost = RpcError::new(conduit_protocol::ErrorCode::Timeout);
        daemon.once::<methods::DraftsSave>(Err(lost));
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(names(&store, cx), ["waited.txt"]);
        assert!(keeps.0.lock().unwrap().1, "it has heard");

        let words = format!("Half a thought\n\n{WAITED}");
        let asked = daemon.calls::<methods::DraftsSave>().len();
        let quit = store.update(cx, |s, cx| {
            let waited = s.attachments[0].local_id;
            s.remove_attachment(waited, cx);
            quits.then(|| s.save_on_quit(&words, cx))
        });
        let ended = cx.background_spawn(futures::future::join_all(quit.into_iter().flatten()));
        cx.run_until_parked();
        cx.foreground_executor().block_test(ended);
        let saves = daemon.calls::<methods::DraftsSave>().split_off(asked);
        let of_files = saves.iter().filter(|save| !save["items"].is_null());
        let named: Vec<_> = of_files.map(|save| save["returned"].clone()).collect();
        let once = serde_json::json!(["m1"]);
        assert_eq!(named, vec![once; if quits { 2 } else { 1 }]);
        if !quits {
            // It has heard: the next one is not told again.
            let asked = daemon.calls::<methods::DraftsSave>().len();
            store.update(cx, |s, cx| s.reconnected(cx));
            cx.run_until_parked();
            let saves = daemon.calls::<methods::DraftsSave>().split_off(asked);
            assert!(saves.iter().all(|save| save["returned"].is_null()));
        }

        assert_eq!(keeps.shown("a"), words, "quits: {quits}");
        store.update(cx, |s, cx| s.switch_draft(chat("b"), &words, cx));
        cx.run_until_parked();
        show(&store, chat("a"), cx);
        assert_eq!(names(&store, cx), [""; 0], "quits: {quits}");
    }
}

/// A chat gets its server's id between a new daemon and its next read: the file that
/// waited there is in the box all the same.
#[gpui_kit::test]
fn a_file_that_waited_is_back_under_the_chats_new_id(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store, _slow) = disk.run(chat("local:n"), cx);
    add(&store, "own.txt", cx);
    show(&store, chat("b"), cx);
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();

    let mut items = serde_json::to_value(disk.items("local:n")).unwrap();
    assert_eq!(items.as_array().unwrap().len(), 1);
    items
        .as_array_mut()
        .unwrap()
        .push(serde_json::json!({"file": {
            "name": "waited.txt", "size": 4, "fileId": "up-1", "destination": "openWebUi",
        }}));
    disk.drafts.lock().unwrap().insert("a".into(), items);
    store.update(cx, |s, cx| s.rekey_chat("local:n", "a", cx));
    show(&store, chat("a"), cx);
    let mut held = names(&store, cx);
    held.sort();
    assert_eq!(held, ["own.txt", "waited.txt"]);
}

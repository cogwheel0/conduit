//! Where an attachment goes: the core's verdict for the model the
//! message goes to, the files held on this computer for a Direct or
//! Apple model, and what a message's limits refuse.

use super::*;

mod context;
mod folder_account;
mod folder_pair;
mod librechat;
mod limits;
mod no_model;
mod recheck;
mod switched_off;

/// Where the next message's files go is the core's verdict for the
/// model it goes to, drawn as given: Open WebUI's own models upload
/// there; a Hermes agent's go to its gateway or are refused; a Direct or
/// Apple model's are held on this computer; a LibreChat model's go to its
/// LibreChat server; unknown until the chat's own models and the verdict
/// answer.
#[gpui_kit::test]
fn files_go_where_the_next_message_goes(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[
        ("c-owui", &["kestrel", DIRECT, LIBRECHAT]),
        ("c-named-like-direct", &["directory-bot"]),
        ("c-direct", &[DIRECT]),
        ("c-apple", &[APPLE]),
        ("c-librechat", &[LIBRECHAT]),
        ("c-agent", &["hermes:agent:default"]),
        ("local:hermes_tides", &["hermes:agent:default"]),
    ];
    for (takes, chat, want) in [
        (true, "c-owui", Files::Take),
        (true, "c-named-like-direct", Files::Take),
        (true, "c-direct", Files::Device),
        (true, "c-apple", Files::Device),
        (true, "c-librechat", Files::LibreChat),
        (true, "c-agent", Files::Hermes),
        (true, "local:hermes_tides", Files::Gateway),
        (false, "local:hermes_tides", Files::Hermes),
    ] {
        let (_daemon, store, _) = routed_store(LISTS, takes, cx);
        open_chat(&store, chat, cx);
        store.read_with(cx, |s, _| assert_eq!(s.files(), want, "{chat}"));
    }
    // Not known while the chat's own models are out; an `@` model for
    // the message is known once the core says where its files go.
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    let held = daemon.hold::<methods::ModelsList>();
    open_chat(&store, "c-owui", cx);
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
    for (named, want) in [(DIRECT, Files::Device), (LIBRECHAT, Files::LibreChat)] {
        store.update(cx, |s, cx| s.set_mention(Some(model(named, named)), cx));
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown, "@{named}"));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), want, "@{named}"));
    }
    drop(held);
    store.update(cx, |s, cx| s.set_mention(None, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Take));
}

/// Every way a file reaches the composer (the + panel and a drop, Open
/// With, a pasted image) sends it to the LibreChat server for a LibreChat
/// model, and never to Open WebUI; a file already on Open WebUI is not
/// attached to it, and a long paste stays text (Paste Large Text as File
/// is Open WebUI's).
#[gpui_kit::test]
fn a_librechat_models_files_go_to_its_server_only(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    let on = conduit_protocol::InterfaceSettingsDto {
        available: true,
        large_text_as_file: true,
        ..Default::default()
    };
    let long = "a".repeat(1500);
    let (_daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
    let pasted = store.update(cx, |s, cx| {
        s.add_paths(std::slice::from_ref(&notes), cx);
        s.add_checked_files(&[(notes.clone(), 17)], cx);
        s.add_image(&png, cx);
        s.add_server_file(
            &ServerFile {
                id: "f9".into(),
                name: "budget.csv".into(),
                size: Some(2048),
                content_type: None,
                updated_at_ms: None,
            },
            cx,
        );
        s.paste_text(&long, &on, "Pasted text.txt".into(), cx)
    });
    cx.run_until_parked();
    assert!(!pasted, "a long paste became a file");
    let mut sent = sent_to(&asked, UploadTo::LibreChat);
    sent.sort();
    assert_eq!(
        sent,
        ["Pasted image.png", "Tide table.txt", "Tide table.txt"]
    );
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    store.read_with(cx, |s, _| {
        assert!(s.takes_files());
        assert_eq!(s.attachments.len(), 3, "the server file was attached");
        assert!(
            s.attachments
                .iter()
                .all(|a| matches!(a.state, UploadState::Done { .. }))
        );
    });
}

/// A Direct or Apple model's files are held on this computer, for that
/// model and chat, and shown so; none goes to Open WebUI.
#[gpui_kit::test]
fn a_direct_or_apple_models_files_stay_on_this_computer(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-apple", &[APPLE])];
    for (chat, model) in [("c-direct", DIRECT), ("c-apple", APPLE)] {
        let (_daemon, store, asked) = routed_store(LISTS, true, cx);
        let targets = direct_targets(&store);
        open_chat(&store, chat, cx);
        let notes = a_file("Tide table.txt");
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&notes), cx);
            s.add_image(&png, cx);
        });
        cx.run_until_parked();
        assert_eq!(
            sent_to(&asked, UploadTo::OpenWebUi),
            Vec::<String>::new(),
            "{chat}"
        );
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2, "{chat}");
        store.read_with(cx, |s, _| {
            assert!(s.attachments.iter().all(Attachment::on_device), "{chat}");
            assert!(!s.uploading() && !s.send_blocked(), "{chat}: Send goes");
        });
        // Every file held here was held for this model and chat.
        let targets = targets.lock().unwrap();
        assert_eq!(targets.len(), 2, "{chat}: a file held with no target");
        for target in targets.iter() {
            assert_eq!(target.model, model, "{chat}");
            assert_eq!(target.chat.as_deref(), Some(chat));
        }
    }
}

/// Review (4877531605): a release that fails while the daemon session
/// that holds the file lives is tried again until it goes through; one
/// from a session since ended is not (the new one holds nothing).
#[gpui_kit::test]
fn a_failed_release_is_tried_again_while_its_session_lives(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    for reconnect in [false, true] {
        let (daemon, store, _asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        daemon.once::<methods::FilesReleaseHeld>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        )));
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.remove_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(released(&daemon), ["direct-local:held-Tide table.txt"]);
        if reconnect {
            store.update(cx, |s, cx| s.reconnected(cx));
        }
        cx.executor().advance_clock(HERMES_FILES_RETRY);
        cx.run_until_parked();
        let tries = released(&daemon).len();
        assert_eq!(
            tries,
            if reconnect { 1 } else { 2 },
            "reconnect: {reconnect}"
        );
    }
}

/// The daemon lets go of a file it holds on this computer when it
/// leaves the draft unsent: Remove, a new draft, another account.
#[gpui_kit::test]
fn a_file_held_on_this_computer_is_let_go_when_it_leaves_the_draft(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let released = |daemon: &FakeDaemon| -> Vec<serde_json::Value> {
        daemon
            .calls::<methods::FilesReleaseHeld>()
            .into_iter()
            .map(|c| c["ids"].clone())
            .collect()
    };
    type Leave = fn(&mut ComposerStore, u64, &mut Context<ComposerStore>);
    let leaves: [(&str, Leave); 3] = [
        ("Remove", |s, id, cx| s.remove_attachment(id, cx)),
        ("New Chat", |s, _, cx| s.start_over(cx)),
        ("another account", |s, _, cx| s.reset(cx)),
    ];
    for (how, leave) in leaves {
        let (daemon, store, _) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            assert!(s.attachments[0].on_device(), "{how}");
            s.attachments[0].local_id
        });
        assert!(released(&daemon).is_empty(), "{how}");
        store.update(cx, |s, cx| leave(s, id, cx));
        cx.run_until_parked();
        assert_eq!(
            released(&daemon),
            vec![json!(["direct-local:held-Tide table.txt"])],
            "{how}"
        );
    }
}

/// A file held for one Direct model, with another Direct model named for
/// the message: the daemon lets go of the first copy and holds it again
/// for that model.
#[gpui_kit::test]
fn a_file_held_for_one_direct_model_is_held_again_for_another(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, APPLE])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let targets = direct_targets(&store);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(Some(model(APPLE, "Apple")), cx));
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::FilesReleaseHeld>()[0]["ids"],
        json!(["direct-local:held-Tide table.txt"])
    );
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    let models: Vec<String> = targets
        .lock()
        .unwrap()
        .iter()
        .map(|t| t.model.clone())
        .collect();
    assert_eq!(models, [DIRECT, APPLE]);
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
}

/// The core's limits refusing a file: the notice carries its reason and
/// limit for the sentence, and the file stays for Try Again.
#[gpui_kit::test]
fn a_file_the_core_refuses_says_why_and_stays_for_try_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let refusing: Uploader = Arc::new(|_| {
        Box::pin(async {
            Err(UploadError {
                message: "too many pictures".into(),
                retry: Retry::Manual,
                wait: Duration::ZERO,
                reason: Some("tooManyImages".into()),
                limit: Some(4),
                refusal: None,
                said: None,
            })
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
    let seen = events(&store, cx);
    open_chat(&store, "c-direct", cx);
    let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
    store.update(cx, |s, cx| s.add_image(&png, cx));
    cx.run_until_parked();
    assert!(seen.lock().unwrap().iter().any(|e| matches!(
        e,
        ComposerEvent::DirectFileRefused { reason, limit: Some(4), .. }
            if reason == "tooManyImages"
    )));
    store.read_with(cx, |s, _| {
        assert!(s.attachments[0].can_retry());
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::NotYetForModel));
        assert!(s.send_blocked());
    });
}

/// A file that is itself the trouble says so on its chip and in its notice,
/// not that it is for another model; from a daemon this build is behind,
/// that it was not attached.
#[gpui_kit::test]
fn a_file_with_something_wrong_says_what(cx: &mut TestAppContext) {
    use crate::views::chat::composer_notices::composer_notice;
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let l10n = crate::l10n::L10n::new("en");
    for (reason, limit, words) in [
        (
            "fileTooLarge",
            Some("16"),
            l10n.file_refusal_file_too_large("tides.pdf", 16),
        ),
        ("fileEmpty", None, l10n.file_refusal_file_empty("tides.pdf")),
        (
            "aLaterReason",
            None,
            l10n.desktop_attachment_failed("tides.pdf"),
        ),
    ] {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let refusing: Uploader = Arc::new(move |_| {
            let mut args = serde_json::json!({"reason": "fileRefused", "refusal": reason,
                "name": "tides.pdf"});
            if let Some(limit) = limit {
                args["limit"] = limit.into();
            }
            let error: conduit_daemon::RpcError = serde_json::from_value(
                serde_json::json!({"code": "rpc.invalidParams", "args": args}),
            )
            .unwrap();
            Box::pin(async move { Err(UploadError::from_rpc(&error)) })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        store.update(cx, |s, cx| {
            s.add_text_file("tides.pdf".into(), "High water".into(), cx)
        });
        cx.run_until_parked();
        let said: Vec<String> = (seen.lock().unwrap().iter())
            .filter_map(|e| composer_notice(&l10n, e))
            .collect();
        assert_eq!(said, [words], "{reason}");
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert!(matches!(a.refusal(), Some(Refusal::File { .. })));
            assert!(a.can_retry() && s.send_blocked());
        });
    }
}

/// A file its Hermes gateway refused is not there: Try Again sends it where the
/// next message goes, to the gateway again or to another model's server.
#[gpui_kit::test]
fn a_file_its_gateway_refused_is_tried_where_the_message_goes(cx: &mut TestAppContext) {
    const AGENT: &str = "hermes:agent:default";
    const LISTS: &[(&str, &[&str])] = &[("", &["kestrel", AGENT])];
    for (then, sent) in [
        (Some(AGENT), UploadTo::HermesGateway),
        (None, UploadTo::OpenWebUi),
    ] {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(&daemon, LISTS);
        let asked: Arc<Mutex<Vec<UploadTo>>> = Arc::default();
        let log = asked.clone();
        let uploader: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push(req.to);
            let refused = req.to == UploadTo::HermesGateway;
            Box::pin(async move {
                if !refused {
                    return uploaded("owui-tides");
                }
                Err(UploadError {
                    refusal: Some("fileEmpty".into()),
                    ..UploadError::manual("refused")
                })
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let mention = |id: Option<&str>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                let listed = &s.models.as_ref().unwrap().models;
                let model = listed.iter().find(|m| Some(m.id.as_str()) == id).cloned();
                assert_eq!(model.is_some(), id.is_some());
                s.set_mention(model, cx)
            });
            cx.run_until_parked();
        };
        mention(Some(AGENT), cx);
        let tides = a_file("Tides.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), [UploadTo::HermesGateway]);

        mention(then, cx);
        assert_eq!(asked.lock().unwrap().len(), 1, "only Try Again sends it");
        store.update(cx, |s, cx| {
            s.retry_attachment(s.attachments[0].local_id, cx)
        });
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), [UploadTo::HermesGateway, sent]);
        store.read_with(cx, |s, _| {
            let refused = matches!(s.attachments[0].refusal(), Some(Refusal::File { .. }));
            assert_eq!(refused, then.is_some());
        });
    }
}

/// A file the server takes at its https address only is not sent there again
/// until the user asks, and says why.
#[gpui_kit::test]
fn a_file_for_an_https_address_waits_for_the_user_and_says_why(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let tries = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let sent = tries.clone();
    let refusing: Uploader = Arc::new(move |_| {
        sent.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let mut e = conduit_daemon::protocol::error("rpc.serverError", "upload failed");
        for (key, value) in [
            ("retry", "exhausted"),
            ("retryAfterMs", "5000"),
            ("httpsOnly", "true"),
        ] {
            e.args.insert(key.into(), value.into());
        }
        Box::pin(async move { Err(UploadError::from_rpc(&e)) })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    cx.executor().advance_clock(Duration::from_secs(600));
    cx.run_until_parked();
    let tried = || tries.load(std::sync::atomic::Ordering::SeqCst);
    assert_eq!(tried(), 1);
    let id = store.read_with(cx, |s, _| {
        assert!(s.attachments[0].can_retry());
        s.attachments[0].local_id
    });
    let l = crate::l10n::L10n::new("en");
    let said = |seen: &[ComposerEvent]| -> Vec<String> {
        let notices = seen.iter();
        notices
            .filter_map(|e| crate::views::chat::composer::composer_notice(&l, e))
            .collect()
    };
    assert_eq!(
        said(&seen.lock().unwrap()),
        [l.server_takes_files_https_only()]
    );
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(tried(), 2);
}

/// A LibreChat server has no page of addresses: the same refusal says to sign
/// in at the https one, as the phones do.
#[test]
fn a_librechat_file_refused_for_https_says_where_to_sign_in() {
    let mut e = conduit_daemon::protocol::error("rpc.serverError", "upload failed");
    for (key, value) in [("retry", "exhausted"), ("failure", "libreChatHttpsOnly")] {
        e.args.insert(key.into(), value.into());
    }
    let Retry::HttpsOnly(whose) = UploadError::from_rpc(&e).retry else {
        panic!("not said to be for https");
    };
    let l = crate::l10n::L10n::new("en");
    let failed = ComposerEvent::AttachmentFailed {
        id: Some(1),
        name: "Tide table.txt".into(),
        https_only: Some(whose),
        said: None,
    };
    assert_eq!(
        crate::views::chat::composer::composer_notice(&l, &failed),
        Some(l.answer_error_libre_chat_https_only())
    );
}

/// Review (4875553449, 4877531528): every way a chip leaves the
/// composer, or is tried again, says which chip, so what was said about
/// it goes too; two files of one name are two chips.
#[gpui_kit::test]
fn a_chip_that_leaves_or_is_tried_again_says_which(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let refusing: Uploader = Arc::new(|_| {
        Box::pin(async {
            Err(UploadError {
                message: "too large".into(),
                retry: Retry::Manual,
                wait: Duration::ZERO,
                reason: Some("documentTooLarge".into()),
                limit: None,
                refusal: None,
                said: None,
            })
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
    let seen = events(&store, cx);
    open_chat(&store, "c-direct", cx);
    let one = a_file("scan.txt");
    let two = crate::temp_dir_kept_for_test().join("again");
    std::fs::create_dir_all(&two).unwrap();
    let two = two.join("scan.txt");
    std::fs::write(&two, b"Another scan").unwrap();
    store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
    cx.run_until_parked();
    let refused: Vec<u64> = seen
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            ComposerEvent::DirectFileRefused { id, .. } => Some(*id),
            _ => None,
        })
        .collect();
    assert_eq!(refused.len(), 2);
    assert_ne!(refused[0], refused[1], "two chips, one name");
    let gone = |seen: &Mutex<Vec<ComposerEvent>>| -> Vec<u64> {
        seen.lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                ComposerEvent::FileGone { id } => Some(*id),
                _ => None,
            })
            .collect()
    };
    let (first, second) = store.read_with(cx, |s, _| {
        (s.attachments[0].local_id, s.attachments[1].local_id)
    });
    store.update(cx, |s, cx| s.remove_attachment(first, cx));
    assert_eq!(gone(&seen), [first]);
    store.update(cx, |s, cx| s.retry_attachment(second, cx));
    assert_eq!(gone(&seen), [first, second], "tried again");
    cx.run_until_parked();
    store.update(cx, |s, cx| s.discard_message(cx));
    assert_eq!(gone(&seen), [first, second, second], "emptied unsent");
}

/// A message just sent shows its picture from what the window holds: no server
/// has it, and the daemon let it go. The message carries its name, not its
/// bytes, and they go with it.
#[gpui_kit::test]
fn a_sent_message_shows_the_picture_held_for_it(cx: &mut TestAppContext) {
    use crate::stores::held_pictures;
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-owui", &["kestrel"])];
    for (chat, held) in [("c-direct", true), ("c-owui", false)] {
        let (_daemon, store, _asked) = routed_store(LISTS, true, cx);
        open_chat(&store, chat, cx);
        let picture = a_file("heron.png");
        let bytes = std::fs::read(&picture).unwrap();
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&picture), cx));
        cx.run_until_parked();
        let sent = store.read_with(cx, |s, _| s.pending_message("What is this?".into()));
        assert_eq!(sent.files[0].data_url, None, "{chat}");
        let file = sent.files[0].in_chat.as_ref().map(|picture| {
            assert_eq!(picture.size, bytes.len() as i64);
            held_pictures::file(&picture.name).expect("one the window holds")
        });
        assert_eq!(file.is_some(), held, "{chat}");
        let Some(file) = file else { continue };
        assert_eq!(held_pictures::read(&file).as_deref(), Some(&bytes));
        store.update(cx, |s, cx| s.clear_message(cx));
        cx.run_until_parked();
        assert!(held_pictures::read(&file).is_some(), "still shown");
        drop(sent);
        assert!(held_pictures::read(&file).is_none(), "kept for nothing");
    }
}

/// Review (4873525383): a file added for an `@` model whose verdict is
/// still out goes nowhere, and when the `@` goes before the verdict
/// comes, it is not sent where the message goes instead: kept, left
/// out, for Try Again.
#[gpui_kit::test]
fn a_file_waiting_for_an_at_models_verdict_never_goes_elsewhere(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    // The `@` model's verdict is held back.
    let verdict = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
    store.update(cx, |s, cx| s.set_mention(None, cx));
    drop(verdict);
    cx.run_until_parked();
    assert_eq!(*asked.lock().unwrap(), vec![], "sent somewhere");
    store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
        assert!(a.can_retry());
    });
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::LeftOutForAnotherModel {
                id: 1,
                name: "Tide table.txt".into()
            })
    );
    // Try Again: where the message goes now.
    let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// Review (4877531545): a verdict asked again that cannot be read
/// leaves the last one stale: a file added meanwhile waits, sent
/// nowhere, until a fresh one lands.
#[gpui_kit::test]
fn a_failed_verdict_read_never_brings_back_the_last_one(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    daemon.once::<methods::ComposerOptions>(Err(conduit_daemon::protocol::error(
        "server.error",
        "down",
    )));
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    assert_eq!(
        sent_to(&asked, UploadTo::OpenWebUi),
        Vec::<String>::new(),
        "sent where the last verdict said"
    );
    store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
    cx.executor().advance_clock(HERMES_FILES_RETRY);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// Review (4877531598): Try Again clicked while an `@` Direct model's
/// verdict is out is bound to that model: with the `@` taken away before
/// the verdict lands, the file is left out again, never sent to Open
/// WebUI, where the message goes now.
#[gpui_kit::test]
fn try_again_is_bound_to_the_model_it_was_clicked_for(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    // Left out: added for the `@` Direct model, then the `@` taken away.
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(None, cx));
    cx.run_until_parked();
    let id = store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
        assert!(a.can_retry());
        a.local_id
    });
    // The `@` again, its verdict held back; Try Again; the `@` away.
    let verdict = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
    store.update(cx, |s, cx| s.set_mention(None, cx));
    drop(verdict);
    cx.run_until_parked();
    assert_eq!(
        sent_to(&asked, UploadTo::OpenWebUi),
        Vec::<String>::new(),
        "sent where another model's message goes"
    );
    store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
        assert!(a.can_retry());
    });
    // Try Again for the model meant now: it goes there.
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// Review (4873525345): a verdict that cannot be read says so once, and
/// is asked again on its own; the file waits meanwhile, sent nowhere.
#[gpui_kit::test]
fn a_verdict_that_cannot_be_read_is_asked_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let seen = events(&store, cx);
    // The chat's models held back while a file is added; then the first
    // read of the verdict fails.
    let loading = daemon.hold::<methods::ModelsList>();
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    daemon.once::<methods::ComposerOptions>(Err(conduit_daemon::protocol::error(
        "server.error",
        "down",
    )));
    drop(loading);
    cx.run_until_parked();
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::VerdictUnavailable)
    );
    store.read_with(cx, |s, _| {
        assert_eq!(s.files(), Files::Unknown);
        assert!(s.attachments[0].waiting());
    });
    cx.executor().advance_clock(HERMES_FILES_RETRY);
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.files(), Files::Device);
        assert!(s.attachments[0].on_device());
    });
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
}

/// Review (4873525422): a send that does not come from Send (a suggested
/// follow-up) takes nothing while a file is still on its way: the text
/// and the file stay.
#[gpui_kit::test]
fn no_send_takes_the_message_while_a_file_is_on_its_way(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(s.take_turn(vec![], cx).is_none(), "taken mid-upload");
        assert_eq!(s.attachments.len(), 1, "dropped");
    });
}

/// Review (4873525318, 4875467567): a file is checked beside every file
/// added before it that is held or still on its way, not refused, so
/// files added together are counted as one message, in order.
#[gpui_kit::test]
fn files_added_together_are_counted_in_order(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
    let targets = direct_targets(&store);
    open_chat(&store, "c-direct", cx);
    // Added together: neither held yet when the other is asked for.
    let one = a_file("Tide table.txt");
    let two = a_file("Moon phases.txt");
    store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
    cx.run_until_parked();
    let mut trays: Vec<(usize, Vec<String>)> = targets
        .lock()
        .unwrap()
        .iter()
        .map(|t| (t.tray.len(), t.tray.iter().map(|f| f.0.clone()).collect()))
        .collect();
    trays.sort();
    // The first is checked alone; the second beside the first, so the
    // second is the one refused when they do not fit together.
    assert_eq!(
        trays,
        [(0, vec![]), (1, vec!["Tide table.txt".to_string()])]
    );
}

/// Review (4875553389): a file added while a folder's own model is still
/// being looked up is not bound to the model the list showed meanwhile:
/// it goes for the folder's model once that lands.
#[gpui_kit::test]
fn a_file_added_before_a_folders_model_lands_goes_for_that_model(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("", &[DIRECT, "kestrel"])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    daemon.returns::<methods::FoldersDraftModel>(
        serde_json::from_value(json!({"folderId": "f", "modelIds": ["kestrel"]})).unwrap(),
    );
    store.update(cx, |s, cx| s.refresh_models(cx));
    cx.run_until_parked();
    let lookup = daemon.hold::<methods::FoldersDraftModel>();
    let folder = DraftKey {
        chat_id: None,
        folder_id: Some("f".into()),
    };
    store.update(cx, |s, cx| s.switch_draft(Some(folder), "", cx));
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    assert_eq!(
        *asked.lock().unwrap(),
        vec![],
        "sent before the folder's model"
    );
    drop(lookup);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    store.read_with(cx, |s, _| assert_eq!(s.attachments[0].refusal(), None));
}

/// Review (4877531622): a comparison chosen beside a file held on this
/// computer for an `@` Direct model is refused before anything is taken,
/// with its own notice; and Queue is not offered for such a message.
#[gpui_kit::test]
fn a_held_file_is_never_compared_nor_queued(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "owl", DIRECT])];
    let (daemon, store, _asked) = routed_store(LISTS, true, cx);
    daemon.on::<methods::ComposerOptions>(comparing());
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        assert!(s.queueable(), "a plain message");
        s.toggle_compare_with(model("owl", "Owl"), cx);
        assert!(!s.queueable(), "a queued comparison");
        s.set_mention(Some(model(DIRECT, "Direct")), cx);
    });
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(s.take_turn(vec![], cx).is_none(), "taken");
        assert_eq!(s.attachments.len(), 1, "the file went");
        assert_eq!(s.compare_with.len(), 1, "the comparison went");
        assert!(!s.queueable(), "queued with a held file");
    });
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::HeldFilesNotCompared)
    );
    // Review (4883407647): a comparison that collapses (only the model the
    // message goes to is left in it) compares nothing: the message goes.
    store.update(cx, |s, cx| {
        s.toggle_compare_with(model("owl", "Owl"), cx);
        s.toggle_compare_with(model(DIRECT, "Direct"), cx);
        assert!(
            s.take_turn(vec![], cx).is_some(),
            "refused for no comparison"
        );
    });
}

/// Review (4883274975): a file held on this computer whose upload answers
/// after the daemon connection came back (the same daemon may still hold
/// that copy) lets that copy go, whether the file is sent again or was
/// removed meanwhile; an Open WebUI upload's answer is the server's own id
/// and is taken, not sent twice.
#[gpui_kit::test]
fn an_answer_from_before_a_reconnect_lets_its_copy_go(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-owui", &["kestrel"])];
    for removed in [false, true] {
        let (daemon, store, _asked, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        if removed {
            let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
            store.update(cx, |s, cx| s.remove_attachment(id, cx));
        }
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        let last = gates.lock().unwrap().remove(0);
        let _ = last.send(uploaded("direct-local:held-before"));
        cx.run_until_parked();
        assert!(
            released(&daemon).contains(&"direct-local:held-before".to_string()),
            "kept (removed: {removed})"
        );
    }
    let (_daemon, store, asked, gates) = gated_routed_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    let last = gates.lock().unwrap().remove(0);
    let _ = last.send(uploaded("owui-file-1"));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi).len(), 1, "sent twice");
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.attachments[0].state,
            UploadState::Done {
                file_id: "owui-file-1".into()
            }
        );
    });
}

/// Review (4873525485): another Hermes connection asks the `@` model's
/// verdict again; the one read of the last connection is not kept.
#[gpui_kit::test]
fn another_hermes_connection_asks_the_at_models_verdict_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    let asked_for = |daemon: &FakeDaemon| {
        daemon
            .calls::<methods::ComposerOptions>()
            .iter()
            .filter(|c| c["modelId"] == json!(DIRECT))
            .count()
    };
    let before = asked_for(&daemon);
    store.update(cx, |s, cx| s.hermes_connection_changed(cx));
    cx.run_until_parked();
    assert_eq!(asked_for(&daemon), before + 1);
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Device));
}

/// Review (4875467583): the `@` model's failed verdict read keeps its own
/// retry when the selected model's read answers after it.
#[gpui_kit::test]
fn an_at_models_failed_verdict_is_asked_again_whatever_the_selected_one_does(
    cx: &mut TestAppContext,
) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    let failed_once: Arc<Mutex<bool>> = Arc::default();
    let failed = failed_once.clone();
    let answer = verdicts(Some(true));
    daemon.on::<methods::ComposerOptions>(move |params| {
        if params["modelId"] == json!(DIRECT) && !*failed.lock().unwrap() {
            *failed.lock().unwrap() = true;
            return Err(conduit_daemon::protocol::error("server.error", "down"));
        }
        answer(params)
    });
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| {
        s.add_paths(std::slice::from_ref(&notes), cx);
        // Both read: the `@` model's (fails), then the selected one's.
        s.set_mention(Some(model(DIRECT, "Direct")), cx);
        s.refresh_options(cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
    cx.executor().advance_clock(HERMES_FILES_RETRY);
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Device));
}

/// Review (4875553425): an `@` model's verdict read for one account is
/// not used for the next: it is asked again.
#[gpui_kit::test]
fn an_at_models_verdict_is_asked_again_for_another_account(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("", &["kestrel", DIRECT])];
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    store.update(cx, |s, cx| s.refresh_models(cx));
    cx.run_until_parked();
    let asked_for = |daemon: &FakeDaemon| {
        daemon
            .calls::<methods::ComposerOptions>()
            .iter()
            .filter(|c| c["modelId"] == json!(DIRECT))
            .count()
    };
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    let first = asked_for(&daemon);
    store.update(cx, |s, cx| s.reset(cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    assert_eq!(
        asked_for(&daemon),
        first + 1,
        "the last account's verdict was used"
    );
}

/// An `@` model's verdict is for one kind of new chat: the switch turned, it
/// is asked again, and the other kind's, late, is thrown away.
#[gpui_kit::test]
fn an_at_models_verdict_is_not_the_other_kind_of_chats(cx: &mut TestAppContext) {
    const NAMED: &str = "directory-bot";
    const LISTS: &[(&str, &[&str])] = &[("", &["kestrel", NAMED])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    store.update(cx, |s, cx| s.set_temporary(false, cx));
    cx.run_until_parked();
    let answer = verdicts(Some(true));
    daemon.on::<methods::ComposerOptions>(move |params| {
        let mut options = answer(params)?;
        if params["temporary"] == json!(true) {
            options["attachmentRoute"] = json!({
                "destination": "refused",
                "sendRefusal": "temporaryChatNotAllowed",
            });
        }
        Ok(options)
    });
    let late = daemon.hold_one::<methods::ComposerOptions>(0);
    store.update(cx, |s, cx| s.set_mention(Some(model(NAMED, NAMED)), cx));
    let seen = events(&store, cx);
    let add = |name: &str, cx: &mut TestAppContext| {
        let file = a_file(name);
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
        cx.run_until_parked();
    };
    add("Tide table.txt", cx);
    store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));

    store.update(cx, |s, cx| s.set_temporary(true, cx));
    cx.run_until_parked();
    // It is the kind of chat that refuses it, not the model.
    let id = store.read_with(cx, |s, _| {
        assert_eq!(s.files(), Files::Refused);
        let a = &s.attachments[0];
        assert!(a.can_retry());
        assert_eq!(a.refusal(), None);
        a.local_id
    });
    late.release();
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Refused));
    // One added now is not taken.
    add("Reeds.txt", cx);
    store.read_with(cx, |s, _| assert_eq!(s.attachments.len(), 1));
    let refused = ComposerEvent::FilesRefusedForTemporaryChat;
    assert_eq!(*seen.lock().unwrap(), [refused.clone(), refused]);

    store.update(cx, |s, cx| s.set_temporary(false, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Take));
    assert_eq!(*asked.lock().unwrap(), vec![], "sent somewhere");
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// Review (4875607547): while the selected model's options are asked
/// again, its last verdict is not used: a file waits, sent nowhere.
#[gpui_kit::test]
fn the_last_verdict_is_not_used_while_it_is_asked_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    let held = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| s.refresh_options(cx));
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    drop(held);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// Review (4873525451): a held file's chip says where it goes: the
/// Direct connection it was held for, or Apple's on-device model, which
/// keeps it on this Mac; its accessible label says the same.
#[gpui_kit::test]
fn a_held_files_chip_says_where_it_goes(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-apple", &[APPLE])];
    let l10n = crate::l10n::L10n::new("en");
    for (chat, want) in [
        (
            "c-direct",
            // "this computer" off the Mac, as the chip says it.
            crate::l10n::mac_or_pc(
                l10n.desktop_attachment_held_for("Routing probe"),
                l10n.desktop_attachment_held_for_pc("Routing probe"),
            ),
        ),
        ("c-apple", l10n.desktop_attachment_held_for_apple()),
    ] {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ModelsList>(move |params| {
            let chat = params.get("chatId").and_then(|c| c.as_str()).unwrap_or("");
            let (id, capabilities) = if chat == "c-apple" {
                (APPLE, json!(["apple_on_device"]))
            } else {
                (DIRECT, json!([]))
            };
            Ok(json!({
                "models": [{
                    "id": id,
                    "name": id,
                    "connection": "Routing probe",
                    "capabilities": capabilities,
                }],
                "selectedId": id,
            }))
        });
        let asked: UploadLog = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
        });
        let _ = LISTS;
        open_chat(&store, chat, cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let goes = store.read_with(cx, |s, _| {
            let (name, apple) = s.held_destination(&s.attachments[0]).expect("held");
            crate::views::chat::composer::held_destination_text(&l10n, name.as_deref(), apple)
        });
        assert_eq!(goes, want, "{chat}");
        let label = crate::views::chat::composer::attachment_label(
            "Tide table.txt",
            &l10n.desktop_attachment_held_until_sent(),
            Some(&goes),
        );
        assert!(label.ends_with(&want), "{label}");
    }
}

/// [`routed_store`] whose uploads each wait for their gate.
fn gated_routed_store(
    lists: &'static [(&'static str, &'static [&'static str])],
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, UploadLog, Gates) {
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, lists);
    let asked: UploadLog = Arc::default();
    let gates: Gates = Arc::default();
    let rpc = daemon.rpc();
    let uploader = gated_uploader(asked.clone(), gates.clone());
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    (daemon, store, asked, gates)
}

fn released(daemon: &FakeDaemon) -> Vec<String> {
    daemon
        .calls::<methods::FilesReleaseHeld>()
        .iter()
        .flat_map(|c| c["ids"].as_array().cloned().unwrap_or_default())
        .filter_map(|id| id.as_str().map(str::to_string))
        .collect()
}

/// An upload for one Direct model that lands after the message moved to
/// another is judged against where it goes now: the copy is let go and
/// the file held again for the new model, never kept for the old.
#[gpui_kit::test]
fn a_late_upload_for_another_direct_model_is_held_again_for_this_one(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, APPLE])];
    let (daemon, store, asked, gates) = gated_routed_store(LISTS, cx);
    let targets = direct_targets(&store);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(Some(model(APPLE, "Apple")), cx));
    cx.run_until_parked();
    let first = gates.lock().unwrap().remove(0);
    let _ = first.send(uploaded("direct-local:held-for-direct"));
    cx.run_until_parked();
    assert_eq!(released(&daemon), ["direct-local:held-for-direct"]);
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
    let models: Vec<String> = targets
        .lock()
        .unwrap()
        .iter()
        .map(|t| t.model.clone())
        .collect();
    assert_eq!(models, [DIRECT, APPLE]);
}

/// A daemon that started again holds none of the files the last one
/// held: each is held again from the composer's own copy.
#[gpui_kit::test]
fn files_held_on_this_computer_are_held_again_after_a_reconnect(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (_daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 1);
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
}

/// A chat that takes its server id keeps its draft's files: the `@`
/// model's verdict is asked again for the new id, and a file held for
/// the old id is held again for the new one.
#[gpui_kit::test]
fn a_chat_moved_to_its_server_id_keeps_its_files_placed(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[
        ("local:tides", &["kestrel", DIRECT]),
        ("c-tides", &["kestrel", DIRECT]),
    ];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let targets = direct_targets(&store);
    open_chat(&store, "local:tides", cx);
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.rekey_chat("local:tides", "c-tides", cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.files(), Files::Device);
        assert!(s.attachments[0].on_device());
        assert!(!s.uploading(), "Send waits");
    });
    assert_eq!(released(&daemon), ["direct-local:held-Tide table.txt"]);
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
    let chats: Vec<Option<String>> = targets
        .lock()
        .unwrap()
        .iter()
        .map(|t| t.chat.clone())
        .collect();
    assert_eq!(
        chats,
        [Some("local:tides".to_string()), Some("c-tides".to_string())]
    );
}

/// A file removed while it is being held: the copy the daemon ends up
/// holding is let go once its upload answers.
#[gpui_kit::test]
fn a_file_removed_while_being_held_is_let_go_once_held(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (daemon, store, _, gates) = gated_routed_store(LISTS, cx);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.remove_attachment(id, cx));
    cx.run_until_parked();
    assert!(released(&daemon).is_empty());
    let gate = gates.lock().unwrap().remove(0);
    let _ = gate.send(uploaded("direct-local:held-gone"));
    cx.run_until_parked();
    assert_eq!(released(&daemon), ["direct-local:held-gone"]);
}

/// A file added before the chat's own models answer is held, and Send
/// waits; once they name a Direct model it is held on this computer,
/// never uploaded. Another model named for the message lets the daemon
/// go of it and leaves it out; Try Again sends it where the message
/// goes now.
#[gpui_kit::test]
fn a_file_held_while_models_load_stays_on_this_computer_for_a_direct_model(
    cx: &mut TestAppContext,
) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let seen = events(&store, cx);
    let held = daemon.hold::<methods::ModelsList>();
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.attachments.len(), 1);
        assert!(s.attachments[0].waiting(), "shown waiting for the model");
        assert!(s.uploading(), "Send waits while it is held");
    });
    drop(held);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    assert_eq!(sent_to(&asked, UploadTo::Device), vec!["Tide table.txt"]);
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
    // `@` an Open WebUI model: let go on the daemon, and left out.
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("kestrel", "Kestrel")), cx)
    });
    cx.run_until_parked();
    let released = daemon.calls::<methods::FilesReleaseHeld>();
    assert_eq!(released.len(), 1);
    assert_eq!(
        released[0]["ids"],
        json!(["direct-local:held-Tide table.txt"])
    );
    store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
        assert!(a.can_retry());
        assert!(s.send_blocked());
    });
    // Said as what it is, never as a failure to attach.
    let about_files: Vec<_> = seen
        .lock()
        .unwrap()
        .iter()
        .filter(|e| {
            matches!(
                e,
                ComposerEvent::AttachmentFailed { .. }
                    | ComposerEvent::LeftOutForAnotherModel { .. }
            )
        })
        .cloned()
        .collect();
    assert_eq!(
        about_files,
        vec![ComposerEvent::LeftOutForAnotherModel {
            id: 1,
            name: "Tide table.txt".into()
        }]
    );
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    // Try Again: it goes where the message goes now.
    let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
}

/// A file uploaded to Open WebUI for an Open WebUI model never rides
/// along to a Direct, LibreChat or Hermes model chosen after: it is left
/// out, shown as such (Send waits until it is removed), nothing more is
/// uploaded, and it is attached again as it was once the message goes
/// to Open WebUI again. (It stays on the Open WebUI server it went to.)
#[gpui_kit::test]
fn an_open_webui_file_never_rides_along_to_another_backend(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (_daemon, store, asked) = routed_store(LISTS, true, cx);
    open_chat(&store, "c-owui", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    let on_server = vec!["owui-Tide table.txt".to_string()];
    store.read_with(cx, |s, _| assert_eq!(s.file_ids(), on_server));
    for named in [DIRECT, APPLE, LIBRECHAT, "hermes:agent:default"] {
        store.update(cx, |s, cx| s.set_mention(Some(model(named, named)), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.file_ids().is_empty(), "{named}: the file rode along");
            assert!(s.send_blocked(), "{named}: Send went without it");
            let a = &s.attachments[0];
            assert_eq!(a.refusal(), Some(Refusal::OpenWebUiOnly), "{named}");
            assert!(!a.can_retry(), "{named}: Try Again would upload it again");
        });
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.file_ids(), on_server, "{named}: not attached again");
            assert!(!s.send_blocked());
        });
    }
    assert_eq!(asked.lock().unwrap().len(), 1, "uploaded more than once");
}

/// An Open WebUI upload that answers after the message turned to a
/// Direct model is left out too, and attached again as it was once the
/// message goes to Open WebUI again.
#[gpui_kit::test]
fn an_open_webui_upload_answering_after_a_switch_is_left_out(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, &[("c-owui", &["kestrel", DIRECT])]);
    let answer: Arc<Mutex<Option<futures::channel::oneshot::Receiver<()>>>> = Arc::default();
    let (go, wait) = futures::channel::oneshot::channel::<()>();
    *answer.lock().unwrap() = Some(wait);
    let uploader: Uploader = {
        let answer = answer.clone();
        Arc::new(move |_req: UploadRequest| {
            let wait = answer.lock().unwrap().take().unwrap();
            Box::pin(async move {
                let _ = wait.await;
                uploaded("owui-late")
            })
        })
    };
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    open_chat(&store, "c-owui", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.uploading()));
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    go.send(()).unwrap();
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
        assert!(s.send_blocked());
    });
    store.update(cx, |s, cx| s.set_mention(None, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.file_ids(), vec!["owui-late".to_string()])
    });
}

/// The pick's answer (`models.select`): the chat's list with the picked
/// model selected.
fn selects_from(daemon: &FakeDaemon, ids: &'static [&'static str]) {
    daemon.on::<methods::ModelsSelect>(move |params| {
        let models: Vec<_> = ids.iter().map(|id| json!({"id": id, "name": id})).collect();
        Ok(json!({"models": models, "selectedId": params.get("id")}))
    });
}

/// Review round 1 (4868353807): a file on Open WebUI picked away from
/// (to a Direct, Apple or LibreChat model) is never carried there: while
/// the pick is out it waits and no send takes it; once the core's verdict
/// for the new model is in, it is left out.
#[gpui_kit::test]
fn an_open_webui_file_waits_while_another_model_is_picked_then_is_left_out(
    cx: &mut TestAppContext,
) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT, APPLE, LIBRECHAT])];
    for picked in [DIRECT, APPLE, LIBRECHAT] {
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        selects_from(&daemon, LISTS[0].1);
        open_chat(&store, "c-owui", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let answer = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model(picked, cx));
        cx.run_until_parked();
        // While the pick is out the core has not placed the file: it
        // waits, and nothing is sent with it.
        store.update(cx, |s, cx| {
            assert_eq!(s.files(), Files::Unknown, "{picked}");
            assert!(s.uploading(), "{picked}: Send goes");
            assert!(s.take_turn(vec![], cx).is_none(), "{picked}: sent");
            assert_eq!(s.attachments.len(), 1, "{picked}: dropped");
        });
        drop(answer);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
        });
        assert_eq!(asked.lock().unwrap().len(), 1, "{picked}");
    }
}

/// Review round 1 (4868353817): a file from the server, picked while
/// the chat's models load, is the server's: left out once they name
/// another backend's model, never sent there.
#[gpui_kit::test]
fn a_server_file_picked_while_models_load_is_left_out_for_another_backend(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let loading = daemon.hold::<methods::ModelsList>();
    open_chat(&store, "c-direct", cx);
    store.update(cx, |s, cx| {
        s.add_server_file(
            &ServerFile {
                id: "f9".into(),
                name: "budget.csv".into(),
                size: Some(2048),
                content_type: None,
                updated_at_ms: None,
            },
            cx,
        )
    });
    drop(loading);
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
        assert!(s.file_ids().is_empty());
        assert!(s.take_turn(vec![], cx).is_none());
    });
    assert!(asked.lock().unwrap().is_empty());
}

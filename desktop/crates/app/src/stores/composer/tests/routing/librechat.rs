//! A LibreChat model's files: sent to the LibreChat server of the account
//! in use, for that model, and only there.

use super::*;

/// The model each upload was sent for, in order.
type ModelLog = Arc<Mutex<Vec<Option<String>>>>;

/// [`routed_store`] whose uploads also say which model each was sent for.
fn librechat_store(
    lists: &'static [(&'static str, &'static [&'static str])],
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, UploadLog, ModelLog) {
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, lists);
    let asked: UploadLog = Arc::default();
    let models: ModelLog = Arc::default();
    let routed = routed_uploader(asked.clone());
    let named = models.clone();
    let uploader: Uploader = Arc::new(move |req: UploadRequest| {
        named.lock().unwrap().push(req.model.clone());
        routed(req)
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    (daemon, store, asked, models)
}

/// A file for an `@` LibreChat model in an Open WebUI chat goes to
/// LibreChat for that model; one whose `@` goes before its verdict comes
/// goes nowhere, kept for Try Again.
#[gpui_kit::test]
fn an_at_librechat_models_file_goes_there_for_it_or_nowhere(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", LIBRECHAT])];
    let (daemon, store, asked, models) = librechat_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.set_mention(Some(model(LIBRECHAT, "River")), cx)
    });
    cx.run_until_parked();
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::LibreChat), vec!["Tide table.txt"]);
    assert_eq!(*models.lock().unwrap(), [Some(LIBRECHAT.to_string())]);
    store.update(cx, |s, cx| s.discard_message(cx));

    // The `@` gone before its verdict: nothing goes anywhere.
    store.update(cx, |s, cx| s.set_mention(None, cx));
    cx.run_until_parked();
    let verdict = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| {
        s.set_mention(Some(model(LIBRECHAT, "River")), cx)
    });
    let moon = a_file("Moon phases.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&moon), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(None, cx));
    drop(verdict);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::LibreChat), vec!["Tide table.txt"]);
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    store.read_with(cx, |s, _| {
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::NotYetForModel));
        assert!(s.attachments[0].can_retry());
    });
    store.update(cx, |s, cx| s.discard_message(cx));

    // Added for an `@` Direct model whose verdict is out, then the `@` is
    // a LibreChat model: never sent to LibreChat on its own.
    let verdict = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    let tern = a_file("Tern count.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tern), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.set_mention(Some(model(LIBRECHAT, "River")), cx)
    });
    drop(verdict);
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::LibreChat), vec!["Tide table.txt"]);
    store.read_with(cx, |s, _| {
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::NotYetForModel));
    });
}

/// A file the server won't ever take is sent once, and the notice has the
/// server's reason; one tried until the tries are used up has what it said last.
#[gpui_kit::test]
fn a_refused_file_says_what_the_server_said(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", LIBRECHAT])];
    for (retries, name, detail) in [
        (0, "LibreChat", "Unsupported file type: text/plain"),
        (3, "LibreChat", "Error processing file"),
        (0, "Harbour", "File type txt is not allowed"),
    ] {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let tries = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let sent = tries.clone();
        let refusing: Uploader = Arc::new(move |_| {
            let before = sent.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let retry = if before < retries {
                "retryable"
            } else {
                "exhausted"
            };
            let mut e = conduit_daemon::protocol::error("rpc.serverError", "upload failed");
            for (key, value) in [("retry", retry), ("name", name), ("detail", detail)] {
                e.args.insert(key.into(), value.into());
            }
            Box::pin(async move { Err(UploadError::from_rpc(&e)) })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
        let seen = events(&store, cx);
        open_chat(&store, "c-owui", cx);
        if name == "LibreChat" {
            store.update(cx, |s, cx| {
                s.set_mention(Some(model(LIBRECHAT, "River")), cx)
            });
        }
        cx.run_until_parked();
        let tides = a_file("tides.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        for _ in 0..10 {
            cx.executor().advance_clock(Duration::from_secs(60));
            cx.run_until_parked();
        }
        assert_eq!(
            tries.load(std::sync::atomic::Ordering::SeqCst),
            retries + 1,
            "{detail}"
        );
        let l = crate::l10n::L10n::new("en");
        let said: Vec<_> = (seen.lock().unwrap().iter())
            .filter_map(|e| crate::views::chat::composer::composer_notice(&l, e))
            .collect();
        let failed = l.desktop_attachment_failed("tides.txt");
        let says = l.answer_error_server_says(name, detail);
        assert_eq!(said, [format!("{failed}\n{says}")]);
        // The notice goes after a while; the chip keeps the reason.
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert!(a.can_retry());
            assert_eq!(a.said().and_then(|e| e.args.get("detail")).unwrap(), detail);
        });
    }
}

/// A file sent to LibreChat, with the message moved to a Direct model, is
/// left out of it (its record is LibreChat's, not the provider's); Try
/// Again holds it on this computer for the Direct model.
#[gpui_kit::test]
fn a_librechat_file_is_left_out_of_a_direct_models_message(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT, DIRECT])];
    let (_daemon, store, asked, _models) = librechat_store(LISTS, cx);
    let seen = events(&store, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::LibreChat), vec!["Tide table.txt"]);
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    let id = store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
        assert!(a.can_retry());
        assert!(s.send_blocked(), "sent without the file it shows");
        a.local_id
    });
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::LeftOutForAnotherModel {
                id,
                name: "Tide table.txt".into()
            })
    );
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::Device), vec!["Tide table.txt"]);
    assert_eq!(sent_to(&asked, UploadTo::LibreChat).len(), 1);
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
}

/// Review (4880887167): a daemon that started again holds no LibreChat
/// record of the last one's: a file sent there is sent again, never named
/// by the last daemon's id.
#[gpui_kit::test]
fn a_librechat_file_is_sent_again_after_a_daemon_restart(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    let (_daemon, store, asked, _models) = librechat_store(LISTS, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.reconnected(cx));
    store.read_with(cx, |s, _| {
        assert!(!s.attachments[0].on_device());
        assert!(s.uploading(), "sent with the last daemon's id");
    });
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::LibreChat).len(), 2);
    store.read_with(cx, |s, _| {
        assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
    });
}

/// Review (4882892046): an upload that answers after the daemon started
/// again is not taken: its id is the last daemon's. The file is sent again
/// and takes the new daemon's answer.
#[gpui_kit::test]
fn an_upload_answering_after_a_daemon_restart_is_sent_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    let (_daemon, store, asked, gates) = gated_routed_store(LISTS, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.reconnected(cx));
    // The new daemon's verdict is in before the last one's answer lands.
    cx.run_until_parked();
    let last = gates.lock().unwrap().remove(0);
    let _ = last.send(uploaded("librechat-last-daemon"));
    cx.run_until_parked();
    assert_eq!(
        sent_to(&asked, UploadTo::LibreChat).len(),
        2,
        "not sent again"
    );
    let next = gates.lock().unwrap().remove(0);
    let _ = next.send(uploaded("librechat-this-daemon"));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(
            s.attachments[0].state,
            UploadState::Done {
                file_id: "librechat-this-daemon".into()
            }
        );
    });
}

/// Review (4880887167, held open in 4882956027): a send that fails after
/// the daemon started again gives the file back with the last daemon's
/// id; it is sent again before any send can name that id.
#[gpui_kit::test]
fn a_file_given_back_after_a_daemon_restart_is_sent_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    let (_daemon, store, asked, _models) = librechat_store(LISTS, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    let used = store.update(cx, |s, cx| {
        let used = s.one_shot();
        assert!(s.take_turn(vec![], cx).is_some(), "not sent");
        used
    });
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| assert!(s.give_back(used, cx)));
    store.read_with(cx, |s, _| {
        assert!(s.uploading(), "ready with the last daemon's id")
    });
    cx.run_until_parked();
    assert_eq!(
        sent_to(&asked, UploadTo::LibreChat).len(),
        2,
        "not sent again"
    );
    store.read_with(cx, |s, _| {
        assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
    });
}

/// S4b: a copy on a LibreChat server that the message does not send is
/// let go (the daemon deletes it there): removed, emptied unsent, left
/// out then removed, or sent elsewhere by Try Again. Another account's id
/// is never sent once that account is no longer in use.
#[gpui_kit::test]
fn a_librechat_copy_the_message_does_not_send_is_let_go(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT, DIRECT])];
    const COPY: &str = "librechat-Tide table.txt";
    for way in [
        "remove",
        "discard",
        "left out, removed",
        "left out, Try Again",
        "reset",
    ] {
        let (daemon, store, _asked, _models) = librechat_store(LISTS, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        if way.starts_with("left out") {
            store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
            cx.run_until_parked();
        }
        store.update(cx, |s, cx| match way {
            "remove" | "left out, removed" => s.remove_attachment(id, cx),
            "discard" => s.discard_message(cx),
            "left out, Try Again" => s.retry_attachment(id, cx),
            _ => s.reset(cx),
        });
        cx.run_until_parked();
        let let_go = released(&daemon).contains(&COPY.to_string());
        assert_eq!(let_go, way != "reset", "{way}");
    }
}

/// S4b: an upload to LibreChat that answers for a chip removed meanwhile,
/// or from before a reconnect, lets the copy it made go.
#[gpui_kit::test]
fn a_librechat_copy_nobody_takes_is_let_go(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    for stale in [false, true] {
        let (daemon, store, _asked, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        if stale {
            store.update(cx, |s, cx| s.reconnected(cx));
        } else {
            let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
            store.update(cx, |s, cx| s.remove_attachment(id, cx));
        }
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        let _ = first.send(uploaded("librechat-first-copy"));
        cx.run_until_parked();
        assert!(
            released(&daemon).contains(&"librechat-first-copy".to_string()),
            "kept (stale: {stale})"
        );
    }
}

/// Review (4884567017): a LibreChat copy is the account's that sent it.
/// An upload answering once another account is in use, or a release tried
/// again after the switch, never sends its id; under the same account a
/// failed release is tried again.
#[gpui_kit::test]
fn a_librechat_copy_is_never_let_go_under_another_account(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    for way in [
        "late answer",
        "tried again",
        "tried again, same account",
        "tried again, same account, reconnected",
    ] {
        let (daemon, store, _asked, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        if way == "late answer" {
            store.update(cx, |s, cx| s.reset(cx));
            cx.run_until_parked();
            let _ = first.send(uploaded("librechat-last-account"));
            cx.run_until_parked();
            assert!(released(&daemon).is_empty(), "{way}");
            continue;
        }
        let _ = first.send(uploaded("librechat-this-account"));
        cx.run_until_parked();
        daemon.once::<methods::FilesReleaseHeld>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        )));
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.remove_attachment(id, cx));
        cx.run_until_parked();
        if way == "tried again" {
            store.update(cx, |s, cx| s.reset(cx));
        }
        if way.ends_with("reconnected") {
            store.update(cx, |s, cx| s.reconnected(cx));
        }
        cx.executor().advance_clock(HERMES_FILES_RETRY);
        cx.run_until_parked();
        let tries = released(&daemon).len();
        assert_eq!(tries, if way == "tried again" { 1 } else { 2 }, "{way}");
    }
}

/// Review 6294738278 ("Retain the LibreChat ID when a model change
/// precedes upload completion"): an upload to LibreChat that answers after
/// the message moved to a Direct model is left out with its id kept, so
/// Remove, emptying the message and Try Again let the copy go.
#[gpui_kit::test]
fn a_librechat_copy_answering_after_a_model_change_is_let_go_later(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT, DIRECT])];
    for way in ["remove", "discard", "Try Again"] {
        let (daemon, store, _asked, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        let _ = first.send(uploaded("librechat-late-copy"));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            assert!(s.attachments[0].failed(), "{way}: not left out");
            s.attachments[0].local_id
        });
        store.update(cx, |s, cx| match way {
            "remove" => s.remove_attachment(id, cx),
            "discard" => s.discard_message(cx),
            _ => s.retry_attachment(id, cx),
        });
        cx.run_until_parked();
        assert!(
            released(&daemon).contains(&"librechat-late-copy".to_string()),
            "{way}: kept on the server"
        );
    }
}

/// Review 6295109879 ("Release completed LibreChat copies before reconnect
/// replaces their IDs"): a reconnect sends a finished LibreChat file again,
/// and the daemon may still hold the first copy's record (the same daemon
/// keeps it): the first copy is let go as the file is sent again, and the
/// second when the message is emptied.
#[gpui_kit::test]
fn a_librechat_copy_replaced_after_a_reconnect_is_let_go(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
    const COPY: &str = "librechat-Tide table.txt";
    let (daemon, store, asked, _models) = librechat_store(LISTS, cx);
    open_chat(&store, "c-librechat", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.reconnected(cx));
    cx.run_until_parked();
    assert_eq!(
        sent_to(&asked, UploadTo::LibreChat).len(),
        2,
        "not sent again"
    );
    let copies = |daemon: &FakeDaemon| released(daemon).iter().filter(|id| *id == COPY).count();
    assert_eq!(copies(&daemon), 1, "the first copy kept");
    store.update(cx, |s, cx| s.discard_message(cx));
    cx.run_until_parked();
    assert_eq!(copies(&daemon), 2, "the second copy kept");
}

/// Review (4885711007): a send whose end the Mac never heard (a timeout, a
/// dropped socket) may still be taking its LibreChat files in the daemon:
/// given back, they are sent again for the next message, and the copies
/// that send holds are never let go from here, by a reconnect, Remove or
/// emptying the message. A send the daemon refused lets them go as before.
#[gpui_kit::test]
fn a_send_whose_end_is_unknown_keeps_its_librechat_copies(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT, "kestrel"])];
    for (code, then) in [
        ("rpc.timeout", "remove"),
        ("rpc.timeout", "discard"),
        ("transport.disconnected", "reconnect"),
        // Review (4885972543): the message moved to an Open WebUI model
        // while the send was out, so the copy comes back left out.
        ("rpc.timeout", "elsewhere, remove"),
        // Answered, and sent, but the answer could not be read.
        ("transport.decode", "remove"),
        ("rpc.invalidParams", "remove"),
    ] {
        let (daemon, store, _asked, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        let _ = first.send(uploaded("librechat-sent-copy"));
        cx.run_until_parked();
        let error = conduit_daemon::protocol::error(code, "no answer");
        let sent = store.update(cx, |s, cx| {
            let used = s.one_shot();
            assert!(s.take_turn(vec![], cx).is_some(), "not sent");
            if then.starts_with("elsewhere") {
                s.set_mention(Some(model("kestrel", "Kestrel")), cx);
            }
            (used, error)
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            let (used, error) = sent;
            assert!(s.give_back(used.unresolved(&error), cx));
        });
        cx.run_until_parked();
        let unknown = code != "rpc.invalidParams";
        let elsewhere = then.starts_with("elsewhere");
        // Sent again where it may go; for another model's message it is
        // left out with Try Again, naming no copy.
        assert_eq!(
            gates.lock().unwrap().len(),
            usize::from(unknown && !elsewhere),
            "{code}, {then}: sent again"
        );
        if elsewhere {
            store.read_with(cx, |s, _| {
                assert!(s.attachments[0].failed(), "{then}: not left out")
            });
        }
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| match then {
            "remove" | "elsewhere, remove" => s.remove_attachment(id, cx),
            "discard" => s.discard_message(cx),
            _ => s.reconnected(cx),
        });
        cx.run_until_parked();
        assert_eq!(
            released(&daemon).contains(&"librechat-sent-copy".to_string()),
            !unknown,
            "{code}, {then}: {:?}",
            released(&daemon)
        );
    }
}

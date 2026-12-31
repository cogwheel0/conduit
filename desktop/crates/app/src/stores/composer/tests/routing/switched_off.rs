//! What the account may no longer do, taken from it while a message is
//! written: what the message has already still goes.

use super::*;

const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "owl"])];

/// Options that allow all of it, or take all of it away, but what a message
/// may carry.
fn allow(daemon: &FakeDaemon, all: bool) {
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
        context: true,
        compare_models: all,
        compared_answer: all,
        attachments: conduit_protocol::AttachmentAvailability {
            files: all,
            images: all,
            notes_and_knowledge: all,
            ..Default::default()
        },
        ..Default::default()
    }));
}

/// Two models chosen, then comparing switched off: the first one answers,
/// and the composer says so. The note the message had goes along, though `#`
/// lists none any more.
#[gpui_kit::test]
fn the_first_of_two_models_answers_and_a_note_still_goes(cx: &mut TestAppContext) {
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    allow(&daemon, true);
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.toggle_compare_with(model("owl", "Owl"), cx);
        s.add_context(
            serde_json::from_value(json!({"id": "n1", "kind": "note", "name": "Pond survey"}))
                .unwrap(),
            cx,
        );
        assert!(s.context_offered());
        assert_eq!(s.comparison_off(), None);
    });
    allow(&daemon, false);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    let first = store.update(cx, |s, cx| {
        assert!(!s.context_offered(), "`#` still lists notes");
        let first = s.selected_model().unwrap().name.clone();
        assert_eq!(s.comparison_off().as_ref(), Some(&first));
        let turn = s.take_turn(vec![], cx).expect("held back");
        assert!(turn.compare_models.is_empty());
        assert_eq!(turn.context.len(), 1);
        first
    });
    let off = ComposerEvent::ComparisonOff { answers: first };
    assert_eq!(
        seen.lock().unwrap().iter().filter(|e| **e == off).count(),
        1
    );
}

/// The daemon refuses a file the account may not add: its chip and its notice
/// say why, not that the model doesn't take it.
#[gpui_kit::test]
fn a_file_the_account_may_not_add_says_why(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    allow(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let refuse: Uploader = Arc::new(|_| {
        Box::pin(async {
            let mut e = conduit_daemon::protocol::error("unsupported", "not allowed");
            e.args.insert("reason".into(), "uploadsNotAllowed".into());
            Err(UploadError::from_rpc(&e))
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(refuse)).with_converter(None));
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.attachments[0].refusal(), Some(Refusal::NotAllowed));
        assert!(s.send_blocked());
    });
    let l10n = crate::l10n::L10n::new("en");
    let said: Vec<String> = seen
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| crate::views::chat::composer_notices::composer_notice(&l10n, e))
        .collect();
    assert_eq!(said, [l10n.file_refusal_uploads_not_allowed()]);
}

/// Advanced switched off only hides the command: a pair chosen before still
/// answers.
#[gpui_kit::test]
fn a_pair_chosen_before_answers_without_the_command(cx: &mut TestAppContext) {
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    allow(&daemon, true);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| s.toggle_compare_with(model("owl", "Owl"), cx));
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
        compare_models: false,
        compared_answer: true,
        ..Default::default()
    }));
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(!s.options.compare_models);
        assert_eq!(s.comparison_off(), None);
        let turn = s.take_turn(vec![], cx).expect("held back");
        assert_eq!(turn.compare_models, ["kestrel", "owl"]);
    });
}

/// An `@` model answers instead of the one shown, so its own answer counts:
/// for comparing, and for `#`, which follow what changes for it later.
#[gpui_kit::test]
fn an_at_models_own_answer_counts_and_follows_a_change(cx: &mut TestAppContext) {
    let (daemon, store, _) = routed_store(LISTS, true, cx);
    let allow_owl = |all: bool| {
        daemon.on::<methods::ComposerOptions>(move |p: &serde_json::Value| {
            let owl = p["modelId"] == "owl";
            verdicts_with(ComposerOptions {
                context: true,
                compared_answer: owl && all,
                attachments: conduit_protocol::AttachmentAvailability {
                    notes_and_knowledge: owl && all,
                    ..Default::default()
                },
                ..Default::default()
            })(p)
        });
    };
    allow_owl(true);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.toggle_compare_with(model("heron", "Heron"), cx);
        assert!(s.comparison_off().is_some());
        s.set_mention(Some(model("owl", "Owl")), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.comparison_off(), None);
        assert!(s.context_offered());
    });
    allow_owl(false);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert_eq!(s.comparison_off().as_deref(), Some("Owl"));
        assert!(!s.context_offered(), "`#` still lists notes");
    });
}

/// A file of the last account's is answered, taken or refused, once another
/// account's file is in the box: that one stays as it is, and nothing is said.
#[gpui_kit::test]
fn a_late_answer_for_the_last_accounts_file_is_not_the_next_ones(cx: &mut TestAppContext) {
    for taken in [true, false] {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        type Answer = Result<conduit_protocol::UploadedFile, UploadError>;
        let answers: Arc<Mutex<Vec<futures::channel::oneshot::Sender<Answer>>>> = Arc::default();
        let out = answers.clone();
        let uploader: Uploader = Arc::new(move |_| {
            let (tell, told) = futures::channel::oneshot::channel();
            out.lock().unwrap().push(tell);
            Box::pin(async move {
                // Never answered: the test is over.
                let over = |_| Err(UploadError::manual("the test is over"));
                told.await.unwrap_or_else(over)
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        let seen = events(&store, cx);
        let attach = |name: &str, cx: &mut TestAppContext| {
            open_chat(&store, "c-owui", cx);
            let file = a_file(name);
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
            cx.run_until_parked();
        };
        attach("tides.txt", cx);
        store.update(cx, |s, cx| s.reset(cx));
        attach("heron.txt", cx);
        assert_eq!(answers.lock().unwrap().len(), 2, "both went out");

        let late = answers.lock().unwrap().remove(0);
        let answer = match taken {
            true => Ok(serde_json::from_value(
                json!({"id": "file-tides", "name": "tides.txt", "size": 3}),
            )
            .unwrap()),
            false => Err(UploadError::manual("refused")),
        };
        assert!(late.send(answer).is_ok(), "still waited for");
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let [heron] = &s.attachments[..] else {
                panic!("one file, the next account's");
            };
            assert_eq!(heron.name, "heron.txt");
            assert!(
                matches!(heron.state, UploadState::Uploading { .. }),
                "taken {taken}"
            );
        });
        let said = (seen.lock().unwrap().iter())
            .any(|e| matches!(e, ComposerEvent::AttachmentFailed { .. }));
        assert!(!said, "taken {taken}");
    }
}

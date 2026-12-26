//! `#` context (knowledge bases, notes, knowledge files and web pages) goes
//! only with a message whose model takes it, as the core's
//! `composer.options` says (`chatSendTakesContext`).

use super::*;
use conduit_protocol::ContextAttachmentKind;

/// [`routed_store`] whose options offer context only to Open WebUI's own
/// models, as the core does.
fn context_store(
    lists: &'static [(&'static str, &'static [&'static str])],
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>) {
    let daemon = FakeDaemon::new();
    let verdict = verdicts(Some(true));
    daemon.on::<methods::ComposerOptions>(move |params| {
        let mut options = verdict(params)?;
        let takes =
            verdict_for(params.get("modelId").and_then(|m| m.as_str())) == Some("openWebUi");
        options["context"] = json!(takes);
        options["attachments"]["notesAndKnowledge"] = json!(takes);
        Ok(options)
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, lists);
    selects_from(&daemon, lists[0].1);
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None).with_converter(None));
    (daemon, store)
}

/// Context chosen for an Open WebUI model stays out of a message to a
/// model that takes none: shown, said once with what it is, and Send waits
/// for its removal. Back to a model that takes it, it goes again. An `@`
/// model's own answer counts the same.
#[gpui_kit::test]
fn context_is_left_out_of_a_message_whose_model_takes_none(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT, LIBRECHAT])];
    let (_daemon, store) = context_store(LISTS, cx);
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.add_knowledge(
            KnowledgeSummary {
                id: "kb-tides".into(),
                name: "Tide notes".into(),
                description: None,
            },
            cx,
        );
        s.add_context(
            ContextAttachmentDto {
                id: "note-pond".into(),
                kind: ContextAttachmentKind::Note,
                name: "Pond survey".into(),
                url: None,
                content: None,
                collection_name: None,
                file_id: None,
            },
            cx,
        );
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(!s.send_blocked(), "Open WebUI"));
    let left_out = |seen: &Mutex<Vec<ComposerEvent>>| {
        seen.lock()
            .unwrap()
            .iter()
            .filter(|e| matches!(e, ComposerEvent::ContextLeftOut { .. }))
            .cloned()
            .collect::<Vec<_>>()
    };
    for picked in [LIBRECHAT, DIRECT] {
        seen.lock().unwrap().clear();
        store.update(cx, |s, cx| s.select_model(picked, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(s.context_left_out(), "{picked}");
            assert!(s.send_blocked(), "{picked}: Send goes");
            assert!(s.take_turn(vec![], cx).is_none(), "{picked}: sent");
            assert_eq!((s.knowledge.len(), s.context.len()), (1, 1), "{picked}");
            // Asked again, it is not said again.
            s.refresh_options(cx);
        });
        cx.run_until_parked();
        assert_eq!(
            left_out(&seen),
            [ComposerEvent::ContextLeftOut {
                names: vec!["Tide notes".into(), "Pond survey".into()],
            }],
            "{picked}"
        );
        store.update(cx, |s, cx| s.select_model("kestrel", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.send_blocked(), "{picked}: back"));
        // What was said goes once it no longer holds.
        assert!(
            seen.lock().unwrap().contains(&ComposerEvent::ContextBack),
            "{picked}: the notice stays"
        );
    }
    // An `@` model is asked of its own.
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.context_left_out(), "@ Direct"));
    // Removed, it goes with its notice.
    seen.lock().unwrap().clear();
    store.update(cx, |s, cx| s.remove_context("note-pond", cx));
    assert!(
        !seen.lock().unwrap().contains(&ComposerEvent::ContextBack),
        "said gone too soon"
    );
    store.update(cx, |s, cx| s.remove_knowledge("kb-tides", cx));
    assert!(
        seen.lock().unwrap().contains(&ComposerEvent::ContextBack),
        "the notice stays"
    );
    store.update(cx, |s, cx| {
        s.add_knowledge(
            KnowledgeSummary {
                id: "kb-tides".into(),
                name: "Tide notes".into(),
                description: None,
            },
            cx,
        );
        s.add_context(
            ContextAttachmentDto {
                id: "note-pond".into(),
                kind: ContextAttachmentKind::Note,
                name: "Pond survey".into(),
                url: None,
                content: None,
                collection_name: None,
                file_id: None,
            },
            cx,
        );
    });
    store.update(cx, |s, cx| s.set_mention(None, cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        let turn = s.take_turn(vec![], cx).expect("not sent with its context");
        assert_eq!((turn.knowledge.len(), turn.context.len()), (1, 1));
    });
}

/// Knowledge and a note, chosen for the next message.
fn choose_context(store: &Entity<ComposerStore>, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| {
        s.add_knowledge(
            KnowledgeSummary {
                id: "kb-tides".into(),
                name: "Tide notes".into(),
                description: None,
            },
            cx,
        );
        s.add_context(
            ContextAttachmentDto {
                id: "note-pond".into(),
                kind: ContextAttachmentKind::Note,
                name: "Pond survey".into(),
                url: None,
                content: None,
                collection_name: None,
                file_id: None,
            },
            cx,
        );
    });
}

fn said(seen: &Mutex<Vec<ComposerEvent>>) -> Vec<ComposerEvent> {
    seen.lock()
        .unwrap()
        .iter()
        .filter(|e| {
            matches!(
                e,
                ComposerEvent::ContextLeftOut { .. } | ComposerEvent::ContextBack
            )
        })
        .cloned()
        .collect()
}

/// Review (4886584126): while the model the message goes to has not said
/// whether it takes context (a pick still out), Send and Queue wait with
/// it, as files wait for their verdict; they go once it says it does.
#[gpui_kit::test]
fn context_waits_for_its_models_verdict(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "osprey", DIRECT])];
    let (daemon, store) = context_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    choose_context(&store, cx);
    store.update(cx, |s, cx| s.select_model(DIRECT, cx));
    cx.run_until_parked();
    let pick = daemon.hold::<methods::ModelsSelect>();
    store.update(cx, |s, cx| s.select_model("osprey", cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(s.uploading(), "Send goes before the verdict");
        assert!(s.take_turn(vec![], cx).is_none(), "sent before the verdict");
        assert_eq!((s.knowledge.len(), s.context.len()), (1, 1));
    });
    drop(pick);
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        let turn = s.take_turn(vec![], cx).expect("held after the verdict");
        assert_eq!((turn.knowledge.len(), turn.context.len()), (1, 1));
    });
}

/// Review (4886584133, 4886584145): what was said stays while the next
/// model's verdict is out, is not said again when it also takes none, and
/// is said anew with what is left when part of the context is removed.
#[gpui_kit::test]
fn the_left_out_notice_follows_what_is_left_out(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT, LIBRECHAT])];
    let (daemon, store) = context_store(LISTS, cx);
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    choose_context(&store, cx);
    store.update(cx, |s, cx| s.select_model(DIRECT, cx));
    cx.run_until_parked();
    let pick = daemon.hold::<methods::ModelsSelect>();
    store.update(cx, |s, cx| s.select_model(LIBRECHAT, cx));
    cx.run_until_parked();
    drop(pick);
    cx.run_until_parked();
    assert_eq!(
        said(&seen),
        [ComposerEvent::ContextLeftOut {
            names: vec!["Tide notes".into(), "Pond survey".into()],
        }],
        "withdrawn or said again across a pick"
    );
    seen.lock().unwrap().clear();
    store.update(cx, |s, cx| s.remove_knowledge("kb-tides", cx));
    assert_eq!(
        said(&seen),
        [ComposerEvent::ContextLeftOut {
            names: vec!["Pond survey".into()],
        }],
        "the notice still names what was removed"
    );
}

/// Outside-diff review on #1613: `#` is offered for the model the message
/// goes to, an `@` model's own answer included, either way round.
#[gpui_kit::test]
fn hash_is_offered_for_the_model_the_message_goes_to(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
    let (_daemon, store) = context_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    store.read_with(cx, |s, _| assert!(s.context_offered(), "Open WebUI"));
    store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(!s.context_offered(), "@ Direct"));
    store.update(cx, |s, cx| {
        s.set_mention(None, cx);
        s.select_model(DIRECT, cx);
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("kestrel", "Kestrel")), cx)
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.context_offered(), "@ Open WebUI"));
}

/// Review (4887237268): a message given back with its `@` model asks that
/// model's answer again (another `@` chosen and dropped meanwhile let it
/// go), rather than waiting for one nobody asked for.
#[gpui_kit::test]
fn a_message_given_back_asks_its_at_models_answer_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "osprey", "heron"])];
    let (_daemon, store) = context_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    choose_context(&store, cx);
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("osprey", "Osprey")), cx)
    });
    cx.run_until_parked();
    let used = store.update(cx, |s, cx| {
        let used = s.one_shot();
        assert!(s.take_turn(vec![], cx).is_some(), "not sent");
        s.set_mention(Some(model("heron", "Heron")), cx);
        s.set_mention(None, cx);
        used
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| assert!(s.give_back(used, cx)));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(!s.uploading(), "waits for an answer never asked for");
        assert!(s.take_turn(vec![], cx).is_some(), "not sent again");
    });
}

/// Review (4887237268): when the model's answer cannot be read while
/// context waits for it, the composer says so, as it does for files.
#[gpui_kit::test]
fn an_unread_answer_is_said_while_context_waits_for_it(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ComposerOptions>(|_| {
        Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        ))
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None).with_converter(None));
    let seen = events(&store, cx);
    let answer = daemon.hold::<methods::ComposerOptions>();
    open_chat(&store, "c-owui", cx);
    choose_context(&store, cx);
    drop(answer);
    cx.run_until_parked();
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::VerdictUnavailable),
        "said nothing"
    );
}

/// Review (4887711322): a new chat's first send lands while the next
/// message waits with an `@` model and context: the chat's new id is the
/// `@` model's question too, asked again, so Send does not wait for an
/// answer nobody asked for. A draft that becomes the chat's
/// (`adopt_draft`) and a composer that follows it (`follow_chat`, Quick
/// Ask's) alike.
#[gpui_kit::test]
fn a_new_chats_id_asks_its_at_models_answer_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[
        ("", &["kestrel", "osprey"]),
        ("c-new", &["kestrel", "osprey"]),
    ];
    for follows in [false, true] {
        let (_daemon, store) = context_store(LISTS, cx);
        store.update(cx, |s, cx| {
            if !follows {
                s.switch_draft(Some(key(None)), "", cx);
            }
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.set_mention(Some(model("osprey", "Osprey")), cx)
        });
        choose_context(&store, cx);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.takes_context(), Some(true), "{follows}")
        });
        store.update(cx, |s, cx| {
            if follows {
                s.follow_chat(Some("c-new".into()), cx);
            } else {
                s.adopt_draft(key(Some("c-new")), "", cx);
            }
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(!s.uploading(), "follows: {follows}: waits for nobody");
            assert!(s.take_turn(vec![], cx).is_some(), "follows: {follows}");
        });
    }
}

/// Review (4887711356): the selected model's answer failing to come says
/// nothing when the next message does not wait for it: its `@` model has
/// already said it takes the context, and no file waits.
#[gpui_kit::test]
fn an_unread_answer_says_nothing_when_nothing_waits_for_it(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "osprey"])];
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ComposerOptions>(|params| {
        if params.get("modelId").and_then(|m| m.as_str()) == Some("kestrel") {
            return Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "busy",
            ));
        }
        Ok(json!({ "context": true }))
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None).with_converter(None));
    let seen = events(&store, cx);
    // The chat's own model's answer is held while the `@` model answers.
    let selected = daemon.hold_one::<methods::ComposerOptions>(0);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("osprey", "Osprey")), cx)
    });
    choose_context(&store, cx);
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert_eq!(s.takes_context(), Some(true)));
    drop(selected);
    cx.run_until_parked();
    assert!(
        !seen
            .lock()
            .unwrap()
            .contains(&ComposerEvent::VerdictUnavailable),
        "said the message waits when it does not"
    );
}

/// #1630: an `@` model's answer that comes after the message moved to
/// another `@` model is dropped, and its question is no longer counted as
/// out: chosen again, that model is asked again, and Send goes.
#[gpui_kit::test]
fn a_dropped_at_answer_leaves_no_question_out(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "osprey", "heron"])];
    let (daemon, store) = context_store(LISTS, cx);
    open_chat(&store, "c-owui", cx);
    choose_context(&store, cx);
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("osprey", "Osprey")), cx)
    });
    cx.run_until_parked();
    let heron = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| s.set_mention(Some(model("heron", "Heron")), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("osprey", "Osprey")), cx)
    });
    cx.run_until_parked();
    drop(heron);
    cx.run_until_parked();
    store.update(cx, |s, cx| s.set_mention(Some(model("heron", "Heron")), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert_eq!(s.takes_context(), Some(true), "never asked again");
        assert!(s.take_turn(vec![], cx).is_some(), "Send waits");
    });
}

/// #1630: a read that failed while nothing waited on it (an `@` model had
/// said it takes the context) does not keep the next one quiet: when the
/// message then waits on an answer that cannot be read, it is said.
#[gpui_kit::test]
fn an_unread_answer_is_said_once_the_message_waits_on_it(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", "osprey", "heron"])];
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ComposerOptions>(|params| {
        if params.get("modelId").and_then(|m| m.as_str()) == Some("osprey") {
            return Ok(json!({ "context": true }));
        }
        Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        ))
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None).with_converter(None));
    let seen = events(&store, cx);
    let selected = daemon.hold_one::<methods::ComposerOptions>(0);
    open_chat(&store, "c-owui", cx);
    store.update(cx, |s, cx| {
        s.set_mention(Some(model("osprey", "Osprey")), cx)
    });
    choose_context(&store, cx);
    cx.run_until_parked();
    drop(selected);
    cx.run_until_parked();
    assert!(
        !seen
            .lock()
            .unwrap()
            .contains(&ComposerEvent::VerdictUnavailable),
        "said while the @ model's answer was enough"
    );
    store.update(cx, |s, cx| s.set_mention(Some(model("heron", "Heron")), cx));
    cx.run_until_parked();
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::VerdictUnavailable),
        "Send waits and nothing says why"
    );
}

/// #1630 sweep: a draft that becomes a new chat's (its first send landed)
/// keeps a verdict for context without an `@` model: its own options are
/// the chat's now, asked again, never waited on without being asked.
#[gpui_kit::test]
fn a_new_chats_id_keeps_context_answered_without_an_at_model(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("", &["kestrel"]), ("c-new", &["kestrel"])];
    let (_daemon, store) = context_store(LISTS, cx);
    store.update(cx, |s, cx| {
        s.switch_draft(Some(key(None)), "", cx);
        s.refresh_models(cx);
    });
    cx.run_until_parked();
    choose_context(&store, cx);
    store.read_with(cx, |s, _| assert_eq!(s.takes_context(), Some(true)));
    store.update(cx, |s, cx| s.adopt_draft(key(Some("c-new")), "", cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        assert!(!s.uploading(), "waits for options nobody asked for");
        assert!(s.take_turn(vec![], cx).is_some());
    });
}

/// Review (4889524631): what was said about one wait is not the next
/// one's. Context removed and chosen again before another read is a new
/// wait: its failed read is said again. Failures within one wait stay
/// quiet.
#[gpui_kit::test]
fn a_new_wait_after_the_context_went_is_said_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
    let daemon = FakeDaemon::new();
    daemon.on::<methods::ComposerOptions>(|_| {
        Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        ))
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None).with_converter(None));
    let seen = events(&store, cx);
    open_chat(&store, "c-owui", cx);
    let said = |seen: &Mutex<Vec<ComposerEvent>>| {
        seen.lock()
            .unwrap()
            .iter()
            .filter(|e| **e == ComposerEvent::VerdictUnavailable)
            .count()
    };
    choose_context(&store, cx);
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    assert_eq!(said(&seen), 1, "the first wait");
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    assert_eq!(said(&seen), 1, "said twice within one wait");
    store.update(cx, |s, cx| {
        s.remove_knowledge("kb-tides", cx);
        s.remove_context("note-pond", cx);
    });
    choose_context(&store, cx);
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    assert_eq!(said(&seen), 2, "the new wait said nothing");
}

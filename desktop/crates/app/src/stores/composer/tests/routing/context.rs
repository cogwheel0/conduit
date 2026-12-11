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

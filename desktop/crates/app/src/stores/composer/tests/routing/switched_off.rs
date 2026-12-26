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

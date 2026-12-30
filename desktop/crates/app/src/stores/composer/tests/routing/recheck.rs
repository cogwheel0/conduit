//! A file a Direct model does not read is tried again for the next one.

use super::*;

const LISTS: &[(&str, &[&str])] = &[("c-river", &[DIRECT, APPLE, "kestrel"])];

type Asked = Arc<Mutex<Vec<(UploadTo, Option<String>)>>>;

/// [`DIRECT`] refuses every file with `reason`, the first once `gate` opens;
/// any other model takes it.
fn store_refusing(
    reason: &'static str,
    gate: Option<futures::channel::oneshot::Receiver<()>>,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, Asked) {
    let refusal = UploadError {
        message: reason.into(),
        retry: Retry::Manual,
        wait: Duration::ZERO,
        reason: Some(reason.into()),
        limit: None,
        refusal: None,
        said: None,
    };
    store_failing(refusal, gate, cx)
}

/// [`store_refusing`] with the whole error.
fn store_failing(
    error: UploadError,
    gate: Option<futures::channel::oneshot::Receiver<()>>,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, Asked) {
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let asked: Asked = Arc::default();
    let log = asked.clone();
    let gate = Arc::new(Mutex::new(gate));
    let uploader: Uploader = Arc::new(move |req: UploadRequest| {
        let model = req.direct.map(|d| d.model);
        log.lock().unwrap().push((req.to, model.clone()));
        let gate = gate.lock().unwrap().take();
        let error = error.clone();
        Box::pin(async move {
            if let Some(gate) = gate {
                let _ = gate.await;
            }
            if model.as_deref() != Some(DIRECT) {
                return uploaded("direct-local:held-river");
            }
            Err(error)
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    open_chat(&store, "c-river", cx);
    let notes = a_file("River.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    (daemon, store, asked)
}

fn mention(store: &Entity<ComposerStore>, id: &str, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.set_mention(Some(model(id, id)), cx));
}

fn done(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> bool {
    store.read_with(cx, |s, _| {
        matches!(s.attachments[0].state, UploadState::Done { .. })
    })
}

#[gpui_kit::test]
fn a_file_a_direct_model_does_not_read_is_tried_for_the_next_one(cx: &mut TestAppContext) {
    for reason in ["noImages", "unsupportedDocument"] {
        let (_daemon, store, asked) = store_refusing(reason, None, cx);
        assert!(!done(&store, cx), "{reason}");
        mention(&store, APPLE, cx);
        cx.run_until_parked();
        assert!(done(&store, cx), "{reason}");
        assert_eq!(
            asked.lock().unwrap()[1..],
            [(UploadTo::Device, Some(APPLE.to_string()))],
            "{reason}"
        );
    }
}

/// A Direct model that is gone is no refusal of the file: the daemon names the
/// model and gives no reason, and the file is one that could not be attached.
#[gpui_kit::test]
fn a_file_for_a_model_that_is_gone_is_tried_for_the_next_one(cx: &mut TestAppContext) {
    let mut gone =
        conduit_daemon::protocol::error("resource.notFound", "that model is not available");
    gone.args.insert("model".into(), DIRECT.into());
    let (_daemon, store, asked) = store_failing(UploadError::from_rpc(&gone), None, cx);
    store.read_with(cx, |s, _| {
        assert!(s.attachments[0].can_retry());
        assert_eq!(s.attachments[0].refusal(), None);
    });
    mention(&store, APPLE, cx);
    cx.run_until_parked();
    assert!(done(&store, cx));
    assert_eq!(
        asked.lock().unwrap()[1..],
        [(UploadTo::Device, Some(APPLE.to_string()))]
    );
}

/// Only Try Again sends a file kept on this computer to a server; a Direct
/// model chosen after that one is asked.
#[gpui_kit::test]
fn a_servers_model_gets_no_file_a_direct_model_refused(cx: &mut TestAppContext) {
    let (_daemon, store, asked) = store_refusing("noImages", None, cx);
    mention(&store, "kestrel", cx);
    cx.run_until_parked();
    assert_eq!(asked.lock().unwrap().len(), 1);
    store.read_with(cx, |s, _| assert!(s.attachments[0].can_retry()));
    mention(&store, APPLE, cx);
    cx.run_until_parked();
    assert!(done(&store, cx));
}

#[gpui_kit::test]
fn a_file_refused_for_itself_stays_refused(cx: &mut TestAppContext) {
    for reason in ["documentTooLarge", "tooManyImages", "tooManyDocuments"] {
        let (_daemon, store, asked) = store_refusing(reason, None, cx);
        mention(&store, APPLE, cx);
        cx.run_until_parked();
        assert_eq!(asked.lock().unwrap().len(), 1, "{reason}");
        store.read_with(cx, |s, _| assert!(s.attachments[0].can_retry(), "{reason}"));
    }
}

#[gpui_kit::test]
fn a_model_named_before_the_refusal_lands_is_asked_once(cx: &mut TestAppContext) {
    let (open, gate) = futures::channel::oneshot::channel();
    let (_daemon, store, asked) = store_refusing("noImages", Some(gate), cx);
    mention(&store, "kestrel", cx);
    mention(&store, APPLE, cx);
    cx.run_until_parked();
    let _ = open.send(());
    cx.run_until_parked();
    assert!(done(&store, cx));
    assert_eq!(
        asked.lock().unwrap()[1..],
        [(UploadTo::Device, Some(APPLE.to_string()))]
    );
}
